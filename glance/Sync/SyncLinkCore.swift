import Foundation

// Connection management shared by every SyncTransport. The Bonjour transport
// wraps it around NWListener/NWBrowser/NWConnection; the test transport wraps
// it around in-memory pipes. Keeping the dial rule, duplicate resolution,
// framing and reconnect backoff here means tests exercise the same code the
// app ships.

// MARK: - Dial rule

enum SyncDialRule {
    /// When two Macs see each other, only the one with the lower DeviceID
    /// dials; the higher one accepts. No duplicate-connection race to negotiate.
    static func shouldDial(local: DeviceID, remote: DeviceID) -> Bool {
        local < remote
    }

    /// Two channels to the same peer (a duplicate slipped through, or a
    /// reconnect raced a dead channel). Keep the one dialed by the lower
    /// DeviceID; if the same side dialed both, keep the newer, since the older
    /// one is presumed dead. Both Macs reach the same answer.
    static func keepsNewChannel(local: DeviceID, remote: DeviceID,
                                existingDialedByLocal: Bool, newDialedByLocal: Bool) -> Bool {
        if existingDialedByLocal == newDialedByLocal { return true }
        return newDialedByLocal == shouldDial(local: local, remote: remote)
    }
}

// MARK: - Dial planner

/// Who to dial and when. Only tracks peers this Mac dials under the dial rule.
/// Times are local monotonic seconds supplied by the caller, never wall clock.
struct SyncDialPlanner {
    /// Delays before retrying after the 1st, 2nd, 3rd, and every later failure.
    static let backoff: [TimeInterval] = [1, 2, 5, 15]

    static func retryDelay(afterFailures failures: Int) -> TimeInterval {
        backoff[min(max(failures, 1), backoff.count) - 1]
    }

    enum State: Equatable {
        case waiting(until: TimeInterval)
        case dialing
        case connected
    }

    struct Entry: Equatable {
        var state: State
        var failures = 0
        var isAdvertised = true
    }

    let localID: DeviceID
    private(set) var entries: [DeviceID: Entry] = [:]

    init(localID: DeviceID) {
        self.localID = localID
    }

    /// A newly advertised peer is dialed right away. Repeat sightings keep the
    /// current schedule, so browse churn never resets the backoff.
    mutating func advertised(_ peer: DeviceID, now: TimeInterval) {
        if entries[peer] != nil {
            entries[peer]?.isAdvertised = true
            return
        }
        guard SyncDialRule.shouldDial(local: localID, remote: peer) else { return }
        entries[peer] = Entry(state: .waiting(until: now))
    }

    /// No more retries for a peer that's gone; a live channel keeps running.
    mutating func withdrawn(_ peer: DeviceID) {
        guard let entry = entries[peer] else { return }
        if case .waiting = entry.state {
            entries[peer] = nil
        } else {
            entries[peer]?.isAdvertised = false
        }
    }

    /// The channel to `peer` is up. That alone doesn't reset the backoff: a
    /// Mac that accepts a connection and closes it at once (it refused it)
    /// would otherwise be redialed every second. `proven` resets it.
    mutating func connected(_ peer: DeviceID) {
        guard entries[peer] != nil else { return }
        entries[peer]?.state = .connected
    }

    /// The channel to `peer` worked (see `SyncLinkCore.provenUptime`): its
    /// failure starts the backoff over.
    mutating func proven(_ peer: DeviceID) {
        entries[peer]?.failures = 0
    }

    /// A dial attempt or a live channel failed: retry with backoff while the
    /// peer is still advertised.
    mutating func failed(_ peer: DeviceID, now: TimeInterval) {
        guard var entry = entries[peer] else { return }
        guard entry.isAdvertised else {
            entries[peer] = nil
            return
        }
        entry.failures += 1
        entry.state = .waiting(until: now + Self.retryDelay(afterFailures: entry.failures))
        entries[peer] = entry
    }

    /// Peers whose next attempt is due, now marked as dialing.
    mutating func dueDials(now: TimeInterval) -> [DeviceID] {
        let due = entries.compactMap { peer, entry -> DeviceID? in
            if case .waiting(let until) = entry.state, until <= now { return peer }
            return nil
        }.sorted()
        for peer in due { entries[peer]?.state = .dialing }
        return due
    }

    var nextAttemptTime: TimeInterval? {
        entries.values.compactMap { entry -> TimeInterval? in
            if case .waiting(let until) = entry.state { return until }
            return nil
        }.min()
    }
}

// MARK: - Link core

/// Tracks discovered peers and open channels for one transport, turning raw
/// channel activity into `SyncTransportEvent`s. Not thread-safe: the owning
/// transport serializes every call (the Bonjour transport on its private
/// queue, tests on the main thread).
final class SyncLinkCore {
    /// Accepted connections that haven't said who they are yet.
    static let maxPendingInbound = 8
    /// An accepted connection must send its first frame within this long.
    static let identifyTimeout: TimeInterval = 10
    /// Cap on advertised peers tracked, so a noisy network can't grow this
    /// without bound.
    static let maxAdvertisedPeers = 32
    /// A channel that closes after being authenticated, or after staying up
    /// at least this long, worked: the redial starts the backoff over. One
    /// that closes sooner counts as a failed dial, so a Mac that keeps
    /// accepting and then refusing a connection is retried on the backoff
    /// schedule (a cleartext hello can arrive before the refusal, so a
    /// frame received isn't proof).
    static let provenUptime: TimeInterval = 10

    /// Called synchronously from inside the method that caused the event.
    var emit: ((SyncTransportEvent) -> Void)?

    private(set) var advertisement: SyncAdvertisement?
    var localID: DeviceID? { advertisement?.deviceID }
    var isRunning: Bool { advertisement != nil }
    private(set) var planner: SyncDialPlanner?
    private(set) var advertisedPeers: [DeviceID: SyncAdvertisement] = [:]
    /// Always admitted to `advertisedPeers`, evicting another if it's full.
    /// Survives `stop()`.
    var preferredPeers: Set<DeviceID> = []
    private var links: [ObjectIdentifier: Link] = [:]
    private var activeByPeer: [DeviceID: ObjectIdentifier] = [:]
    /// Pairings in progress, by peer, as seen from the cleartext pairing
    /// messages going by (`isPairing`).
    private var pairings: [DeviceID: PairingTrace] = [:]

    /// A pairing nobody has sent anything for in this long is over: the
    /// coordinator gives up on one after 60 seconds.
    static let pairingIdleTimeout: TimeInterval = 70

    private struct PairingTrace {
        var lastActivity: TimeInterval
        var sentConfirm = false
        var receivedConfirm = false
    }

    private final class Link {
        let channel: SyncChannel
        let dialedByLocal: Bool
        let openedAt: TimeInterval
        /// Known up front when dialing; learned from the first frame when accepting.
        var peer: DeviceID?
        /// Ready and identified: this is the channel envelopes go out on.
        var isActive = false
        /// When it became active.
        var activeSince: TimeInterval?
        /// The coordinator proved the peer on this channel (`markAuthenticated`).
        var isAuthenticated = false
        var decoder = SyncFrameDecoder()

        init(channel: SyncChannel, dialedByLocal: Bool, peer: DeviceID?, openedAt: TimeInterval) {
            self.channel = channel
            self.dialedByLocal = dialedByLocal
            self.peer = peer
            self.openedAt = openedAt
        }
    }

    var connectedPeers: Set<DeviceID> { Set(activeByPeer.keys) }
    var openChannelCount: Int { links.count }

    func isOpen(_ channel: SyncChannel) -> Bool {
        links[ObjectIdentifier(channel)] != nil
    }

    // MARK: Lifecycle

    func start(advertising advertisement: SyncAdvertisement) {
        stop()
        self.advertisement = advertisement
        planner = SyncDialPlanner(localID: advertisement.deviceID)
    }

    func updateAdvertisement(_ advertisement: SyncAdvertisement) {
        guard self.advertisement?.deviceID == advertisement.deviceID else { return }
        self.advertisement = advertisement
    }

    /// Closes every channel and forgets everything, without emitting events.
    func stop() {
        let open = links.values
        links.removeAll()
        activeByPeer.removeAll()
        advertisedPeers.removeAll()
        pairings.removeAll()
        planner = nil
        advertisement = nil
        for link in open { link.channel.close() }
    }

    /// Starts over with the same advertisement, for a transport rebuilding
    /// itself after a wake or a network change: closes every channel and
    /// forgets every peer like `stop()`, but first reports each connected peer
    /// `disconnected` and each advertised one `peerLost`, so the coordinator
    /// isn't left with peers that no longer exist. Dial backoff starts fresh.
    func restart() {
        guard let advertisement else { return }
        let connected = connectedPeers.sorted()
        let advertised = advertisedPeers.keys.sorted()
        start(advertising: advertisement)
        for peer in connected { emit?(.disconnected(peer)) }
        for peer in advertised { emit?(.peerLost(peer)) }
    }

    // MARK: Discovery

    func peerAdvertised(_ peer: SyncAdvertisement, now: TimeInterval) {
        guard let localID, peer.deviceID != localID else { return }
        let previous = advertisedPeers[peer.deviceID]
        guard previous != nil || advertisedPeers.count < Self.maxAdvertisedPeers
                || (preferredPeers.contains(peer.deviceID) && evictAdvertisedPeer()) else { return }
        advertisedPeers[peer.deviceID] = peer
        planner?.advertised(peer.deviceID, now: now)
        if previous != peer { emit?(.peerDiscovered(peer)) }
    }

    /// Makes room for a preferred peer: forgets a non-preferred one, if
    /// possible one with no open channel (an open one stays open; it just
    /// isn't redialed). Returns false if every peer is preferred.
    private func evictAdvertisedPeer() -> Bool {
        let candidates = advertisedPeers.keys.filter { !preferredPeers.contains($0) }
        guard let victim = candidates.filter({ activeByPeer[$0] == nil }).min() ?? candidates.min() else {
            return false
        }
        peerWithdrawn(victim)
        return true
    }

    func peerWithdrawn(_ peer: DeviceID) {
        guard advertisedPeers.removeValue(forKey: peer) != nil else { return }
        planner?.withdrawn(peer)
        emit?(.peerLost(peer))
    }

    // MARK: Dialing

    /// Peers to dial now. For each, the transport opens a channel and calls
    /// `outboundStarted` (or `dialFailed` if it can't even try).
    func dueDials(now: TimeInterval) -> [DeviceID] {
        planner?.dueDials(now: now) ?? []
    }

    var nextDialTime: TimeInterval? { planner?.nextAttemptTime }

    func dialFailed(_ peer: DeviceID, now: TimeInterval) {
        planner?.failed(peer, now: now)
    }

    func outboundStarted(_ channel: SyncChannel, to peer: DeviceID, now: TimeInterval) {
        guard isRunning else {
            channel.close()
            return
        }
        links[ObjectIdentifier(channel)] = Link(channel: channel, dialedByLocal: true, peer: peer, openedAt: now)
    }

    func outboundReady(_ channel: SyncChannel, now: TimeInterval) {
        guard let link = links[ObjectIdentifier(channel)], link.dialedByLocal, !link.isActive,
              let peer = link.peer else { return }
        promote(link, as: peer, now: now)
    }

    // MARK: Accepting

    func inboundAccepted(_ channel: SyncChannel, now: TimeInterval) {
        let pending = links.values.filter { !$0.dialedByLocal && $0.peer == nil }.count
        guard isRunning, pending < Self.maxPendingInbound else {
            channel.close()
            return
        }
        links[ObjectIdentifier(channel)] = Link(channel: channel, dialedByLocal: false, peer: nil, openedAt: now)
    }

    /// Closes accepted connections that never identified themselves.
    func sweep(now: TimeInterval) {
        for link in links.values where link.peer == nil && now - link.openedAt >= Self.identifyTimeout {
            drop(link, now: now)
        }
    }

    // MARK: Traffic

    func received(_ data: Data, on channel: SyncChannel, now: TimeInterval) {
        let key = ObjectIdentifier(channel)
        guard let link = links[key] else { return }
        let frames: [Data]
        do {
            frames = try link.decoder.append(data)
        } catch {
            drop(link, now: now)
            return
        }
        for frame in frames {
            // An earlier frame in this batch may have closed the channel.
            guard links[key] === link else { return }
            guard let envelope = try? SyncFrameCodec.decodeEnvelope(frame) else {
                drop(link, now: now)
                return
            }
            if link.isActive {
                guard envelope.sender == link.peer else {
                    drop(link, now: now)
                    return
                }
            } else if link.dialedByLocal {
                // Nothing should arrive before the dial completes.
                drop(link, now: now)
                return
            } else {
                // The first frame on an accepted connection must be the
                // sender's hello, which names it. The name is only a claim:
                // a paired Mac proves it with the sealed hello that follows,
                // and until then the coordinator shares nothing beyond hello
                // and pairing (see the wire format in SyncModels.swift).
                guard envelope.sender != localID, case .hello = envelope.payload else {
                    drop(link, now: now)
                    return
                }
                guard promote(link, as: envelope.sender, now: now) else { return }
            }
            notePairing(envelope.payload, with: envelope.sender, sent: false, now: now)
            emit?(.received(envelope))
        }
    }

    func send(_ envelope: SyncEnvelope, to peer: DeviceID, now: TimeInterval) {
        guard let key = activeByPeer[peer], let link = links[key],
              let frame = try? SyncFrameCodec.encode(envelope) else { return }
        notePairing(envelope.payload, with: peer, sent: true, now: now)
        link.channel.write(frame)
    }

    // MARK: Pairing

    /// Whether a pairing seems to be in progress with any peer, so the
    /// transport should hold off a restart that would cut it short. A
    /// pairing counts from its first message until a cancel, both
    /// confirmations, the channel closing, or `pairingIdleTimeout` of
    /// silence.
    func isPairing(now: TimeInterval) -> Bool {
        pairings.values.contains { now - $0.lastActivity < Self.pairingIdleTimeout }
    }

    private func notePairing(_ payload: SyncMessage, with peer: DeviceID, sent: Bool, now: TimeInterval) {
        guard case .pairing(let step) = payload else { return }
        if case .cancel = step {
            pairings[peer] = nil
            return
        }
        var trace = pairings[peer] ?? PairingTrace(lastActivity: now)
        trace.lastActivity = now
        if case .confirm = step {
            if sent { trace.sentConfirm = true } else { trace.receivedConfirm = true }
        }
        pairings[peer] = trace.sentConfirm && trace.receivedConfirm ? nil : trace
    }

    /// The coordinator proved `peer` on its active channel (a sealed frame
    /// opened). From then on no new channel claiming to be `peer` replaces
    /// it: anyone can send a hello with any DeviceID. A real reconnect
    /// succeeds once this channel closes or goes quiet and is dropped.
    func markAuthenticated(_ peer: DeviceID) {
        guard let key = activeByPeer[peer], let link = links[key] else { return }
        link.isAuthenticated = true
    }

    func disconnect(_ peer: DeviceID, now: TimeInterval) {
        guard let key = activeByPeer[peer], let link = links[key] else { return }
        drop(link, now: now)
    }

    /// The transport noticed a channel ended (failed, cancelled, EOF).
    func channelClosed(_ channel: SyncChannel, now: TimeInterval) {
        guard let link = links.removeValue(forKey: ObjectIdentifier(channel)) else { return }
        didClose(link, now: now)
    }

    // MARK: Internals

    /// Makes `link` the active channel to `peer`, applying the duplicate rule
    /// against any channel already active. Returns false if `link` lost and
    /// was closed.
    @discardableResult
    private func promote(_ link: Link, as peer: DeviceID, now: TimeInterval) -> Bool {
        guard let localID else { return false }
        if let existingKey = activeByPeer[peer], let existing = links[existingKey], existing !== link {
            let keepNew = !existing.isAuthenticated
                && SyncDialRule.keepsNewChannel(local: localID, remote: peer,
                                                existingDialedByLocal: existing.dialedByLocal,
                                                newDialedByLocal: link.dialedByLocal)
            guard keepNew else {
                discard(link)
                planner?.connected(peer)
                return false
            }
            // The coordinator re-handshakes on the replacement channel.
            discard(existing)
            activeByPeer[peer] = nil
            pairings[peer] = nil
            emit?(.disconnected(peer))
        }
        link.peer = peer
        link.isActive = true
        link.activeSince = now
        activeByPeer[peer] = ObjectIdentifier(link.channel)
        planner?.connected(peer)
        emit?(.connected(peer))
        return true
    }

    /// Closes a channel with no bookkeeping (its peer stays connected elsewhere).
    private func discard(_ link: Link) {
        links[ObjectIdentifier(link.channel)] = nil
        link.channel.close()
    }

    /// Closes a channel and reports the loss.
    private func drop(_ link: Link, now: TimeInterval) {
        let key = ObjectIdentifier(link.channel)
        guard links[key] === link else { return }
        links[key] = nil
        link.channel.close()
        didClose(link, now: now)
    }

    private func didClose(_ link: Link, now: TimeInterval) {
        guard let peer = link.peer else { return }
        if link.isActive {
            activeByPeer[peer] = nil
            pairings[peer] = nil
            if link.isAuthenticated || now - (link.activeSince ?? now) >= Self.provenUptime {
                planner?.proven(peer)
            }
            planner?.failed(peer, now: now)
            emit?(.disconnected(peer))
        } else if link.dialedByLocal {
            planner?.failed(peer, now: now)
        }
    }
}
