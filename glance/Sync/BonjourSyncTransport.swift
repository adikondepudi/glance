import AppKit
import Foundation
import Network
import os.log

/// `SyncTransport` over the local network: advertises `_glance-sync._tcp`
/// with NWListener, finds other Macs with NWBrowser, and talks
/// length-prefixed JSON over plain TCP NWConnections. Peer-to-peer Wi-Fi
/// (AWDL), cellular, and VPN and other tunnel interfaces are never used, so
/// traffic stays on the network the Macs are joined to (Wi-Fi, Ethernet or
/// Thunderbolt Bridge): every connection is checked when it comes up, before
/// anything is said on it (`SyncInterfaceFilter.isLocalRoute`).
///
/// Network.framework objects can go quietly dead across sleep and network
/// changes, so the whole stack (listener, browser, connections) is rebuilt
/// after the Mac wakes and when its local-network interfaces change
/// (`SyncRestartPolicy`). If Bonjour renames this Mac's service, the
/// listener alone is registered again (`SyncRenamePolicy`).
///
/// All Network.framework work happens on one private serial queue; events
/// hop to the main thread.
final class BonjourSyncTransport: SyncTransport, @unchecked Sendable {
    static let serviceType = "_glance-sync._tcp"
    private static let connectTimeoutSeconds = 5
    /// kDNSServiceErr_PolicyDenied: macOS refused local network access
    /// (Apple TN3179).
    static let policyDeniedError: Int32 = -65570

    /// Main thread only.
    var onEvent: (@MainActor (SyncTransportEvent) -> Void)?
    /// Main thread only. Bumped by start/stop so events from a previous
    /// session that are still in flight get dropped.
    private var mainSession = 0
    /// Main thread only.
    private var wakeObserver: NSObjectProtocol?

    // Everything below is confined to `queue`.
    private let queue = DispatchQueue(label: "com.glance.sync.transport")
    private let core = SyncLinkCore()
    private var session = 0
    /// Bumped whenever the listener and browser are torn down, so callbacks
    /// from old ones (and their connections) are ignored.
    private var generation = 0
    /// Bumped whenever the listener is cancelled, with the rest or alone
    /// (to register it again after a rename). Accepted connections outlive
    /// their listener, so they go by `generation`.
    private var listenerGeneration = 0
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var isListenerReady = false
    private var isBrowserReady = false
    private var endpoints: [DeviceID: NWEndpoint] = [:]
    private var dialWakeup: DispatchWorkItem?
    /// Builds the listener and browser a moment after a restart.
    private var rebuildTimer: DispatchWorkItem?
    /// Registers the listener again a while after Bonjour renamed it.
    private var relistenTimer: DispatchWorkItem?
    private var renamePolicy = SyncRenamePolicy()
    private var pathMonitor: NWPathMonitor?
    /// The latest network path; nil until the monitor reports the first one.
    /// The listener and browser wait for it, so they know which interfaces
    /// on it are tunnels.
    private var currentPath: NWPath?
    private var restartPolicy = SyncRestartPolicy()
    private var restartTimer: DispatchWorkItem?
    /// The network status last reported this session.
    private var reportedNetworkStatus: SyncNetworkStatus?
    private let logger = Logger(subsystem: "com.glance.app", category: "Sync")

    init() {
        core.emit = { [weak self] event in self?.report(event) }
    }

    // MARK: SyncTransport

    func start(advertising advertisement: SyncAdvertisement) {
        mainSession += 1
        let session = mainSession
        observeWake()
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
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil
        queue.async { self.stopOnQueue(session: session) }
    }

    func send(_ envelope: SyncEnvelope, to peer: DeviceID) {
        queue.async { self.core.send(envelope, to: peer, now: Self.now) }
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

    /// Main thread.
    private func observeWake() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.systemDidWake() }
        }
    }

    /// Hands an event to the main thread, unless its session has ended by then.
    private func report(_ event: SyncTransportEvent) {
        let session = self.session
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard session == self.mainSession else { return }
                self.onEvent?(event)
            }
        }
    }

    // MARK: Lifecycle (queue)

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static func parameters(excluding tunnels: [NWInterface]) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = connectTimeoutSeconds
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = false
        // The local network only: cellular by type, VPN and other tunnels by
        // name, since by type they're "other", like Thunderbolt Bridge, which
        // sync should use. Only tunnels on the current path can be named
        // here (a split-tunnel VPN's isn't on it), so `isOnLocalNetwork`
        // checks every connection once it's up.
        parameters.prohibitedInterfaceTypes = [.cellular]
        parameters.prohibitedInterfaces = tunnels
        return parameters
    }

    /// The tunnel interfaces on the current path, to keep sync off them.
    /// The listener keeps the list from when it was built: a VPN that comes
    /// up later isn't on it. Its parameters can't change, and rebuilding it
    /// would register the Bonjour service again (and turn connections away
    /// meanwhile) each time a VPN connects or reconnects, so accepted
    /// connections rely on `isOnLocalNetwork` instead, which doesn't use it.
    private var tunnelInterfaces: [NWInterface] {
        currentPath?.availableInterfaces.filter { !SyncInterfaceFilter.isLocal($0.name) } ?? []
    }

    private static func service(for advertisement: SyncAdvertisement) -> NWListener.Service {
        var txt = NWTXTRecord()
        for (key, value) in advertisement.txtFields { txt[key] = value }
        // The instance name is the DeviceID: unique on the network, and Bonjour
        // never has to rename it.
        return NWListener.Service(name: advertisement.deviceID.rawValue, type: serviceType,
                                  domain: nil, txtRecord: txt)
    }

    /// Starts a session: the listener and browser follow once the path
    /// monitor reports the first path.
    private func startOnQueue(_ advertisement: SyncAdvertisement, session: Int) {
        tearDown()
        self.session = session
        reportedNetworkStatus = nil
        core.start(advertising: advertisement)
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, self.session == session else { return }
            self.pathUpdated(path)
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    private func stopOnQueue(session: Int) {
        self.session = session
        tearDown()
    }

    private func tearDown() {
        tearDownStack()
        pathMonitor?.cancel()
        pathMonitor = nil
        currentPath = nil
        restartTimer?.cancel()
        restartTimer = nil
        restartPolicy.reset()
        renamePolicy.reset()
        core.stop()
    }

    /// Cancels the listener and browser. Connections belong to the core.
    private func tearDownStack() {
        generation += 1
        cancelListener()
        browser?.cancel()
        browser = nil
        isBrowserReady = false
        dialWakeup?.cancel()
        dialWakeup = nil
        rebuildTimer?.cancel()
        rebuildTimer = nil
        endpoints.removeAll()
    }

    private func cancelListener() {
        listenerGeneration += 1
        listener?.cancel()
        listener = nil
        isListenerReady = false
        relistenTimer?.cancel()
        relistenTimer = nil
    }

    private func buildStack() {
        guard core.isRunning, currentPath != nil else { return }
        startListener()
        startBrowser()
    }

    private func startListener() {
        guard let advertisement = core.advertisement else { return }
        let generation = listenerGeneration
        do {
            let listener = try NWListener(using: Self.parameters(excluding: tunnelInterfaces))
            listener.service = Self.service(for: advertisement)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self, self.listenerGeneration == generation else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, self.listenerGeneration == generation else { return }
                switch state {
                case .ready:
                    self.isListenerReady = true
                    self.componentReady()
                case .failed(let error):
                    self.logger.error("Sync listener failed: \(error.localizedDescription, privacy: .public)")
                    self.isListenerReady = false
                    self.componentFailed()
                default:
                    break
                }
            }
            listener.serviceRegistrationUpdateHandler = { [weak self] change in
                guard let self, self.listenerGeneration == generation,
                      case .add(let endpoint) = change,
                      case .service(let name, _, _, _) = endpoint else { return }
                self.serviceRegistered(as: name)
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            logger.error("Couldn't create sync listener: \(error.localizedDescription, privacy: .public)")
            componentFailed()
        }
    }

    private func startBrowser() {
        let generation = self.generation
        let browseParameters = NWParameters()
        browseParameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil),
                                using: browseParameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.generation == generation else { return }
            self.handleBrowseResults(results)
        }
        browser.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == generation else { return }
            self.browserStateChanged(state)
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    /// Rebuilds the listener, browser and connections. The core reports every
    /// peer gone first; Bonjour finds them again and they're redialed. The
    /// new listener and browser start a moment after the old ones are gone,
    /// so Bonjour doesn't see the new registration clash with the old one.
    private func restart() {
        guard core.isRunning, currentPath != nil else { return }
        logger.info("Restarting the sync transport")
        core.restart()
        tearDownStack()
        renamePolicy.reset()
        let generation = self.generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == generation else { return }
            self.buildStack()
        }
        rebuildTimer = work
        queue.asyncAfter(deadline: .now() + SyncRestartPolicy.rebuildDelay, execute: work)
    }

    /// Bonjour registered this Mac's service as `name`. If that isn't the
    /// DeviceID (Bonjour renamed it, "<id> (2)", because the name was still
    /// taken), other Macs ignore it: withdraw it and register again later.
    private func serviceRegistered(as name: String) {
        guard let localID = core.localID,
              SyncRenamePolicy.isRenamed(name, expected: localID.rawValue) else { return }
        guard let delay = renamePolicy.renamed() else {
            logger.error("Bonjour keeps renaming this Mac's sync service; other Macs can't find it until the network changes")
            return
        }
        logger.info("Bonjour renamed this Mac's sync service; registering it again in \(delay, privacy: .public) s")
        cancelListener()
        let generation = self.generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == generation, self.listener == nil else { return }
            self.startListener()
        }
        relistenTimer = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: Restarts (queue)

    private func pathUpdated(_ path: NWPath) {
        let isFirst = currentPath == nil
        currentPath = path
        restartPolicy.pathUpdated(Self.restartPath(path), now: Self.now)
        if isFirst { buildStack() }
        scheduleRestart()
    }

    private func systemDidWake() {
        guard core.isRunning else { return }
        restartPolicy.systemDidWake(now: Self.now)
        scheduleRestart()
    }

    private func componentFailed() {
        restartPolicy.componentFailed(now: Self.now)
        scheduleRestart()
    }

    private func componentReady() {
        guard isListenerReady, isBrowserReady else { return }
        restartPolicy.componentsReady(now: Self.now)
    }

    private func scheduleRestart() {
        restartTimer?.cancel()
        restartTimer = nil
        guard let deadline = restartPolicy.deadline else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let now = Self.now
            if self.restartPolicy.fire(now: now, isPairing: self.core.isPairing(now: now)) {
                self.restart()
            } else {
                self.scheduleRestart()
            }
        }
        restartTimer = work
        queue.asyncAfter(deadline: .now() + max(0, deadline - Self.now), execute: work)
    }

    private static func restartPath(_ path: NWPath) -> SyncRestartPolicy.Path {
        SyncRestartPolicy.Path(isSatisfied: path.status == .satisfied,
                               interfaces: path.availableInterfaces.map(\.name))
    }

    private func browserStateChanged(_ state: NWBrowser.State) {
        if case .ready = state {
            isBrowserReady = true
            componentReady()
        } else {
            isBrowserReady = false
        }
        if let status = Self.networkStatus(for: state), status != reportedNetworkStatus {
            reportedNetworkStatus = status
            if status == .localNetworkDenied {
                logger.error("Local network access is denied; sync can't find other Macs")
            }
            report(.networkStatus(status))
        }
        if case .failed(let error) = state {
            logger.error("Sync browser failed: \(error.localizedDescription, privacy: .public)")
            componentFailed()
        }
    }

    // MARK: Discovery (queue)

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        guard let localID = core.localID else { return }
        let candidates = results.compactMap { result -> SyncBrowseCandidate<NWEndpoint>? in
            guard case .bonjour(let txt) = result.metadata,
                  case .service(let name, let type, let domain, let interface) = result.endpoint else { return nil }
            // Found over a tunnel: ignore it, or, if it was also found on the
            // local network, dial it there.
            let interfaces = (interface.map { [$0] } ?? []) + result.interfaces
            let endpoint: NWEndpoint
            switch SyncInterfaceFilter.browseRoute(interfaces: interfaces.map(\.name)) {
            case .asFound:
                endpoint = result.endpoint
            case .viaInterface(let index):
                endpoint = .service(name: name, type: type, domain: domain, interface: interfaces[index])
            case .refused:
                return nil
            }
            return SyncBrowseCandidate(instanceName: name, txt: txt.dictionary, endpoint: endpoint)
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
            let channel = ConnectionChannel(NWConnection(to: endpoint, using: Self.parameters(excluding: tunnelInterfaces)))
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
        let generation = self.generation
        channel.connection.stateUpdateHandler = { [weak self, weak channel] state in
            guard let self, let channel, self.generation == generation else { return }
            switch state {
            case .ready:
                guard self.isOnLocalNetwork(channel.connection, outbound: outbound) else {
                    self.logger.info("Refused a sync connection that isn't on the local network")
                    channel.close()
                    self.connectionEnded(channel)
                    return
                }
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

    /// Whether a ready connection runs over the local network rather than a
    /// VPN or other tunnel, by its addresses and the interfaces they're on.
    private func isOnLocalNetwork(_ connection: NWConnection, outbound: Bool) -> Bool {
        let path = connection.currentPath
        return SyncInterfaceFilter.isLocalRoute(
            local: Self.address(of: path?.localEndpoint),
            remote: Self.address(of: path?.remoteEndpoint ?? connection.endpoint),
            pathInterface: SyncInterfaceFilter.routeInterface(
                pathInterfaces: path?.availableInterfaces.map(\.name) ?? [], outbound: outbound),
            interfaces: Self.interfaceAddresses())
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
    /// What a browser state says about local network access, or nil if it
    /// says nothing. On macOS 15 and later, a browser that isn't allowed on
    /// the local network waits (or fails) with kDNSServiceErr_PolicyDenied;
    /// once it's ready, browsing works.
    static func networkStatus(for state: NWBrowser.State) -> SyncNetworkStatus? {
        switch state {
        case .ready:
            return .ok
        case .waiting(let error), .failed(let error):
            if case .dns(let code) = error, code == policyDeniedError { return .localNetworkDenied }
            return nil
        default:
            return nil
        }
    }
}

extension BonjourSyncTransport {
    /// Whether `endpoint` is an address on the local network
    /// (`SyncInterfaceFilter.isLocalNetwork`). Anything else (a public
    /// address from elsewhere, loopback, a name, a Bonjour service) is
    /// refused.
    static func isLocalNetwork(_ endpoint: NWEndpoint, onLink: [LocalSubnet] = []) -> Bool {
        guard let address = address(of: endpoint) else { return false }
        return SyncInterfaceFilter.isLocalNetwork(address, onLink: onLink)
    }

    /// The IP address of a host-and-port endpoint, with the interface it's
    /// scoped to; nil for anything else.
    static func address(of endpoint: NWEndpoint?) -> SyncAddress? {
        guard case .hostPort(let host, _)? = endpoint else { return nil }
        switch host {
        case .ipv4(let address):
            return SyncAddress(bytes: Array(address.rawValue), scope: address.interface?.name)
        case .ipv6(let address):
            return SyncAddress(bytes: Array(address.rawValue), scope: address.interface?.name)
        default:
            return nil
        }
    }

    /// The subnets of this Mac's interfaces that are up and can carry sync.
    static func localSubnets() -> [LocalSubnet] {
        SyncInterfaceFilter.localSubnets(interfaceAddresses())
    }

    /// Every IPv4 and IPv6 address of this Mac's interfaces.
    static func interfaceAddresses() -> [SyncInterfaceAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var addresses: [SyncInterfaceAddress] = []
        for ifa in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let addr = ifa.pointee.ifa_addr else { continue }
            let family = Int32(addr.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let flags = Int32(ifa.pointee.ifa_flags)
            addresses.append(SyncInterfaceAddress(
                name: String(cString: ifa.pointee.ifa_name),
                address: addressBytes(addr, family: family),
                mask: ifa.pointee.ifa_netmask.map { addressBytes($0, family: family) } ?? [],
                isUp: flags & IFF_UP != 0,
                isLoopback: flags & IFF_LOOPBACK != 0))
        }
        return addresses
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
}
