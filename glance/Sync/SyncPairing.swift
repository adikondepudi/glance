import Foundation
import CryptoKit

// Pairing two Macs: X25519 key agreement with commit-then-reveal and a 6-digit
// numeric-comparison code, the Bluetooth LE Secure Connections model.
//
//   initiator (user clicked Pair)              responder (user accepted the prompt)
//   request  {commitment: SHA256(pubI ‖ nonceI)}  →
//                                             ←  response {publicKey: pubR, nonce: nonceR}
//   reveal   {publicKey: pubI, nonce: nonceI}  →   (responder checks the commitment)
//   both show the code; each user clicks "Codes match"
//   confirm  {mac: HMAC(confirmKey, "initiator" ‖ T)} ⇄ confirm {mac: HMAC(confirmKey, "responder" ‖ T)}
//   each side stores the pairing key once its own user confirmed AND the
//   other side's confirmation MAC checked out.
//   cancel   either way, any time: abort, store nothing.
//
// Pair Again uses the same exchange. A Mac that already holds a pairing with
// the other never prompts for its request (anyone can claim a DeviceID in the
// clear); the request waits there for minutes (pairAgainWaitTicks, as long as
// the Mac that sent it waits) until that Mac's user chooses Pair Again for it,
// which answers it, so the two clicks meet in either order. If both users
// choose it at once, the lower DeviceID's request goes ahead. A 1.2 Mac turns
// requests from a paired Mac down (it has no "pairAgain" capability), so Pair
// Again with one sends nothing and answers its request once its user chooses
// Pair Again there. The old key stays in use until the new pairing finishes,
// and is put back if it doesn't (see SyncPairingProblem).
//
// Because the initiator commits before seeing the responder's key and nonce,
// and the responder's nonce is fixed before the initiator reveals, a
// machine-in-the-middle can't grind its keys to make both screens show the
// same code: it gets one 1-in-a-million guess per attempt, and the user sees
// an attempt every time. Nothing here is derived from the code, so a sniffed
// exchange can't be brute-forced offline the way a code-derived key could.

enum SyncPairingRole: String, Equatable {
    case initiator
    case responder
}

// MARK: - Wire

/// `SyncMessage.pairing`, always in the clear. Wire form:
/// `{"step": "request", "commitment": "<base64>"}`, and so on per step.
enum SyncPairingMessage: Equatable {
    case request(commitment: Data)
    case response(publicKey: Data, nonce: Data)
    case reveal(publicKey: Data, nonce: Data)
    case confirm(mac: Data)
    case cancel
    case unknown(step: String)
}

extension SyncPairingMessage: Codable {
    private enum CodingKeys: String, CodingKey { case step, commitment, publicKey, nonce, mac }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let step = try container.decode(String.self, forKey: .step)
        switch step {
        case "request":
            self = .request(commitment: try container.decode(Data.self, forKey: .commitment))
        case "response":
            self = .response(publicKey: try container.decode(Data.self, forKey: .publicKey),
                             nonce: try container.decode(Data.self, forKey: .nonce))
        case "reveal":
            self = .reveal(publicKey: try container.decode(Data.self, forKey: .publicKey),
                           nonce: try container.decode(Data.self, forKey: .nonce))
        case "confirm":
            self = .confirm(mac: try container.decode(Data.self, forKey: .mac))
        case "cancel":
            self = .cancel
        default:
            self = .unknown(step: step)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .request(let commitment):
            try container.encode("request", forKey: .step)
            try container.encode(commitment, forKey: .commitment)
        case .response(let publicKey, let nonce):
            try container.encode("response", forKey: .step)
            try container.encode(publicKey, forKey: .publicKey)
            try container.encode(nonce, forKey: .nonce)
        case .reveal(let publicKey, let nonce):
            try container.encode("reveal", forKey: .step)
            try container.encode(publicKey, forKey: .publicKey)
            try container.encode(nonce, forKey: .nonce)
        case .confirm(let mac):
            try container.encode("confirm", forKey: .step)
            try container.encode(mac, forKey: .mac)
        case .cancel:
            try container.encode("cancel", forKey: .step)
        case .unknown(let step):
            try container.encode(step, forKey: .step)
        }
    }
}

// MARK: - Derivations

/// Everything both Macs saw during one pairing, in a fixed order.
struct SyncPairingTranscript: Equatable {
    var initiator: DeviceID
    var responder: DeviceID
    var initiatorPublicKey: Data
    var responderPublicKey: Data
    var initiatorNonce: Data
    var responderNonce: Data

    /// "glance-sync v1 pairing", then each field as a 2-byte big-endian
    /// length and its bytes: initiator ID, responder ID (lowercase UUID
    /// strings), initiator key, responder key, initiator nonce, responder nonce.
    var bytes: Data {
        var data = Data("glance-sync v1 pairing".utf8)
        let fields = [Data(initiator.rawValue.utf8), Data(responder.rawValue.utf8),
                      initiatorPublicKey, responderPublicKey, initiatorNonce, responderNonce]
        for field in fields {
            data.append(UInt8(truncatingIfNeeded: field.count >> 8))
            data.append(UInt8(truncatingIfNeeded: field.count))
            data.append(field)
        }
        return data
    }
}

/// Every value derived from the X25519 shared secret uses
/// HKDF-SHA256(secret, salt: SHA256(transcript), info: <label>), with a
/// distinct label per use.
enum SyncPairingCrypto {
    static let codeLabel = "glance-sync v1 code"
    static let pairingKeyLabel = "glance-sync v1 pairing key"
    static let confirmLabel = "glance-sync v1 confirm"

    static func commitment(publicKey: Data, nonce: Data) -> Data {
        Data(SHA256.hash(data: publicKey + nonce))
    }

    /// Six decimal digits, zero-padded: the first 8 HKDF bytes as a big-endian
    /// integer, mod 1,000,000 (the modulo bias is below 1e-13).
    static func code(sharedSecret: SymmetricKey, transcript: SyncPairingTranscript) -> String {
        let bytes = derive(sharedSecret, transcript, label: codeLabel, count: 8)
            .withUnsafeBytes { Array($0) }
        let value = bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return String(format: "%06llu", value % 1_000_000)
    }

    static func pairingKey(sharedSecret: SymmetricKey, transcript: SyncPairingTranscript) -> SymmetricKey {
        derive(sharedSecret, transcript, label: pairingKeyLabel, count: SyncCrypto.keyLength)
    }

    /// HMAC-SHA256(confirmKey, role ‖ transcript). The role keeps one side's
    /// confirmation from being reflected back as the other's.
    static func confirmationMAC(sharedSecret: SymmetricKey, transcript: SyncPairingTranscript,
                                from role: SyncPairingRole) -> Data {
        let key = derive(sharedSecret, transcript, label: confirmLabel, count: 32)
        return Data(HMAC<SHA256>.authenticationCode(for: confirmationMessage(transcript, role), using: key))
    }

    static func isValidConfirmation(_ mac: Data, sharedSecret: SymmetricKey,
                                    transcript: SyncPairingTranscript, from role: SyncPairingRole) -> Bool {
        let key = derive(sharedSecret, transcript, label: confirmLabel, count: 32)
        // Constant-time comparison.
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: confirmationMessage(transcript, role),
                                                      using: key)
    }

    private static func confirmationMessage(_ transcript: SyncPairingTranscript, _ role: SyncPairingRole) -> Data {
        Data(role.rawValue.utf8) + transcript.bytes
    }

    private static func derive(_ secret: SymmetricKey, _ transcript: SyncPairingTranscript,
                               label: String, count: Int) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: Data(SHA256.hash(data: transcript.bytes)),
                               info: Data(label.utf8), outputByteCount: count)
    }
}

// MARK: - Session

enum SyncPairingError: Error, Equatable {
    /// The revealed key and nonce don't hash to the commitment.
    case commitmentMismatch
    /// Not a usable X25519 public key, or a nonce of the wrong size.
    case invalidKey
    /// A step that doesn't fit where this pairing is.
    case outOfOrder
}

/// The cryptographic half of one pairing attempt, for one side. The
/// coordinator drives it and handles messages, prompts and timeouts.
struct SyncPairingSession {
    let role: SyncPairingRole
    let localID: DeviceID
    let peerID: DeviceID
    private let privateKey: Curve25519.KeyAgreement.PrivateKey
    let nonce: Data
    /// Responder only: the initiator's commitment from its request.
    private let peerCommitment: Data?
    private(set) var transcript: SyncPairingTranscript?
    private var sharedSecret: SymmetricKey?

    var publicKey: Data { privateKey.publicKey.rawRepresentation }
    var commitment: Data { SyncPairingCrypto.commitment(publicKey: publicKey, nonce: nonce) }
    var hasSecret: Bool { sharedSecret != nil }

    /// - Parameter peerCommitment: required for a responder, ignored for an initiator.
    /// - Parameters privateKey, nonce: fixed values for test vectors; random otherwise.
    init(role: SyncPairingRole, localID: DeviceID, peerID: DeviceID, peerCommitment: Data? = nil,
         privateKey: Curve25519.KeyAgreement.PrivateKey = .init(),
         nonce: Data = SyncCrypto.randomBytes(SyncCrypto.nonceLength)) {
        self.role = role
        self.localID = localID
        self.peerID = peerID
        self.peerCommitment = role == .responder ? peerCommitment : nil
        self.privateKey = privateKey
        self.nonce = nonce
    }

    /// Initiator: the responder's key and nonce arrived.
    mutating func receiveResponse(publicKey: Data, nonce: Data) throws {
        guard role == .initiator, sharedSecret == nil else { throw SyncPairingError.outOfOrder }
        try agree(peerPublicKey: publicKey, peerNonce: nonce)
    }

    /// Responder: the initiator revealed what it committed to.
    mutating func receiveReveal(publicKey: Data, nonce: Data) throws {
        guard role == .responder, sharedSecret == nil, let peerCommitment else { throw SyncPairingError.outOfOrder }
        let expected = SyncPairingCrypto.commitment(publicKey: publicKey, nonce: nonce)
        // Both are public; a plain comparison leaks nothing.
        guard expected == peerCommitment else { throw SyncPairingError.commitmentMismatch }
        try agree(peerPublicKey: publicKey, peerNonce: nonce)
    }

    var code: String? {
        guard let sharedSecret, let transcript else { return nil }
        return SyncPairingCrypto.code(sharedSecret: sharedSecret, transcript: transcript)
    }

    /// What this side sends once its user confirmed the code.
    var confirmationMAC: Data? {
        guard let sharedSecret, let transcript else { return nil }
        return SyncPairingCrypto.confirmationMAC(sharedSecret: sharedSecret, transcript: transcript, from: role)
    }

    func isValidPeerConfirmation(_ mac: Data) -> Bool {
        guard let sharedSecret, let transcript else { return false }
        let peerRole: SyncPairingRole = role == .initiator ? .responder : .initiator
        return SyncPairingCrypto.isValidConfirmation(mac, sharedSecret: sharedSecret,
                                                     transcript: transcript, from: peerRole)
    }

    var pairingKey: SymmetricKey? {
        guard let sharedSecret, let transcript else { return nil }
        return SyncPairingCrypto.pairingKey(sharedSecret: sharedSecret, transcript: transcript)
    }

    private mutating func agree(peerPublicKey: Data, peerNonce: Data) throws {
        guard peerNonce.count == SyncCrypto.nonceLength,
              let peerKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKey),
              let secret = try? privateKey.sharedSecretFromKeyAgreement(with: peerKey) else {
            throw SyncPairingError.invalidKey
        }
        let raw = secret.withUnsafeBytes { Data($0) }
        // A low-order public key forces an all-zero secret the attacker knows.
        guard raw.contains(where: { $0 != 0 }) else { throw SyncPairingError.invalidKey }
        sharedSecret = SymmetricKey(data: raw)
        switch role {
        case .initiator:
            transcript = SyncPairingTranscript(initiator: localID, responder: peerID,
                                               initiatorPublicKey: publicKey, responderPublicKey: peerPublicKey,
                                               initiatorNonce: nonce, responderNonce: peerNonce)
        case .responder:
            transcript = SyncPairingTranscript(initiator: peerID, responder: localID,
                                               initiatorPublicKey: peerPublicKey, responderPublicKey: publicKey,
                                               initiatorNonce: peerNonce, responderNonce: nonce)
        }
    }
}

// MARK: - UI state

/// The pairing in progress (or just finished), as the Sync tab shows it.
struct SyncPairingState: Equatable {
    enum Phase: Equatable {
        /// Responder: another Mac asked to pair; waiting for this Mac's user.
        case incomingRequest
        /// Waiting for the other Mac: its user to accept (initiator), or its
        /// reveal (responder).
        case waitingForPeer
        /// Show the code; waiting for this Mac's user to compare it.
        case comparing(code: String)
        /// This Mac's user confirmed; waiting for the other Mac's.
        case waitingForPeerConfirmation(code: String)
        case paired
        case failed(SyncPairingFailure)
    }

    let peer: DeviceID
    var peerName: String
    let role: SyncPairingRole
    var phase: Phase
    /// Whether Pair or Codes Match work yet: false for the first moments
    /// after each appears (`SyncCoordinator.pairingArmTicks`).
    var canRespond = false
    /// The other Mac says it already holds a pairing with this one, so it
    /// gets no prompt; its user continues with Pair Again there.
    var isPairAgain = false

    var code: String? {
        switch phase {
        case .comparing(let code), .waitingForPeerConfirmation(let code): return code
        default: return nil
        }
    }

    var isFinished: Bool {
        switch phase {
        case .paired, .failed: return true
        default: return false
        }
    }
}

enum SyncPairingFailure: Equatable {
    /// The other Mac ignored the request or was busy.
    case declined
    /// Someone cancelled on the other Mac after the codes appeared.
    case cancelled
    case timedOut
    case connectionLost
    /// The exchange didn't verify (commitment, key or confirmation mismatch).
    /// Nothing was stored.
    case verificationFailed
    /// The pairing checked out but the key couldn't be saved.
    case couldNotSave
}

// MARK: - Broken pairings

/// Why the pairing with another Mac doesn't work, as this Mac sees it on the
/// current connection. Pairing can leave the two Macs out of step: each saves
/// the key once its own user confirmed and the other Mac's confirmation
/// arrived, so if the last confirmation is lost, only one of them finishes.
/// A Mac can also lose its key, or be unpaired while the other is away.
///
/// Worked out from what the other Mac says in the clear (its hello's key ID)
/// and from sealed frames that don't open, all of which anyone on the network
/// can forge for any DeviceID. So a problem only changes what the Sync tab
/// shows and enables Pair Again; it never removes, replaces or downgrades a
/// key, and never untrusts a Mac. Only a pairing that finishes, codes
/// compared on both Macs, replaces a key.
enum SyncPairingProblem: Equatable {
    /// Paired here, but the other Mac holds no pairing with this one: it
    /// never finished pairing, or was unpaired while this Mac was away.
    case notPairedThere
    /// Both Macs hold a pairing with each other, but not the same one.
    case keysDontMatch
    /// Listed as paired here, but this Mac's key is gone from the keychain.
    case missingKey
    /// The key IDs match, but the other Mac's sealed hello didn't open, or
    /// didn't come in time: it couldn't prove it holds the key.
    case couldNotVerify
    /// Not paired here, but the other Mac says it is: pairing finished on
    /// that Mac and not on this one.
    case unfinishedHere
}
