import CryptoKit
import Foundation
@testable import glance

/// Pairing storage for one test Mac: in memory, never the real Keychain or
/// UserDefaults.
final class SyncTestStores {
    let keys = InMemorySyncKeyStore()
    let peers = InMemoryPairedPeerStore()

    /// The key two test Macs share when seeded as already paired.
    static func sharedKey(_ a: DeviceID, _ b: DeviceID) -> SymmetricKey {
        let (low, high) = a < b ? (a, b) : (b, a)
        return SymmetricKey(data: SHA256.hash(data: Data("\(low)|\(high)".utf8)))
    }

    static let seededPairedAt = Date(timeIntervalSince1970: 0)

    /// Records `other` as paired with `local`, as if they had paired earlier.
    func seedPairing(local: DeviceID, with other: DeviceID, key: SymmetricKey? = nil, name: String = "Paired Mac") {
        try? keys.setKey(key ?? Self.sharedKey(local, other), for: other)
        peers.save(peers.load() + [SyncPairedPeer(id: other, name: name, pairedAt: Self.seededPairedAt)])
    }
}

extension SymmetricKey {
    var bytes: Data { withUnsafeBytes { Data($0) } }
}

extension InMemorySyncTransport {
    /// Session nonces from every cleartext hello this endpoint sent to `peer`.
    func helloNonces(to peer: DeviceID) -> [Data] {
        sent.compactMap { entry in
            guard entry.to == peer, case .hello(let hello) = entry.envelope.payload else { return nil }
            return hello.nonce.flatMap { Data(base64Encoded: $0) }
        }
    }

    /// Everything this endpoint asked to send to `receiver`, with sealed
    /// frames opened the way the receiver would (minus the replay check),
    /// from `key` and the nonces in both sides' cleartext hellos. A sealed
    /// frame that doesn't open stays `.sealed`.
    func openedMessages(to receiver: InMemorySyncTransport, key: SymmetricKey) -> [SyncMessage] {
        let senderID: DeviceID = id
        let receiverID: DeviceID = receiver.id
        let localNonces = helloNonces(to: receiverID)
        let remoteNonces = receiver.helloNonces(to: senderID)
        return sent.filter { $0.to == receiverID }.map { entry in
            guard case .sealed(let box) = entry.envelope.payload else { return entry.envelope.payload }
            let aad = SyncCrypto.associatedData(v: entry.envelope.v, sender: senderID)
            for local in localNonces {
                for remote in remoteNonces {
                    let keys = SyncCrypto.sessionKeys(pairingKey: key, local: senderID, remote: receiverID,
                                                      localNonce: local, remoteNonce: remote)
                    if let plaintext = try? SyncCrypto.open(box, key: keys.sending, associatedData: aad),
                       let message = try? JSONDecoder().decode(SyncMessage.self, from: plaintext) {
                        return message
                    }
                }
            }
            return entry.envelope.payload
        }
    }

    /// Heartbeats to `receiver`, sealed or not.
    func heartbeatCount(to receiver: InMemorySyncTransport, key: SymmetricKey) -> Int {
        openedMessages(to: receiver, key: key).filter {
            if case .heartbeat = $0 { return true }
            return false
        }.count
    }

    /// Heartbeats ever sent to `peer` in the clear. Always zero in this version.
    func cleartextHeartbeatCount(to peer: DeviceID) -> Int {
        sent.filter {
            if case .heartbeat = $0.envelope.payload { return $0.to == peer }
            return false
        }.count
    }
}
