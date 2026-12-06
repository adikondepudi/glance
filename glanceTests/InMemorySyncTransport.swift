import Foundation
@testable import glance

/// A fake local network for sync tests. Advertisements, dials, bytes and
/// transport events are all queued, and nothing happens until the test calls
/// `pump()`. Time moves only through `advance(by:)`. No sockets, no sleeps.
///
/// Each endpoint runs the production `SyncLinkCore`, so the dial rule,
/// duplicate-channel resolution, framing and reconnect backoff exercised here
/// are the same code `BonjourSyncTransport` ships.
final class InMemorySyncNetwork {
    private(set) var now: TimeInterval = 0
    /// Every dial attempt, in order.
    private(set) var dials: [(from: DeviceID, to: DeviceID, at: TimeInterval)] = []
    /// When set, every write is delivered in pieces of at most this many bytes.
    var chunkSize: Int?

    fileprivate var endpoints: [DeviceID: InMemorySyncTransport] = [:]
    private var pending: [() -> Void] = []
    private var downLinks: Set<Set<DeviceID>> = []
    private var blackholes: Set<[DeviceID]> = []
    private var pipes: [InMemoryChannel] = []

    func makeTransport() -> InMemorySyncTransport {
        InMemorySyncTransport(network: self)
    }

    /// Runs queued work, then any dials that have come due, until nothing is
    /// left to do.
    func pump() {
        var steps = 0
        while true {
            if pending.isEmpty {
                for id in endpoints.keys.sorted() { endpoints[id]?.dialDuePeers() }
            }
            guard !pending.isEmpty else { return }
            pending.removeFirst()()
            steps += 1
            precondition(steps < 100_000, "in-memory sync network never settled")
        }
    }

    func advance(by seconds: TimeInterval) {
        now += seconds
    }

    /// A broken link: open channels between `a` and `b` close on both ends and
    /// new dials fail, but both stay advertised.
    func setLinkDown(_ a: DeviceID, _ b: DeviceID, _ down: Bool) {
        if down {
            downLinks.insert([a, b])
            for pipe in pipes where pipe.connects(a, b) { pipe.sever() }
        } else {
            downLinks.remove([a, b])
        }
    }

    /// Silently drops everything `from` writes to `to`, like a connection
    /// that died without either end noticing.
    func setBlackhole(from: DeviceID, to: DeviceID, _ on: Bool) {
        if on { blackholes.insert([from, to]) } else { blackholes.remove([from, to]) }
    }

    // MARK: Plumbing for endpoints and channels

    fileprivate func enqueue(_ work: @escaping () -> Void) {
        pending.append(work)
    }

    fileprivate func isLinkUp(_ a: DeviceID, _ b: DeviceID) -> Bool {
        !downLinks.contains([a, b])
    }

    fileprivate func isBlackholed(from: DeviceID, to: DeviceID) -> Bool {
        blackholes.contains([from, to])
    }

    fileprivate func pieces(of data: Data) -> [Data] {
        guard let size = chunkSize, size > 0 else { return [data] }
        return stride(from: 0, to: data.count, by: size).map {
            data.subdata(in: $0..<min($0 + size, data.count))
        }
    }

    fileprivate func register(_ endpoint: InMemorySyncTransport) {
        endpoints[endpoint.id] = endpoint
        for other in endpoints.values where other !== endpoint {
            let (ad, otherAd) = (endpoint.advertisement!, other.advertisement!)
            enqueue { other.core.peerAdvertised(ad, now: self.now) }
            enqueue { endpoint.core.peerAdvertised(otherAd, now: self.now) }
        }
    }

    fileprivate func readvertise(_ endpoint: InMemorySyncTransport) {
        let ad = endpoint.advertisement!
        for other in endpoints.values where other !== endpoint {
            enqueue { other.core.peerAdvertised(ad, now: self.now) }
        }
    }

    /// `endpoint` finds every other Mac again, as after a transport restart.
    fileprivate func rediscover(for endpoint: InMemorySyncTransport) {
        for id in endpoints.keys.sorted() {
            guard let other = endpoints[id], other !== endpoint, let ad = other.advertisement else { continue }
            enqueue { endpoint.core.peerAdvertised(ad, now: self.now) }
        }
    }

    fileprivate func unregister(_ id: DeviceID) {
        endpoints[id] = nil
        for other in endpoints.values {
            enqueue { other.core.peerWithdrawn(id) }
        }
    }

    fileprivate func dial(from dialer: InMemorySyncTransport, to peer: DeviceID) {
        dials.append((dialer.id, peer, now))
        let local = InMemoryChannel(owner: dialer)
        dialer.core.outboundStarted(local, to: peer, now: now)
        enqueue {
            guard !local.isClosed, let target = self.endpoints[peer], self.isLinkUp(dialer.id, peer) else {
                local.isClosed = true
                dialer.core.channelClosed(local, now: self.now)
                return
            }
            let remote = InMemoryChannel(owner: target)
            local.remote = remote
            remote.remote = local
            self.pipes.append(local)
            target.core.inboundAccepted(remote, now: self.now)
            dialer.core.outboundReady(local, now: self.now)
        }
    }

    fileprivate func forget(_ channel: InMemoryChannel) {
        pipes.removeAll { $0 === channel || $0 === channel.remote }
    }
}

/// One end of an in-memory pipe.
final class InMemoryChannel: SyncChannel {
    let owner: InMemorySyncTransport
    var remote: InMemoryChannel?
    var isClosed = false

    init(owner: InMemorySyncTransport) {
        self.owner = owner
    }

    func connects(_ a: DeviceID, _ b: DeviceID) -> Bool {
        guard let remote else { return false }
        return Set([owner.id, remote.owner.id]) == Set([a, b])
    }

    func write(_ data: Data) {
        guard !isClosed, let remote, !remote.isClosed else { return }
        let network = owner.network
        guard !network.isBlackholed(from: owner.id, to: remote.owner.id) else { return }
        for piece in network.pieces(of: data) {
            network.enqueue {
                guard !remote.isClosed else { return }
                remote.owner.core.received(piece, on: remote, now: network.now)
            }
        }
    }

    /// Closed by this end: the other end hears about it after anything
    /// already written.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        owner.network.forget(self)
        guard let remote else { return }
        let network = owner.network
        network.enqueue {
            guard !remote.isClosed else { return }
            remote.isClosed = true
            remote.owner.core.channelClosed(remote, now: network.now)
        }
    }

    /// The link broke underneath: both ends find out.
    func sever() {
        let network = owner.network
        for end in [self, remote].compactMap({ $0 }) where !end.isClosed {
            end.isClosed = true
            network.enqueue { end.owner.core.channelClosed(end, now: network.now) }
        }
        network.forget(self)
    }
}

final class InMemorySyncTransport: SyncTransport {
    let network: InMemorySyncNetwork
    let core = SyncLinkCore()
    var onEvent: (@MainActor (SyncTransportEvent) -> Void)?
    private(set) var advertisement: SyncAdvertisement?
    /// Everything the coordinator asked to send, delivered or not.
    private(set) var sent: [(envelope: SyncEnvelope, to: DeviceID)] = []

    /// This endpoint's DeviceID; kept after `stop()`.
    private(set) var id: DeviceID!

    fileprivate init(network: InMemorySyncNetwork) {
        self.network = network
        core.emit = { [unowned self] event in
            self.network.enqueue {
                MainActor.assumeIsolated { self.onEvent?(event) }
            }
        }
    }

    func start(advertising advertisement: SyncAdvertisement) {
        self.advertisement = advertisement
        id = advertisement.deviceID
        core.start(advertising: advertisement)
        network.register(self)
    }

    func updateAdvertisement(_ advertisement: SyncAdvertisement) {
        guard self.advertisement != nil else { return }
        self.advertisement = advertisement
        core.updateAdvertisement(advertisement)
        network.readvertise(self)
    }

    func stop() {
        guard let advertisement else { return }
        core.stop()
        network.unregister(advertisement.deviceID)
        self.advertisement = nil
    }

    func send(_ envelope: SyncEnvelope, to peer: DeviceID) {
        sent.append((envelope, peer))
        core.send(envelope, to: peer, now: network.now)
    }

    func disconnect(_ peer: DeviceID) {
        core.disconnect(peer, now: network.now)
    }

    func markAuthenticated(_ peer: DeviceID) {
        core.markAuthenticated(peer)
    }

    func setPreferredPeers(_ peers: Set<DeviceID>) {
        core.preferredPeers = peers
    }

    /// Rebuilds this endpoint the way `BonjourSyncTransport` does after a
    /// wake or a network change: the core reports every peer gone and closes
    /// its channels, then the other Macs are discovered and dialed again.
    func restart() {
        guard advertisement != nil else { return }
        core.restart()
        network.rediscover(for: self)
    }

    /// Reports a network status the way the Bonjour browser does.
    func reportNetworkStatus(_ status: SyncNetworkStatus) {
        network.enqueue {
            MainActor.assumeIsolated { self.onEvent?(.networkStatus(status)) }
        }
    }

    /// Dials `peer` regardless of the dial rule, to provoke a duplicate.
    func forceDial(_ peer: DeviceID) {
        network.dial(from: self, to: peer)
    }

    fileprivate func dialDuePeers() {
        for peer in core.dueDials(now: network.now) {
            network.dial(from: self, to: peer)
        }
    }
}
