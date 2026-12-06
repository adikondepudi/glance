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

    // MARK: - Interfaces

    func testTunnelsAreRefusedAndLocalLinksAllowed() {
        for name in ["bridge0", "en0", "en1", "en5", "lo0"] {
            XCTAssertFalse(BonjourSyncTransport.isTunnel(name), name)
        }
        for name in ["utun0", "utun3", "ipsec0", "ppp0", "gif0", "stf0"] {
            XCTAssertTrue(BonjourSyncTransport.isTunnel(name), name)
        }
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
