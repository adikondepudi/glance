import Foundation
import Network
import os.log

/// `SyncTransport` over the local network: advertises `_glance-sync._tcp`
/// with NWListener, finds other Macs with NWBrowser, and talks
/// length-prefixed JSON over plain TCP NWConnections. Peer-to-peer Wi-Fi
/// (AWDL) is off, so traffic stays on the network the Macs are joined to.
///
/// All Network.framework work happens on one private serial queue; events
/// hop to the main thread.
final class BonjourSyncTransport: SyncTransport, @unchecked Sendable {
    static let serviceType = "_glance-sync._tcp"
    private static let connectTimeoutSeconds = 5

    /// Main thread only.
    var onEvent: (@MainActor (SyncTransportEvent) -> Void)?
    /// Main thread only. Bumped by start/stop so events from a previous
    /// session that are still in flight get dropped.
    private var mainSession = 0

    // Everything below is confined to `queue`.
    private let queue = DispatchQueue(label: "com.glance.sync.transport")
    private let core = SyncLinkCore()
    private var session = 0
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var endpoints: [DeviceID: NWEndpoint] = [:]
    private var dialWakeup: DispatchWorkItem?
    private let logger = Logger(subsystem: "com.glance.app", category: "Sync")

    init() {
        core.emit = { [weak self] event in
            guard let self else { return }
            let session = self.session
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard session == self.mainSession else { return }
                    self.onEvent?(event)
                }
            }
        }
    }

    // MARK: SyncTransport

    func start(advertising advertisement: SyncAdvertisement) {
        mainSession += 1
        let session = mainSession
        queue.async { self.startOnQueue(advertisement, session: session) }
    }

    func updateAdvertisement(_ advertisement: SyncAdvertisement) {
        queue.async {
            guard self.core.isRunning else { return }
            self.core.updateAdvertisement(advertisement)
            self.listener?.service = Self.service(for: advertisement)
        }
    }

    func stop() {
        mainSession += 1
        let session = mainSession
        queue.async { self.stopOnQueue(session: session) }
    }

    func send(_ envelope: SyncEnvelope, to peer: DeviceID) {
        queue.async { self.core.send(envelope, to: peer) }
    }

    func disconnect(_ peer: DeviceID) {
        queue.async { self.core.disconnect(peer, now: Self.now) }
    }

    func markAuthenticated(_ peer: DeviceID) {
        queue.async { self.core.markAuthenticated(peer) }
    }

    func setPreferredPeers(_ peers: Set<DeviceID>) {
        queue.async { self.core.preferredPeers = peers }
    }

    // MARK: Lifecycle (queue)

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = connectTimeoutSeconds
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = false
        // The local network only: no VPN tunnels (utun is "other") or
        // cellular. `isLocalNetwork` checks each accepted peer as a backstop.
        parameters.prohibitedInterfaceTypes = [.other, .cellular]
        return parameters
    }

    private static func service(for advertisement: SyncAdvertisement) -> NWListener.Service {
        var txt = NWTXTRecord()
        for (key, value) in advertisement.txtFields { txt[key] = value }
        // The instance name is the DeviceID: unique on the network, and Bonjour
        // never has to rename it.
        return NWListener.Service(name: advertisement.deviceID.rawValue, type: serviceType,
                                  domain: nil, txtRecord: txt)
    }

    private func startOnQueue(_ advertisement: SyncAdvertisement, session: Int) {
        tearDown()
        self.session = session
        core.start(advertising: advertisement)

        do {
            let listener = try NWListener(using: Self.parameters())
            listener.service = Self.service(for: advertisement)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self, self.session == session else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, self.session == session else { return }
                if case .failed(let error) = state {
                    self.logger.error("Sync listener failed: \(error.localizedDescription, privacy: .public)")
                    self.scheduleRestart(session: session)
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            logger.error("Couldn't create sync listener: \(error.localizedDescription, privacy: .public)")
            scheduleRestart(session: session)
        }

        let browseParameters = NWParameters()
        browseParameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil),
                                using: browseParameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.session == session else { return }
            self.handleBrowseResults(results)
        }
        browser.stateUpdateHandler = { [weak self] state in
            guard let self, self.session == session else { return }
            if case .failed(let error) = state {
                self.logger.error("Sync browser failed: \(error.localizedDescription, privacy: .public)")
                self.scheduleRestart(session: session)
            }
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    private func stopOnQueue(session: Int) {
        self.session = session
        tearDown()
    }

    private func tearDown() {
        listener?.cancel()
        listener = nil
        browser?.cancel()
        browser = nil
        dialWakeup?.cancel()
        dialWakeup = nil
        endpoints.removeAll()
        core.stop()
    }

    /// A failed listener or browser rebuilds the whole stack after a pause.
    private func scheduleRestart(session: Int) {
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.session == session, let advertisement = self.core.advertisement else { return }
            self.startOnQueue(advertisement, session: session)
        }
    }

    // MARK: Discovery (queue)

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        guard let localID = core.localID else { return }
        let candidates = results.compactMap { result -> SyncBrowseCandidate<NWEndpoint>? in
            guard case .bonjour(let txt) = result.metadata else { return nil }
            var instanceName: String?
            if case .service(let name, _, _, _) = result.endpoint { instanceName = name }
            return SyncBrowseCandidate(instanceName: instanceName, txt: txt.dictionary, endpoint: result.endpoint)
        }
        let seen = Self.select(candidates, localID: localID, current: endpoints)

        for peer in endpoints.keys where seen[peer] == nil {
            endpoints[peer] = nil
            core.peerWithdrawn(peer)
        }
        for peer in seen.keys.sorted() {
            core.peerAdvertised(seen[peer]!.0, now: Self.now)
        }
        // Only Macs the core is tracking (it caps them, paired ones first)
        // keep an endpoint, so this table is bounded too.
        endpoints = seen.mapValues { $0.1 }.filter { core.advertisedPeers[$0.key] != nil }
        runDueDials()
    }

    // MARK: Connections (queue)

    private func runDueDials() {
        let now = Self.now
        for peer in core.dueDials(now: now) {
            guard let endpoint = endpoints[peer] else {
                core.dialFailed(peer, now: now)
                continue
            }
            let channel = ConnectionChannel(NWConnection(to: endpoint, using: Self.parameters()))
            core.outboundStarted(channel, to: peer, now: now)
            run(channel, outbound: true)
        }
        scheduleDialWakeup()
    }

    private func scheduleDialWakeup() {
        dialWakeup?.cancel()
        dialWakeup = nil
        guard let next = core.nextDialTime else { return }
        let work = DispatchWorkItem { [weak self] in self?.runDueDials() }
        dialWakeup = work
        queue.asyncAfter(deadline: .now() + max(0, next - Self.now), execute: work)
    }

    private func accept(_ connection: NWConnection) {
        guard Self.isLocalNetwork(connection.endpoint, onLink: Self.localSubnets()) else {
            connection.cancel()
            return
        }
        let channel = ConnectionChannel(connection)
        core.inboundAccepted(channel, now: Self.now)
        guard core.isOpen(channel) else { return }
        run(channel, outbound: false)
        queue.asyncAfter(deadline: .now() + SyncLinkCore.identifyTimeout + 0.5) { [weak self] in
            self?.core.sweep(now: Self.now)
        }
    }

    private func run(_ channel: ConnectionChannel, outbound: Bool) {
        let session = self.session
        channel.connection.stateUpdateHandler = { [weak self, weak channel] state in
            guard let self, let channel, self.session == session else { return }
            switch state {
            case .ready:
                if outbound { self.core.outboundReady(channel, now: Self.now) }
                self.receive(on: channel)
            case .waiting, .failed:
                // .waiting means "no route right now": fail fast and let the
                // backoff schedule retry instead of Network.framework.
                channel.close()
                self.connectionEnded(channel)
            case .cancelled:
                self.connectionEnded(channel)
            default:
                break
            }
        }
        channel.connection.start(queue: queue)
    }

    private func receive(on channel: ConnectionChannel) {
        channel.connection.receive(minimumIncompleteLength: 1,
                                   maximumLength: SyncFrameCodec.maxFrameLength) { [weak self, weak channel] data, _, isComplete, error in
            guard let self, let channel, self.core.isOpen(channel) else { return }
            if let data, !data.isEmpty {
                self.core.received(data, on: channel, now: Self.now)
            }
            if isComplete || error != nil {
                channel.close()
                self.connectionEnded(channel)
            } else if self.core.isOpen(channel) {
                self.receive(on: channel)
            }
        }
    }

    private func connectionEnded(_ channel: ConnectionChannel) {
        core.channelClosed(channel, now: Self.now)
        scheduleDialWakeup()
    }
}

private final class ConnectionChannel: SyncChannel {
    let connection: NWConnection

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    func write(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func close() {
        connection.cancel()
    }
}

/// One Bonjour browse result, reduced to what discovery needs.
struct SyncBrowseCandidate<Endpoint: Equatable> {
    var instanceName: String?
    var txt: [String: String]
    var endpoint: Endpoint
}

extension BonjourSyncTransport {
    /// One advertisement and endpoint per Mac. A result counts only if its
    /// TXT `id` is its Bonjour instance name (every Mac publishes under its
    /// DeviceID), so one service can't claim another Mac's ID. When a Mac
    /// shows up more than once (several interfaces), the endpoint already in
    /// use wins, then the first in a stable order.
    static func select<Endpoint: Equatable>(_ candidates: [SyncBrowseCandidate<Endpoint>],
                                            localID: DeviceID,
                                            current: [DeviceID: Endpoint]) -> [DeviceID: (SyncAdvertisement, Endpoint)] {
        var seen: [DeviceID: (SyncAdvertisement, Endpoint)] = [:]
        let ordered = candidates.sorted { ($0.instanceName ?? "") < ($1.instanceName ?? "") }
        for candidate in ordered {
            guard let advertisement = SyncAdvertisement(txtFields: candidate.txt),
                  let name = candidate.instanceName, DeviceID(name) == advertisement.deviceID,
                  advertisement.deviceID != localID else { continue }
            let id = advertisement.deviceID
            if seen[id] == nil || current[id] == candidate.endpoint {
                seen[id] = (advertisement, candidate.endpoint)
            }
        }
        return seen
    }
}

/// A subnet this Mac is on: one interface's address and netmask, as bytes
/// (4 for IPv4, 16 for IPv6).
struct LocalSubnet: Equatable {
    let address: [UInt8]
    let mask: [UInt8]

    /// Whether `bytes` is on this subnet. An empty mask matches nothing.
    func contains(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == address.count, mask.count == address.count,
              mask.contains(where: { $0 != 0 }) else { return false }
        return zip(zip(bytes, address), mask).allSatisfy { pair, m in pair.0 & m == pair.1 & m }
    }
}

extension BonjourSyncTransport {
    /// Whether an inbound connection comes from the local network: IPv4
    /// private (10/8, 172.16/12, 192.168/16) or link-local (169.254/16), IPv6
    /// link-local (fe80::/10) or unique local (fc00::/7), including IPv4
    /// addresses mapped into IPv6, or any address on one of `onLink`, the
    /// subnets this Mac's own interfaces are on. That last part matters on
    /// home networks with public IPv6, where Macs reach each other over their
    /// global addresses. Anything else (a public address from elsewhere,
    /// loopback, a name) is refused.
    static func isLocalNetwork(_ endpoint: NWEndpoint, onLink: [LocalSubnet] = []) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address):
            let bytes = Array(address.rawValue)
            return isLocalIPv4(bytes) || onLink.contains { $0.contains(bytes) }
        case .ipv6(let address):
            let bytes = Array(address.rawValue)
            guard bytes.count == 16 else { return false }
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                let v4 = Array(bytes[12...])
                return isLocalIPv4(v4) || onLink.contains { $0.contains(v4) }
            }
            if (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80) || bytes[0] & 0xFE == 0xFC { return true }
            return onLink.contains { $0.contains(bytes) }
        default:
            return false
        }
    }

    /// Interface name prefixes that aren't the local network: VPN and other
    /// tunnels, and peer-to-peer Wi-Fi.
    static let nonLocalInterfacePrefixes = ["utun", "ipsec", "ppp", "gif", "stf", "awdl", "llw"]

    /// The subnets of this Mac's interfaces that are up, other than loopback,
    /// tunnels and peer-to-peer Wi-Fi.
    static func localSubnets() -> [LocalSubnet] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var subnets: [LocalSubnet] = []
        for ifa in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ifa.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let addr = ifa.pointee.ifa_addr, let mask = ifa.pointee.ifa_netmask else { continue }
            let name = String(cString: ifa.pointee.ifa_name)
            guard !nonLocalInterfacePrefixes.contains(where: { name.hasPrefix($0) }) else { continue }
            let family = Int32(addr.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            subnets.append(LocalSubnet(address: addressBytes(addr, family: family),
                                       mask: addressBytes(mask, family: family)))
        }
        return subnets
    }

    /// The address bytes in a sockaddr of `family`. Netmask sockaddrs can be
    /// shorter than a full struct; missing bytes count as zero.
    private static func addressBytes(_ sa: UnsafeMutablePointer<sockaddr>, family: Int32) -> [UInt8] {
        let (offset, count) = family == AF_INET
            ? (MemoryLayout<sockaddr_in>.offset(of: \.sin_addr)!, 4)
            : (MemoryLayout<sockaddr_in6>.offset(of: \.sin6_addr)!, 16)
        let length = Int(sa.pointee.sa_len)
        let raw = UnsafeRawPointer(sa)
        return (0..<count).map { i in
            offset + i < length ? raw.load(fromByteOffset: offset + i, as: UInt8.self) : 0
        }
    }

    private static func isLocalIPv4(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        switch (bytes[0], bytes[1]) {
        case (10, _), (192, 168), (169, 254): return true
        case (172, let second): return (16...31).contains(second)
        default: return false
        }
    }
}
