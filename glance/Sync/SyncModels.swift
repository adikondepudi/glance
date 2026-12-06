import Foundation
import SystemConfiguration

// Wire types for syncing with the user's other Macs over the local network.
//
// Everything on the wire is a length-prefixed JSON `SyncEnvelope` (see
// SyncFraming.swift). Compatibility rules:
// - The envelope keys `v`, `sender` and `payload`, and the `type` key inside
//   `payload`, are frozen across protocol versions, so any two builds can
//   always read each other's hello and decide whether they can talk.
// - Within one protocol version, evolution is additive only: new message
//   types decode as `.unknown` on older builds (and are ignored), new fields
//   must be optional, and unknown JSON keys are ignored.
// - Nothing on the wire is used as a wall-clock time. Countdowns are
//   durations; the one timestamp, a break's `startedAt`, is only a
//   tiebreak (see SyncBreakStart).
//
// Wire format (protocol v1, with pairing):
//
//   frame    = uint32 big-endian length ‖ UTF-8 JSON envelope
//   envelope = {"v": 1, "sender": "<DeviceID>", "payload": <message>}
//   message  = {"type": "<name>", "<name>": {...body}}     bodyless: {"type": "<name>"}
//
// In the clear, only these:
//   hello    {name, appVersion, protocolVersion, minProtocolVersion, capabilities,
//             nonce: base64 of 32 random bytes, fresh for every connection,
//             keyID: hex of the first 8 bytes of HMAC-SHA256(pairingKey, "glance-sync v1 key id"),
//                    sent only to a Mac the sender holds a pairing key for}
//   pairing  {step: "request" | "response" | "reveal" | "confirm" | "cancel", ...}
//            (see SyncPairing.swift)
//   goodbye  to Macs that aren't paired
//
// Everything else goes only to paired Macs, sealed:
//   sealed   {counter: UInt64, box: base64(ChaChaPoly ciphertext ‖ 16-byte tag)}
//     key       per direction, per connection (SyncCrypto.sessionKeys):
//               HKDF-SHA256(pairingKey, salt: nonce of lower DeviceID ‖ nonce of higher,
//                           info: "glance-sync v1 session <sender>><receiver>")
//     nonce     4 zero bytes ‖ counter, big-endian; counter is 1, 2, 3, … per direction
//     aad       "glance-sync v1 sealed|<v>|<sender>"
//     plaintext JSON of an inner message: hello (first, proves the key), heartbeat,
//               event (break mirroring, SyncBreakMirror.swift), goodbye, unpair,
//               or newer types (ignored when unknown)
//   Both sides send a sealed hello as soon as they have the other's nonce;
//   the first sealed frame that opens marks the channel authenticated. After
//   that, a frame that fails to open, a counter at or below the last one
//   accepted, or any cleartext message drops the connection.
//
// M1 builds see "pairing" and "sealed" as unknown types and ignore them: an
// M1 Mac lists an M2 Mac as connected with no countdown, and an M2 Mac lists
// an M1 Mac as needing an update. The envelope's `auth` field stays reserved
// and is never sent.

// MARK: - Protocol version

enum SyncProtocol {
    /// Newest protocol version this build speaks.
    static let version = 1
    /// Oldest protocol version this build can still speak.
    static let minimumVersion = 1
    static var supportedVersions: ClosedRange<Int> { minimumVersion...version }

    /// Highest version both sides speak, or nil when the ranges don't overlap
    /// (one of the two Macs needs a glance update before they can sync).
    static func negotiate(local: ClosedRange<Int>, remote: ClosedRange<Int>) -> Int? {
        let version = min(local.upperBound, remote.upperBound)
        return version >= max(local.lowerBound, remote.lowerBound) ? version : nil
    }
}

// MARK: - Device identity

/// A Mac's sync identity: a random UUID minted the first time sync is turned
/// on and kept in UserDefaults. Encoded as a lowercase UUID string, and
/// ordered by that string, so every Mac agrees on which of two IDs is lower.
struct DeviceID: Hashable, Comparable, Codable, CustomStringConvertible {
    let rawValue: String

    init(_ uuid: UUID) {
        rawValue = uuid.uuidString.lowercased()
    }

    init?(_ string: String) {
        guard let uuid = UUID(uuidString: string) else { return nil }
        self.init(uuid)
    }

    init(from decoder: Decoder) throws {
        let string = try decoder.singleValueContainer().decode(String.self)
        guard let id = DeviceID(string) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "DeviceID is not a UUID"))
        }
        self = id
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    static func < (lhs: DeviceID, rhs: DeviceID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var description: String { rawValue }
}

enum SyncIdentity {
    static let deviceIDKey = "syncDeviceID"

    /// This Mac's DeviceID, minted and persisted on first use.
    static func deviceID(in defaults: UserDefaults = .standard) -> DeviceID {
        if let stored = defaults.string(forKey: deviceIDKey), let id = DeviceID(stored) {
            return id
        }
        let id = DeviceID(UUID())
        defaults.set(id.rawValue, forKey: deviceIDKey)
        return id
    }
}

enum SyncDeviceName {
    static let maxLength = 63

    /// The name other Macs see: the user's custom name if set, otherwise the
    /// Computer Name from System Settings > General > Sharing.
    static func resolve(custom: String) -> String {
        let trimmed = sanitize(custom)
        return trimmed.isEmpty ? computerName : trimmed
    }

    static var computerName: String {
        // SCDynamicStore is a fast local lookup (Host.current() can block on DNS).
        let name = SCDynamicStoreCopyComputerName(nil, nil) as String?
        let cleaned = sanitize(name ?? "")
        return cleaned.isEmpty ? "Mac" : cleaned
    }

    /// Names arrive from other machines on the network: keep them to one short
    /// printable line.
    static func sanitize(_ name: String) -> String {
        let printable = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let trimmed = String(String.UnicodeScalarView(printable))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(maxLength))
    }
}

// MARK: - Discovery

/// What a Mac publishes in its Bonjour TXT record, readable before connecting.
struct SyncAdvertisement: Equatable {
    var deviceID: DeviceID
    var name: String
    var appVersion: String
    var protocolVersion: Int

    init(deviceID: DeviceID, name: String, appVersion: String, protocolVersion: Int = SyncProtocol.version) {
        self.deviceID = deviceID
        self.name = name
        self.appVersion = appVersion
        self.protocolVersion = protocolVersion
    }

    /// TXT keys: `v` protocol version, `id` DeviceID, `name` device name,
    /// `app` marketing version.
    var txtFields: [String: String] {
        ["v": String(protocolVersion), "id": deviceID.rawValue, "name": name, "app": appVersion]
    }

    init?(txtFields fields: [String: String]) {
        guard let idString = fields["id"], let id = DeviceID(idString) else { return nil }
        deviceID = id
        name = SyncDeviceName.sanitize(fields["name"] ?? "")
        appVersion = SyncDeviceName.sanitize(fields["app"] ?? "")
        protocolVersion = fields["v"].flatMap { Int($0) } ?? 0
    }
}

// MARK: - Envelope

struct SyncEnvelope: Equatable {
    /// Protocol version this envelope was written in.
    let v: Int
    let sender: DeviceID
    let payload: SyncMessage
    /// Reserved; never sent. Authentication travels in `SyncMessage.sealed`
    /// instead. Decoded leniently so a later build can reshape it freely.
    var auth: SyncEnvelopeAuth?

    init(v: Int = SyncProtocol.version, sender: DeviceID, payload: SyncMessage, auth: SyncEnvelopeAuth? = nil) {
        self.v = v
        self.sender = sender
        self.payload = payload
        self.auth = auth
    }
}

extension SyncEnvelope: Codable {
    private enum CodingKeys: String, CodingKey { case v, sender, payload, auth }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        v = try container.decode(Int.self, forKey: .v)
        sender = try container.decode(DeviceID.self, forKey: .sender)
        payload = try container.decode(SyncMessage.self, forKey: .payload)
        auth = try? container.decodeIfPresent(SyncEnvelopeAuth.self, forKey: .auth)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(v, forKey: .v)
        try container.encode(sender, forKey: .sender)
        try container.encode(payload, forKey: .payload)
        try container.encodeIfPresent(auth, forKey: .auth)
    }
}

/// Reserved room in the envelope. Unused: paired Macs authenticate with
/// sealed payloads (see the wire format at the top of this file).
struct SyncEnvelopeAuth: Codable, Equatable {
    var keyID: String
    var counter: UInt64
    var tag: String
}

// MARK: - Messages

/// Wire form: `{"type": "<name>", "<name>": {...body}}`. Bodyless messages
/// carry only `type`. Unrecognized types (from newer builds) decode as
/// `.unknown` and are ignored by the receiver.
enum SyncMessage: Equatable {
    /// First message on every connection, in both directions.
    case hello(SyncHello)
    /// Every 2 s to each connected, compatible peer.
    case heartbeat(SyncHeartbeat)
    /// Sync turned off or app quitting: drop me now instead of timing out.
    case goodbye
    /// Sealed only. A discrete transition, e.g. a break starting. Only sent
    /// to trusted peers whose hello lists the matching capability.
    case event(SyncEvent)
    /// One step of pairing, in the clear (SyncPairing.swift).
    case pairing(SyncPairingMessage)
    /// An inner message for a paired Mac, encrypted and authenticated.
    case sealed(SyncSealedBox)
    /// Sealed only: the sender forgot this pairing; forget it too.
    case unpair
    case unknown(type: String)

    var type: String {
        switch self {
        case .hello: return "hello"
        case .heartbeat: return "heartbeat"
        case .goodbye: return "goodbye"
        case .event: return "event"
        case .pairing: return "pairing"
        case .sealed: return "sealed"
        case .unpair: return "unpair"
        case .unknown(let type): return type
        }
    }
}

extension SyncMessage: Codable {
    private enum CodingKeys: String, CodingKey { case type, hello, heartbeat, event, pairing, sealed }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "hello": self = .hello(try container.decode(SyncHello.self, forKey: .hello))
        case "heartbeat": self = .heartbeat(try container.decode(SyncHeartbeat.self, forKey: .heartbeat))
        case "goodbye": self = .goodbye
        case "event":
            // An event this build can't read (a newer shape) is ignored
            // like an unknown type rather than failing the whole envelope.
            if let event = try? container.decode(SyncEvent.self, forKey: .event) {
                self = .event(event)
            } else {
                self = .unknown(type: type)
            }
        case "pairing": self = .pairing(try container.decode(SyncPairingMessage.self, forKey: .pairing))
        case "sealed": self = .sealed(try container.decode(SyncSealedBox.self, forKey: .sealed))
        case "unpair": self = .unpair
        default: self = .unknown(type: type)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        switch self {
        case .hello(let hello): try container.encode(hello, forKey: .hello)
        case .heartbeat(let heartbeat): try container.encode(heartbeat, forKey: .heartbeat)
        case .event(let event): try container.encode(event, forKey: .event)
        case .pairing(let step): try container.encode(step, forKey: .pairing)
        case .sealed(let box): try container.encode(box, forKey: .sealed)
        case .goodbye, .unpair, .unknown: break
        }
    }
}

struct SyncHello: Codable, Equatable {
    var name: String
    var appVersion: String
    /// Newest protocol version the sender speaks.
    var protocolVersion: Int
    /// Oldest protocol version the sender can still speak.
    var minProtocolVersion: Int
    /// Optional features the sender supports, so later features can be
    /// negotiated per peer without a protocol bump. M1 sends ["presence"];
    /// builds that can pair add "pairing", builds that mirror breaks add
    /// "breakMirror".
    var capabilities: [String]
    /// Base64 of this connection's 32-byte session nonce. Absent from M1 builds.
    var nonce: String? = nil
    /// `SyncCrypto.keyID` of the pairing key the sender holds for the
    /// receiver; absent when it holds none.
    var keyID: String? = nil
}

struct SyncHeartbeat: Codable, Equatable {
    /// The sender's own local countdown, read-only.
    var countdown: SyncCountdown
}

/// A read-only snapshot of one Mac's local break countdown. Deliberately
/// coarse: no smart-pause reason, no idle time, no break message.
struct SyncCountdown: Codable, Equatable {
    enum Phase: String, Codable, Equatable {
        case working
        case onBreak
        case paused
        case idle
        case outsideSchedule
        case unknown

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Phase(rawValue: raw) ?? .unknown
        }
    }

    var phase: Phase
    /// `.working`: seconds until the next break. `.onBreak`: seconds left in it.
    var secondsRemaining: Int?
    var isLongBreak: Bool?

    /// Longest countdown another Mac can report; anything outside
    /// 0...maxSeconds is clamped when decoded.
    static let maxSeconds = 7 * 24 * 60 * 60

    init(phase: Phase, secondsRemaining: Int? = nil, isLongBreak: Bool? = nil) {
        self.phase = phase
        self.secondsRemaining = secondsRemaining
        self.isLongBreak = isLongBreak
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        phase = try container.decode(Phase.self, forKey: .phase)
        secondsRemaining = try container.decodeIfPresent(Int.self, forKey: .secondsRemaining)
            .map { min(max($0, 0), Self.maxSeconds) }
        isLongBreak = try container.decodeIfPresent(Bool.self, forKey: .isLongBreak)
    }

    /// Maps this Mac's break state to what other Macs get to see.
    init(state: BreakState, secondsUntilBreak: Int, breakSecondsRemaining: Int) {
        switch state {
        case .working, .reminding:
            self.init(phase: .working, secondsRemaining: max(0, secondsUntilBreak))
        case .onBreak(let isLong):
            self.init(phase: .onBreak, secondsRemaining: max(0, breakSecondsRemaining), isLongBreak: isLong)
        case .paused, .smartPaused:
            // Smart-pause reasons (e.g. a meeting) stay on this Mac.
            self.init(phase: .paused)
        case .idle:
            self.init(phase: .idle)
        case .outsideSchedule:
            self.init(phase: .outsideSchedule)
        }
    }

    /// The countdown `seconds` later, assuming it kept running. Used to keep a
    /// peer's display ticking between heartbeats.
    func advanced(by seconds: Int) -> SyncCountdown {
        guard seconds > 0, let remaining = secondsRemaining,
              phase == .working || phase == .onBreak else { return self }
        var copy = self
        copy.secondsRemaining = remaining > seconds ? remaining - seconds : 0  // never overflows
        return copy
    }

    var displayText: String {
        switch phase {
        case .working:
            let seconds = min(max(secondsRemaining ?? 0, 0), 99 * 3600)
            return String(format: "%d:%02d", seconds / 60, seconds % 60)
        case .onBreak: return String(localized: "On break", comment: "Another Mac's state, shown in the Other Macs list")
        case .paused: return String(localized: "Paused", comment: "Another Mac's state, shown in the Other Macs list")
        case .idle: return String(localized: "Idle", comment: "Another Mac's state, shown in the Other Macs list")
        case .outsideSchedule: return String(localized: "Off schedule", comment: "Another Mac's state, shown in the Other Macs list")
        case .unknown: return "—"
        }
    }
}
