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
        guard Self.isLocalNetwork(connection.endpoint) else {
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

extension BonjourSyncTransport {
    /// Whether an inbound connection comes from the local network: IPv4
    /// private (10/8, 172.16/12, 192.168/16) or link-local (169.254/16), IPv6
    /// link-local (fe80::/10) or unique local (fc00::/7), including IPv4
    /// addresses mapped into IPv6. Anything else (a public address over a VPN
    /// or global IPv6, loopback, a name) is refused.
    static func isLocalNetwork(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address):
            return isLocalIPv4(Array(address.rawValue))
        case .ipv6(let address):
            let bytes = Array(address.rawValue)
            guard bytes.count == 16 else { return false }
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                return isLocalIPv4(Array(bytes[12...]))
            }
            return (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80) || bytes[0] & 0xFE == 0xFC
        default:
            return false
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
