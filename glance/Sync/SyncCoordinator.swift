import Foundation
import Combine
import CryptoKit

/// Another Mac as the UI sees it.
struct SyncPeer: Identifiable, Equatable {
    enum Status: Equatable {
        /// Found on the network; handshake (or, for a paired Mac, proving the
        /// pairing) not finished.
        case connecting
        /// Paired: connected, authenticated, sending heartbeats. Not paired:
        /// connected and ready to pair.
        case online
        /// Was online, but the connection dropped or went silent. Retrying.
        case unreachable
        /// Speaks a protocol version this build can't, or can't pair; one of
        /// the two Macs needs a glance update.
        case needsUpdate
        /// Paired here, but the pairing needs attention: the other Mac
        /// doesn't hold the same one, or couldn't prove it does
        /// (`SyncPeer.pairingProblem` says which). Pair Again fixes it.
        case needsPairing
        /// Paired, but not on the network right now.
        case offline
    }

    let id: DeviceID
    var name: String
    var appVersion: String?
    var status: Status
    /// Only for paired, online peers. Rolled forward locally between heartbeats.
    var countdown: SyncCountdown?
    var isPaired = false
    var pairedAt: Date?
    /// Set for a paired Mac that `needsPairing`, and for a nearby one that
    /// says it's paired with this Mac (`.unfinishedHere`). Display only.
    var pairingProblem: SyncPairingProblem?
    /// It says it's paired with this Mac but runs a glance from before Pair
    /// Again (1.2), which turns down requests from Macs it's paired with: Pair
    /// Again has to be chosen here first, then there. Display only.
    var olderGlanceHoldsPairing = false
}

/// Runs sync for this Mac: discovery, pairing, and presence. Keeps a table of
/// nearby Macs and says hello on every connection. Macs that aren't paired get
/// hello and pairing messages only. A paired Mac must prove it holds the
/// pairing key (its sealed hello opens) before it counts as trusted; trusted
/// Macs get a sealed heartbeat with this Mac's countdown every 2 s. The
/// countdown is only read, through the `countdown` closure handed in at init.
/// With `mirrorBreaks(...)`, breaks are also mirrored to and from trusted
/// Macs (see `SyncBreakMirror`); that is the only way sync changes break
/// state.
///
/// Everything it depends on comes in through `init` and `mirrorBreaks`, so
/// tests can run several coordinators in one process over an in-memory
/// transport with in-memory key stores and drive them with `syncTick()`,
/// exactly like `BreakManager.tick()`.
@MainActor
final class SyncCoordinator: ObservableObject {
    static let heartbeatIntervalTicks = 2
    /// Three missed heartbeats.
    static let peerTimeoutTicks = 6
    /// Cap on Macs that aren't paired with this one. Paired Macs always
    /// get a place, however many others are on the network.
    static let maxPeers = 16
    /// A connection without an encrypted session (an unpaired or mis-paired
    /// Mac) hears a hello at least this often, and is dropped after
    /// `unpairedTimeoutTicks` of silence, so dead or idle ones don't linger.
    static let unpairedKeepaliveTicks = 10
    static let unpairedTimeoutTicks = 30
    static let capabilities = ["presence", "pairing", pairAgainCapability]
    /// Holds a Pair Again request from a paired Mac until this Mac's user
    /// chooses Pair Again too. Builds without it (1.2) turn such requests
    /// down, so Pair Again with one of them waits for its request instead.
    static let pairAgainCapability = "pairAgain"
    /// A pairing must finish within this long, or both sides drop it.
    static let pairingTimeoutTicks = 60
    /// Pair Again with a Mac that holds a pairing with this one: its user has
    /// to choose Pair Again there too, so the request waits there this long
    /// (no prompt), time to walk over, and this Mac waits as long. Once it's
    /// answered, comparing the codes gets the usual `pairingTimeoutTicks`.
    static let pairAgainWaitTicks = 300
    /// Pair Again still answers a held request that ran out this recently
    /// (two Macs' clocks drift a little), and the Mac that sent it waits
    /// twice this beyond `pairAgainWaitTicks`, so that answer still finds it.
    static let pairAgainGraceTicks = 10
    /// After a request this Mac's user didn't accept (ignored, or withdrawn,
    /// lost or timed out before anyone answered), or one that failed
    /// verification, new requests are declined without a prompt for this
    /// long. Doubles with each such request in a row, up to the maximum.
    static let pairingCooldownTicks = 30
    static let maxPairingCooldownTicks = 300
    /// However requests end, prompts are at least this far apart.
    static let pairingPromptIntervalTicks = 5
    /// Pair and Codes Match only respond this long after they appear, so a
    /// Return or click meant for something else can't answer a prompt that
    /// just popped up.
    static let pairingArmTicks = 2
    /// A paired Mac whose key ID matches proves the key with its sealed
    /// hello right after its cleartext one; without that by now, the
    /// pairing needs attention (`SyncPairingProblem.couldNotVerify`).
    static let verificationTimeoutTicks = 5

    @Published private(set) var isRunning = false
    /// Every known Mac, paired or nearby, sorted by name.
    @Published private(set) var peers: [SyncPeer] = []
    /// The pairing in progress or just finished; nil when there's none.
    @Published private(set) var pairing: SyncPairingState?
    /// Whether this Mac can look for others on the local network, as the
    /// transport last reported. `.ok` while sync is off.
    @Published private(set) var networkStatus: SyncNetworkStatus = .ok

    /// Paired Macs that are connected and authenticated: the ones with a countdown.
    var onlinePeers: [SyncPeer] { peers.filter { $0.isPaired && $0.status == .online } }
    var pairedPeers: [SyncPeer] { peers.filter(\.isPaired) }
    var nearbyPeers: [SyncPeer] { peers.filter { !$0.isPaired } }
    /// Peers for which `isTrusted` holds, sorted.
    var trustedPeerIDs: [DeviceID] { records.keys.sorted().filter(isTrusted) }

    private(set) var localID: DeviceID?
    private(set) var deviceName: String

    private let transport: SyncTransport
    private let deviceIDProvider: () -> DeviceID
    private let appVersion: String
    private let countdown: () -> SyncCountdown
    private let keyStore: SyncKeyStore
    private let pairedPeerStore: SyncPairedPeerStore
    private let now: () -> Date
    private let supportedVersions: ClosedRange<Int>
    private let tickAutomatically: Bool
    private var timer: Timer?
    private var tickCount = 0
    private var records: [DeviceID: PeerRecord] = [:]
    private var paired: [DeviceID: SyncPairedPeer] = [:]
    /// Keys for `paired`, read from the key store when sync starts.
    private var pairingKeys: [DeviceID: SymmetricKey] = [:]
    private var activePairing: ActivePairing?
    private var pairingCooldownUntilTick = 0
    /// Requests in a row that ended without this Mac's user accepting.
    private var unansweredPairingRequests = 0
    /// Break mirroring; nil until `mirrorBreaks(_:showsRemoteBreaks:now:)`.
    private var breakMirror: SyncBreakMirror?
    private var lastPairingPromptTick: Int?

    private struct PeerRecord {
        let id: DeviceID
        var advertisedName: String?
        var helloName: String?
        var appVersion: String?
        var isAdvertised = false
        var isConnected = false
        var helloReceived = false
        /// From the peer's latest hello on this connection.
        var capabilities: [String] = []
        var isIncompatible = false
        var wasOnline = false
        var lastHeardTick = 0
        var lastSentTick = 0
        var countdown: SyncCountdown?
        var countdownTick = 0
        /// Paired, the key IDs matched, and still a sealed hello didn't open
        /// or didn't come in time. Kept across reconnects until a sealed
        /// frame opens or a new pairing finishes; display only.
        var failedVerification = false

        // Per connection.
        var localNonce: Data?
        var remoteNonce: Data?
        /// The key ID the other Mac said it holds for this one.
        var remoteKeyID: String?
        /// Sent a session nonce and the "pairing" capability.
        var canPair = false
        /// Set once both sides have each other's nonce and the same key.
        var secure: SyncSecureChannel?
        /// When `secure` was set up.
        var sessionTick = 0
        /// A sealed frame from this peer opened on this connection.
        var isAuthenticated = false
        /// Not paired here, yet the peer sent sealed frames: it thinks it is.
        var sentSealedUnpaired = false
        /// A request from a Mac already paired with this one. It never
        /// prompts: it waits here until this Mac's user chooses Pair Again
        /// for that Mac, which answers it, or until it's withdrawn, out of
        /// time, or its connection ends.
        var heldPairingRequest: HeldPairingRequest?

        mutating func resetConnection() {
            helloReceived = false
            capabilities = []
            countdown = nil
            localNonce = nil
            remoteNonce = nil
            remoteKeyID = nil
            canPair = false
            secure = nil
            isAuthenticated = false
            sentSealedUnpaired = false
            heldPairingRequest = nil
        }
    }

    private struct HeldPairingRequest {
        let commitment: Data
        let expiresAtTick: Int
    }

    private struct ActivePairing {
        let peer: DeviceID
        let role: SyncPairingRole
        /// Responder: the initiator's commitment, kept until the user accepts.
        let peerCommitment: Data?
        /// Initiator: from the start. Responder: once the user accepts.
        var session: SyncPairingSession?
        var deadlineTick: Int
        /// When the prompt on screen starts taking answers.
        var armedAtTick: Int
        /// This Mac's user started it (Pair, Pair Again), rather than
        /// accepting a request that came in. Only such a pairing may replace
        /// one this Mac already holds.
        var startedHere: Bool
        var localConfirmed = false
        var peerConfirmed = false
        /// The new key is already in the key store (written before this Mac
        /// sent its confirmation); undone if the pairing doesn't finish.
        var keyWritten = false
        /// What the key store held for the peer before, restored on rollback.
        var previousKey: SymmetricKey?
        /// Initiator: the other Mac holds the request until its user chooses
        /// Pair Again (`pairAgainWaitTicks`), not the usual deadline.
        var waitsForPairAgain = false

        /// Pair Again with a Mac on an older glance that turns this Mac's
        /// requests down: no request went out; its request is answered as
        /// soon as it comes in, because this Mac's user already chose to.
        var awaitsRequest: Bool { role == .responder && peerCommitment == nil && session == nil }
    }

    /// - Parameters:
    ///   - deviceID: Called on first start; mints this Mac's ID if needed.
    ///   - countdown: Reads this Mac's current countdown for heartbeats.
    ///   - keyStore: Pairing keys. The app passes the Keychain; tests pass
    ///     an in-memory store.
    ///   - pairedPeerStore: The list of paired Macs (names, dates).
    ///   - now: Wall clock, used only to stamp `pairedAt` for display.
    ///   - supportedVersions: Protocol versions to offer. Tests override it to
    ///     simulate an incompatible build.
    ///   - tickAutomatically: Run `syncTick()` on a 1 s timer while running.
    ///     Tests pass false and tick by hand.
    init(transport: SyncTransport,
         deviceID: @escaping () -> DeviceID,
         deviceName: String,
         appVersion: String,
         countdown: @escaping () -> SyncCountdown,
         keyStore: SyncKeyStore,
         pairedPeerStore: SyncPairedPeerStore,
         now: @escaping () -> Date = Date.init,
         supportedVersions: ClosedRange<Int> = SyncProtocol.supportedVersions,
         tickAutomatically: Bool = true) {
        self.transport = transport
        self.deviceIDProvider = deviceID
        self.deviceName = deviceName
        self.appVersion = appVersion
        self.countdown = countdown
        self.keyStore = keyStore
        self.pairedPeerStore = pairedPeerStore
        self.now = now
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
        activePairing = nil
        pairing = nil
        pairingCooldownUntilTick = 0
        unansweredPairingRequests = 0
        lastPairingPromptTick = nil
        loadPairings()
        isRunning = true
        transport.onEvent = { [weak self] event in self?.handle(event) }
        breakMirror?.start(localID: id)
        transport.start(advertising: advertisement(for: id))
        publishPairedIDs()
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
        if let active = activePairing {
            sendClear(.pairing(.cancel), to: active.peer)
            rollBackKey(active)
        }
        activePairing = nil
        pairing = nil
        for id in records.keys.sorted() where records[id]?.isConnected == true {
            send(.goodbye, to: id)
        }
        timer?.invalidate()
        timer = nil
        breakMirror?.stop()
        transport.stop()
        transport.onEvent = nil
        records.removeAll()
        networkStatus = .ok
        isRunning = false
        publishPeers()
    }

    func setDeviceName(_ name: String) {
        guard name != deviceName else { return }
        deviceName = name
        guard isRunning, let localID else { return }
        transport.updateAdvertisement(advertisement(for: localID))
        for id in records.keys.sorted() where records[id]?.isConnected == true {
            send(.hello(makeHello(for: id)), to: id)
        }
    }

    // MARK: - Trust

    /// Whether `peer` is a paired Mac whose current connection has proven it
    /// holds the pairing key. Everything beyond hello and pairing, in either
    /// direction, is gated on this.
    func isTrusted(_ peer: DeviceID) -> Bool {
        guard paired[peer] != nil, pairingKeys[peer] != nil, let record = records[peer] else { return false }
        return record.isConnected && record.isAuthenticated
    }

    /// Sends `message` sealed to `peer` if it's trusted. Returns whether it
    /// went out.
    @discardableResult
    func sendSecurely(_ message: SyncMessage, to peer: DeviceID) -> Bool {
        guard isTrusted(peer) else { return false }
        return sendSealed(message, to: peer)
    }

    /// Sends `message` sealed to every trusted peer.
    func broadcastSecurely(_ message: SyncMessage) {
        for id in trustedPeerIDs { sendSealed(message, to: id) }
    }

    // MARK: - Break mirroring

    /// Mirrors breaks between this Mac and trusted Macs that support it. Call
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
    /// breaks, and only sealed; older builds and unpaired Macs never see them.
    private func sendBreakEvent(_ event: SyncEvent, to peer: DeviceID?) {
        let targets = peer.map { [$0] } ?? records.keys.sorted()
        for id in targets where records[id]?.capabilities.contains(SyncBreakMirror.capability) == true {
            sendSecurely(.event(event), to: id)
        }
    }

    // MARK: - Tick

    /// One second of sync time: peer timeouts, the pairing deadline, then
    /// heartbeats every `heartbeatIntervalTicks`. Driven by a timer in the
    /// app, by hand in tests.
    func syncTick() {
        guard isRunning else { return }
        tickCount += 1

        for id in records.keys.sorted() {
            guard var record = records[id], record.isConnected else { continue }
            if record.secure != nil, !record.isAuthenticated, !record.failedVerification,
               activePairing?.peer != id, tickCount - record.sessionTick >= Self.verificationTimeoutTicks {
                // The key IDs matched, but no sealed hello opened in time.
                record.failedVerification = true
                records[id] = record
            }
            // Paired Macs with a session send heartbeats every 2 s; others
            // (unpaired, mis-paired or incompatible) only keepalive hellos,
            // and a pairing in progress has its own deadline.
            let silence = tickCount - record.lastHeardTick
            if record.secure == nil {
                // A pairing in progress has its own deadline, but still
                // keeps the connection alive: the other Mac may hold this
                // Mac's Pair Again request for minutes.
                if activePairing?.peer == id || silence < Self.unpairedTimeoutTicks {
                    if tickCount - record.lastSentTick >= Self.unpairedKeepaliveTicks {
                        sendClear(.hello(makeHello(for: id)), to: id)
                    }
                    continue
                }
            } else if silence < Self.peerTimeoutTicks {
                continue
            }
            // Gone quiet: the connection is probably dead (sleep, network
            // change). Drop it; the transport redials while Bonjour still
            // lists the peer.
            record.isConnected = false
            record.resetConnection()
            records[id] = record
            pruneIfGone(id)
            transport.disconnect(id)
        }

        if let active = activePairing, tickCount >= active.deadlineTick {
            failPairing(.timedOut, notifyPeer: true)
        } else if let active = activePairing, tickCount >= active.armedAtTick, pairing?.canRespond == false {
            pairing?.canRespond = true
        }

        if tickCount % Self.heartbeatIntervalTicks == 0 {
            let recipients = records.keys.sorted().filter(receivesPresence)
            if !recipients.isEmpty {
                let heartbeat = SyncHeartbeat(countdown: countdown())
                for id in recipients { sendSealed(.heartbeat(heartbeat), to: id) }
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
            records[id]?.resetConnection()
            records[id]?.localNonce = SyncCrypto.randomBytes(SyncCrypto.nonceLength)
            records[id]?.lastHeardTick = tickCount
            records[id]?.lastSentTick = tickCount
            sendClear(.hello(makeHello(for: id)), to: id)

        case .disconnected(let id):
            records[id]?.isConnected = false
            records[id]?.resetConnection()
            pairingPeerGone(id)
            pruneIfGone(id)

        case .received(let envelope):
            receive(envelope)

        case .networkStatus(let status):
            if networkStatus != status { networkStatus = status }
            return
        }
        publishPeers()
    }

    private func receive(_ envelope: SyncEnvelope) {
        let id = envelope.sender
        guard id != localID, var record = records[id], record.isConnected else { return }
        record.lastHeardTick = tickCount

        if case .sealed(let box) = envelope.payload {
            guard var secure = record.secure else {
                // A Mac that still thinks it's paired with this one; nothing
                // here can read it.
                if paired[id] == nil { record.sentSealedUnpaired = true }
                records[id] = record
                return
            }
            let message: SyncMessage
            do {
                message = try secure.open(box, v: envelope.v)
            } catch {
                // Tampered, replayed, or the wrong key. Before the channel
                // is authenticated, the pairing needs attention (on screen
                // only: anyone can send a frame that doesn't open).
                if !record.isAuthenticated { records[id]?.failedVerification = true }
                rejectConnection(id)
                return
            }
            record.secure = secure
            let firstAuthenticated = !record.isAuthenticated
            record.isAuthenticated = true
            record.failedVerification = false
            records[id] = record
            if firstAuthenticated { transport.markAuthenticated(id) }
            receiveTrusted(message, from: id, firstAuthenticated: firstAuthenticated)
            return
        }

        guard !record.isAuthenticated else {
            // Once a connection is authenticated, everything on it is sealed.
            rejectConnection(id)
            return
        }
        records[id] = record
        receiveClear(envelope.payload, from: id)
    }

    /// Cleartext from a Mac that isn't (yet) authenticated on this connection.
    private func receiveClear(_ message: SyncMessage, from id: DeviceID) {
        guard var record = records[id] else { return }
        switch message {
        case .hello(let hello):
            let isFirst = !record.helloReceived
            record.helloName = Self.cleaned(hello.name)
            record.appVersion = Self.cleaned(hello.appVersion)
            record.capabilities = hello.capabilities
            record.helloReceived = true
            let remote = hello.minProtocolVersion...max(hello.minProtocolVersion, hello.protocolVersion)
            record.isIncompatible = SyncProtocol.negotiate(local: supportedVersions, remote: remote) == nil
            if !record.isIncompatible { record.wasOnline = true }
            if isFirst {
                // Nonce and key ID are fixed for the life of the connection.
                let nonce = hello.nonce.flatMap { Data(base64Encoded: $0) }
                record.remoteNonce = nonce?.count == SyncCrypto.nonceLength ? nonce : nil
                record.remoteKeyID = hello.keyID
                record.canPair = record.remoteNonce != nil && hello.capabilities.contains("pairing")
            }
            records[id] = record
            if isFirst && !record.isIncompatible { establishSession(with: id) }

        case .goodbye:
            // Anyone can claim a paired Mac's ID in the clear; a paired Mac
            // says goodbye sealed, or its connection just closes.
            guard paired[id] == nil else { break }
            records[id] = nil
            pairingPeerGone(id)

        case .pairing(let step):
            receivePairing(step, from: id)

        default:
            // Presence, break events, unpair and anything newer only count
            // sealed, from a trusted Mac. Cleartext ones are ignored.
            break
        }
    }

    /// An inner message that opened on an authenticated connection: `id` is
    /// trusted. New message types for paired Macs are handled here.
    private func receiveTrusted(_ message: SyncMessage, from id: DeviceID, firstAuthenticated: Bool) {
        guard var record = records[id] else { return }
        switch message {
        case .hello(let hello):
            record.helloName = Self.cleaned(hello.name)
            record.appVersion = Self.cleaned(hello.appVersion)
            record.capabilities = hello.capabilities
            records[id] = record
            // A rename on the other Mac carries over to the pairing.
            if let name = record.helloName, var entry = paired[id], entry.name != name {
                entry.name = name
                paired[id] = entry
                savePairings()
            }

        case .heartbeat(let heartbeat):
            record.countdown = heartbeat.countdown
            record.countdownTick = tickCount
            records[id] = record

        case .event(let event):
            // Only ever reached through a sealed frame that opened.
            if isTrusted(id) { breakMirror?.receive(event, from: id) }

        case .goodbye:
            records[id] = nil

        case .unpair:
            forgetPairing(id)

        case .pairing, .sealed, .unknown:
            // Not valid inside a sealed frame, or newer than this build.
            break
        }

        if firstAuthenticated && receivesPresence(id) {
            // Answer right away so the other Mac shows this countdown
            // without waiting for the next beat.
            sendSealed(.heartbeat(SyncHeartbeat(countdown: countdown())), to: id)
        }
    }

    /// Authentication failed: drop the connection (the transport redials).
    private func rejectConnection(_ id: DeviceID) {
        if var record = records[id] {
            // Ignore anything already queued from this connection.
            record.isConnected = false
            record.resetConnection()
            records[id] = record
        }
        pairingPeerGone(id)
        transport.disconnect(id)
    }

    /// Sets up the encrypted channel once both Macs have each other's nonce
    /// and hold the same pairing key, and proves this side with a sealed hello.
    private func establishSession(with id: DeviceID) {
        guard let localID, var record = records[id], record.isConnected, record.secure == nil,
              paired[id] != nil, let key = pairingKeys[id],
              let localNonce = record.localNonce, let remoteNonce = record.remoteNonce,
              record.remoteKeyID == SyncCrypto.keyID(for: key) else { return }
        record.secure = SyncSecureChannel(pairingKey: key, localID: localID, remoteID: id,
                                          localNonce: localNonce, remoteNonce: remoteNonce)
        record.sessionTick = tickCount
        records[id] = record
        sendSealed(.hello(makeHello(for: id)), to: id)
    }

    // MARK: - Pairing

    /// Whether the Pair (or Pair Again) button for `id` should be enabled.
    func canPair(with id: DeviceID) -> Bool {
        guard isRunning, activePairing == nil, let record = records[id] else { return false }
        // A paired Mac can only be paired again when the pairing needs
        // attention, never while its channel works.
        if paired[id] != nil && pairingProblem(record) == nil { return false }
        return record.isConnected && record.helloReceived && record.canPair
            && !record.isIncompatible && !record.isAuthenticated
    }

    /// Starts pairing with a nearby Mac (Pair), or again with a paired one
    /// whose pairing needs attention (Pair Again). A Mac that isn't paired
    /// with this one prompts its user; once they accept, both Macs show a
    /// code to compare. A Mac that is paired with this one never prompts: its
    /// request waits there (`pairAgainWaitTicks`) until its user chooses Pair
    /// Again too, and the codes appear. Choosing Pair Again here while that
    /// Mac's request waits answers it the same way, so the two clicks meet
    /// in either order. A Mac on an older glance that's paired with this one
    /// turns requests down, so for that one this waits for its request.
    func pair(with id: DeviceID) {
        guard let localID, canPair(with: id), let record = records[id] else { return }
        // A session on this connection never proved the key (canPair rules
        // out an authenticated one). It gives way, so the pairing's own
        // deadline applies instead of the heartbeat timeout.
        records[id]?.secure = nil
        if let held = record.heldPairingRequest {
            records[id]?.heldPairingRequest = nil
            if tickCount < held.expiresAtTick + Self.pairAgainGraceTicks {
                respond(to: id, commitment: held.commitment, startedHere: true)
                publishPeers()
                return
            }
        }
        // The other Mac says it holds a pairing with this one, so it won't
        // prompt: its user has to choose Pair Again there.
        let isPairAgain = record.remoteKeyID != nil
        if olderGlanceHoldsPairing(record) {
            activePairing = ActivePairing(peer: id, role: .responder, peerCommitment: nil, session: nil,
                                          deadlineTick: tickCount + Self.pairAgainWaitTicks,
                                          armedAtTick: tickCount + Self.pairingArmTicks, startedHere: true)
            pairing = SyncPairingState(peer: id, peerName: displayName(id), role: .responder,
                                       phase: .waitingForPeer, isPairAgain: true)
            publishPeers()
            return
        }
        // Either Mac holding a pairing means the other may hold the request.
        let waitsForPairAgain = isPairAgain || paired[id] != nil
        let wait = waitsForPairAgain ? Self.pairAgainWaitTicks + 2 * Self.pairAgainGraceTicks : Self.pairingTimeoutTicks
        let session = SyncPairingSession(role: .initiator, localID: localID, peerID: id)
        activePairing = ActivePairing(peer: id, role: .initiator, peerCommitment: nil, session: session,
                                      deadlineTick: tickCount + wait,
                                      armedAtTick: tickCount + Self.pairingArmTicks, startedHere: true,
                                      waitsForPairAgain: waitsForPairAgain)
        pairing = SyncPairingState(peer: id, peerName: displayName(id), role: .initiator, phase: .waitingForPeer,
                                   isPairAgain: isPairAgain)
        sendClear(.pairing(.request(commitment: session.commitment)), to: id)
        publishPeers()
    }

    /// The user accepted another Mac's request.
    func acceptPairingRequest() {
        guard let active = activePairing, active.role == .responder, active.session == nil,
              let commitment = active.peerCommitment,
              pairing?.phase == .incomingRequest, pairing?.canRespond == true else { return }
        respond(to: active.peer, commitment: commitment, startedHere: false)
    }

    /// Answers `id`'s request with this Mac's key and nonce.
    private func respond(to id: DeviceID, commitment: Data, startedHere: Bool) {
        guard let localID else { return }
        let session = SyncPairingSession(role: .responder, localID: localID, peerID: id, peerCommitment: commitment)
        if startedHere {
            activePairing = ActivePairing(peer: id, role: .responder, peerCommitment: commitment, session: session,
                                          deadlineTick: tickCount + Self.pairingTimeoutTicks,
                                          armedAtTick: tickCount + Self.pairingArmTicks, startedHere: true)
            pairing = SyncPairingState(peer: id, peerName: displayName(id), role: .responder, phase: .waitingForPeer)
        } else {
            activePairing?.session = session
            pairing?.phase = .waitingForPeer
        }
        sendClear(.pairing(.response(publicKey: session.publicKey, nonce: session.nonce)), to: id)
    }

    /// The user says the code on this Mac matches the one on the other.
    func confirmPairingCode() {
        guard var active = activePairing, case .comparing(let code)? = pairing?.phase,
              pairing?.canRespond == true, let mac = active.session?.confirmationMAC,
              let key = active.session?.pairingKey else { return }
        // Never replace a pairing this Mac's user didn't choose to replace
        // (requests from paired Macs only go ahead through Pair Again here).
        // A key left in the store by a pairing that never finished is no
        // pairing; it's overwritten, and put back if this one fails too.
        if paired[active.peer] != nil && !active.startedHere {
            failPairing(.verificationFailed, notifyPeer: true)
            return
        }
        // Keep the key first, and only then tell the other Mac the codes
        // match: if this Mac can't store it, neither Mac ends up paired.
        active.previousKey = keyStore.key(for: active.peer)
        do {
            try keyStore.setKey(key, for: active.peer)
        } catch {
            failPairing(.couldNotSave, notifyPeer: true)
            return
        }
        active.keyWritten = true
        active.localConfirmed = true
        activePairing = active
        sendClear(.pairing(.confirm(mac: mac)), to: active.peer)
        if active.peerConfirmed {
            completePairing()
        } else {
            pairing?.phase = .waitingForPeerConfirmation(code: code)
        }
    }

    /// Cancels the pairing in progress (telling the other Mac), ignores an
    /// incoming request, or dismisses a finished pairing.
    func cancelPairing() {
        if let active = activePairing {
            sendClear(.pairing(.cancel), to: active.peer)
            if active.role == .responder && !active.startedHere { startPairingCooldown() }
        }
        activePairing = nil
        pairing = nil
        publishPeers()
    }

    /// Forgets a paired Mac, and tells it to forget this one if connected.
    func unpair(_ id: DeviceID) {
        guard paired[id] != nil || pairingKeys[id] != nil else { return }
        if records[id]?.secure != nil {
            sendSealed(.unpair, to: id)
        }
        forgetPairing(id)
        publishPeers()
    }

    private func receivePairing(_ step: SyncPairingMessage, from id: DeviceID) {
        guard let record = records[id], record.helloReceived, record.canPair, !record.isIncompatible else { return }
        if case .request(let commitment) = step {
            receivePairingRequest(commitment: commitment, from: id)
            return
        }
        if case .cancel = step { records[id]?.heldPairingRequest = nil }
        // Anything else belongs to the pairing in progress with this Mac.
        guard var active = activePairing, active.peer == id else {
            // An answer to a request this Mac no longer has (Pair Again
            // there just as it ran out here): say so, so that Mac stops
            // waiting.
            if case .response = step { sendClear(.pairing(.cancel), to: id) }
            return
        }

        switch step {
        case .request:
            break

        case .response(let publicKey, let nonce):
            guard active.role == .initiator, var session = active.session,
                  (try? session.receiveResponse(publicKey: publicKey, nonce: nonce)) != nil,
                  let code = session.code else {
                return failPairing(.verificationFailed, notifyPeer: true)
            }
            active.session = session
            // Answered after a long wait: the codes get the usual time.
            if active.waitsForPairAgain { active.deadlineTick = tickCount + Self.pairingTimeoutTicks }
            activePairing = active
            sendClear(.pairing(.reveal(publicKey: session.publicKey, nonce: session.nonce)), to: id)
            showCode(code)

        case .reveal(let publicKey, let nonce):
            guard active.role == .responder, var session = active.session,
                  (try? session.receiveReveal(publicKey: publicKey, nonce: nonce)) != nil,
                  let code = session.code else {
                return failPairing(.verificationFailed, notifyPeer: true)
            }
            active.session = session
            activePairing = active
            showCode(code)

        case .confirm(let mac):
            guard let session = active.session, session.hasSecret, !active.peerConfirmed,
                  session.isValidPeerConfirmation(mac) else {
                return failPairing(.verificationFailed, notifyPeer: true)
            }
            active.peerConfirmed = true
            activePairing = active
            if active.localConfirmed { completePairing() }

        case .cancel:
            let reason: SyncPairingFailure =
                active.role == .initiator && pairing?.phase == .waitingForPeer ? .declined : .cancelled
            failPairing(reason, notifyPeer: false)

        case .unknown:
            break
        }
    }

    private func receivePairingRequest(commitment: Data, from id: DeviceID) {
        guard let localID, commitment.count == SHA256.byteCount else {
            sendClear(.pairing(.cancel), to: id)
            return
        }
        if let active = activePairing, active.peer == id, active.awaitsRequest {
            // Pair Again here is waiting for this request (the other Mac
            // runs an older glance): answer it, as this Mac's user chose to.
            respond(to: id, commitment: commitment, startedHere: true)
            return
        }
        if let active = activePairing, active.peer == id, active.role == .initiator,
           active.session?.hasSecret == false {
            // Both users chose to pair these two Macs at the same moment.
            // The lower DeviceID's request goes ahead and the other Mac
            // answers it, as if its user had accepted: they already chose to.
            // Neither cancels, which would end the other's attempt.
            if id < localID { respond(to: id, commitment: commitment, startedHere: true) }
            return
        }
        // A Mac already paired with this one gets no prompt: anyone on the
        // network can claim its ID, so only this Mac's user can start a
        // re-pair. The request waits for them to choose Pair Again for it,
        // as long as the Mac that sent it waits for an answer.
        if paired[id] != nil {
            guard activePairing == nil else {
                sendClear(.pairing(.cancel), to: id)
                return
            }
            records[id]?.heldPairingRequest = HeldPairingRequest(commitment: commitment,
                                                                 expiresAtTick: tickCount + Self.pairAgainWaitTicks)
            return
        }
        // One at a time, and a quiet spell after this Mac turned one down,
        // so requests from the network can't pile up on the user.
        let promptAllowed = lastPairingPromptTick.map { tickCount - $0 >= Self.pairingPromptIntervalTicks } ?? true
        guard activePairing == nil, promptAllowed, tickCount >= pairingCooldownUntilTick else {
            sendClear(.pairing(.cancel), to: id)
            return
        }
        lastPairingPromptTick = tickCount
        activePairing = ActivePairing(peer: id, role: .responder, peerCommitment: commitment, session: nil,
                                      deadlineTick: tickCount + Self.pairingTimeoutTicks,
                                      armedAtTick: tickCount + Self.pairingArmTicks, startedHere: false)
        pairing = SyncPairingState(peer: id, peerName: displayName(id), role: .responder, phase: .incomingRequest)
    }

    /// Both users confirmed and both confirmations checked out: store the key
    /// and switch this connection to the encrypted channel.
    private func completePairing() {
        // Both confirmed; the key was stored before this Mac confirmed.
        guard let active = activePairing, active.keyWritten, let key = active.session?.pairingKey else { return }
        activePairing = nil
        unansweredPairingRequests = 0
        pairingKeys[active.peer] = key
        paired[active.peer] = SyncPairedPeer(id: active.peer, name: displayName(active.peer), pairedAt: now())
        savePairings()
        publishPairedIDs()
        records[active.peer]?.heldPairingRequest = nil
        records[active.peer]?.remoteKeyID = SyncCrypto.keyID(for: key)
        records[active.peer]?.failedVerification = false
        // A session under the old key (Pair Again after one that couldn't
        // verify) gives way to one under the new key.
        records[active.peer]?.secure = nil
        pairing?.phase = .paired
        establishSession(with: active.peer)
        publishPeers()
    }

    private func failPairing(_ reason: SyncPairingFailure, notifyPeer: Bool) {
        guard let active = activePairing else { return }
        activePairing = nil
        rollBackKey(active)
        if notifyPeer { sendClear(.pairing(.cancel), to: active.peer) }
        let unanswered = pairing?.phase == .incomingRequest
        if active.role == .responder && !active.awaitsRequest
            && (unanswered || reason == .verificationFailed || reason == .timedOut) {
            startPairingCooldown()
        }
        if unanswered {
            // Nobody here answered yet: the prompt just goes away.
            pairing = nil
        } else {
            pairing?.phase = .failed(reason)
        }
    }

    /// Undoes `confirmPairingCode`'s key write for a pairing that didn't finish.
    private func rollBackKey(_ active: ActivePairing) {
        guard active.keyWritten else { return }
        if let previous = active.previousKey {
            try? keyStore.setKey(previous, for: active.peer)
        } else {
            keyStore.removeKey(for: active.peer)
        }
    }

    private func pairingPeerGone(_ id: DeviceID) {
        guard activePairing?.peer == id else { return }
        failPairing(.connectionLost, notifyPeer: false)
    }

    private func startPairingCooldown() {
        unansweredPairingRequests += 1
        let doublings = min(unansweredPairingRequests - 1, 8)
        pairingCooldownUntilTick = tickCount + min(Self.pairingCooldownTicks << doublings, Self.maxPairingCooldownTicks)
    }

    /// Puts the code on screen; Codes Match takes answers once it's armed.
    private func showCode(_ code: String) {
        activePairing?.armedAtTick = tickCount + Self.pairingArmTicks
        pairing?.phase = .comparing(code: code)
        pairing?.canRespond = false
    }

    // MARK: - Stored pairings

    /// Tells the transport which Macs always get a place in its tables.
    private func publishPairedIDs() {
        transport.setPreferredPeers(Set(paired.keys))
    }

    private func loadPairings() {
        paired = Dictionary(pairedPeerStore.load().map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        pairingKeys = [:]
        for id in paired.keys {
            if let key = keyStore.key(for: id) { pairingKeys[id] = key }
        }
    }

    private func savePairings() {
        pairedPeerStore.save(paired.values.sorted { $0.pairedAt < $1.pairedAt })
    }

    private func forgetPairing(_ id: DeviceID) {
        keyStore.removeKey(for: id)
        pairingKeys[id] = nil
        if paired.removeValue(forKey: id) != nil {
            savePairings()
            publishPairedIDs()
        }
        if var record = records[id] {
            record.secure = nil
            record.isAuthenticated = false
            record.countdown = nil
            record.remoteKeyID = nil
            record.failedVerification = false
            record.heldPairingRequest = nil
            records[id] = record
        }
        pruneIfGone(id)
    }

    // MARK: - Helpers

    /// Whether this Mac's countdown goes to `id`: only a trusted, compatible
    /// Mac. Unpaired Macs get hello only, never heartbeats.
    private func receivesPresence(_ id: DeviceID) -> Bool {
        guard let record = records[id] else { return false }
        return record.isConnected && record.helloReceived && !record.isIncompatible && isTrusted(id)
    }

    /// What's wrong with the pairing with `record`'s Mac, judged from its
    /// current connection, if anything (see `SyncPairingProblem`). Built from
    /// what it says in the clear, which anyone could forge for its ID, so
    /// this feeds the Sync tab and Pair Again and nothing else.
    private func pairingProblem(_ record: PeerRecord) -> SyncPairingProblem? {
        guard record.isConnected, record.helloReceived, record.canPair, !record.isIncompatible,
              !record.isAuthenticated else { return nil }
        guard paired[record.id] != nil else {
            return record.remoteKeyID != nil || record.sentSealedUnpaired ? .unfinishedHere : nil
        }
        guard let key = pairingKeys[record.id] else { return .missingKey }
        guard let remoteKeyID = record.remoteKeyID else { return .notPairedThere }
        guard remoteKeyID == SyncCrypto.keyID(for: key) else { return .keysDontMatch }
        return record.failedVerification ? .couldNotVerify : nil
    }

    /// Whether `record`'s Mac says it holds a pairing with this one but runs
    /// a glance from before Pair Again, which turns down requests from Macs
    /// it's paired with. From its cleartext hello, so it only changes the
    /// Sync tab and whether Pair Again sends a request or waits for one.
    private func olderGlanceHoldsPairing(_ record: PeerRecord) -> Bool {
        record.isConnected && record.helloReceived && record.remoteKeyID != nil
            && !record.capabilities.contains(Self.pairAgainCapability)
    }

    private func status(of record: PeerRecord?, isPaired: Bool) -> SyncPeer.Status {
        guard let record else { return .offline }
        if record.isIncompatible { return .needsUpdate }
        if record.isConnected && record.helloReceived {
            guard record.canPair else { return .needsUpdate }
            guard isPaired else { return .online }
            if record.isAuthenticated { return .online }
            return pairingProblem(record) == nil ? .connecting : .needsPairing
        }
        if isPaired && !record.isAdvertised && !record.isConnected { return .offline }
        return record.wasOnline ? .unreachable : .connecting
    }

    /// Creates a record for `id` if there's room. Returns whether one exists.
    /// Paired Macs are always admitted. Other Macs share `maxPeers` places;
    /// when those are full, one that isn't connected (only advertised) and
    /// was heard from least recently makes room.
    private func ensureRecord(_ id: DeviceID) -> Bool {
        if records[id] != nil { return true }
        if paired[id] == nil {
            let unpaired = records.values.filter { paired[$0.id] == nil }
            if unpaired.count >= Self.maxPeers {
                let idle = unpaired.filter { !$0.isConnected && activePairing?.peer != $0.id }
                guard let evict = idle.min(by: { ($0.lastHeardTick, $0.id) < ($1.lastHeardTick, $1.id) }) else {
                    return false
                }
                records[evict.id] = nil
            }
        }
        records[id] = PeerRecord(id: id, lastHeardTick: tickCount)
        return true
    }

    /// Strings from other Macs, made safe to display; nil if nothing's left.
    private static func cleaned(_ string: String) -> String? {
        let clean = SyncDeviceName.sanitize(string)
        return clean.isEmpty ? nil : clean
    }

    private func displayName(_ id: DeviceID) -> String {
        records[id]?.helloName ?? records[id]?.advertisedName ?? paired[id]?.name ?? "Mac"
    }

    private func pruneIfGone(_ id: DeviceID) {
        guard let record = records[id], !record.isAdvertised, !record.isConnected else { return }
        records[id] = nil
    }

    /// Sealed once this connection has a session, in the clear before.
    private func send(_ message: SyncMessage, to peer: DeviceID) {
        if records[peer]?.secure != nil {
            sendSealed(message, to: peer)
        } else {
            sendClear(message, to: peer)
        }
    }

    private func sendClear(_ message: SyncMessage, to peer: DeviceID) {
        guard let localID else { return }
        records[peer]?.lastSentTick = tickCount
        transport.send(SyncEnvelope(sender: localID, payload: message), to: peer)
    }

    @discardableResult
    private func sendSealed(_ message: SyncMessage, to peer: DeviceID) -> Bool {
        guard let localID, var secure = records[peer]?.secure else { return false }
        guard let box = try? secure.seal(message) else { return false }
        records[peer]?.secure = secure
        records[peer]?.lastSentTick = tickCount
        transport.send(SyncEnvelope(sender: localID, payload: .sealed(box)), to: peer)
        return true
    }

    private func makeHello(for peer: DeviceID) -> SyncHello {
        SyncHello(name: deviceName, appVersion: appVersion,
                  protocolVersion: supportedVersions.upperBound,
                  minProtocolVersion: supportedVersions.lowerBound,
                  capabilities: Self.capabilities + (breakMirror == nil ? [] : [SyncBreakMirror.capability]),
                  nonce: records[peer]?.localNonce?.base64EncodedString(),
                  keyID: paired[peer] != nil ? pairingKeys[peer].map(SyncCrypto.keyID(for:)) : nil)
    }

    private func advertisement(for id: DeviceID) -> SyncAdvertisement {
        SyncAdvertisement(deviceID: id, name: deviceName, appVersion: appVersion,
                          protocolVersion: supportedVersions.upperBound)
    }

    private func publishPeers() {
        guard isRunning else {
            if !peers.isEmpty { peers = [] }
            return
        }
        let ids = Set(records.keys).union(paired.keys)
        let list = ids.map { id -> SyncPeer in
            let record = records[id]
            let entry = paired[id]
            let status = status(of: record, isPaired: entry != nil)
            var countdown: SyncCountdown?
            if let record, entry != nil, status == .online {
                countdown = record.countdown?.advanced(by: tickCount - record.countdownTick)
            }
            return SyncPeer(
                id: id,
                name: entry?.name ?? record?.helloName ?? record?.advertisedName ?? "Mac",
                appVersion: record?.appVersion,
                status: status,
                countdown: countdown,
                isPaired: entry != nil,
                pairedAt: entry?.pairedAt,
                pairingProblem: record.flatMap(pairingProblem),
                olderGlanceHoldsPairing: record.map(olderGlanceHoldsPairing) ?? false
            )
        }.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        if list != peers { peers = list }
    }
}
