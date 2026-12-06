import Foundation

/// Which interfaces and addresses count as the local network for sync. Pure:
/// the transport passes in what Network.framework and `getifaddrs` report.
///
/// Sync runs over Wi-Fi, Ethernet and Thunderbolt Bridge (`en*`, `bridge*`).
/// It refuses VPNs and other tunnels and overlay networks, whose peers are
/// usually somewhere else even though their addresses look private (VPNs
/// tend to hand out RFC 1918 or unique local addresses), and peer-to-peer
/// Wi-Fi.
enum SyncInterfaceFilter {
    /// Name prefixes of interfaces that aren't the local network.
    static let nonLocalPrefixes = [
        "utun",         // most VPNs: system VPN profiles, WireGuard, Tailscale, VPN apps
        "ipsec",        // the built-in IKEv2 VPN
        "ppp",          // L2TP and PPTP VPNs
        "gif", "stf",   // IP-in-IP and 6to4 tunnels
        "feth",         // ZeroTier (fake Ethernet pairs)
        "zt",           // ZeroTier's older tap driver
        "tap", "tun",   // tun/tap drivers (OpenVPN and others)
        "wg",           // WireGuard tools that keep the wg name
        "gpd",          // GlobalProtect
        "awdl", "llw",  // peer-to-peer Wi-Fi (AirDrop and the like)
        "nan",          // Wi-Fi Aware, also peer-to-peer
        "lo",           // loopback
    ]

    /// Whether the interface named `name` can carry sync: not a tunnel,
    /// peer-to-peer Wi-Fi or loopback.
    static func isLocal(_ name: String) -> Bool {
        !nonLocalPrefixes.contains { name.hasPrefix($0) }
    }

    // MARK: Addresses

    /// Whether `address` is on the local network: IPv4 private (10/8,
    /// 172.16/12, 192.168/16) or link-local (169.254/16), IPv6 link-local
    /// (fe80::/10) or unique local (fc00::/7), or any address on one of
    /// `onLink`, the subnets this Mac's own interfaces are on. That last part
    /// matters on home networks with public IPv6, where Macs reach each other
    /// over their global addresses. An address scoped to a tunnel is refused
    /// whatever it looks like.
    static func isLocalNetwork(_ address: SyncAddress, onLink: [LocalSubnet] = []) -> Bool {
        if let scope = address.scope, !isLocal(scope) { return false }
        let bytes = address.bytes
        switch bytes.count {
        case 4:
            return isPrivateIPv4(bytes) || onLink.contains { $0.contains(bytes) }
        case 16:
            return address.isLinkLocalIPv6 || bytes[0] & 0xFE == 0xFC || onLink.contains { $0.contains(bytes) }
        default:
            return false
        }
    }

    private static func isPrivateIPv4(_ bytes: [UInt8]) -> Bool {
        switch (bytes[0], bytes[1]) {
        case (10, _), (192, 168), (169, 254): return true
        case (172, let second): return (16...31).contains(second)
        default: return false
        }
    }

    // MARK: Interfaces

    /// The subnets of this Mac's interfaces that are up and can carry sync.
    static func localSubnets(_ interfaces: [SyncInterfaceAddress]) -> [LocalSubnet] {
        interfaces.filter { $0.isUp && !$0.isLoopback && isLocal($0.name) }
            .map { LocalSubnet(address: $0.address, mask: $0.mask) }
    }

    /// Whether a connection that just became ready runs over the local
    /// network, so it may carry a hello. Network.framework's own prohibited
    /// interfaces only cover the tunnels it lists on the default path (a
    /// split-tunnel VPN's isn't), so every connection, inbound or outbound,
    /// is checked once it's up:
    /// - `pathInterface`, the interface Network.framework says the
    ///   connection uses, if it says (`routeInterface`), can carry sync;
    /// - the connection's local address is scoped to, or belongs to,
    ///   interfaces that can all carry sync (`interfaces` is this Mac's
    ///   addresses, from `getifaddrs`);
    /// - the remote address is on the local network (`isLocalNetwork`).
    /// When either address is unknown, the connection is refused.
    static func isLocalRoute(local: SyncAddress?, remote: SyncAddress?, pathInterface: String?,
                             interfaces: [SyncInterfaceAddress]) -> Bool {
        if let pathInterface, !isLocal(pathInterface) { return false }
        guard let local, let remote else { return false }
        let owners: [String]
        if let scope = local.scope {
            owners = [scope]
        } else {
            owners = interfaces.filter { SyncAddress(bytes: $0.address).unscoped == local.unscoped }.map(\.name)
        }
        guard !owners.isEmpty, owners.allSatisfy(isLocal) else { return false }
        return isLocalNetwork(remote, onLink: localSubnets(interfaces))
    }

    /// The interface a ready connection's path says it uses, for
    /// `isLocalRoute`: the first of `pathInterfaces` (the path's available
    /// interfaces) for a connection this Mac dialed, nil for one it
    /// accepted. An accepted connection's path lists the listener's
    /// interfaces in system order, not the one the connection arrived on
    /// (a flow on en0 can list a VPN's utun first), so only its local
    /// address says where it runs.
    static func routeInterface(pathInterfaces: [String], outbound: Bool) -> String? {
        outbound ? pathInterfaces.first : nil
    }

    // MARK: Discovery

    /// How to reach a Mac found by Bonjour, given the interfaces it was
    /// found on (the result's own interface, if any, then the others).
    enum BrowseRoute: Equatable {
        /// Found only on interfaces that can carry sync (or nothing says):
        /// dial the result as it is.
        case asFound
        /// Found on a tunnel as well: dial it on the interface at this index.
        case viaInterface(at: Int)
        /// Found only on tunnels: ignore it.
        case refused
    }

    static func browseRoute(interfaces names: [String]) -> BrowseRoute {
        guard names.contains(where: { !isLocal($0) }) else { return .asFound }
        guard let index = names.firstIndex(where: isLocal) else { return .refused }
        return .viaInterface(at: index)
    }
}

/// An IP address as bytes (4 for IPv4, 16 for IPv6), with the interface it's
/// scoped to (IPv6 link-local), if known.
struct SyncAddress: Equatable {
    let bytes: [UInt8]
    let scope: String?

    /// An IPv4 address mapped into IPv6 (`::ffff:a.b.c.d`) becomes plain IPv4.
    init(bytes: [UInt8], scope: String? = nil) {
        if bytes.count == 16, bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
            self.bytes = Array(bytes[12...])
        } else {
            self.bytes = bytes
        }
        self.scope = scope
    }

    var isLinkLocalIPv6: Bool {
        bytes.count == 16 && bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80
    }

    /// The bytes without a scope the kernel may have embedded in a
    /// link-local address (bytes 2 and 3, the KAME convention), for
    /// comparing an address from `getifaddrs` with one from a connection.
    var unscoped: [UInt8] {
        guard isLinkLocalIPv6 else { return bytes }
        var bytes = self.bytes
        bytes[2] = 0
        bytes[3] = 0
        return bytes
    }
}

/// One address of one of this Mac's interfaces, from `getifaddrs`.
struct SyncInterfaceAddress: Equatable {
    var name: String
    var address: [UInt8]
    var mask: [UInt8]
    var isUp = true
    var isLoopback = false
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
