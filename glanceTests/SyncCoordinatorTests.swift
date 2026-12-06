import XCTest
@testable import glance

/// Two (or three) `SyncCoordinator`s in one process over the in-memory
/// network. Every step is explicit: `pump()` delivers traffic, `syncTick()`
/// is one second of sync time, `advance(by:)` moves the transport clock.
/// Presence only flows between paired Macs, so most tests seed a pairing
/// (in-memory stores, as if paired earlier); pairing itself is covered in
/// SyncPairingTests.
@MainActor
final class SyncCoordinatorTests: XCTestCase {
    private let idA = DeviceID("00000000-0000-0000-0000-00000000000a")!  // lower: dials
    private let idB = DeviceID("00000000-0000-0000-0000-00000000000b")!
    private let idC = DeviceID("00000000-0000-0000-0000-00000000000c")!

    private var network: InMemorySyncNetwork!
    private var countdowns: [DeviceID: SyncCountdown] = [:]
    private var transports: [DeviceID: InMemorySyncTransport] = [:]
    private var stores: [DeviceID: SyncTestStores] = [:]

    override func setUp() {
        super.setUp()
        network = InMemorySyncNetwork()
        countdowns = [
            idA: SyncCountdown(phase: .working, secondsRemaining: 1200),
            idB: SyncCountdown(phase: .working, secondsRemaining: 300),
            idC: SyncCountdown(phase: .idle),
        ]
        transports = [:]
        stores = [:]
    }

    override func tearDown() {
        network = nil
        transports = [:]
        stores = [:]
        super.tearDown()
    }

    private func makeCoordinator(_ id: DeviceID, name: String,
                                 versions: ClosedRange<Int> = SyncProtocol.supportedVersions,
                                 pairedWith others: [DeviceID] = []) -> SyncCoordinator {
        let transport = network.makeTransport()
        transports[id] = transport
        let store = SyncTestStores()
        for other in others { store.seedPairing(local: id, with: other) }
        stores[id] = store
        return SyncCoordinator(
            transport: transport,
            deviceID: { id },
            deviceName: name,
            appVersion: "1.1.0",
            countdown: { [unowned self] in self.countdowns[id]! },
            keyStore: store.keys,
            pairedPeerStore: store.peers,
            supportedVersions: versions,
            tickAutomatically: false
        )
    }

    /// A and B, paired, started and connected.
    private func connectedPair() -> (SyncCoordinator, SyncCoordinator) {
        let a = makeCoordinator(idA, name: "MacBook Pro", pairedWith: [idB])
        let b = makeCoordinator(idB, name: "Studio iMac", pairedWith: [idA])
        a.start()
        b.start()
        network.pump()
        return (a, b)
    }

    private func tick(_ coordinators: SyncCoordinator..., times: Int = 1) {
        for _ in 0..<times {
            for coordinator in coordinators { coordinator.syncTick() }
            network.pump()
        }
    }

    private func peer(_ id: DeviceID, in coordinator: SyncCoordinator) -> SyncPeer? {
        coordinator.peers.first { $0.id == id }
    }

    /// Heartbeats `sender` sent `peer`, opened with their shared key.
    private func heartbeats(from sender: DeviceID, to peer: DeviceID) -> Int {
        XCTAssertEqual(transports[sender]!.cleartextHeartbeatCount(to: peer), 0, "presence is never sent in the clear")
        return transports[sender]!.heartbeatCount(to: transports[peer]!, key: SyncTestStores.sharedKey(sender, peer))
    }

    // MARK: - Presence

    func testMacsFindEachOtherAndShowCountdowns() {
        let (a, b) = connectedPair()

        XCTAssertEqual(a.peers, [SyncPeer(id: idB, name: "Studio iMac", appVersion: "1.1.0", status: .online,
                                          countdown: SyncCountdown(phase: .working, secondsRemaining: 300),
                                          isPaired: true, pairedAt: SyncTestStores.seededPairedAt)])
        XCTAssertTrue(a.isTrusted(idB))
        XCTAssertTrue(b.isTrusted(idA))
        XCTAssertEqual(b.onlinePeers.map(\.name), ["MacBook Pro"])
        XCTAssertEqual(peer(idA, in: b)?.countdown, SyncCountdown(phase: .working, secondsRemaining: 1200))
    }

    func testOnlyTheLowerDeviceIDDials() {
        // Start order doesn't matter: B (higher) comes up first, A still dials.
        let b = makeCoordinator(idB, name: "B", pairedWith: [idA])
        let a = makeCoordinator(idA, name: "A", pairedWith: [idB])
        b.start()
        network.pump()
        a.start()
        network.pump()

        XCTAssertEqual(network.dials.map { $0.from }, [idA])
        XCTAssertEqual(network.dials.map { $0.to }, [idB])
        XCTAssertEqual(a.onlinePeers.count, 1)
        XCTAssertEqual(b.onlinePeers.count, 1)
    }

    func testThreeMacsFormAFullMesh() {
        let a = makeCoordinator(idA, name: "A", pairedWith: [idB, idC])
        let b = makeCoordinator(idB, name: "B", pairedWith: [idA, idC])
        let c = makeCoordinator(idC, name: "C", pairedWith: [idA, idB])
        [a, b, c].forEach { $0.start() }
        network.pump()

        XCTAssertEqual(Set(network.dials.map { "\($0.from)>\($0.to)" }),
                       ["\(idA)>\(idB)", "\(idA)>\(idC)", "\(idB)>\(idC)"])
        XCTAssertEqual(a.onlinePeers.map(\.name), ["B", "C"])
        XCTAssertEqual(c.onlinePeers.map(\.name), ["A", "B"])
        XCTAssertEqual(peer(idC, in: a)?.countdown?.displayText, "Idle")
    }

    func testFramesSplitIntoTinyPiecesStillArrive() {
        network.chunkSize = 3
        let (a, _) = connectedPair()
        XCTAssertEqual(a.onlinePeers.first?.countdown?.secondsRemaining, 300)
    }

    func testHeartbeatsRefreshTheCountdownAndTheDisplayKeepsTicking() {
        let (a, b) = connectedPair()
        countdowns[idB] = SyncCountdown(phase: .onBreak, secondsRemaining: 20, isLongBreak: false)

        tick(a, b) // tick 1: no heartbeat yet
        XCTAssertEqual(peer(idB, in: a)?.countdown?.phase, .working)
        XCTAssertEqual(peer(idB, in: a)?.countdown?.secondsRemaining, 299, "rolled forward locally")

        tick(a, b) // tick 2: heartbeat
        XCTAssertEqual(peer(idB, in: a)?.countdown, SyncCountdown(phase: .onBreak, secondsRemaining: 20, isLongBreak: false))

        tick(a) // only A's clock moves: B sends nothing new
        XCTAssertEqual(peer(idB, in: a)?.countdown?.secondsRemaining, 19)
    }

    func testOutOfRangeCountdownsAreClampedNotTrusted() throws {
        let (a, b) = connectedPair()
        countdowns[idB] = SyncCountdown(phase: .working, secondsRemaining: Int.min)
        tick(a, b, times: 2)
        XCTAssertEqual(peer(idB, in: a)?.countdown?.secondsRemaining, 0)
        tick(a)  // rolling it forward used to overflow
        XCTAssertEqual(peer(idB, in: a)?.countdown?.secondsRemaining, 0)

        countdowns[idB] = SyncCountdown(phase: .onBreak, secondsRemaining: Int.max)
        tick(a, b, times: 2)
        let seconds = try XCTUnwrap(peer(idB, in: a)?.countdown?.secondsRemaining)
        XCTAssertTrue((SyncCountdown.maxSeconds - 2...SyncCountdown.maxSeconds).contains(seconds))

        XCTAssertEqual(SyncCountdown(phase: .working, secondsRemaining: Int.min).advanced(by: Int.max).secondsRemaining, 0)
        XCTAssertEqual(SyncCountdown(phase: .working, secondsRemaining: Int.max).advanced(by: 1).secondsRemaining, Int.max - 1)
    }

    func testRenamingResendsHello() {
        let (a, b) = connectedPair()
        b.setDeviceName("Kitchen iMac")
        network.pump()
        XCTAssertEqual(peer(idB, in: a)?.name, "Kitchen iMac")
    }

    // MARK: - Timeout & reconnect

    func testSilentPeerTimesOutThenReconnects() {
        let (a, b) = connectedPair()
        network.setBlackhole(from: idB, to: idA, true)

        tick(a, times: SyncCoordinator.peerTimeoutTicks - 1)
        XCTAssertEqual(peer(idB, in: a)?.status, .online)

        tick(a)
        XCTAssertEqual(peer(idB, in: a)?.status, .unreachable)
        XCTAssertNil(peer(idB, in: a)?.countdown)
        XCTAssertTrue(a.onlinePeers.isEmpty, "hidden from the popover")
        XCTAssertEqual(peer(idA, in: b)?.status, .unreachable, "A dropped the dead channel")

        // A redials after the first backoff step and the link works again.
        network.setBlackhole(from: idB, to: idA, false)
        network.advance(by: 1)
        network.pump()
        XCTAssertEqual(peer(idB, in: a)?.status, .online)
        XCTAssertEqual(peer(idA, in: b)?.status, .online)
        XCTAssertEqual(peer(idB, in: a)?.countdown?.secondsRemaining, 300)
        XCTAssertEqual(network.dials.count, 2)
    }

    func testReconnectBacksOffOneTwoFiveThenFifteen() {
        let (a, b) = connectedPair()
        network.setLinkDown(idA, idB, true)
        network.pump()
        XCTAssertEqual(peer(idB, in: a)?.status, .unreachable)
        XCTAssertEqual(peer(idA, in: b)?.status, .unreachable)

        for _ in 0..<40 {
            network.advance(by: 1)
            network.pump()
        }
        XCTAssertEqual(network.dials.map { $0.at }, [0, 1, 3, 8, 23, 38])
        XCTAssertTrue(network.dials.allSatisfy { $0.from == idA })

        network.setLinkDown(idA, idB, false)
        for _ in 0..<15 {
            network.advance(by: 1)
            network.pump()
        }
        XCTAssertEqual(network.dials.last?.at, 53)
        XCTAssertEqual(peer(idB, in: a)?.status, .online)
        XCTAssertEqual(peer(idA, in: b)?.status, .online)
    }

    func testDuplicateDialFromTheHigherMacIsDropped() {
        let (a, b) = connectedPair()
        transports[idB]!.forceDial(idA)
        network.pump()
        tick(a, b, times: 2)

        XCTAssertEqual(transports[idA]!.core.openChannelCount, 1)
        XCTAssertEqual(transports[idB]!.core.openChannelCount, 1)
        XCTAssertEqual(a.onlinePeers.count, 1)
        XCTAssertEqual(b.onlinePeers.count, 1)
    }

    // MARK: - Leaving

    func testStoppingSaysGoodbyeAndDisappearsAtOnce() {
        let (a, b) = connectedPair()
        b.stop()
        XCTAssertTrue(transports[idB]!.openedMessages(to: transports[idA]!, key: SyncTestStores.sharedKey(idA, idB))
            .contains(.goodbye), "sealed goodbye")
        network.pump()

        XCTAssertEqual(peer(idB, in: a)?.status, .offline, "no 6-second wait; still listed as paired")
        XCTAssertTrue(a.onlinePeers.isEmpty)
        XCTAssertTrue(b.peers.isEmpty)
        XCTAssertFalse(b.isRunning)

        b.start()
        network.pump()
        XCTAssertEqual(a.onlinePeers.map(\.id), [idB], "turning sync back on reconnects")
    }

    func testMacThatStopsAdvertisingBeforeConnectingIsForgotten() {
        let a = makeCoordinator(idA, name: "A")
        let b = makeCoordinator(idB, name: "B")
        network.setLinkDown(idA, idB, true)
        a.start()
        b.start()
        network.pump()
        XCTAssertEqual(peer(idB, in: a)?.status, .connecting)

        b.stop()
        network.pump()
        XCTAssertTrue(a.peers.isEmpty)
    }

    // MARK: - Versions & unknown traffic

    func testIncompatibleMacIsFlaggedAndGetsNoCountdown() {
        let a = makeCoordinator(idA, name: "A", pairedWith: [idB])
        let b = makeCoordinator(idB, name: "B", versions: 2...2, pairedWith: [idA])
        a.start()
        b.start()
        network.pump()
        tick(a, b, times: SyncCoordinator.peerTimeoutTicks + 2)

        XCTAssertEqual(network.dials.count, 1, "no heartbeats expected, so no timeout/redial churn")
        XCTAssertEqual(peer(idB, in: a)?.status, .needsUpdate)
        XCTAssertEqual(peer(idA, in: b)?.status, .needsUpdate)
        XCTAssertTrue(a.onlinePeers.isEmpty)
        XCTAssertEqual(heartbeats(from: idA, to: idB), 0)
        XCTAssertEqual(heartbeats(from: idB, to: idA), 0)
    }

    func testMessagesFromNewerBuildsAreIgnored() {
        let (a, b) = connectedPair()
        // Newer message types travel sealed, like everything between paired Macs.
        XCTAssertTrue(b.sendSecurely(.unknown(type: "event"), to: idA))
        network.pump()
        tick(a, b, times: SyncCoordinator.peerTimeoutTicks)

        XCTAssertEqual(peer(idB, in: a)?.status, .online)
        XCTAssertEqual(transports[idA]!.core.connectedPeers, [idB])
    }

    // MARK: - Golden invariant

    /// Sync only ever reads this Mac's countdown: running it, alone or with a
    /// busy peer, must leave BreakManager exactly as it was.
    func testSyncNeverTouchesBreakState() {
        let bm = BreakManager.shared
        bm.resetForTesting()
        let before = (bm.state, bm.secondsUntilBreak, bm.isPausedByUser, bm.shortBreakCount, bm.breaksSkippedCount)

        let transport = network.makeTransport()
        transports[idA] = transport
        let store = SyncTestStores()
        store.seedPairing(local: idA, with: idB)
        let a = SyncCoordinator(
            transport: transport,
            deviceID: { self.idA },
            deviceName: "This Mac",
            appVersion: "1.1.0",
            countdown: {
                SyncCountdown(state: bm.state, secondsUntilBreak: bm.secondsUntilBreak,
                              breakSecondsRemaining: bm.currentBreakDuration - bm.secondsIntoBreak)
            },
            keyStore: store.keys,
            pairedPeerStore: store.peers,
            tickAutomatically: false
        )
        a.start()
        tick(a, times: 10) // alone: zero peers

        let b = makeCoordinator(idB, name: "Peer", pairedWith: [idA])
        countdowns[idB] = SyncCountdown(phase: .onBreak, secondsRemaining: 20, isLongBreak: true)
        b.start()
        network.pump()
        tick(a, b, times: 10)
        b.stop()
        network.pump()
        a.stop()

        XCTAssertEqual(heartbeats(from: idA, to: idB), 6, "1 on hello + 5 beats; the countdown really was read")
        let after = (bm.state, bm.secondsUntilBreak, bm.isPausedByUser, bm.shortBreakCount, bm.breaksSkippedCount)
        XCTAssertTrue(before == after, "\(before) != \(after)")
        bm.resetForTesting()
    }
}
