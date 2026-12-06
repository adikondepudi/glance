import Foundation
import CryptoKit
import Security

// Where pairings are kept. Keys go in the Keychain, so they never travel with
// a copied preferences file; the list of paired Macs (names, dates) is plain
// UserDefaults data. Tests use the in-memory versions of both.

// MARK: - Keys

enum SyncKeyStoreError: Error, Equatable {
    case keychain(OSStatus)
}

/// Pairing keys, one per paired Mac. Called on the main thread.
protocol SyncKeyStore: AnyObject {
    func key(for peer: DeviceID) -> SymmetricKey?
    func setKey(_ key: SymmetricKey, for peer: DeviceID) throws
    func removeKey(for peer: DeviceID)
}

/// Generic passwords in the login keychain: service "com.glance.sync",
/// account = the peer's DeviceID, readable after first unlock. Uses the
/// legacy (file-based) keychain on purpose: the data-protection keychain
/// needs a keychain-access-groups entitlement this app doesn't have.
final class KeychainSyncKeyStore: SyncKeyStore {
    static let service = "com.glance.sync"

    private func baseQuery(_ peer: DeviceID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecAttrAccount as String: peer.rawValue]
    }

    func key(for peer: DeviceID) -> SymmetricKey? {
        var query = baseQuery(peer)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, data.count == SyncCrypto.keyLength else { return nil }
        return SymmetricKey(data: data)
    }

    func setKey(_ key: SymmetricKey, for peer: DeviceID) throws {
        let data = key.withUnsafeBytes { Data($0) }
        let attributes: [String: Any] = [kSecValueData as String: data,
                                         kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        var status = SecItemUpdate(baseQuery(peer) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = baseQuery(peer).merging(attributes) { $1 }
            item[kSecAttrLabel as String] = "glance sync pairing"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SyncKeyStoreError.keychain(status) }
    }

    func removeKey(for peer: DeviceID) {
        SecItemDelete(baseQuery(peer) as CFDictionary)
    }
}

/// Keys in memory only: tests and previews.
final class InMemorySyncKeyStore: SyncKeyStore {
    struct WriteFailed: Error {}

    private(set) var keys: [DeviceID: SymmetricKey] = [:]
    /// Makes `setKey` throw, like a locked or broken keychain.
    var failsWrites = false

    init(_ keys: [DeviceID: SymmetricKey] = [:]) {
        self.keys = keys
    }

    func key(for peer: DeviceID) -> SymmetricKey? { keys[peer] }
    func setKey(_ key: SymmetricKey, for peer: DeviceID) throws {
        if failsWrites { throw WriteFailed() }
        keys[peer] = key
    }
    func removeKey(for peer: DeviceID) { keys[peer] = nil }
}

// MARK: - Paired Macs

/// A Mac this one is paired with. The name is the one it last
/// authenticated with, so a rename shows up without re-pairing.
struct SyncPairedPeer: Codable, Equatable, Identifiable {
    let id: DeviceID
    var name: String
    var pairedAt: Date
}

protocol SyncPairedPeerStore: AnyObject {
    func load() -> [SyncPairedPeer]
    func save(_ peers: [SyncPairedPeer])
}

/// JSON in UserDefaults under `syncPairedPeers`, like other list settings.
final class UserDefaultsPairedPeerStore: SyncPairedPeerStore {
    static let defaultsKey = "syncPairedPeers"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> [SyncPairedPeer] {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let peers = try? JSONDecoder().decode([SyncPairedPeer].self, from: data) else { return [] }
        return peers
    }

    func save(_ peers: [SyncPairedPeer]) {
        guard let data = try? JSONEncoder().encode(peers) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

final class InMemoryPairedPeerStore: SyncPairedPeerStore {
    private(set) var peers: [SyncPairedPeer]

    init(_ peers: [SyncPairedPeer] = []) {
        self.peers = peers
    }

    func load() -> [SyncPairedPeer] { peers }
    func save(_ peers: [SyncPairedPeer]) { self.peers = peers }
}
