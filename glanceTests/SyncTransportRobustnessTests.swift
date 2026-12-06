import Network
import XCTest
@testable import glance

/// The transport's restart decisions, its interface filter and its Local
/// Network status, as pure logic plus the coordinator over the in-memory
/// network. No sockets, no sleeps: time is passed in.
@MainActor
final class SyncTransportRobustnessTests: XCTestCase {
    private let idA = DeviceID("00000000-0000-0000-0000-00000000000a")!  // lower: dials
    private let idB = DeviceID("00000000-0000-0000-0000-00000000000b")!
    private let idC = DeviceID("00000000-0000-0000-0000-00000000000c")!

    private typealias Path = SyncRestartPolicy.Path
    private let wifi = Path(isSatisfied: true, interfaces: ["en0", "lo0"])

    // MARK: - Restart policy

    func testFirstPathIsOnlyABaseline() {
        var policy = SyncRestartPolicy()
        XCTAssertFalse(policy.pathUpdated(wifi, now: 0))
        XCTAssertNil(policy.deadline)
        XCTAssertFalse(policy.fire(now: 100))
    }

    func testRepeatedPathUpdatesAreIgnored() {
        var policy = SyncRestartPolicy()
        policy.pathUpdated(wifi, now: 0)
        XCTAssertFalse(policy.pathUpdated(wifi, now: 1))
        XCTAssertFalse(policy.pathUpdated(Path(isSatisfied: true, interfaces: ["lo0", "en0", "en0"]), now: 2),
                       "the same interfaces in another order are no change")
        XCTAssertNil(policy.deadline)
    }

    func testInterfaceChangeRestartsOnceAfterTheDebounce() {
        var policy = SyncRestartPolicy()
        policy.pathUpdated(wifi, now: 0)
        XCTAssertTrue(policy.pathUpdated(Path(isSatisfied: true, interfaces: ["en0", "en5", "lo0"]), now: 10))
        XCTAssertEqual(policy.deadline, 12)
        XCTAssertFalse(policy.fire(now: 11.9))
        XCTAssertTrue(policy.fire(now: 12))
        XCTAssertFalse(policy.fire(now: 13), "each restart fires once")
        XCTAssertNil(policy.deadline)
    }

    func testStatusChangeRestarts() {
        var policy = SyncRestartPolicy()
        policy.pathUpdated(wifi, now: 0)
        XCTAssertTrue(policy.pathUpdated(Path(isSatisfied: false, interfaces: ["en0", "lo0"]), now: 5))
        XCTAssertTrue(policy.fire(now: 7))
        XCTAssertTrue(policy.pathUpdated(wifi, now: 8), "and again when the network comes back")
        XCTAssertTrue(policy.fire(now: 10))
    }

    func testABurstOfChangesCollapsesIntoOneRestartAfterTheLast() {
        var policy = SyncRestartPolicy()
        policy.pathUpdated(wifi, now: 0)
        policy.pathUpdated(Path(isSatisfied: false, interfaces: ["lo0"]), now: 10)
        policy.pathUpdated(Path(isSatisfied: true, interfaces: ["lo0", "utun3"]), now: 11)
        policy.pathUpdated(Path(isSatisfied: true, interfaces: ["en0", "lo0", "utun3"]), now: 11.5)
        XCTAssertFalse(policy.fire(now: 13))
        XCTAssertTrue(policy.fire(now: 13.5))
        XCTAssertFalse(policy.fire(now: 20))
    }

    func testWakeRestartsAfterTheDebounceAndAbsorbsTheNetworkComingBack() {
        var policy = SyncRestartPolicy()
        policy.pathUpdated(wifi, now: 0)
        policy.systemDidWake(now: 50)
        XCTAssertEqual(policy.deadline, 52)
        // Wi-Fi drops and rejoins right after the wake.
        policy.pathUpdated(Path(isSatisfied: false, interfaces: ["lo0"]), now: 50.5)
        policy.pathUpdated(wifi, now: 51)
        XCTAssertFalse(policy.fire(now: 52))
        XCTAssertTrue(policy.fire(now: 53))
        XCTAssertFalse(policy.fire(now: 60))
    }

    func testWakeBeforeAnyPathStillRestarts() {
        var policy = SyncRestartPolicy()
        policy.systemDidWake(now: 3)
        XCTAssertTrue(policy.fire(now: 5))
    }

    func testPeerToPeerWiFiComingAndGoingIsNoChange() {
        var policy = SyncRestartPolicy()
        policy.pathUpdated(wifi, now: 0)
        XCTAssertFalse(policy.pathUpdated(Path(isSatisfied: true, interfaces: ["en0", "lo0", "awdl0", "llw0"]), now: 1))
        XCTAssertFalse(policy.pathUpdated(wifi, now: 2))
        XCTAssertNil(policy.deadline)
    }

    func testFailureRestartsAfterFiveSecondsButKeepsAnEarlierRestart() {
        var policy = SyncRestartPolicy()
        policy.pathUpdated(wifi, now: 0)
        policy.componentFailed(now: 10)
        XCTAssertEqual(policy.deadline, 15)
        policy.componentFailed(now: 12)
        XCTAssertEqual(policy.deadline, 15, "a second failure doesn't push the restart back")

        policy.systemDidWake(now: 20)
        policy.componentFailed(now: 20.5)
        XCTAssertEqual(policy.deadline, 22, "a sooner restart already pending wins")
    }

    func testResetForgetsThePendingRestartAndTheBaseline() {
        var policy = SyncRestartPolicy()
        policy.pathUpdated(wifi, now: 0)
        policy.systemDidWake(now: 1)
        policy.reset()
        XCTAssertNil(policy.deadline)
        XCTAssertNil(policy.lastPath)
        XCTAssertFalse(policy.pathUpdated(Path(isSatisfied: true, interfaces: ["en5"]), now: 2),
                       "the first path after a reset is a new baseline")
    }

    func testTunnelsComingAndGoingAreNoChange() {
        var policy = SyncRestartPolicy()
        policy.pathUpdated(wifi, now: 0)
        for interfaces in [["en0", "lo0", "utun3"], ["utun4", "en0", "lo0", "utun3"], ["en0", "ipsec0", "feth2847"],
                           ["en0", "ppp0", "gpd0", "nan0"], ["en0"]] {
            XCTAssertFalse(policy.pathUpdated(Path(isSatisfied: true, interfaces: interfaces), now: 1), "\(interfaces)")
        }
        XCTAssertNil(policy.deadline)
        XCTAssertTrue(policy.pathUpdated(Path(isSatisfied: true, interfaces: ["en0", "utun3", "bridge0"]), now: 2),
                      "Thunderbolt Bridge coming up is a change")
    }

    func testRepeatedFailuresBackOffUpToFiveMinutes() {
        var policy = SyncRestartPolicy()
        policy.pathUpdated(wifi, now: 0)
        var now: TimeInterval = 100
        var delays: [TimeInterval] = []
        for _ in 0..<9 {
            policy.componentFailed(now: now)
            let deadline = policy.deadline!
            delays.append(deadline - now)
            XCTAssertFalse(policy.fire(now: deadline - 0.1))
            XCTAssertTrue(policy.fire(now: deadline))
            now = deadline + 1  // the rebuilt listener fails again right away
        }
        XCTAssertEqual(delays, [5, 10, 20, 40, 80, 160, 300, 300, 300])
        XCTAssertEqual(policy.failureStreak, 9)
    }

    func testBackoffStartsOverOnceTheListenerAndBrowserStayUp() {
        var policy = SyncRestartPolicy()
        policy.pathUpdated(wifi, now: 0)
        policy.componentFailed(now: 10)
        XCTAssertTrue(policy.fire(now: 15))
        policy.componentsReady(now: 16)
        policy.componentFailed(now: 20)
        XCTAssertEqual(policy.deadline, 30, "up only briefly: the streak goes on")
        XCTAssertTrue(policy.fire(now: 30))

        policy.componentsReady(now: 31)
        policy.componentsReady(now: 60)
        policy.componentFailed(now: 91)
        XCTAssertEqual(policy.failureStreak, 1, "up for a minute: a new streak")
        XCTAssertEqual(policy.deadline, 96)
    }

    func testResetForgetsTheFailureStreak() {
        var policy = SyncRestartPolicy()
        policy.componentFailed(now: 0)
        policy.componentFailed(now: 1)
        policy.reset()
        XCTAssertEqual(policy.failureStreak, 0)
        policy.componentFailed(now: 10)
        XCTAssertEqual(policy.deadline, 15)
    }

    func testAPairingPutsOffARestartForAWhile() {
        var policy = SyncRestartPolicy()
        policy.pathUpdated(wifi, now: 0)
        policy.pathUpdated(Path(isSatisfied: true, interfaces: ["en0", "en5"]), now: 10)
        XCTAssertFalse(policy.fire(now: 12, isPairing: true))
        XCTAssertEqual(policy.deadline, 17, "looked at again a few seconds later")
        XCTAssertFalse(policy.fire(now: 17, isPairing: true))
        XCTAssertTrue(policy.fire(now: 22, isPairing: false), "the pairing finished")
        XCTAssertNil(policy.deadline)
    }

    func testAPairingCantPutOffARestartForever() {
        var policy = SyncRestartPolicy()
        policy.pathUpdated(wifi, now: 0)
        policy.pathUpdated(Path(isSatisfied: false, interfaces: []), now: 10)
        var now: TimeInterval = 12
        var deferrals = 0
        while !policy.fire(now: now, isPairing: true) {
            deferrals += 1
            now = policy.deadline!
            XCTAssertLessThanOrEqual(now, 12 + SyncRestartPolicy.maxPairingDeferral)
        }
        XCTAssertEqual(now, 12 + SyncRestartPolicy.maxPairingDeferral)
        XCTAssertEqual(deferrals, 18)
        XCTAssertNil(policy.deadline)
    }

    func testARestartAfterAWakeDoesntWaitForAPairing() {
        var policy = SyncRestartPolicy()
        policy.pathUpdated(wifi, now: 0)
        policy.systemDidWake(now: 50)
        XCTAssertTrue(policy.fire(now: 52, isPairing: true))
        // The next restart, for a network change, waits again.
        policy.pathUpdated(Path(isSatisfied: true, interfaces: ["en5"]), now: 60)
        XCTAssertFalse(policy.fire(now: 62, isPairing: true))
    }

    // MARK: - Bonjour renames

    func testRenamesAreRetriedABoundedNumberOfTimes() {
        var policy = SyncRenamePolicy()
        var delays: [TimeInterval] = []
        while let delay = policy.renamed() { delays.append(delay) }
        XCTAssertEqual(delays, [2, 5, 15, 30, 60])
        XCTAssertNil(policy.renamed(), "given up until the transport restarts")
        policy.reset()
        XCTAssertEqual(policy.renamed(), 2)
    }

    func testRenamedServiceNamesAreRecognized() {
        let id = idA.rawValue
        XCTAssertFalse(SyncRenamePolicy.isRenamed(id, expected: id))
        XCTAssertFalse(SyncRenamePolicy.isRenamed(id.uppercased(), expected: id))
        XCTAssertTrue(SyncRenamePolicy.isRenamed("\(id) (2)", expected: id))
        XCTAssertTrue(SyncRenamePolicy.isRenamed(idB.rawValue, expected: id))
    }

    // MARK: - Pairing in progress

    func testPairingMessagesMarkAPairingInProgressUntilItEnds() throws {
        let (core, channel) = connectedCore()
        XCTAssertFalse(core.isPairing(now: 0))
        core.send(envelope(idA, .pairing(.request(commitment: Data(repeating: 1, count: 32)))), to: idB, now: 10)
        XCTAssertTrue(core.isPairing(now: 10))
        core.received(try frame(envelope(idB, .pairing(.response(publicKey: Data([1]), nonce: Data([2]))))),
                      on: channel, now: 20)
        XCTAssertTrue(core.isPairing(now: 20 + SyncLinkCore.pairingIdleTimeout - 1), "the clock runs from the last message")
        XCTAssertFalse(core.isPairing(now: 20 + SyncLinkCore.pairingIdleTimeout), "gone quiet")

        core.send(envelope(idA, .pairing(.reveal(publicKey: Data([3]), nonce: Data([4])))), to: idB, now: 100)
        core.send(envelope(idA, .pairing(.confirm(mac: Data([5])))), to: idB, now: 101)
        XCTAssertTrue(core.isPairing(now: 101), "only this Mac has confirmed")
        core.received(try frame(envelope(idB, .pairing(.confirm(mac: Data([6]))))), on: channel, now: 102)
        XCTAssertFalse(core.isPairing(now: 102), "both confirmed: done")
    }

    func testACancelOrALostChannelEndsThePairing() throws {
        let (core, channel) = connectedCore()
        core.send(envelope(idA, .pairing(.request(commitment: Data(repeating: 1, count: 32)))), to: idB, now: 0)
        core.received(try frame(envelope(idB, .pairing(.cancel))), on: channel, now: 1)
        XCTAssertFalse(core.isPairing(now: 1), "declined")

        core.send(envelope(idA, .pairing(.request(commitment: Data(repeating: 1, count: 32)))), to: idB, now: 2)
        core.channelClosed(channel, now: 3)
        XCTAssertFalse(core.isPairing(now: 3), "the channel went away")
    }

    func testOnlyPairingTrafficOnAnOpenChannelCounts() {
        let (core, _) = connectedCore()
        core.send(envelope(idA, .goodbye), to: idB, now: 0)
        core.send(envelope(idA, .pairing(.request(commitment: Data(repeating: 1, count: 32)))), to: idC, now: 0)
        XCTAssertFalse(core.isPairing(now: 0), "no channel to C")
        core.send(envelope(idA, .pairing(.request(commitment: Data(repeating: 1, count: 32)))), to: idB, now: 1)
        core.restart()
        XCTAssertFalse(core.isPairing(now: 1), "a restart forgets it")
    }

    // MARK: - Local Network status

    func testPolicyDeniedMapsToLocalNetworkDenied() {
        let denied = NWError.dns(BonjourSyncTransport.policyDeniedError)
        XCTAssertEqual(BonjourSyncTransport.networkStatus(for: .waiting(denied)), .localNetworkDenied)
        XCTAssertEqual(BonjourSyncTransport.networkStatus(for: .failed(denied)), .localNetworkDenied)
        XCTAssertEqual(BonjourSyncTransport.networkStatus(for: .ready), .ok)
    }

    func testOtherBrowserStatesSayNothingAboutAccess() {
        XCTAssertNil(BonjourSyncTransport.networkStatus(for: .setup))
        XCTAssertNil(BonjourSyncTransport.networkStatus(for: .cancelled))
        XCTAssertNil(BonjourSyncTransport.networkStatus(for: .waiting(.dns(-65537))))
        XCTAssertNil(BonjourSyncTransport.networkStatus(for: .failed(.posix(.ENETDOWN))))
        XCTAssertNil(BonjourSyncTransport.networkStatus(for: .waiting(.posix(.ENETUNREACH))))
    }

    func testCoordinatorSurfacesDeniedAccessUntilBrowsingWorks() {
        let network = InMemorySyncNetwork()
        let transport = network.makeTransport()
        let a = makeCoordinator(idA, transport: transport)
        a.start()
        network.pump()
        XCTAssertEqual(a.networkStatus, .ok)

        transport.reportNetworkStatus(.localNetworkDenied)
        network.pump()
        XCTAssertEqual(a.networkStatus, .localNetworkDenied)

        transport.reportNetworkStatus(.ok)
        network.pump()
        XCTAssertEqual(a.networkStatus, .ok)
    }

    func testTurningSyncOffClearsDeniedAccess() {
        let network = InMemorySyncNetwork()
        let transport = network.makeTransport()
        let a = makeCoordinator(idA, transport: transport)
        a.start()
        transport.reportNetworkStatus(.localNetworkDenied)
        network.pump()
        XCTAssertEqual(a.networkStatus, .localNetworkDenied)

        a.stop()
        XCTAssertEqual(a.networkStatus, .ok)
        transport.reportNetworkStatus(.localNetworkDenied)
        network.pump()
        XCTAssertEqual(a.networkStatus, .ok, "reports after sync is off are ignored")
    }

    // MARK: - Restart

    func testCoreRestartReportsEveryPeerGoneAndStartsFresh() {
        let core = SyncLinkCore()
        var events: [SyncTransportEvent] = []
        core.emit = { events.append($0) }
        let local = SyncAdvertisement(deviceID: idA, name: "Local", appVersion: "1")
        core.start(advertising: local)
        core.peerAdvertised(SyncAdvertisement(deviceID: idB, name: "B", appVersion: "1"), now: 0)
        core.peerAdvertised(SyncAdvertisement(deviceID: idC, name: "C", appVersion: "1"), now: 0)
        XCTAssertEqual(Set(core.dueDials(now: 0)), [idB, idC])
        let channel = RecordingChannel()
        core.outboundStarted(channel, to: idB, now: 0)
        core.outboundReady(channel, now: 0)
        core.dialFailed(idC, now: 0)
        events.removeAll()

        core.restart()
        XCTAssertEqual(events, [.disconnected(idB), .peerLost(idB), .peerLost(idC)])
        XCTAssertTrue(channel.isClosed)
        XCTAssertEqual(core.advertisement, local)
        XCTAssertTrue(core.advertisedPeers.isEmpty)
        XCTAssertEqual(core.openChannelCount, 0)

        // Found again, both are dialed at once: no backoff carried over.
        core.peerAdvertised(SyncAdvertisement(deviceID: idB, name: "B", appVersion: "1"), now: 1)
        core.peerAdvertised(SyncAdvertisement(deviceID: idC, name: "C", appVersion: "1"), now: 1)
        XCTAssertEqual(Set(core.dueDials(now: 1)), [idB, idC])
    }

    func testRestartOfAStoppedCoreDoesNothing() {
        let core = SyncLinkCore()
        var events: [SyncTransportEvent] = []
        core.emit = { events.append($0) }
        core.restart()
        XCTAssertFalse(core.isRunning)
        XCTAssertEqual(events, [])
    }

    func testPairedMacsReconnectAndReauthenticateAfterARestart() {
        let network = InMemorySyncNetwork()
        let transportA = network.makeTransport()
        let transportB = network.makeTransport()
        let a = makeCoordinator(idA, transport: transportA, pairedWith: idB)
        let b = makeCoordinator(idB, transport: transportB, pairedWith: idA)
        a.start()
        b.start()
        network.pump()
        XCTAssertTrue(a.isTrusted(idB))
        XCTAssertTrue(b.isTrusted(idA))
        let dialsBefore = network.dials.count
        let hellosBefore = transportA.helloNonces(to: idB).count

        transportA.restart()
        network.pump()

        XCTAssertEqual(network.dials.count, dialsBefore + 1, "A dials B again right away")
        XCTAssertGreaterThan(transportA.helloNonces(to: idB).count, hellosBefore, "a fresh handshake")
        XCTAssertTrue(a.isTrusted(idB))
        XCTAssertTrue(b.isTrusted(idA))
        XCTAssertEqual(a.onlinePeers.map(\.id), [idB])
        XCTAssertEqual(b.onlinePeers.map(\.id), [idA])

        for _ in 0..<SyncCoordinator.peerTimeoutTicks + 1 {
            a.syncTick()
            b.syncTick()
            network.pump()
        }
        XCTAssertTrue(a.isTrusted(idB), "heartbeats flow on the new channel")
        XCTAssertTrue(b.isTrusted(idA))
    }

    // MARK: - Helpers

    /// A core for A with an open channel to B (A dials).
    private func connectedCore() -> (SyncLinkCore, RecordingChannel) {
        let core = SyncLinkCore()
        core.start(advertising: SyncAdvertisement(deviceID: idA, name: "A", appVersion: "1"))
        core.peerAdvertised(SyncAdvertisement(deviceID: idB, name: "B", appVersion: "1"), now: 0)
        XCTAssertEqual(core.dueDials(now: 0), [idB])
        let channel = RecordingChannel()
        core.outboundStarted(channel, to: idB, now: 0)
        core.outboundReady(channel, now: 0)
        XCTAssertEqual(core.connectedPeers, [idB])
        return (core, channel)
    }

    private func envelope(_ sender: DeviceID, _ message: SyncMessage) -> SyncEnvelope {
        SyncEnvelope(sender: sender, payload: message)
    }

    private func frame(_ envelope: SyncEnvelope) throws -> Data {
        try SyncFrameCodec.encode(envelope)
    }

    private final class RecordingChannel: SyncChannel {
        var isClosed = false
        func write(_ data: Data) {}
        func close() { isClosed = true }
    }

    private func makeCoordinator(_ id: DeviceID, transport: InMemorySyncTransport,
                                 pairedWith other: DeviceID? = nil) -> SyncCoordinator {
        let stores = SyncTestStores()
        if let other { stores.seedPairing(local: id, with: other) }
        storesInUse.append(stores)
        return SyncCoordinator(
            transport: transport,
            deviceID: { id },
            deviceName: "Mac \(id.rawValue.suffix(1))",
            appVersion: "1.2.0",
            countdown: { SyncCountdown(phase: .working, secondsRemaining: 600) },
            keyStore: stores.keys,
            pairedPeerStore: stores.peers,
            tickAutomatically: false
        )
    }

    private var storesInUse: [SyncTestStores] = []
}
