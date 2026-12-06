import XCTest
import Network
@testable import glance

/// Wire format, framing, dial rule, backoff and the shared link core. Pure
/// value tests: no network, no timers, no UserDefaults.standard.
final class SyncWireTests: XCTestCase {
    private let low = DeviceID("00000000-0000-0000-0000-00000000000a")!
    private let high = DeviceID("00000000-0000-0000-0000-00000000000b")!
    private let other = DeviceID("00000000-0000-0000-0000-00000000000c")!

    private let hello = SyncHello(name: "Studio iMac", appVersion: "1.2.0", protocolVersion: 1,
                                  minProtocolVersion: 1, capabilities: ["presence"])

    private func frame(_ envelope: SyncEnvelope) throws -> Data {
        try SyncFrameCodec.encode(envelope)
    }

    private func json(_ envelope: SyncEnvelope) throws -> [String: Any] {
        let body = try frame(envelope).dropFirst(4)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body)) as? [String: Any])
    }

    // MARK: - Envelope & messages

    func testEveryMessageRoundTrips() throws {
        let messages: [SyncMessage] = [
            .hello(hello),
            .heartbeat(SyncHeartbeat(countdown: SyncCountdown(phase: .working, secondsRemaining: 1199))),
            .heartbeat(SyncHeartbeat(countdown: SyncCountdown(phase: .onBreak, secondsRemaining: 12, isLongBreak: true))),
            .heartbeat(SyncHeartbeat(countdown: SyncCountdown(phase: .paused))),
            .heartbeat(SyncHeartbeat(countdown: SyncCountdown(phase: .idle))),
            .heartbeat(SyncHeartbeat(countdown: SyncCountdown(phase: .outsideSchedule))),
            .goodbye,
        ]
        for message in messages {
            let envelope = SyncEnvelope(sender: low, payload: message)
            let decoded = try SyncFrameCodec.decodeEnvelope(Data(frame(envelope).dropFirst(4)))
            XCTAssertEqual(decoded, envelope)
        }
    }

    func testEnvelopeJSONShape() throws {
        let object = try json(SyncEnvelope(sender: low, payload: .hello(hello)))
        XCTAssertEqual(object["v"] as? Int, 1)
        XCTAssertEqual(object["sender"] as? String, low.rawValue)
        XCTAssertNil(object["auth"], "auth is reserved and must not be sent in M1")
        let payload = try XCTUnwrap(object["payload"] as? [String: Any])
        XCTAssertEqual(payload["type"] as? String, "hello")
        let body = try XCTUnwrap(payload["hello"] as? [String: Any])
        XCTAssertEqual(body["name"] as? String, "Studio iMac")
        XCTAssertEqual(body["protocolVersion"] as? Int, 1)
        XCTAssertEqual(body["minProtocolVersion"] as? Int, 1)
        XCTAssertEqual(body["capabilities"] as? [String], ["presence"])

        let goodbye = try json(SyncEnvelope(sender: low, payload: .goodbye))
        XCTAssertEqual((goodbye["payload"] as? [String: Any])?.count, 1, "bodyless messages carry only type")
    }

    /// What an M1 build sees from a newer one: a message type it doesn't know,
    /// extra keys, and an auth block of any shape. All must decode.
    func testNewerTrafficDecodesLeniently() throws {
        let raw = """
        {"v":2,"sender":"\(high.rawValue.uppercased())","auth":{"anything":[1,2,3]},"futureKey":true,
         "payload":{"type":"event","event":{"kind":"breakStarted","duration":20}}}
        """
        let envelope = try SyncFrameCodec.decodeEnvelope(Data(raw.utf8))
        XCTAssertEqual(envelope.v, 2)
        XCTAssertEqual(envelope.sender, high, "DeviceIDs normalize to lowercase")
        XCTAssertEqual(envelope.payload, .unknown(type: "event"))
        XCTAssertNil(envelope.auth)

        let heartbeat = """
        {"v":1,"sender":"\(high.rawValue)","payload":{"type":"heartbeat",
         "heartbeat":{"countdown":{"phase":"stretching","secondsRemaining":5},"idleSeconds":3}}}
        """
        let decoded = try SyncFrameCodec.decodeEnvelope(Data(heartbeat.utf8))
        XCTAssertEqual(decoded.payload, .heartbeat(SyncHeartbeat(countdown: SyncCountdown(phase: .unknown, secondsRemaining: 5))))
    }

    func testAuthBlockRoundTripsWhenPresent() throws {
        let auth = SyncEnvelopeAuth(keyID: "k1", counter: 7, tag: "dGFn")
        let envelope = SyncEnvelope(sender: low, payload: .goodbye, auth: auth)
        XCTAssertEqual(try SyncFrameCodec.decodeEnvelope(Data(frame(envelope).dropFirst(4))), envelope)
    }

    func testMalformedEnvelopesAreRejected() {
        let badSender = #"{"v":1,"sender":"not-a-uuid","payload":{"type":"goodbye"}}"#
        XCTAssertThrowsError(try SyncFrameCodec.decodeEnvelope(Data(badSender.utf8)))
        let noType = #"{"v":1,"sender":"00000000-0000-0000-0000-00000000000a","payload":{}}"#
        XCTAssertThrowsError(try SyncFrameCodec.decodeEnvelope(Data(noType.utf8)))
        XCTAssertThrowsError(try SyncFrameCodec.decodeEnvelope(Data("garbage".utf8)))
    }

    func testDeviceIDOrderingIsCaseInsensitive() {
        XCTAssertLessThan(low, high)
        XCTAssertEqual(DeviceID("00000000-0000-0000-0000-00000000000A"), low)
        XCTAssertNil(DeviceID("nope"))
    }

    func testDeviceIDIsMintedOnceAndPersisted() throws {
        let suite = "glanceTests.syncIdentity.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = SyncIdentity.deviceID(in: defaults)
        XCTAssertEqual(defaults.string(forKey: SyncIdentity.deviceIDKey), first.rawValue)
        XCTAssertEqual(SyncIdentity.deviceID(in: defaults), first)

        defaults.set("corrupted", forKey: SyncIdentity.deviceIDKey)
        XCTAssertNotEqual(SyncIdentity.deviceID(in: defaults), first, "an unreadable ID is replaced")
    }

    func testProtocolNegotiation() {
        XCTAssertEqual(SyncProtocol.negotiate(local: 1...1, remote: 1...1), 1)
        XCTAssertEqual(SyncProtocol.negotiate(local: 1...2, remote: 1...3), 2)
        XCTAssertEqual(SyncProtocol.negotiate(local: 1...1, remote: 1...2), 1)
        XCTAssertNil(SyncProtocol.negotiate(local: 1...1, remote: 2...2))
        XCTAssertNil(SyncProtocol.negotiate(local: 3...4, remote: 1...2))
    }

    func testAdvertisementTXTRoundTrip() {
        let ad = SyncAdvertisement(deviceID: low, name: "MacBook Pro", appVersion: "1.1.0")
        XCTAssertEqual(ad.txtFields, ["v": "1", "id": low.rawValue, "name": "MacBook Pro", "app": "1.1.0"])
        XCTAssertEqual(SyncAdvertisement(txtFields: ad.txtFields), ad)
        XCTAssertNil(SyncAdvertisement(txtFields: ["name": "No ID"]))
        XCTAssertNil(SyncAdvertisement(txtFields: ["id": "bogus"]))
    }

    func testPeerNamesAreSanitized() {
        XCTAssertEqual(SyncDeviceName.sanitize("  Kitchen\n\u{7}iMac \t"), "KitcheniMac")
        XCTAssertEqual(SyncDeviceName.sanitize(String(repeating: "x", count: 500)).count, SyncDeviceName.maxLength)
        XCTAssertEqual(SyncDeviceName.resolve(custom: "  Desk  "), "Desk")
        XCTAssertFalse(SyncDeviceName.resolve(custom: "   ").isEmpty, "blank falls back to the computer name")
    }

    // MARK: - Countdown snapshot

    func testCountdownMappingSharesNoReasons() {
        XCTAssertEqual(SyncCountdown(state: .working, secondsUntilBreak: 90, breakSecondsRemaining: 0),
                       SyncCountdown(phase: .working, secondsRemaining: 90))
        XCTAssertEqual(SyncCountdown(state: .reminding, secondsUntilBreak: 30, breakSecondsRemaining: 0),
                       SyncCountdown(phase: .working, secondsRemaining: 30))
        XCTAssertEqual(SyncCountdown(state: .onBreak(isLong: false), secondsUntilBreak: 0, breakSecondsRemaining: 14),
                       SyncCountdown(phase: .onBreak, secondsRemaining: 14, isLongBreak: false))
        XCTAssertEqual(SyncCountdown(state: .smartPaused(reason: "Meeting"), secondsUntilBreak: 50, breakSecondsRemaining: 0),
                       SyncCountdown(phase: .paused))
        XCTAssertEqual(SyncCountdown(state: .idle, secondsUntilBreak: 50, breakSecondsRemaining: 0).phase, .idle)
        XCTAssertEqual(SyncCountdown(state: .outsideSchedule, secondsUntilBreak: 50, breakSecondsRemaining: 0).phase, .outsideSchedule)
        XCTAssertEqual(SyncCountdown(state: .onBreak(isLong: true), secondsUntilBreak: 0, breakSecondsRemaining: -3).secondsRemaining, 0)
    }

    func testCountdownRollsForwardForDisplay() {
        let working = SyncCountdown(phase: .working, secondsRemaining: 61)
        XCTAssertEqual(working.displayText, "1:01")
        XCTAssertEqual(working.advanced(by: 2).displayText, "0:59")
        XCTAssertEqual(working.advanced(by: 500).secondsRemaining, 0)
        XCTAssertEqual(SyncCountdown(phase: .paused).advanced(by: 5), SyncCountdown(phase: .paused))
        XCTAssertEqual(SyncCountdown(phase: .onBreak, secondsRemaining: 9).displayText, "On break")
    }

    // MARK: - Framing

    func testFrameSurvivesByteByByteDelivery() throws {
        let bytes = try frame(SyncEnvelope(sender: low, payload: .hello(hello)))
        var decoder = SyncFrameDecoder()
        var frames: [Data] = []
        for byte in bytes {
            frames += try decoder.append(Data([byte]))
        }
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(try SyncFrameCodec.decodeEnvelope(frames[0]).payload, .hello(hello))
    }

    func testSeveralFramesInOneRead() throws {
        let a = try frame(SyncEnvelope(sender: low, payload: .hello(hello)))
        let b = try frame(SyncEnvelope(sender: low, payload: .goodbye))
        let c = try frame(SyncEnvelope(sender: low, payload: .heartbeat(SyncHeartbeat(countdown: SyncCountdown(phase: .idle)))))
        var decoder = SyncFrameDecoder()
        // Two whole frames plus the first three bytes of the third's prefix.
        let first = try decoder.append(a + b + c.prefix(3))
        XCTAssertEqual(try first.map { try SyncFrameCodec.decodeEnvelope($0).payload }, [.hello(hello), .goodbye])
        let rest = try decoder.append(c.dropFirst(3))
        XCTAssertEqual(rest.count, 1)
        XCTAssertEqual(try decoder.append(Data()), [])
    }

    func testOversizedFrameIsRejectedFromItsLengthAlone() {
        var decoder = SyncFrameDecoder()
        var length = UInt32(SyncFrameCodec.maxFrameLength + 1).bigEndian
        let header = Data(bytes: &length, count: 4)
        XCTAssertThrowsError(try decoder.append(header)) { error in
            XCTAssertEqual(error as? SyncFrameError, .frameTooLarge(SyncFrameCodec.maxFrameLength + 1))
        }
        var empty = SyncFrameDecoder()
        XCTAssertThrowsError(try empty.append(Data([0, 0, 0, 0]))) { error in
            XCTAssertEqual(error as? SyncFrameError, .emptyFrame)
        }
    }

    func testOversizedEnvelopeIsNotEncoded() {
        var huge = hello
        huge.capabilities = Array(repeating: String(repeating: "x", count: 1000), count: 70)
        XCTAssertThrowsError(try frame(SyncEnvelope(sender: low, payload: .hello(huge)))) { error in
            guard case .frameTooLarge = error as? SyncFrameError else { return XCTFail("\(error)") }
        }
    }

    // MARK: - Dial rule & backoff

    func testOnlyTheLowerDeviceIDDials() {
        XCTAssertTrue(SyncDialRule.shouldDial(local: low, remote: high))
        XCTAssertFalse(SyncDialRule.shouldDial(local: high, remote: low))
    }

    func testDuplicateChannelsKeepTheOneDialedByTheLowerID() {
        // From the lower Mac's side: its own dial beats the higher Mac's.
        XCTAssertFalse(SyncDialRule.keepsNewChannel(local: low, remote: high, existingDialedByLocal: true, newDialedByLocal: false))
        XCTAssertTrue(SyncDialRule.keepsNewChannel(local: low, remote: high, existingDialedByLocal: false, newDialedByLocal: true))
        // From the higher Mac's side: the same answer, mirrored.
        XCTAssertTrue(SyncDialRule.keepsNewChannel(local: high, remote: low, existingDialedByLocal: true, newDialedByLocal: false))
        XCTAssertFalse(SyncDialRule.keepsNewChannel(local: high, remote: low, existingDialedByLocal: false, newDialedByLocal: true))
        // Same dialer both times (a reconnect): the newer channel wins.
        XCTAssertTrue(SyncDialRule.keepsNewChannel(local: low, remote: high, existingDialedByLocal: true, newDialedByLocal: true))
        XCTAssertTrue(SyncDialRule.keepsNewChannel(local: high, remote: low, existingDialedByLocal: false, newDialedByLocal: false))
    }

    func testBackoffIsOneTwoFiveThenFifteen() {
        XCTAssertEqual((1...6).map(SyncDialPlanner.retryDelay(afterFailures:)), [1, 2, 5, 15, 15, 15])
    }

    func testPlannerDialsHigherPeersAndBacksOff() {
        var planner = SyncDialPlanner(localID: low)
        planner.advertised(high, now: 0)
        planner.advertised(DeviceID("00000000-0000-0000-0000-000000000001")!, now: 0) // lower: never dialed
        XCTAssertEqual(planner.dueDials(now: 0), [high])
        XCTAssertEqual(planner.dueDials(now: 0), [], "already dialing")

        planner.failed(high, now: 10)
        planner.advertised(high, now: 10) // repeat sightings don't reset the schedule
        XCTAssertEqual(planner.nextAttemptTime, 11)
        XCTAssertEqual(planner.dueDials(now: 10.9), [])
        XCTAssertEqual(planner.dueDials(now: 11), [high])
        planner.failed(high, now: 11)
        XCTAssertEqual(planner.nextAttemptTime, 13)

        _ = planner.dueDials(now: 13)
        planner.connected(high)
        planner.failed(high, now: 20)
        XCTAssertEqual(planner.nextAttemptTime, 25, "a connection that hasn't proven itself is a failure")

        _ = planner.dueDials(now: 25)
        planner.connected(high)
        planner.proven(high)
        planner.failed(high, now: 100)
        XCTAssertEqual(planner.nextAttemptTime, 101, "a connection that worked resets the backoff")
    }

    func testPlannerStopsRetryingWithdrawnPeers() {
        var planner = SyncDialPlanner(localID: low)
        planner.advertised(high, now: 0)
        planner.withdrawn(high)
        XCTAssertNil(planner.nextAttemptTime)

        planner.advertised(high, now: 0)
        _ = planner.dueDials(now: 0)
        planner.connected(high)
        planner.withdrawn(high) // the live channel keeps running...
        XCTAssertEqual(planner.entries[high]?.state, .connected)
        planner.failed(high, now: 5) // ...but isn't redialed once it ends
        XCTAssertNil(planner.entries[high])
    }

    // MARK: - Link core

    private final class FakeChannel: SyncChannel {
        var written: [Data] = []
        var isClosed = false
        func write(_ data: Data) { written.append(data) }
        func close() { isClosed = true }
    }

    private func makeCore(_ id: DeviceID) -> (SyncLinkCore, () -> [SyncTransportEvent]) {
        let core = SyncLinkCore()
        var events: [SyncTransportEvent] = []
        core.emit = { events.append($0) }
        core.start(advertising: SyncAdvertisement(deviceID: id, name: "Local", appVersion: "1"))
        return (core, { defer { events.removeAll() }; return events })
    }

    func testCoreKeepsItsOwnDialOverADuplicateFromTheHigherPeer() throws {
        let (core, events) = makeCore(low)
        core.peerAdvertised(SyncAdvertisement(deviceID: high, name: "High", appVersion: "1"), now: 0)
        XCTAssertEqual(core.dueDials(now: 0), [high])
        let mine = FakeChannel()
        core.outboundStarted(mine, to: high, now: 0)
        core.outboundReady(mine, now: 0)
        XCTAssertEqual(events().last, .connected(high))

        let theirs = FakeChannel()
        core.inboundAccepted(theirs, now: 1)
        core.received(try frame(SyncEnvelope(sender: high, payload: .hello(hello))), on: theirs, now: 1)
        XCTAssertTrue(theirs.isClosed)
        XCTAssertFalse(mine.isClosed)
        XCTAssertEqual(events(), [], "a losing duplicate is invisible to the coordinator")
        XCTAssertEqual(core.openChannelCount, 1)
    }

    func testCoreReplacesAStaleChannelFromTheSameDialer() throws {
        let (core, events) = makeCore(high)
        let old = FakeChannel()
        core.inboundAccepted(old, now: 0)
        core.received(try frame(SyncEnvelope(sender: low, payload: .hello(hello))), on: old, now: 0)
        XCTAssertEqual(events(), [.connected(low), .received(SyncEnvelope(sender: low, payload: .hello(hello)))])

        let fresh = FakeChannel()
        core.inboundAccepted(fresh, now: 5)
        core.received(try frame(SyncEnvelope(sender: low, payload: .hello(hello))), on: fresh, now: 5)
        XCTAssertTrue(old.isClosed)
        XCTAssertEqual(events(), [.disconnected(low), .connected(low), .received(SyncEnvelope(sender: low, payload: .hello(hello)))])

        core.send(SyncEnvelope(sender: high, payload: .goodbye), to: low, now: 0)
        XCTAssertEqual(fresh.written.count, 1)
        XCTAssertEqual(old.written.count, 0)
    }

    func testCoreDropsChannelsThatLieAboutTheirSender() throws {
        let (core, events) = makeCore(low)
        core.peerAdvertised(SyncAdvertisement(deviceID: high, name: "High", appVersion: "1"), now: 0)
        _ = core.dueDials(now: 0)
        let channel = FakeChannel()
        core.outboundStarted(channel, to: high, now: 0)
        core.outboundReady(channel, now: 0)
        _ = events()

        core.received(try frame(SyncEnvelope(sender: other, payload: .goodbye)), on: channel, now: 2)
        XCTAssertTrue(channel.isClosed)
        XCTAssertEqual(events(), [.disconnected(high)])
        XCTAssertEqual(core.nextDialTime, 3, "retried after the first backoff step")

        // An accepted connection claiming to be this Mac is refused too.
        let loop = FakeChannel()
        core.inboundAccepted(loop, now: 2)
        core.received(try frame(SyncEnvelope(sender: low, payload: .goodbye)), on: loop, now: 2)
        XCTAssertTrue(loop.isClosed)
    }

    /// One dial from `core` (the lower Mac) to `high` that comes up at
    /// `start` and closes at `end`. Returns when `high` is dialed next.
    private func dialCycle(_ core: SyncLinkCore, _ events: () -> [SyncTransportEvent],
                           at start: TimeInterval, closeAt end: TimeInterval,
                           authenticate: Bool = false) -> TimeInterval? {
        XCTAssertEqual(core.dueDials(now: start), [high])
        let channel = FakeChannel()
        core.outboundStarted(channel, to: high, now: start)
        core.outboundReady(channel, now: start)
        if authenticate { core.markAuthenticated(high) }
        core.channelClosed(channel, now: end)
        XCTAssertEqual(events(), [.connected(high), .disconnected(high)])
        return core.nextDialTime
    }

    func testCoreBacksOffAPeerThatAcceptsAndClosesAtOnce() throws {
        // The higher Mac refuses each connection right after accepting it
        // (not the local network, too many pending, a duplicate it keeps).
        let (core, events) = makeCore(low)
        core.peerAdvertised(SyncAdvertisement(deviceID: high, name: "High", appVersion: "1"), now: 0)
        _ = events()
        var now: TimeInterval = 0
        var delays: [TimeInterval] = []
        for _ in 0..<5 {
            let next = try XCTUnwrap(dialCycle(core, events, at: now, closeAt: now))
            XCTAssertEqual(core.dueDials(now: next - 0.1), [], "not redialed early")
            delays.append(next - now)
            now = next
        }
        XCTAssertEqual(delays, [1, 2, 5, 15, 15])
    }

    func testCoreStartsTheBackoffOverOnceAChannelWorked() {
        let (core, events) = makeCore(low)
        core.peerAdvertised(SyncAdvertisement(deviceID: high, name: "High", appVersion: "1"), now: 0)
        _ = events()
        XCTAssertEqual(dialCycle(core, events, at: 0, closeAt: 0), 1)
        XCTAssertEqual(dialCycle(core, events, at: 1, closeAt: 1), 3)
        XCTAssertEqual(dialCycle(core, events, at: 3, closeAt: 3), 8, "three quick refusals")
        XCTAssertEqual(dialCycle(core, events, at: 8, closeAt: 8.5, authenticate: true), 9.5,
                       "authenticated, then lost: it worked")
        XCTAssertEqual(dialCycle(core, events, at: 9.5, closeAt: 9.5 + SyncLinkCore.provenUptime), 20.5,
                       "up a while without authenticating (an unpaired Mac): it worked")
        XCTAssertEqual(dialCycle(core, events, at: 20.5, closeAt: 20.5 + SyncLinkCore.provenUptime - 1), 31.5,
                       "closed just short of that: a failure")
    }

    func testCoreKeepsAnAuthenticatedChannelOverASpoofedHello() throws {
        let (core, events) = makeCore(high)
        let real = FakeChannel()
        core.inboundAccepted(real, now: 0)
        core.received(try frame(SyncEnvelope(sender: low, payload: .hello(hello))), on: real, now: 0)
        _ = events()
        core.markAuthenticated(low)

        // Anyone can open a connection and say hello as `low`.
        let spoof = FakeChannel()
        core.inboundAccepted(spoof, now: 1)
        core.received(try frame(SyncEnvelope(sender: low, payload: .hello(hello))), on: spoof, now: 1)
        XCTAssertTrue(spoof.isClosed)
        XCTAssertFalse(real.isClosed)
        XCTAssertEqual(events(), [], "the coordinator never sees it")
        core.send(SyncEnvelope(sender: high, payload: .goodbye), to: low, now: 0)
        XCTAssertEqual(real.written.count, 1, "traffic stays on the authenticated channel")

        // Once the real channel is gone, a reconnect goes through as before.
        core.channelClosed(real, now: 2)
        let reconnect = FakeChannel()
        core.inboundAccepted(reconnect, now: 3)
        core.received(try frame(SyncEnvelope(sender: low, payload: .hello(hello))), on: reconnect, now: 3)
        XCTAssertEqual(events(), [.disconnected(low), .connected(low), .received(SyncEnvelope(sender: low, payload: .hello(hello)))])
    }

    func testBrowseResultsMustBeNamedAfterTheirDeviceID() {
        func candidate(_ name: String?, id: DeviceID, endpoint: String) -> SyncBrowseCandidate<String> {
            SyncBrowseCandidate(instanceName: name, txt: ["v": "1", "id": id.rawValue, "name": "Mac", "app": "1"],
                                endpoint: endpoint)
        }
        let selected = BonjourSyncTransport.select([
            candidate(high.rawValue.uppercased(), id: high, endpoint: "wifi"),
            candidate(other.rawValue, id: high, endpoint: "impostor"),  // claims high's ID under its own name
            candidate(nil, id: other, endpoint: "unnamed"),
            candidate(low.rawValue, id: low, endpoint: "self"),
        ], localID: low, current: [:])
        XCTAssertEqual(selected.mapValues(\.1), [high: "wifi"])

        // Same Mac on two interfaces: the endpoint already in use wins.
        let twice = [candidate(high.rawValue, id: high, endpoint: "ethernet"),
                     candidate(high.rawValue, id: high, endpoint: "wifi")]
        XCTAssertEqual(BonjourSyncTransport.select(twice, localID: low, current: [high: "wifi"])[high]?.1, "wifi")
        XCTAssertEqual(BonjourSyncTransport.select(twice.reversed(), localID: low, current: [high: "ethernet"])[high]?.1,
                       "ethernet")
    }

    func testPreferredPeersAlwaysFitInTheAdvertisedTable() {
        let (core, _) = makeCore(low)
        func ad(_ id: DeviceID) -> SyncAdvertisement { SyncAdvertisement(deviceID: id, name: "Mac", appVersion: "1") }
        for n in 0..<SyncLinkCore.maxAdvertisedPeers {
            core.peerAdvertised(ad(DeviceID(String(format: "00000000-0000-0000-0001-%012x", n))!), now: 0)
        }
        core.peerAdvertised(ad(other), now: 0)
        XCTAssertNil(core.advertisedPeers[other], "full")

        core.preferredPeers = [high]
        core.peerAdvertised(ad(high), now: 0)
        XCTAssertNotNil(core.advertisedPeers[high], "a paired Mac makes room")
        XCTAssertEqual(core.advertisedPeers.count, SyncLinkCore.maxAdvertisedPeers)
    }

    func testOnlyLocalNetworkPeersAreAccepted() {
        func v4(_ s: String) -> NWEndpoint { .hostPort(host: .ipv4(IPv4Address(s)!), port: 5000) }
        func v6(_ s: String) -> NWEndpoint { .hostPort(host: .ipv6(IPv6Address(s)!), port: 5000) }
        for local in [v4("10.1.2.3"), v4("172.16.0.1"), v4("172.31.255.254"), v4("192.168.1.20"),
                      v4("169.254.7.7"), v6("fe80::1"), v6("febf::1"), v6("fd12:3456::1"), v6("fc00::1"),
                      v6("::ffff:192.168.0.5")] {
            XCTAssertTrue(BonjourSyncTransport.isLocalNetwork(local), "\(local)")
        }
        for remote in [v4("8.8.8.8"), v4("172.32.0.1"), v4("172.15.0.1"), v4("100.64.0.1"), v4("127.0.0.1"),
                       v4("192.169.0.1"), v6("2001:db8::1"), v6("fec0::1"), v6("::1"), v6("::ffff:8.8.8.8"),
                       .hostPort(host: .name("example.com", nil), port: 5000),
                       .service(name: "x", type: "_glance-sync._tcp", domain: "local.", interface: nil)] {
            XCTAssertFalse(BonjourSyncTransport.isLocalNetwork(remote), "\(remote)")
        }
    }

    func testAddressesOnThisMacsSubnetsAreAccepted() {
        func v4(_ s: String) -> NWEndpoint { .hostPort(host: .ipv4(IPv4Address(s)!), port: 5000) }
        func v6(_ s: String) -> NWEndpoint { .hostPort(host: .ipv6(IPv6Address(s)!), port: 5000) }
        func bytes6(_ s: String) -> [UInt8] { Array(IPv6Address(s)!.rawValue) }
        // A home network with public IPv6 (/64) and a public IPv4 LAN (/24).
        let subnets = [
            LocalSubnet(address: bytes6("2600:1700:e60:33b0:c5d:573f:9629:530b"),
                        mask: bytes6("ffff:ffff:ffff:ffff::")),
            LocalSubnet(address: [203, 0, 113, 7], mask: [255, 255, 255, 0]),
        ]
        for local in [v6("2600:1700:e60:33b0:1a:f4b4:7e82:24ee"), v6("2600:1700:e60:33b0::49"),
                      v4("203.0.113.200"), v6("::ffff:203.0.113.9"), v4("192.168.1.66"), v6("fe80::1")] {
            XCTAssertTrue(BonjourSyncTransport.isLocalNetwork(local, onLink: subnets), "\(local)")
        }
        for remote in [v6("2600:1700:e60:33b1::1"), v6("2001:db8::1"), v4("203.0.114.1"), v4("8.8.8.8"),
                       v6("::1"), v4("127.0.0.1")] {
            XCTAssertFalse(BonjourSyncTransport.isLocalNetwork(remote, onLink: subnets), "\(remote)")
        }
        // Without this Mac's subnets, public IPv6 stays refused.
        XCTAssertFalse(BonjourSyncTransport.isLocalNetwork(v6("2600:1700:e60:33b0::49")))
    }

    func testLocalSubnetMatching() {
        let lan = LocalSubnet(address: [192, 168, 1, 67], mask: [255, 255, 255, 0])
        XCTAssertTrue(lan.contains([192, 168, 1, 66]))
        XCTAssertFalse(lan.contains([192, 168, 2, 66]))
        XCTAssertFalse(lan.contains(Array(repeating: 0, count: 16)), "IPv4 subnet, IPv6 address")
        let empty = LocalSubnet(address: [192, 168, 1, 67], mask: [0, 0, 0, 0])
        XCTAssertFalse(empty.contains([8, 8, 8, 8]), "an empty mask matches nothing")
    }

    func testThisMacsSubnetsSkipLoopbackAndTunnels() {
        for subnet in BonjourSyncTransport.localSubnets() {
            XCTAssertTrue(subnet.address.count == 4 || subnet.address.count == 16)
            XCTAssertEqual(subnet.mask.count, subnet.address.count)
            XCTAssertFalse(subnet.contains([127, 0, 0, 1]), "loopback")
            XCTAssertFalse(subnet.contains(Array(IPv6Address("::1")!.rawValue)), "loopback")
        }
    }

    func testCoreRequiresHelloAsTheFirstInboundFrame() throws {
        let (core, events) = makeCore(high)
        let channel = FakeChannel()
        core.inboundAccepted(channel, now: 0)
        core.received(try frame(SyncEnvelope(sender: low, payload: .goodbye)), on: channel, now: 0)
        XCTAssertTrue(channel.isClosed)
        XCTAssertEqual(events(), [], "never identified, so never connected")
        XCTAssertEqual(core.openChannelCount, 0)
    }

    func testCoreDropsOversizedAndGarbageFrames() throws {
        let (core, _) = makeCore(high)
        let oversized = FakeChannel()
        core.inboundAccepted(oversized, now: 0)
        core.received(Data([0xFF, 0xFF, 0xFF, 0xFF]), on: oversized, now: 0)
        XCTAssertTrue(oversized.isClosed)

        let garbage = FakeChannel()
        core.inboundAccepted(garbage, now: 0)
        core.received(try SyncFrameCodec.frame(Data("{not json".utf8)), on: garbage, now: 0)
        XCTAssertTrue(garbage.isClosed)
        XCTAssertEqual(core.openChannelCount, 0)
    }

    func testCoreLimitsAndExpiresAnonymousConnections() {
        let (core, _) = makeCore(high)
        let channels = (0...SyncLinkCore.maxPendingInbound).map { _ in FakeChannel() }
        for channel in channels { core.inboundAccepted(channel, now: 0) }
        XCTAssertTrue(channels.last!.isClosed, "over the pending cap")
        XCTAssertEqual(core.openChannelCount, SyncLinkCore.maxPendingInbound)

        core.sweep(now: SyncLinkCore.identifyTimeout - 1)
        XCTAssertEqual(core.openChannelCount, SyncLinkCore.maxPendingInbound)
        core.sweep(now: SyncLinkCore.identifyTimeout)
        XCTAssertEqual(core.openChannelCount, 0)
        XCTAssertTrue(channels.allSatisfy(\.isClosed))
    }
}
