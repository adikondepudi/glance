import Foundation
import CryptoKit
import Security

// The encrypted channel between two paired Macs. The wire format is described
// at the top of SyncModels.swift; pairing itself lives in SyncPairing.swift.

enum SyncCryptoError: Error, Equatable {
    /// Not valid base64, or too short to hold a tag.
    case malformed
    /// Wrong key, tampered bytes, or a frame meant for another direction.
    case authenticationFailed
    /// A counter at or below the last one already accepted.
    case replay
}

/// One sealed inner message: `SyncMessage.sealed`.
struct SyncSealedBox: Codable, Equatable {
    /// Per-direction frame counter; also the ChaChaPoly nonce.
    var counter: UInt64
    /// Base64 of ciphertext ‖ 16-byte Poly1305 tag.
    var box: String
}

/// The two keys for one connection to one paired Mac.
struct SyncSessionKeys {
    let sending: SymmetricKey
    let receiving: SymmetricKey
}

enum SyncCrypto {
    /// Bytes in a per-connection session nonce, a pairing nonce, and a key.
    static let nonceLength = 32
    static let keyLength = 32
    private static let tagLength = 16

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return Data(bytes)
    }

    // MARK: Session keys

    /// Per-direction keys for one connection. Both nonces are fresh per
    /// connection, so frames from an earlier connection never open on a
    /// later one.
    ///
    ///     salt = nonce of the lower DeviceID ‖ nonce of the higher DeviceID
    ///     key(sender → receiver) = HKDF-SHA256(pairingKey, salt,
    ///         info: "glance-sync v1 session <sender>><receiver>", 32 bytes)
    static func sessionKeys(pairingKey: SymmetricKey, local: DeviceID, remote: DeviceID,
                            localNonce: Data, remoteNonce: Data) -> SyncSessionKeys {
        let salt = local < remote ? localNonce + remoteNonce : remoteNonce + localNonce
        return SyncSessionKeys(
            sending: directionKey(pairingKey: pairingKey, salt: salt, from: local, to: remote),
            receiving: directionKey(pairingKey: pairingKey, salt: salt, from: remote, to: local)
        )
    }

    static func directionKey(pairingKey: SymmetricKey, salt: Data, from sender: DeviceID, to receiver: DeviceID) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: pairingKey, salt: salt,
                               info: Data("glance-sync v1 session \(sender.rawValue)>\(receiver.rawValue)".utf8),
                               outputByteCount: keyLength)
    }

    /// A short, non-secret name for a pairing key, sent in hello so two Macs
    /// can tell up front whether they still hold the same pairing:
    /// hex of the first 8 bytes of HMAC-SHA256(pairingKey, "glance-sync v1 key id").
    static func keyID(for pairingKey: SymmetricKey) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data("glance-sync v1 key id".utf8), using: pairingKey)
        return Data(mac).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Sealing

    /// 4 zero bytes ‖ the counter, big-endian. Unique per key because each
    /// direction of each connection has its own key and the counter only grows.
    static func nonce(counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: counter.bigEndian) { bytes.append(contentsOf: $0) }
        // 12 bytes is always a valid ChaChaPoly nonce.
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    /// Binds the envelope's cleartext fields to the ciphertext.
    static func associatedData(v: Int, sender: DeviceID) -> Data {
        Data("glance-sync v1 sealed|\(v)|\(sender.rawValue)".utf8)
    }

    static func seal(_ plaintext: Data, key: SymmetricKey, counter: UInt64, associatedData: Data) throws -> SyncSealedBox {
        let sealed = try ChaChaPoly.seal(plaintext, using: key, nonce: nonce(counter: counter),
                                         authenticating: associatedData)
        return SyncSealedBox(counter: counter, box: (sealed.ciphertext + sealed.tag).base64EncodedString())
    }

    /// Opens a box without any replay check; `SyncSecureChannel` adds that.
    static func open(_ box: SyncSealedBox, key: SymmetricKey, associatedData: Data) throws -> Data {
        guard let raw = Data(base64Encoded: box.box), raw.count >= tagLength else { throw SyncCryptoError.malformed }
        do {
            let sealed = try ChaChaPoly.SealedBox(nonce: nonce(counter: box.counter),
                                                  ciphertext: raw.prefix(raw.count - tagLength),
                                                  tag: raw.suffix(tagLength))
            return try ChaChaPoly.open(sealed, using: key, authenticating: associatedData)
        } catch {
            throw SyncCryptoError.authenticationFailed
        }
    }
}

/// The encrypted, authenticated channel to one paired Mac over one connection.
/// Sealing numbers frames 1, 2, 3, …; opening accepts only counters above the
/// last one accepted, so a replayed or reordered frame is rejected.
struct SyncSecureChannel {
    let localID: DeviceID
    let remoteID: DeviceID
    private let keys: SyncSessionKeys
    private(set) var lastSentCounter: UInt64 = 0
    private(set) var lastReceivedCounter: UInt64 = 0

    init(pairingKey: SymmetricKey, localID: DeviceID, remoteID: DeviceID, localNonce: Data, remoteNonce: Data) {
        self.localID = localID
        self.remoteID = remoteID
        keys = SyncCrypto.sessionKeys(pairingKey: pairingKey, local: localID, remote: remoteID,
                                      localNonce: localNonce, remoteNonce: remoteNonce)
    }

    mutating func seal(_ message: SyncMessage, v: Int = SyncProtocol.version) throws -> SyncSealedBox {
        let plaintext = try JSONEncoder().encode(message)
        lastSentCounter += 1
        return try SyncCrypto.seal(plaintext, key: keys.sending, counter: lastSentCounter,
                                   associatedData: SyncCrypto.associatedData(v: v, sender: localID))
    }

    mutating func open(_ box: SyncSealedBox, v: Int) throws -> SyncMessage {
        guard box.counter > lastReceivedCounter else { throw SyncCryptoError.replay }
        let plaintext = try SyncCrypto.open(box, key: keys.receiving,
                                            associatedData: SyncCrypto.associatedData(v: v, sender: remoteID))
        // Authentic but unreadable would mean a broken peer; treat it the same.
        guard let message = try? JSONDecoder().decode(SyncMessage.self, from: plaintext) else {
            throw SyncCryptoError.malformed
        }
        lastReceivedCounter = box.counter
        return message
    }
}
