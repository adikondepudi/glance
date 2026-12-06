import Foundation
import Combine

/// Another Mac as the UI sees it.
struct SyncPeer: Identifiable, Equatable {
    enum Status: Equatable {
        /// Found on the network; handshake not finished.
        case connecting
        /// Connected and sending heartbeats.
        case online
        /// Was online, but the connection dropped or went silent. Retrying.
        case unreachable
        /// Speaks a protocol version this build can't; one of the two Macs
        /// needs a glance update.
        case needsUpdate
    }

    let id: DeviceID
    var name: String
    var appVersion: String?
    var status: Status
    /// Only for online peers. Rolled forward locally between heartbeats.
    var countdown: SyncCountdown?
}

/// Runs sync for this Mac. Keeps a table of nearby Macs, says hello on every
/// connection, and sends each connected peer a heartbeat with this Mac's
/// countdown every 2 s. The countdown is only read, through the `countdown`
/// closure handed in at init. With `mirrorBreaks(...)`, breaks are also
/// mirrored to and from other Macs (see `SyncBreakMirror`); that is the only
/// way sync changes break state.
///
/// Everything it depends on comes in through `init` and `mirrorBreaks`, so
/// tests can run several coordinators in one process over an in-memory
/// transport and drive them with `syncTick()`, exactly like
/// `BreakManager.tick()`.
@MainActor
final class SyncCoordinator: ObservableObject {
    static let heartbeatIntervalTicks = 2
    /// Three missed heartbeats.
    static let peerTimeoutTicks = 6
    static let maxPeers = 16
    static let capabilities = ["presence"]

    @Published private(set) var isRunning = false
    /// Every known Mac, sorted by name.
    @Published private(set) var peers: [SyncPeer] = []

    var onlinePeers: [SyncPeer] { peers.filter { $0.status == .online } }
    private(set) var localID: DeviceID?
    private(set) var deviceName: String

    private let transport: SyncTransport
    private let deviceIDProvider: () -> DeviceID
    private let appVersion: String
    private let countdown: () -> SyncCountdown
    private let supportedVersions: ClosedRange<Int>
    private let tickAutomatically: Bool
    private var timer: Timer?
    private var tickCount = 0
    private var records: [DeviceID: PeerRecord] = [:]
    /// Break mirroring; nil until `mirrorBreaks(_:showsRemoteBreaks:now:)`.
    private var breakMirror: SyncBreakMirror?

    private struct PeerRecord {
        let id: DeviceID
        var advertisedName: String?
        var helloName: String?
        var appVersion: String?
        var isAdvertised = false
        var isConnected = false
        var helloReceived = false
        /// From the peer's latest hello.
        var capabilities: [String] = []
        var isIncompatible = false
        var wasOnline = false
        var lastHeardTick = 0
        var countdown: SyncCountdown?
        var countdownTick = 0

        var status: SyncPeer.Status {
            if isIncompatible { return .needsUpdate }
            if isConnected && helloReceived { return .online }
            return wasOnline ? .unreachable : .connecting
        }
    }

    /// - Parameters:
    ///   - deviceID: Called on first start; mints this Mac's ID if needed.
    ///   - countdown: Reads this Mac's current countdown for heartbeats.
    ///   - supportedVersions: Protocol versions to offer. Tests override it to
    ///     simulate an incompatible build.
    ///   - tickAutomatically: Run `syncTick()` on a 1 s timer while running.
    ///     Tests pass false and tick by hand.
    init(transport: SyncTransport,
         deviceID: @escaping () -> DeviceID,
         deviceName: String,
         appVersion: String,
         countdown: @escaping () -> SyncCountdown,
         supportedVersions: ClosedRange<Int> = SyncProtocol.supportedVersions,
         tickAutomatically: Bool = true) {
        self.transport = transport
        self.deviceIDProvider = deviceID
        self.deviceName = deviceName
        self.appVersion = appVersion
        self.countdown = countdown
        self.supportedVersions = supportedVersions
        self.tickAutomatically = tickAutomatically
    }

    // MARK: - Lifecycle

    func setEnabled(_ enabled: Bool) {
        enabled ? start() : stop()
    }

    func start() {
        guard !isRunning else { return }
        let id = localID ?? deviceIDProvider()
        localID = id
        tickCount = 0
        records.removeAll()
        isRunning = true
        transport.onEvent = { [weak self] event in self?.handle(event) }
        breakMirror?.start(localID: id)
        transport.start(advertising: advertisement(for: id))
        if tickAutomatically {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.syncTick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
        publishPeers()
    }

    /// Says goodbye to connected peers so they drop this Mac at once, then
    /// shuts the transport down.
    func stop() {
        guard isRunning else { return }
        for id in records.keys.sorted() where records[id]?.isConnected == true {
            send(.goodbye, to: id)
        }
        timer?.invalidate()
        timer = nil
        breakMirror?.stop()
        transport.stop()
        transport.onEvent = nil
        records.removeAll()
        isRunning = false
        publishPeers()
    }

    func setDeviceName(_ name: String) {
        guard name != deviceName else { return }
        deviceName = name
        guard isRunning, let localID else { return }
        transport.updateAdvertisement(advertisement(for: localID))
        for id in records.keys.sorted() where records[id]?.isConnected == true {
            send(.hello(makeHello()), to: id)
        }
    }

    // MARK: - Break mirroring

    /// Mirrors breaks between this Mac and other Macs that support it. Call
    /// once, before `start()`, so the first hello advertises it.
    func mirrorBreaks(_ breaks: BreakControlling,
                      showsRemoteBreaks: @escaping () -> Bool,
                      now: @escaping () -> Date = Date.init) {
        guard breakMirror == nil else { return }
        let mirror = SyncBreakMirror(breaks: breaks, showsRemoteBreaks: showsRemoteBreaks, now: now)
        mirror.send = { [weak self] event, peer in self?.sendBreakEvent(event, to: peer) }
        breakMirror = mirror
        if isRunning, let localID { mirror.start(localID: localID) }
    }

    /// Break events go only to trusted Macs whose hello says they mirror
    /// breaks; older builds never see them.
    private func sendBreakEvent(_ event: SyncEvent, to peer: DeviceID?) {
        let targets = peer.map { [$0] } ?? records.keys.sorted()
        for id in targets where isTrusted(id)
            && records[id]?.capabilities.contains(SyncBreakMirror.capability) == true {
            send(.event(event), to: id)
        }
    }

    // MARK: - Tick

    /// One second of sync time: peer timeouts, then heartbeats every
    /// `heartbeatIntervalTicks`. Driven by a timer in the app, by hand in tests.
    func syncTick() {
        guard isRunning else { return }
        tickCount += 1

        for id in records.keys.sorted() {
            // Incompatible Macs never send heartbeats, so they can't time out.
            guard var record = records[id], record.isConnected, !record.isIncompatible,
                  tickCount - record.lastHeardTick >= Self.peerTimeoutTicks else { continue }
            // Gone quiet: the connection is probably dead (sleep, network
            // change). Drop it; the transport redials while Bonjour still
            // lists the peer.
            record.isConnected = false
            record.helloReceived = false
            record.countdown = nil
            records[id] = record
            pruneIfGone(id)
            transport.disconnect(id)
        }

        if tickCount % Self.heartbeatIntervalTicks == 0 {
            let heartbeat = SyncHeartbeat(countdown: countdown())
            for id in records.keys.sorted() where receivesPresence(id) {
                send(.heartbeat(heartbeat), to: id)
            }
        }
        publishPeers()
    }

    // MARK: - Transport events

    private func handle(_ event: SyncTransportEvent) {
        guard isRunning else { return }
        switch event {
        case .peerDiscovered(let advertisement):
            let id = advertisement.deviceID
            guard id != localID, ensureRecord(id) else { break }
            records[id]?.isAdvertised = true
            records[id]?.advertisedName = Self.cleaned(advertisement.name)
            if records[id]?.appVersion == nil {
                records[id]?.appVersion = Self.cleaned(advertisement.appVersion)
            }

        case .peerLost(let id):
            records[id]?.isAdvertised = false
            pruneIfGone(id)

        case .connected(let id):
            guard id != localID, ensureRecord(id) else {
                transport.disconnect(id)
                break
            }
            records[id]?.isConnected = true
            records[id]?.helloReceived = false
            records[id]?.countdown = nil
            records[id]?.lastHeardTick = tickCount
            send(.hello(makeHello()), to: id)

        case .disconnected(let id):
            records[id]?.isConnected = false
            records[id]?.helloReceived = false
            records[id]?.countdown = nil
            pruneIfGone(id)

        case .received(let envelope):
            receive(envelope)
        }
        publishPeers()
    }

    private func receive(_ envelope: SyncEnvelope) {
        let id = envelope.sender
        guard id != localID, var record = records[id], record.isConnected else { return }
        record.lastHeardTick = tickCount

        switch envelope.payload {
        case .hello(let hello):
            record.helloName = Self.cleaned(hello.name)
            record.appVersion = Self.cleaned(hello.appVersion)
            record.capabilities = hello.capabilities
            record.helloReceived = true
            let remote = hello.minProtocolVersion...max(hello.minProtocolVersion, hello.protocolVersion)
            record.isIncompatible = SyncProtocol.negotiate(local: supportedVersions, remote: remote) == nil
            if !record.isIncompatible { record.wasOnline = true }
            records[id] = record
            // Answer with a heartbeat right away so the other Mac shows this
            // countdown without waiting for the next beat.
            if receivesPresence(id) {
                send(.heartbeat(SyncHeartbeat(countdown: countdown())), to: id)
            }

        case .heartbeat(let heartbeat):
            if record.helloReceived && !record.isIncompatible {
                record.countdown = heartbeat.countdown
                record.countdownTick = tickCount
            }
            records[id] = record

        case .goodbye:
            records[id] = nil

        case .event(let event):
            records[id] = record
            if isTrusted(id) { breakMirror?.receive(event, from: id) }

        case .unknown:
            // Something newer than this build understands.
            records[id] = record
        }
    }

    // MARK: - Helpers

    /// Whether this Mac's countdown goes to `id`.
    private func receivesPresence(_ id: DeviceID) -> Bool {
        guard let record = records[id] else { return false }
        // M2: also require that `id` is a paired Mac on an authenticated
        // channel. Unpaired Macs get hello only, never heartbeats.
        return record.isConnected && record.helloReceived && !record.isIncompatible
    }

    /// Whether `peer` may change this Mac's break state.
    private func isTrusted(_ peer: DeviceID) -> Bool {
        receivesPresence(peer) // M2 replaces this
    }

    /// Creates a record for `id` if there's room. Returns whether one exists.
    private func ensureRecord(_ id: DeviceID) -> Bool {
        if records[id] != nil { return true }
        guard records.count < Self.maxPeers else { return false }
        records[id] = PeerRecord(id: id)
        return true
    }

    /// Strings from other Macs, made safe to display; nil if nothing's left.
    private static func cleaned(_ string: String) -> String? {
        let clean = SyncDeviceName.sanitize(string)
        return clean.isEmpty ? nil : clean
    }

    private func pruneIfGone(_ id: DeviceID) {
        guard let record = records[id], !record.isAdvertised, !record.isConnected else { return }
        records[id] = nil
    }

    private func send(_ message: SyncMessage, to peer: DeviceID) {
        guard let localID else { return }
        transport.send(SyncEnvelope(sender: localID, payload: message), to: peer)
    }

    private func makeHello() -> SyncHello {
        SyncHello(name: deviceName, appVersion: appVersion,
                  protocolVersion: supportedVersions.upperBound,
                  minProtocolVersion: supportedVersions.lowerBound,
                  capabilities: Self.capabilities + (breakMirror == nil ? [] : [SyncBreakMirror.capability]))
    }

    private func advertisement(for id: DeviceID) -> SyncAdvertisement {
        SyncAdvertisement(deviceID: id, name: deviceName, appVersion: appVersion,
                          protocolVersion: supportedVersions.upperBound)
    }

    private func publishPeers() {
        let list = records.values.map { record -> SyncPeer in
            let status = record.status
            return SyncPeer(
                id: record.id,
                name: record.helloName ?? record.advertisedName ?? "Mac",
                appVersion: record.appVersion,
                status: status,
                countdown: status == .online
                    ? record.countdown?.advanced(by: tickCount - record.countdownTick)
                    : nil
            )
        }.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        if list != peers { peers = list }
    }
}
