import CryptoKit
import XCTest
@testable import glance

/// Pairing between `SyncCoordinator`s in one process over the in-memory
/// network, with in-memory key stores (never the real Keychain). Every step
/// is explicit: `pump()` delivers traffic, `syncTick()` is one second.
@MainActor
final class SyncPairingTests: XCTestCase {
    private let idA = DeviceID("00000000-0000-0000-0000-00000000000a")!  // lower: dials
    private let idB = DeviceID("00000000-0000-0000-0000-00000000000b")!
    private let idC = DeviceID("00000000-0000-0000-0000-00000000000c")!
    private let pairedAt = Date(timeIntervalSince1970: 1_000)

    private var network: InMemorySyncNetwork!
    private var transports: [DeviceID: InMemorySyncTransport] = [:]
    private var stores: [DeviceID: SyncTestStores] = [:]

    override func setUp() {
        super.setUp()
        network = InMemorySyncNetwork()
        transports = [:]
        stores = [:]
    }

    override func tearDown() {
        network = nil
        transports = [:]
        stores = [:]
        super.tearDown()
    }

    /// Reuses `id`'s stores if it had a coordinator before, like the app
    /// after a relaunch.
    private func makeCoordinator(_ id: DeviceID, name: String) -> SyncCoordinator {
        let transport = network.makeTransport()
        transports[id] = transport
        let store = stores[id] ?? SyncTestStores()
        stores[id] = store
        let seconds = id == idA ? 1200 : 300
        return SyncCoordinator(
            transport: transport,
            deviceID: { id },
            deviceName: name,
            appVersion: "1.2.0",
            countdown: { SyncCountdown(phase: .working, secondsRemaining: seconds) },
            keyStore: store.keys,
            pairedPeerStore: store.peers,
            now: { [pairedAt] in pairedAt },
            tickAutomatically: false
        )
    }

    /// A and B, sync on, connected, not paired.
    private func nearbyPair() -> (SyncCoordinator, SyncCoordinator) {
        let a = makeCoordinator(idA, name: "MacBook Pro")
        let b = makeCoordinator(idB, name: "Studio iMac")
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

    /// Lets the prompts on screen start taking answers.
    private func waitForArming(_ coordinators: SyncCoordinator...) {
        for _ in 0..<SyncCoordinator.pairingArmTicks {
            for coordinator in coordinators { coordinator.syncTick() }
            network.pump()
        }
    }

    /// A asks B, B's user accepts: both now show the code, ready for
    /// Codes Match. Returns it.
    private func requestAndAccept(_ a: SyncCoordinator, _ b: SyncCoordinator) -> String? {
        a.pair(with: idB)
        network.pump()
        XCTAssertEqual(b.pairing?.phase, .incomingRequest)
        waitForArming(a, b)
        b.acceptPairingRequest()
        network.pump()
        waitForArming(a, b)
        return a.pairing?.code
    }

    /// The full happy path between A and B.
    private func pairAB(_ a: SyncCoordinator, _ b: SyncCoordinator) {
        _ = requestAndAccept(a, b)
        a.confirmPairingCode()
        network.pump()
        b.confirmPairingCode()
        network.pump()
        XCTAssertEqual(a.pairing?.phase, .paired)
        XCTAssertEqual(b.pairing?.phase, .paired)
        a.cancelPairing()  // "Done"
        b.cancelPairing()
    }

    private func key(_ owner: DeviceID, for peer: DeviceID) -> Data? {
        stores[owner]!.keys.key(for: peer)?.bytes
    }

    private func assertNothingStored(file: StaticString = #filePath, line: UInt = #line) {
        for id in [idA, idB] {
            XCTAssertTrue(stores[id]!.keys.keys.isEmpty, "keys on \(id)", file: file, line: line)
            XCTAssertTrue(stores[id]!.peers.peers.isEmpty, "paired list on \(id)", file: file, line: line)
        }
    }

    /// The type of every message `from` sent `to`, in order.
    private func sentTypes(from: DeviceID, to: DeviceID) -> [String] {
        transports[from]!.sent.filter { $0.to == to }.map(\.envelope.payload.type)
    }

    // MARK: - Unpaired

    func testUnpairedPeerOnlyEverGetsHello() {
        let (a, b) = nearbyPair()
        tick(a, b, times: 10)

        XCTAssertEqual(peer(idB, in: a), SyncPeer(id: idB, name: "Studio iMac", appVersion: "1.2.0", status: .online))
        XCTAssertEqual(a.nearbyPeers.map(\.id), [idB])
        XCTAssertTrue(a.pairedPeers.isEmpty)
        XCTAssertTrue(a.onlinePeers.isEmpty, "no countdown in the popover")
        XCTAssertFalse(a.isTrusted(idB))
        XCTAssertFalse(b.isTrusted(idA))
        XCTAssertTrue(a.canPair(with: idB))
        XCTAssertEqual(Set(sentTypes(from: idA, to: idB)), ["hello"], "keepalive hellos, no heartbeat, sealed or otherwise")
        XCTAssertEqual(Set(sentTypes(from: idB, to: idA)), ["hello"])
        XCTAssertEqual(network.dials.count, 1, "keepalives keep an idle unpaired peer connected")
    }

    // MARK: - Pairing

    func testPairingEndToEnd() throws {
        let (a, b) = nearbyPair()

        a.pair(with: idB)
        XCTAssertFalse(a.canPair(with: idB), "one pairing at a time")
        network.pump()
        XCTAssertEqual(a.pairing, SyncPairingState(peer: idB, peerName: "Studio iMac", role: .initiator, phase: .waitingForPeer))
        XCTAssertEqual(b.pairing, SyncPairingState(peer: idA, peerName: "MacBook Pro", role: .responder, phase: .incomingRequest))

        waitForArming(a, b)
        b.acceptPairingRequest()
        network.pump()
        let code = try XCTUnwrap(a.pairing?.code)
        XCTAssertEqual(code.count, 6)
        XCTAssertEqual(a.pairing?.phase, .comparing(code: code))
        XCTAssertEqual(b.pairing?.phase, .comparing(code: code), "both Macs show the same code")

        waitForArming(a, b)
        a.confirmPairingCode()
        network.pump()
        XCTAssertEqual(a.pairing?.phase, .waitingForPeerConfirmation(code: code))
        XCTAssertEqual(b.pairing?.phase, .comparing(code: code))
        // A saved the key before confirming, but isn't paired until B confirms.
        XCTAssertNotNil(key(idA, for: idB))
        XCTAssertTrue(stores[idA]!.peers.peers.isEmpty)
        XCTAssertTrue(stores[idB]!.keys.keys.isEmpty)
        XCTAssertFalse(a.isTrusted(idB))

        b.confirmPairingCode()
        network.pump()
        XCTAssertEqual(a.pairing?.phase, .paired)
        XCTAssertEqual(b.pairing?.phase, .paired)

        let shared = try XCTUnwrap(key(idA, for: idB))
        XCTAssertEqual(shared.count, 32)
        XCTAssertEqual(key(idB, for: idA), shared)
        XCTAssertEqual(stores[idA]!.peers.peers, [SyncPairedPeer(id: idB, name: "Studio iMac", pairedAt: pairedAt)])
        XCTAssertEqual(stores[idB]!.peers.peers, [SyncPairedPeer(id: idA, name: "MacBook Pro", pairedAt: pairedAt)])

        // The same connection switches to the encrypted channel at once.
        XCTAssertTrue(a.isTrusted(idB))
        XCTAssertTrue(b.isTrusted(idA))
        XCTAssertEqual(a.onlinePeers.map(\.id), [idB])
        XCTAssertEqual(peer(idB, in: a)?.countdown?.secondsRemaining, 300)
        XCTAssertEqual(peer(idA, in: b)?.countdown?.secondsRemaining, 1200)
        XCTAssertTrue(a.nearbyPeers.isEmpty)

        tick(a, b, times: 4)
        let sharedKey = SymmetricKey(data: shared)
        XCTAssertEqual(transports[idA]!.heartbeatCount(to: transports[idB]!, key: sharedKey), 3, "1 on trust + 2 beats")
        XCTAssertEqual(transports[idA]!.cleartextHeartbeatCount(to: idB), 0)
        XCTAssertEqual(network.dials.count, 1, "no reconnect needed")

        a.cancelPairing()
        XCTAssertNil(a.pairing, "Done dismisses the sheet")
        XCTAssertTrue(a.isTrusted(idB))
    }

    func testIgnoredRequestStoresNothingAndCoolsDown() {
        let (a, b) = nearbyPair()
        a.pair(with: idB)
        network.pump()
        b.cancelPairing()  // Ignore
        network.pump()
        XCTAssertNil(b.pairing)
        XCTAssertEqual(a.pairing?.phase, .failed(.declined))
        a.cancelPairing()

        // Asking again soon after is declined without bothering B's user.
        tick(a, b, times: SyncCoordinator.pairingPromptIntervalTicks)
        a.pair(with: idB)
        network.pump()
        XCTAssertNil(b.pairing)
        XCTAssertEqual(a.pairing?.phase, .failed(.declined))
        a.cancelPairing()

        tick(a, b, times: SyncCoordinator.pairingCooldownTicks)
        a.pair(with: idB)
        network.pump()
        XCTAssertEqual(b.pairing?.phase, .incomingRequest, "asked again after the cooldown")
        assertNothingStored()
    }

    func testOnlyOneRequestAtATime() {
        let a = makeCoordinator(idA, name: "A")
        let b = makeCoordinator(idB, name: "B")
        let c = makeCoordinator(idC, name: "C")
        [a, b, c].forEach { $0.start() }
        network.pump()

        a.pair(with: idB)
        network.pump()
        c.pair(with: idB)
        network.pump()
        XCTAssertEqual(b.pairing?.peer, idA, "the first request keeps the prompt")
        XCTAssertEqual(c.pairing?.phase, .failed(.declined))
        XCTAssertEqual(a.pairing?.phase, .waitingForPeer)
    }

    func testCancellingAfterTheCodesAppearStoresNothing() {
        let (a, b) = nearbyPair()
        XCTAssertNotNil(requestAndAccept(a, b))
        a.confirmPairingCode()
        network.pump()
        b.cancelPairing()  // the codes didn't match
        network.pump()

        XCTAssertNil(b.pairing)
        XCTAssertEqual(a.pairing?.phase, .failed(.cancelled))
        assertNothingStored()
        XCTAssertFalse(a.isTrusted(idB))
        XCTAssertEqual(sentTypes(from: idA, to: idB).filter { $0 == "sealed" }, [])
    }

    func testOneSidedConfirmTimesOutAndStoresNothing() {
        let (a, b) = nearbyPair()
        XCTAssertNotNil(requestAndAccept(a, b))
        a.confirmPairingCode()
        network.pump()

        // The deadline counts from the request; arming took some of it.
        tick(a, b, times: SyncCoordinator.pairingTimeoutTicks - 2 * SyncCoordinator.pairingArmTicks - 1)
        XCTAssertEqual(b.pairing?.phase, .comparing(code: a.pairing!.code!))
        tick(a, b)
        XCTAssertEqual(a.pairing?.phase, .failed(.timedOut))
        XCTAssertEqual(b.pairing?.phase, .failed(.timedOut))
        assertNothingStored()

        // A late confirmation from B changes nothing.
        b.confirmPairingCode()
        network.pump()
        assertNothingStored()
    }

    func testForgedRevealFailsTheCommitment() {
        let (a, b) = nearbyPair()
        a.pair(with: idB)
        network.pump()
        waitForArming(a, b)
        b.acceptPairingRequest()
        // A's real reveal is lost; something else answers in its place.
        network.setBlackhole(from: idA, to: idB, true)
        network.pump()
        network.setBlackhole(from: idA, to: idB, false)
        let forged = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        transports[idA]!.send(SyncEnvelope(sender: idA, payload: .pairing(.reveal(publicKey: forged,
                                                                                  nonce: Data(repeating: 9, count: 32)))),
                              to: idB)
        network.pump()

        XCTAssertEqual(b.pairing?.phase, .failed(.verificationFailed))
        XCTAssertEqual(a.pairing?.phase, .failed(.cancelled), "B told A")
        assertNothingStored()
    }

    func testForgedConfirmationFailsVerification() {
        let (a, b) = nearbyPair()
        XCTAssertNotNil(requestAndAccept(a, b))
        b.confirmPairingCode()
        transports[idA]!.send(SyncEnvelope(sender: idA, payload: .pairing(.confirm(mac: Data(repeating: 0, count: 32)))),
                              to: idB)
        network.pump()

        XCTAssertEqual(b.pairing?.phase, .failed(.verificationFailed))
        XCTAssertEqual(a.pairing?.phase, .failed(.cancelled))
        a.confirmPairingCode()
        network.pump()
        assertNothingStored()
    }

    func testLosingTheConnectionAbortsPairing() {
        let (a, b) = nearbyPair()
        XCTAssertNotNil(requestAndAccept(a, b))
        network.setLinkDown(idA, idB, true)
        network.pump()
        XCTAssertEqual(a.pairing?.phase, .failed(.connectionLost))
        XCTAssertEqual(b.pairing?.phase, .failed(.connectionLost))
        assertNothingStored()
    }

    // MARK: - Saving the key

    private func sentConfirm(from: DeviceID, to: DeviceID) -> Bool {
        transports[from]!.sent.contains {
            guard $0.to == to, case .pairing(.confirm(_)) = $0.envelope.payload else { return false }
            return true
        }
    }

    func testAMacThatCantSaveTheKeyNeverConfirms() {
        let (a, b) = nearbyPair()
        stores[idB]!.keys.failsWrites = true
        XCTAssertNotNil(requestAndAccept(a, b))
        a.confirmPairingCode()
        network.pump()
        XCTAssertNotNil(key(idA, for: idB), "A keeps the key before confirming")

        b.confirmPairingCode()
        network.pump()
        XCTAssertEqual(b.pairing?.phase, .failed(.couldNotSave))
        XCTAssertFalse(sentConfirm(from: idB, to: idA), "B never told A the codes match")
        XCTAssertEqual(a.pairing?.phase, .failed(.cancelled))
        assertNothingStored()
        XCTAssertFalse(a.isTrusted(idB))
        XCTAssertFalse(b.isTrusted(idA))
    }

    func testAnUnfinishedRePairPutsTheOldKeyBack() throws {
        let (first, b) = nearbyPair()
        pairAB(first, b)
        let original = try XCTUnwrap(key(idB, for: idA))
        first.stop()
        network.pump()
        stores[idA] = SyncTestStores()  // A lost its key
        let a = makeCoordinator(idA, name: "MacBook Pro")
        a.start()
        network.pump()

        b.pair(with: idA)  // Pair Again, from B
        network.pump()
        waitForArming(a, b)
        a.acceptPairingRequest()
        network.pump()
        waitForArming(a, b)
        b.confirmPairingCode()
        network.pump()
        XCTAssertNotEqual(key(idB, for: idA), original, "written before B confirmed")

        a.cancelPairing()  // the codes didn't match
        network.pump()
        XCTAssertEqual(b.pairing?.phase, .failed(.cancelled))
        XCTAssertEqual(key(idB, for: idA), original, "B's old key is back")
        XCTAssertEqual(b.pairedPeers.map(\.id), [idA])
        XCTAssertNil(key(idA, for: idB))
    }

    // MARK: - Prompt safety

    func testAnswersOnlyCountOnceThePromptIsArmed() {
        let (a, b) = nearbyPair()
        a.pair(with: idB)
        network.pump()
        XCTAssertEqual(b.pairing?.canRespond, false)
        b.acceptPairingRequest()  // a Return meant for another app
        network.pump()
        XCTAssertEqual(b.pairing?.phase, .incomingRequest, "too soon: ignored")
        tick(a, b, times: SyncCoordinator.pairingArmTicks - 1)
        b.acceptPairingRequest()
        XCTAssertEqual(b.pairing?.phase, .incomingRequest)

        tick(a, b)
        XCTAssertEqual(b.pairing?.canRespond, true)
        b.acceptPairingRequest()
        network.pump()
        let code = a.pairing?.code
        XCTAssertNotNil(code)
        XCTAssertEqual(a.pairing?.canRespond, false, "the code re-arms")
        a.confirmPairingCode()
        network.pump()
        XCTAssertEqual(a.pairing?.phase, .comparing(code: code!), "too soon: ignored")

        tick(a, b, times: SyncCoordinator.pairingArmTicks)
        a.confirmPairingCode()
        XCTAssertEqual(a.pairing?.phase, .waitingForPeerConfirmation(code: code!))
    }

    func testRequestsNobodyAnsweredBackOff() {
        let (a, b) = nearbyPair()
        // Withdrawn before anyone on B answered.
        a.pair(with: idB)
        network.pump()
        a.cancelPairing()
        network.pump()
        XCTAssertNil(b.pairing)

        tick(a, b, times: SyncCoordinator.pairingPromptIntervalTicks)
        a.pair(with: idB)
        network.pump()
        XCTAssertNil(b.pairing, "cooling down")
        XCTAssertEqual(a.pairing?.phase, .failed(.declined))
        a.cancelPairing()

        tick(a, b, times: SyncCoordinator.pairingCooldownTicks)
        a.pair(with: idB)
        network.pump()
        XCTAssertEqual(b.pairing?.phase, .incomingRequest)

        // Lost before anyone answered: the next cooldown is twice as long.
        network.setLinkDown(idA, idB, true)
        network.pump()
        XCTAssertNil(b.pairing)
        network.setLinkDown(idA, idB, false)
        network.advance(by: 1)
        network.pump()
        a.cancelPairing()
        tick(a, b, times: SyncCoordinator.pairingCooldownTicks)
        a.pair(with: idB)
        network.pump()
        XCTAssertNil(b.pairing, "still cooling down after 30 s")
        a.cancelPairing()
        tick(a, b, times: SyncCoordinator.pairingCooldownTicks)
        a.pair(with: idB)
        network.pump()
        XCTAssertEqual(b.pairing?.phase, .incomingRequest, "after 60 s")
        assertNothingStored()
    }

    func testAMacClaimingAPairedIDCantPairAgainFromThere() throws {
        let (first, b) = nearbyPair()
        var a = first
        pairAB(a, b)
        let original = try XCTUnwrap(key(idB, for: idA))

        // Something now answers as A without A's key (or A lost it) and asks
        // to pair: B never offers that, and its pairing stays as it was.
        a.stop()
        network.pump()
        stores[idA] = SyncTestStores()
        a = makeCoordinator(idA, name: "MacBook Pro")
        a.start()
        network.pump()
        XCTAssertEqual(peer(idA, in: b)?.status, .needsPairing)
        tick(a, b, times: SyncCoordinator.pairingPromptIntervalTicks)
        a.pair(with: idB)
        network.pump()
        XCTAssertNil(b.pairing, "no prompt on B")
        XCTAssertEqual(a.pairing?.phase, .failed(.declined))
        XCTAssertEqual(key(idB, for: idA), original)
        a.cancelPairing()

        // B's own user can still repair it from B.
        XCTAssertTrue(b.canPair(with: idA))
        b.pair(with: idA)
        network.pump()
        waitForArming(a, b)
        a.acceptPairingRequest()
        network.pump()
        waitForArming(a, b)
        a.confirmPairingCode()
        b.confirmPairingCode()
        network.pump()
        XCTAssertTrue(a.isTrusted(idB))
        XCTAssertNotEqual(key(idB, for: idA), original, "replaced, because B's user chose to")
        XCTAssertEqual(key(idB, for: idA), key(idA, for: idB))
    }

    func testIncomingRequestsNotifyInsteadOfTakingFocus() {
        var posted: [(id: String, title: String)] = []
        var removed: [String] = []
        let prompter = SyncPairingPrompter(post: { id, title, _ in posted.append((id, title)) },
                                           remove: { removed.append($0) })
        let (a, b) = nearbyPair()

        a.pair(with: idB)
        network.pump()
        prompter.update(a.pairing)
        XCTAssertTrue(posted.isEmpty, "the Mac that asked gets no notification")
        prompter.update(b.pairing)
        prompter.update(b.pairing)
        XCTAssertEqual(posted.map(\.title), ["“MacBook Pro” wants to sync with this Mac"], "once per request")
        let id = posted[0].id

        waitForArming(a, b)
        b.acceptPairingRequest()
        prompter.update(b.pairing)
        XCTAssertEqual(removed, [id], "withdrawn once answered")
        prompter.update(nil)
        XCTAssertEqual(posted.count, 1)
        XCTAssertEqual(removed, [id])
    }

    // MARK: - Spoofing a paired Mac

    func testASecondConnectionClaimingATrustedMacDoesntDisplaceIt() {
        let (a, b) = nearbyPair()
        pairAB(a, b)
        let sentBefore = transports[idB]!.sent.count
        // A second channel arrives at B claiming to be A (lower ID, so the
        // plain duplicate rule would have let it win).
        transports[idA]!.forceDial(idB)
        network.pump()
        tick(a, b, times: 2)

        XCTAssertTrue(a.isTrusted(idB))
        XCTAssertTrue(b.isTrusted(idA))
        XCTAssertEqual(transports[idA]!.core.openChannelCount, 1)
        XCTAssertEqual(transports[idB]!.core.openChannelCount, 1)
        XCTAssertFalse(transports[idB]!.sent[sentBefore...].contains { $0.envelope.payload.type == "hello" },
                       "no new handshake: the authenticated channel stayed up")
        XCTAssertEqual(network.dials.count, 2, "only the forced dial")
    }

    func testCleartextGoodbyeFromAPairedIDIsIgnored() {
        // Paired on both sides, but with different keys: connected, not
        // authenticated, so cleartext still flows.
        stores[idA] = SyncTestStores()
        stores[idA]!.seedPairing(local: idA, with: idB, key: SymmetricKey(data: Data(repeating: 1, count: 32)))
        stores[idB] = SyncTestStores()
        stores[idB]!.seedPairing(local: idB, with: idA, key: SymmetricKey(data: Data(repeating: 2, count: 32)))
        let (a, _) = nearbyPair()
        XCTAssertEqual(peer(idB, in: a)?.status, .needsPairing)

        transports[idB]!.send(SyncEnvelope(sender: idB, payload: .goodbye), to: idA)
        network.pump()
        XCTAssertEqual(peer(idB, in: a)?.status, .needsPairing, "still connected and listed")
        XCTAssertTrue(a.canPair(with: idB))
    }

    // MARK: - Crowded networks

    func testPairedMacsAlwaysGetAPlaceAmongManyOthers() {
        stores[idA] = SyncTestStores()
        stores[idA]!.seedPairing(local: idA, with: idB)
        stores[idB] = SyncTestStores()
        stores[idB]!.seedPairing(local: idB, with: idA)
        let b = makeCoordinator(idB, name: "Studio iMac")
        let crowd = (0...SyncCoordinator.maxPeers).map { n -> SyncCoordinator in
            let id = DeviceID(String(format: "00000000-0000-0000-0001-%012x", n))!
            return makeCoordinator(id, name: "Mac \(n)")
        }
        // The crowd only reaches B, so B's table is the one that fills up.
        let crowdIDs = (0...SyncCoordinator.maxPeers).map { DeviceID(String(format: "00000000-0000-0000-0001-%012x", $0))! }
        for (i, x) in crowdIDs.enumerated() {
            for y in crowdIDs[(i + 1)...] { network.setLinkDown(x, y, true) }
        }
        b.start()
        crowd.forEach { $0.start() }
        network.pump()
        XCTAssertEqual(b.peers.filter { !$0.isPaired }.count, SyncCoordinator.maxPeers, "unpaired Macs are capped")
        XCTAssertEqual(transports[idB]!.core.openChannelCount, SyncCoordinator.maxPeers, "and the rest turned away")

        let a = makeCoordinator(idA, name: "MacBook Pro")
        a.start()
        network.pump()
        XCTAssertTrue(b.isTrusted(idA), "the paired Mac still gets in")
        XCTAssertTrue(a.isTrusted(idB))
        XCTAssertEqual(b.peers.filter { !$0.isPaired }.count, SyncCoordinator.maxPeers)
    }

    func testSilentUnpairedConnectionsAreDropped() {
        let (a, b) = nearbyPair()
        let hellos = { self.sentTypes(from: self.idB, to: self.idA).filter { $0 == "hello" }.count }
        let before = hellos()
        tick(a, b, times: 2 * SyncCoordinator.unpairedTimeoutTicks)
        XCTAssertGreaterThanOrEqual(hellos() - before, 2 * SyncCoordinator.unpairedTimeoutTicks / SyncCoordinator.unpairedKeepaliveTicks,
                                    "idle unpaired Macs keep each other alive")
        XCTAssertTrue(b.canPair(with: idA))

        // A stops talking without closing the connection.
        network.setBlackhole(from: idA, to: idB, true)
        tick(a, b, times: SyncCoordinator.unpairedTimeoutTicks - 1)
        XCTAssertTrue(b.canPair(with: idA))
        tick(a, b)
        XCTAssertFalse(b.canPair(with: idA), "dropped")
        XCTAssertEqual(transports[idB]!.core.openChannelCount, 0)
    }

    // MARK: - After pairing

    func testPairingSurvivesCoordinatorRecreation() {
        var (a, b) = nearbyPair()
        pairAB(a, b)
        a.stop()
        b.stop()
        network.pump()

        // Relaunch: new coordinators and transports, same stores.
        a = makeCoordinator(idA, name: "MacBook Pro")
        b = makeCoordinator(idB, name: "Studio iMac")
        XCTAssertTrue(a.peers.isEmpty, "nothing listed while sync is off")
        a.start()
        XCTAssertEqual(peer(idB, in: a)?.status, .offline, "paired, not seen yet")
        b.start()
        network.pump()

        XCTAssertTrue(a.isTrusted(idB))
        XCTAssertTrue(b.isTrusted(idA))
        XCTAssertNil(a.pairing)
        XCTAssertEqual(peer(idB, in: a)?.countdown?.secondsRemaining, 300)
        XCTAssertEqual(peer(idB, in: a)?.pairedAt, pairedAt)
    }

    func testUnpairPropagatesAndPairingAgainWorks() {
        let (a, b) = nearbyPair()
        pairAB(a, b)
        let shared = SymmetricKey(data: key(idA, for: idB)!)

        a.unpair(idB)
        network.pump()
        assertNothingStored()
        XCTAssertFalse(a.isTrusted(idB))
        XCTAssertFalse(b.isTrusted(idA))
        XCTAssertEqual(peer(idB, in: a)?.isPaired, false)
        XCTAssertEqual(peer(idA, in: b)?.isPaired, false, "B forgot A too")
        XCTAssertEqual(peer(idA, in: b)?.status, .online, "still nearby, ready to pair")
        XCTAssertTrue(transports[idA]!.openedMessages(to: transports[idB]!, key: shared).contains(.unpair))

        let before = transports[idB]!.sent.count
        tick(a, b, times: SyncCoordinator.pairingPromptIntervalTicks)
        XCTAssertEqual(transports[idB]!.sent.count, before, "nothing more goes to an unpaired Mac")

        // Pair again on the same connection.
        pairAB(a, b)
        XCTAssertTrue(a.isTrusted(idB))
        XCTAssertTrue(b.isTrusted(idA))
        XCTAssertNotEqual(key(idA, for: idB), shared.bytes, "a fresh key")
    }

    func testRenamingAPairedMacKeepsThePairing() {
        let (a, b) = nearbyPair()
        pairAB(a, b)
        b.setDeviceName("Kitchen iMac")
        network.pump()

        XCTAssertEqual(peer(idB, in: a)?.name, "Kitchen iMac")
        XCTAssertEqual(stores[idA]!.peers.peers.map(\.name), ["Kitchen iMac"])
        XCTAssertTrue(a.isTrusted(idB))
        XCTAssertEqual(sentTypes(from: idB, to: idA).last, "sealed", "the new name travels sealed")
    }

    func testReplayedTamperedOrCleartextFramesDropTheConnection() throws {
        let (a, b) = nearbyPair()
        pairAB(a, b)
        tick(a, b, times: 2)
        let lastSealed = try XCTUnwrap(transports[idB]!.sent.last { $0.to == idA && $0.envelope.payload.type == "sealed" })

        func expectDrop(_ inject: () -> Void, _ message: String) {
            inject()
            network.pump()
            XCTAssertFalse(a.isTrusted(idB), message)
            XCTAssertEqual(peer(idB, in: a)?.status, .unreachable, message)
            // A redials after the first backoff step; a fresh session starts.
            network.advance(by: 1)
            network.pump()
            XCTAssertTrue(a.isTrusted(idB), "reconnected after: \(message)")
        }

        expectDrop({ transports[idB]!.send(lastSealed.envelope, to: idA) }, "replay")

        guard case .sealed(var box) = lastSealed.envelope.payload else { return XCTFail() }
        box.counter = 1_000
        expectDrop({ transports[idB]!.send(SyncEnvelope(sender: idB, payload: .sealed(box)), to: idA) }, "tampered")

        let fake = SyncMessage.heartbeat(SyncHeartbeat(countdown: SyncCountdown(phase: .paused)))
        expectDrop({ transports[idB]!.send(SyncEnvelope(sender: idB, payload: fake), to: idA) }, "cleartext")
        XCTAssertEqual(peer(idB, in: a)?.countdown?.phase, .working, "the fake countdown was never shown")
    }

    func testHalfPairedMacAsksToPairAgain() {
        // A still holds a pairing that B forgot while A was away.
        stores[idA] = SyncTestStores()
        stores[idA]!.seedPairing(local: idA, with: idB, name: "Studio iMac")
        let (a, b) = nearbyPair()
        tick(a, b, times: SyncCoordinator.peerTimeoutTicks + 2)

        XCTAssertEqual(peer(idB, in: a)?.status, .needsPairing)
        XCTAssertEqual(peer(idA, in: b)?.isPaired, false)
        XCTAssertEqual(peer(idA, in: b)?.status, .online)
        XCTAssertEqual(sentTypes(from: idA, to: idB), ["hello"], "nothing sealed to a Mac without the key")
        XCTAssertEqual(network.dials.count, 1, "no reconnect loop")

        XCTAssertTrue(a.canPair(with: idB))
        pairAB(a, b)
        XCTAssertTrue(a.isTrusted(idB))
        XCTAssertTrue(b.isTrusted(idA))
        XCTAssertEqual(key(idA, for: idB), key(idB, for: idA), "the old key was replaced")
    }

    // MARK: - Persistence

    private static let settingsKeys = [UserDefaultsPairedPeerStore.defaultsKey]

    func testPairedPeerListRoundTripsThroughUserDefaults() {
        let sandbox = UserDefaultsSandbox()
        sandbox.track(Self.settingsKeys)
        defer { sandbox.restoreAll() }

        let store = UserDefaultsPairedPeerStore()
        let list = [SyncPairedPeer(id: idB, name: "Studio iMac", pairedAt: pairedAt)]
        store.save(list)
        XCTAssertEqual(UserDefaultsPairedPeerStore().load(), list)
        store.save([])
        XCTAssertEqual(store.load(), [])
    }
}
