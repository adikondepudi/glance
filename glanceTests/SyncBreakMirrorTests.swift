import XCTest
@testable import glance

/// A stand-in for `BreakManager`: just enough state for mirroring, and
/// helpers for what this Mac's user or timer does. `applyRemote` never calls
/// `onLocalEvent`, like the real one.
@MainActor
final class FakeBreaks: BreakControlling {
    var onLocalEvent: ((BreakLocalEvent) -> Void)?
    var state: BreakState = .working
    var running: RunningBreak?
    var runningBreak: RunningBreak? { running }
    var longBreakSeconds = 900
    var keepsBreakUntilEnded = false

    private(set) var applied: [RemoteBreakEvent] = []
    /// Overlays put up: what this Mac would record as breaks started.
    private(set) var overlaysShown = 0
    /// One per break that left the screen: what this Mac would record.
    private(set) var outcomes: [BreakEnding] = []

    func applyRemote(_ event: RemoteBreakEvent) {
        applied.append(event)
        switch event {
        case let .start(id, isLong, duration, remaining, message):
            guard state == .working || state == .reminding else { return }
            show(id: id, isLong: isLong, duration: duration, remaining: remaining, message: message)
        case let .adopt(id, duration, remaining):
            guard running != nil else { return }
            running?.id = id
            running?.duration = duration
            running?.remaining = remaining
        case let .extend(id, remaining), let .shorten(id, remaining):
            guard running?.id == id else { return }
            running?.remaining = remaining
        case let .end(id, ending):
            guard running?.id == id else { return }
            if ending == .completed && keepsBreakUntilEnded {
                running?.remaining = 0
                running?.isAwaitingBackToWork = true
            } else {
                takeDown(ending)
            }
        }
    }

    // MARK: This Mac's own transitions

    @discardableResult
    func startLocalBreak(duration: Int = 20, remaining: Int? = nil, isLong: Bool = false,
                         message: String = "Look away") -> UUID {
        let id = UUID()
        show(id: id, isLong: isLong, duration: duration, remaining: remaining ?? duration, message: message)
        onLocalEvent?(.breakStarted(id: id, isLong: isLong, duration: duration,
                                    remaining: remaining ?? duration, message: message))
        return id
    }

    func endLocally(_ ending: BreakEnding) {
        guard let id = running?.id else { return }
        if ending == .completed && keepsBreakUntilEnded {
            running?.remaining = 0
            running?.isAwaitingBackToWork = true
        } else {
            takeDown(ending)
        }
        onLocalEvent?(.breakEnded(id: id, ending: ending))
    }

    func snoozeLocally(by seconds: Int) {
        guard let id = running?.id else { return }
        running?.remaining += seconds
        onLocalEvent?(.breakExtended(id: id, remaining: running!.remaining))
    }

    func makeQuickLocally(remaining: Int) {
        guard let id = running?.id else { return }
        running?.remaining = remaining
        onLocalEvent?(.breakShortened(id: id, remaining: remaining))
    }

    private func show(id: UUID, isLong: Bool, duration: Int, remaining: Int, message: String) {
        running = RunningBreak(id: id, isLong: isLong, duration: duration, remaining: remaining,
                               message: message, isAwaitingBackToWork: false)
        state = .onBreak(isLong: isLong)
        overlaysShown += 1
    }

    private func takeDown(_ ending: BreakEnding) {
        running = nil
        state = .working
        outcomes.append(ending)
    }
}

/// Break mirroring between `SyncCoordinator`s over the in-memory network,
/// each with a `FakeBreaks`. Nothing moves until `network.pump()`.
@MainActor
final class SyncBreakMirrorTests: XCTestCase {
    private let idA = DeviceID("00000000-0000-0000-0000-00000000000a")!
    private let idB = DeviceID("00000000-0000-0000-0000-00000000000b")!
    private let idC = DeviceID("00000000-0000-0000-0000-00000000000c")!

    private var network: InMemorySyncNetwork!
    private var transports: [DeviceID: InMemorySyncTransport] = [:]
    private var breaks: [DeviceID: FakeBreaks] = [:]
    private var clocks: [DeviceID: Date] = [:]
    private var showsRemote: [DeviceID: Bool] = [:]
    /// Keeps every coordinator alive for the whole test.
    private var macs: [DeviceID: SyncCoordinator] = [:]
    private var stores: [DeviceID: SyncTestStores] = [:]

    override func setUp() {
        super.setUp()
        network = InMemorySyncNetwork()
        transports = [:]
        breaks = [:]
        clocks = [:]
        showsRemote = [:]
        macs = [:]
        stores = [:]
    }

    override func tearDown() {
        macs = [:]
        network = nil
        transports = [:]
        breaks = [:]
        super.tearDown()
    }

    /// By default every test Mac is already paired with the others: break
    /// events only flow between paired Macs.
    private func makeMac(_ id: DeviceID, mirrors: Bool = true,
                         versions: ClosedRange<Int> = SyncProtocol.supportedVersions,
                         paired: Bool = true) -> SyncCoordinator {
        let transport = network.makeTransport()
        transports[id] = transport
        let store = SyncTestStores()
        if paired {
            for other in [idA, idB, idC] where other != id { store.seedPairing(local: id, with: other) }
        }
        stores[id] = store
        let fake = FakeBreaks()
        breaks[id] = fake
        clocks[id] = Date(timeIntervalSince1970: 1_800_000_000)
        showsRemote[id] = true
        let coordinator = SyncCoordinator(
            transport: transport,
            deviceID: { id },
            deviceName: "Mac \(id.rawValue.suffix(1))",
            appVersion: "1.2.0",
            countdown: { SyncCountdown(phase: .working, secondsRemaining: 600) },
            keyStore: store.keys,
            pairedPeerStore: store.peers,
            supportedVersions: versions,
            tickAutomatically: false
        )
        if mirrors {
            coordinator.mirrorBreaks(fake,
                                     showsRemoteBreaks: { [unowned self] in self.showsRemote[id] ?? false },
                                     now: { [unowned self] in self.clocks[id]! })
        }
        macs[id] = coordinator
        return coordinator
    }

    /// A and B, both mirroring, started and connected.
    @discardableResult
    private func connectedPair() -> (SyncCoordinator, SyncCoordinator) {
        let a = makeMac(idA)
        let b = makeMac(idB)
        a.start()
        b.start()
        network.pump()
        return (a, b)
    }

    /// Events `sender` sent `peer`, opened with their shared key. Events
    /// never travel in the clear.
    private func events(from sender: DeviceID, to peer: DeviceID) -> [SyncEvent] {
        let cleartext = transports[sender]!.sent.filter { $0.to == peer && $0.envelope.payload.type == "event" }
        XCTAssertTrue(cleartext.isEmpty, "break events are only ever sent sealed")
        return transports[sender]!.openedMessages(to: transports[peer]!, key: SyncTestStores.sharedKey(sender, peer))
            .compactMap {
                guard case .event(let event) = $0 else { return nil }
                return event
            }
    }

    /// Re-sends an event over the authenticated channel, as a duplicate or
    /// a late delivery from a trusted Mac would arrive.
    private func resend(_ event: SyncEvent, from sender: DeviceID, to peer: DeviceID) {
        XCTAssertTrue(macs[sender]!.sendSecurely(.event(event), to: peer))
        network.pump()
    }

    /// Writes an event in the clear straight onto the connection, the way
    /// another device on the network would try to.
    private func inject(_ event: SyncEvent, from sender: DeviceID, to peer: DeviceID) {
        transports[sender]!.send(SyncEnvelope(sender: sender, payload: .event(event)), to: peer)
        network.pump()
    }

    // MARK: - Start

    func testBreakShowsOnTheOtherMacWithTheSendersTimeLeft() {
        connectedPair()
        let id = breaks[idA]!.startLocalBreak(duration: 300, remaining: 280, isLong: true, message: "Stretch")
        network.pump()

        XCTAssertEqual(breaks[idB]!.applied, [.start(id: id, isLong: true, duration: 300, remaining: 280, message: "Stretch")])
        XCTAssertEqual(breaks[idB]!.running?.id, id)
        XCTAssertEqual(breaks[idB]!.running?.remaining, 280, "time left on the sender, not the full duration")
        XCTAssertEqual(breaks[idB]!.state, .onBreak(isLong: true))
        XCTAssertTrue(breaks[idA]!.applied.isEmpty, "applying it on B sends nothing back")
        XCTAssertEqual(events(from: idB, to: idA), [])
    }

    func testOutOfRangeValuesFromAnotherMacAreClamped() {
        connectedPair()
        let id = UUID()
        let start = SyncBreakStart(breakID: id, isLong: false, duration: 999_999, remaining: 999_999,
                                   message: "  Look\u{0007} away\n ", startedAt: 0, origin: idA)
        resend(.breakStarted(start), from: idA, to: idB)

        XCTAssertEqual(breaks[idB]!.applied, [.start(id: id, isLong: false, duration: SyncBreakMirror.maxBreakSeconds,
                                                     remaining: SyncBreakMirror.maxBreakSeconds, message: "Look away")])
        resend(.breakStarted(SyncBreakStart(breakID: UUID(), isLong: false, duration: 20, remaining: 0,
                                            message: "", startedAt: 0, origin: idA)), from: idA, to: idB)
        XCTAssertEqual(breaks[idB]!.applied.count, 1, "a break with no time left isn't shown")
    }

    // MARK: - Ending anywhere ends it everywhere

    func testSkippingOnEitherMacEndsTheBreakOnBoth() {
        connectedPair()
        let first = breaks[idA]!.startLocalBreak()
        network.pump()
        breaks[idB]!.endLocally(.skipped) // skipped on the Mac that mirrored it
        network.pump()

        XCTAssertNil(breaks[idA]!.running)
        XCTAssertEqual(breaks[idA]!.applied.last, .end(id: first, ending: .skipped))
        XCTAssertEqual(breaks[idA]!.outcomes, [.skipped])
        XCTAssertEqual(breaks[idB]!.outcomes, [.skipped])

        let second = breaks[idA]!.startLocalBreak()
        network.pump()
        breaks[idA]!.endLocally(.endedEarly) // ended on the Mac it started on
        network.pump()

        XCTAssertNil(breaks[idB]!.running)
        XCTAssertEqual(breaks[idB]!.applied.last, .end(id: second, ending: .endedEarly))
        XCTAssertEqual(breaks[idA]!.outcomes, [.skipped, .endedEarly], "one outcome per break, no echo")
        XCTAssertEqual(breaks[idB]!.outcomes, [.skipped, .endedEarly])
    }

    func testCompletionFollowsEachMacsKeepUpSetting() {
        connectedPair()
        breaks[idB]!.keepsBreakUntilEnded = true
        let id = breaks[idA]!.startLocalBreak()
        network.pump()

        breaks[idA]!.endLocally(.completed) // A's countdown ran out first
        network.pump()
        XCTAssertNil(breaks[idA]!.running)
        XCTAssertEqual(breaks[idB]!.running?.isAwaitingBackToWork, true, "B keeps its overlay up for Back to work")

        breaks[idB]!.endLocally(.backToWork)
        network.pump()
        XCTAssertNil(breaks[idB]!.running)
        XCTAssertEqual(breaks[idA]!.applied, [], "the end of a break A already finished is ignored")
        XCTAssertEqual(events(from: idB, to: idA), [.breakEnded(SyncBreakEnd(breakID: id, ending: .backToWork))])
    }

    func testSnoozeAndMakeItQuickRetimeTheMirroredBreak() {
        connectedPair()
        let id = breaks[idA]!.startLocalBreak(duration: 300, isLong: true)
        network.pump()

        breaks[idA]!.snoozeLocally(by: 60)
        network.pump()
        XCTAssertEqual(breaks[idB]!.applied.last, .extend(id: id, remaining: 360))
        XCTAssertEqual(breaks[idB]!.running?.remaining, 360)

        breaks[idB]!.makeQuickLocally(remaining: 15)
        network.pump()
        XCTAssertEqual(breaks[idA]!.applied.last, .shorten(id: id, remaining: 15))
        XCTAssertEqual(breaks[idA]!.running?.remaining, 15)
    }

    func testRemoteSnoozeCantOutlastTheLongBreak() {
        connectedPair()
        let id = breaks[idA]!.startLocalBreak(duration: 300, isLong: true)
        network.pump()

        resend(.breakExtended(SyncBreakRetime(breakID: id, remaining: SyncBreakMirror.maxBreakSeconds)), from: idA, to: idB)
        XCTAssertEqual(breaks[idB]!.running?.remaining, breaks[idB]!.longBreakSeconds)
        resend(.breakExtended(SyncBreakRetime(breakID: id, remaining: Int.max)), from: idA, to: idB)
        XCTAssertEqual(breaks[idB]!.running?.remaining, breaks[idB]!.longBreakSeconds)
        resend(.breakExtended(SyncBreakRetime(breakID: id, remaining: Int.min)), from: idA, to: idB)
        XCTAssertEqual(breaks[idB]!.running?.remaining, 0)
    }

    // MARK: - Idempotency

    func testRepeatedAndLateEventsAreIgnored() {
        connectedPair()
        let id = breaks[idA]!.startLocalBreak()
        network.pump()
        let start = events(from: idA, to: idB)[0]

        resend(start, from: idA, to: idB)
        XCTAssertEqual(breaks[idB]!.applied.count, 1, "a repeated start changes nothing")
        XCTAssertEqual(breaks[idB]!.overlaysShown, 1)

        breaks[idA]!.endLocally(.skipped)
        network.pump()
        resend(.breakEnded(SyncBreakEnd(breakID: id, ending: .skipped)), from: idA, to: idB)
        resend(start, from: idA, to: idB)
        XCTAssertEqual(breaks[idB]!.overlaysShown, 1, "a late start for a finished break doesn't come back")
        XCTAssertEqual(breaks[idB]!.outcomes, [.skipped])

        let other = breaks[idB]!.startLocalBreak()
        network.pump()
        resend(.breakEnded(SyncBreakEnd(breakID: id, ending: .skipped)), from: idA, to: idB)
        resend(.breakEnded(SyncBreakEnd(breakID: UUID(), ending: .skipped)), from: idA, to: idB)
        resend(.breakExtended(SyncBreakRetime(breakID: UUID(), remaining: 999)), from: idA, to: idB)
        XCTAssertEqual(breaks[idB]!.running?.id, other, "ends and snoozes for other breaks leave this one alone")
        XCTAssertEqual(breaks[idB]!.running?.remaining, 20)
    }

    // MARK: - Simultaneous starts

    func testSimultaneousStartsConvergeOnTheEarlierBreak() {
        connectedPair()
        clocks[idB] = clocks[idA]!.addingTimeInterval(0.2)
        let a = breaks[idA]!.startLocalBreak(duration: 20)
        let b = breaks[idB]!.startLocalBreak(duration: 25)
        network.pump() // the two starts cross on the wire

        XCTAssertEqual(breaks[idA]!.running?.id, a)
        XCTAssertEqual(breaks[idB]!.running?.id, a, "B adopts A's earlier break")
        XCTAssertEqual(breaks[idB]!.running?.remaining, 20)
        XCTAssertEqual(breaks[idB]!.applied, [.adopt(id: a, duration: 20, remaining: 20)])
        XCTAssertEqual(breaks[idA]!.applied, [], "A keeps its own break")
        XCTAssertEqual(breaks[idA]!.overlaysShown, 1)
        XCTAssertEqual(breaks[idB]!.overlaysShown, 1, "one overlay each, so one stats entry each")

        // The losing break is gone everywhere: its late events do nothing.
        resend(.breakEnded(SyncBreakEnd(breakID: b, ending: .skipped)), from: idB, to: idA)
        XCTAssertEqual(breaks[idA]!.running?.id, a)

        breaks[idB]!.endLocally(.skipped)
        network.pump()
        XCTAssertNil(breaks[idA]!.running)
        XCTAssertEqual(breaks[idA]!.outcomes, [.skipped])
        XCTAssertEqual(breaks[idB]!.outcomes, [.skipped])
    }

    func testSimultaneousStartsAtTheSameInstantGoToTheLowerMac() {
        connectedPair()
        breaks[idB]!.startLocalBreak(duration: 25)
        let a = breaks[idA]!.startLocalBreak(duration: 20)
        network.pump()

        XCTAssertEqual(breaks[idA]!.running?.id, a)
        XCTAssertEqual(breaks[idB]!.running?.id, a)
        XCTAssertEqual(breaks[idB]!.running?.remaining, 20)
    }

    func testAMacThatMissedTheStartAdoptsTheBreakWhenItStartsItsOwn() {
        connectedPair()
        network.setLinkDown(idA, idB, true)
        network.pump()
        let a = breaks[idA]!.startLocalBreak(duration: 20) // B never hears about it
        network.pump()
        XCTAssertNil(breaks[idB]!.running)

        network.setLinkDown(idA, idB, false)
        network.advance(by: 1)
        network.pump()
        breaks[idA]!.running?.remaining = 17 // A's break has run 3 s
        clocks[idB] = clocks[idA]!.addingTimeInterval(3)
        breaks[idB]!.startLocalBreak(duration: 25)
        network.pump()

        XCTAssertEqual(breaks[idB]!.running?.id, a, "A answered B's start with its own, earlier break")
        XCTAssertEqual(breaks[idB]!.running?.remaining, 17, "with the time A has left now")
        XCTAssertEqual(breaks[idA]!.running?.id, a)
    }

    // MARK: - When the receiver ignores a break

    func testBreaksAreIgnoredWhileThisMacIsntWorking() {
        connectedPair()
        let states: [(BreakState, String)] = [
            (.paused, "manually paused"),
            (.smartPaused(reason: "Video call"), "smart-paused"),
            (.idle, "idle or asleep"),
            (.outsideSchedule, "outside its schedule"),
        ]
        for (state, label) in states {
            breaks[idB]!.state = state
            breaks[idA]!.startLocalBreak()
            network.pump()
            XCTAssertNil(breaks[idB]!.running, label)
            XCTAssertEqual(breaks[idB]!.state, state, label)

            breaks[idA]!.endLocally(.skipped)
            network.pump()
            XCTAssertEqual(breaks[idB]!.state, state, "\(label): the later end is harmless")
        }
        XCTAssertTrue(breaks[idB]!.applied.isEmpty)
        XCTAssertEqual(breaks[idB]!.overlaysShown, 0)

        breaks[idB]!.state = .reminding
        let id = breaks[idA]!.startLocalBreak()
        network.pump()
        XCTAssertEqual(breaks[idB]!.running?.id, id, "the heads-up gives way to the break")
    }

    func testTurningMirroringOffIgnoresOtherMacsBreaks() {
        connectedPair()
        showsRemote[idB] = false
        breaks[idA]!.startLocalBreak()
        network.pump()
        breaks[idA]!.endLocally(.skipped)
        network.pump()

        XCTAssertNil(breaks[idB]!.running)
        XCTAssertTrue(breaks[idB]!.applied.isEmpty)

        // B's own breaks still show on A.
        let id = breaks[idB]!.startLocalBreak()
        network.pump()
        XCTAssertEqual(breaks[idA]!.running?.id, id)
    }

    // MARK: - Who gets break events

    func testUntrustedMacsCantStartBreaks() {
        let a = makeMac(idA)
        let b = makeMac(idB, versions: 2...2) // connected, but not a Mac A syncs with
        a.start()
        b.start()
        network.pump()
        XCTAssertEqual(a.peers.first { $0.id == idB }?.status, .needsUpdate)

        let start = SyncBreakStart(breakID: UUID(), isLong: false, duration: 20, remaining: 20,
                                   message: "", startedAt: 0, origin: idB)
        XCTAssertFalse(b.sendSecurely(.event(.breakStarted(start)), to: idA), "no authenticated channel")
        inject(.breakStarted(start), from: idB, to: idA)
        XCTAssertTrue(breaks[idA]!.applied.isEmpty)
        XCTAssertNil(breaks[idA]!.running)

        breaks[idA]!.startLocalBreak()
        network.pump()
        XCTAssertEqual(events(from: idA, to: idB), [], "and get none of this Mac's")
    }

    func testMacsWithoutBreakMirroringGetNoEvents() {
        let a = makeMac(idA)
        let b = makeMac(idB, mirrors: false) // an M1 build: presence only
        let c = makeMac(idC)
        [a, b, c].forEach { $0.start() }
        network.pump()
        XCTAssertEqual(a.onlinePeers.count, 2)

        breaks[idA]!.startLocalBreak()
        network.pump()
        breaks[idA]!.endLocally(.skipped)
        network.pump()

        XCTAssertEqual(events(from: idA, to: idB), [])
        XCTAssertEqual(events(from: idA, to: idC).count, 2)
        XCTAssertEqual(breaks[idC]!.outcomes, [.skipped])
        XCTAssertEqual(breaks[idC]!.overlaysShown, 1)
    }

    func testTheHookIsOnlySetWhileSyncRuns() {
        let a = makeMac(idA)
        XCTAssertNil(breaks[idA]!.onLocalEvent)
        a.start()
        XCTAssertNotNil(breaks[idA]!.onLocalEvent)
        a.stop()
        XCTAssertNil(breaks[idA]!.onLocalEvent, "sync off: zero behavior change")
    }

    // MARK: - Wire

    func testEventsRoundTripAndKeepTheirShape() throws {
        let id = UUID()
        let events: [SyncEvent] = [
            .breakStarted(SyncBreakStart(breakID: id, isLong: true, duration: 300, remaining: 280,
                                         message: "Stretch", startedAt: 1_800_000_000_123, origin: idA)),
            .breakExtended(SyncBreakRetime(breakID: id, remaining: 340)),
            .breakShortened(SyncBreakRetime(breakID: id, remaining: 10)),
            .breakEnded(SyncBreakEnd(breakID: id, ending: .backToWork)),
        ]
        for event in events {
            let envelope = SyncEnvelope(sender: idA, payload: .event(event))
            let body = try SyncFrameCodec.encode(envelope).dropFirst(4)
            XCTAssertEqual(try SyncFrameCodec.decodeEnvelope(Data(body)), envelope)

            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body)) as? [String: Any])
            let payload = try XCTUnwrap(object["payload"] as? [String: Any])
            XCTAssertEqual(payload["type"] as? String, "event")
            let wire = try XCTUnwrap(payload["event"] as? [String: Any])
            XCTAssertEqual(wire["kind"] as? String, event.kind)
            XCTAssertNotNil(wire[event.kind] as? [String: Any])
        }
    }

    func testNewerEventsDecodeLeniently() throws {
        let sender = idB.rawValue
        func payload(_ json: String) throws -> SyncMessage {
            let raw = #"{"v":1,"sender":"\#(sender)","payload":\#(json)}"#
            return try SyncFrameCodec.decodeEnvelope(Data(raw.utf8)).payload
        }
        XCTAssertEqual(try payload(#"{"type":"event","event":{"kind":"pausedManually","pausedManually":{}}}"#),
                       .event(.unknown(kind: "pausedManually")))
        XCTAssertEqual(try payload(#"{"type":"event","event":{"kind":"breakStarted","duration":20}}"#),
                       .unknown(type: "event"), "a malformed event is ignored, not fatal")
        let id = UUID()
        XCTAssertEqual(try payload(#"{"type":"event","event":{"kind":"breakEnded","breakEnded":{"breakID":"\#(id.uuidString)","ending":"dozedOff"}}}"#),
                       .event(.breakEnded(SyncBreakEnd(breakID: id, ending: .endedEarly))),
                       "a way of ending this build doesn't know still ends the break")
        XCTAssertEqual(try payload(#"{"type":"event"}"#), .unknown(type: "event"))
    }

    func testHelloAdvertisesBreakMirroringOnlyWhenAttached() {
        let a = makeMac(idA)
        let b = makeMac(idB, mirrors: false)
        a.start()
        b.start()
        network.pump()

        func capabilities(from sender: DeviceID) -> [String]? {
            for entry in transports[sender]!.sent {
                if case .hello(let hello) = entry.envelope.payload { return hello.capabilities }
            }
            return nil
        }
        XCTAssertEqual(capabilities(from: idA), ["presence", "pairing", "pairAgain", "breakMirror"])
        XCTAssertEqual(capabilities(from: idB), ["presence", "pairing", "pairAgain"])
    }

    // MARK: - Pairing gates break events

    func testUnpairedMacsCantStartOrEndBreaks() {
        let a = makeMac(idA, paired: false)
        let b = makeMac(idB, paired: false)
        a.start()
        b.start()
        network.pump()
        XCTAssertEqual(a.nearbyPeers.map(\.id), [idB], "connected, compatible, mirroring, but not paired")
        XCTAssertFalse(a.isTrusted(idB))

        // Another Mac's break can't start here.
        let start = SyncBreakStart(breakID: UUID(), isLong: false, duration: 20, remaining: 20,
                                   message: "", startedAt: 0, origin: idB)
        XCTAssertFalse(b.sendSecurely(.event(.breakStarted(start)), to: idA))
        inject(.breakStarted(start), from: idB, to: idA)
        XCTAssertTrue(breaks[idA]!.applied.isEmpty)
        XCTAssertNil(breaks[idA]!.running)
        breaks[idB]!.startLocalBreak()
        network.pump()
        XCTAssertNil(breaks[idA]!.running, "B's own break doesn't reach A either")

        // Nor can this Mac's break be ended from there.
        let id = breaks[idA]!.startLocalBreak()
        network.pump()
        inject(.breakEnded(SyncBreakEnd(breakID: id, ending: .skipped)), from: idB, to: idA)
        XCTAssertEqual(breaks[idA]!.running?.id, id)
        XCTAssertTrue(breaks[idA]!.outcomes.isEmpty)
        XCTAssertTrue(breaks[idB]!.applied.isEmpty, "and B never heard of it")
        XCTAssertEqual(transports[idA]!.sent.filter { $0.to == idB }.map(\.envelope.payload.type), ["hello"],
                       "nothing but hello goes to an unpaired Mac")
    }

    func testCleartextEventsOnAPairedConnectionAreRejected() {
        let (a, _) = connectedPair()
        let id = breaks[idA]!.startLocalBreak()
        network.pump()
        XCTAssertEqual(breaks[idB]!.running?.id, id)

        // A forged "skipped" in the clear, as if from B: dropped, and the
        // connection with it.
        inject(.breakEnded(SyncBreakEnd(breakID: id, ending: .skipped)), from: idB, to: idA)
        XCTAssertEqual(breaks[idA]!.running?.id, id)
        XCTAssertTrue(breaks[idA]!.outcomes.isEmpty)
        XCTAssertFalse(a.isTrusted(idB))
    }
}
