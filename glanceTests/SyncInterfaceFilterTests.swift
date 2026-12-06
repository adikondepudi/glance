import Network
import XCTest
@testable import glance

/// Which interfaces and connections count as the local network for sync.
/// Pure: interface tables are made up, nothing touches the network.
final class SyncInterfaceFilterTests: XCTestCase {
    private typealias Filter = SyncInterfaceFilter

    private func v4(_ s: String, scope: String? = nil) -> SyncAddress {
        SyncAddress(bytes: Array(IPv4Address(s)!.rawValue), scope: scope)
    }

    private func v6(_ s: String, scope: String? = nil) -> SyncAddress {
        SyncAddress(bytes: Array(IPv6Address(s)!.rawValue), scope: scope)
    }

    private func iface(_ name: String, _ address: SyncAddress, mask: [UInt8]) -> SyncInterfaceAddress {
        SyncInterfaceAddress(name: name, address: address.bytes, mask: mask)
    }

    private let mask24: [UInt8] = [255, 255, 255, 0]
    private let mask16: [UInt8] = [255, 255, 0, 0]
    private let mask32: [UInt8] = [255, 255, 255, 255]
    private let mask64 = Array(repeating: UInt8(255), count: 8) + Array(repeating: UInt8(0), count: 8)

    /// A Mac on Wi-Fi with public IPv6, Thunderbolt Bridge, and VPNs that
    /// hand out private-looking addresses.
    private var mac: [SyncInterfaceAddress] {
        [
            iface("lo0", v4("127.0.0.1"), mask: [255, 0, 0, 0]),
            iface("en0", v4("192.168.1.10"), mask: mask24),
            iface("en0", v6("2600:1700:e60:33b0::10"), mask: mask64),
            iface("bridge0", v4("169.254.20.2"), mask: mask16),
            iface("utun3", v4("10.8.0.2"), mask: mask32),                    // corporate VPN
            iface("utun4", v6("fd7a:115c:a1e0::5"), mask: mask64),           // Tailscale
            iface("feth2847", v4("192.168.192.5"), mask: mask24),            // ZeroTier
        ]
    }

    // MARK: - Interfaces

    func testLocalNetworkInterfacesAreAllowed() {
        for name in ["en0", "en1", "en5", "en7", "bridge0", "bridge100", "ap1"] {
            XCTAssertTrue(Filter.isLocal(name), name)
        }
    }

    func testTunnelsPeerToPeerAndLoopbackAreRefused() {
        for name in ["utun0", "utun7", "ipsec0", "ppp0", "gif0", "stf0", "feth2847", "zt0", "ztmjfcpyhd",
                     "tap0", "tun3", "wg0", "gpd0", "awdl0", "llw0", "nan0", "lo0"] {
            XCTAssertFalse(Filter.isLocal(name), name)
        }
    }

    func testLocalSubnetsSkipTunnelsLoopbackAndDownInterfaces() {
        var interfaces = mac
        interfaces.append(SyncInterfaceAddress(name: "en5", address: [10, 0, 5, 2], mask: mask24, isUp: false))
        interfaces.append(SyncInterfaceAddress(name: "lo1", address: [127, 0, 0, 2], mask: mask32, isLoopback: true))
        XCTAssertEqual(Filter.localSubnets(interfaces), [
            LocalSubnet(address: [192, 168, 1, 10], mask: mask24),
            LocalSubnet(address: v6("2600:1700:e60:33b0::10").bytes, mask: mask64),
            LocalSubnet(address: [169, 254, 20, 2], mask: mask16),
        ])
    }

    // MARK: - Addresses

    func testMappedIPv4IsPlainIPv4() {
        XCTAssertEqual(v6("::ffff:192.168.1.20"), v4("192.168.1.20"))
        XCTAssertTrue(Filter.isLocalNetwork(v6("::ffff:192.168.1.20")))
        XCTAssertFalse(Filter.isLocalNetwork(v6("::ffff:8.8.8.8")))
    }

    func testLinkLocalPeersScopedToATunnelAreRefused() {
        XCTAssertTrue(Filter.isLocalNetwork(v6("fe80::1")))
        XCTAssertTrue(Filter.isLocalNetwork(v6("fe80::1", scope: "en0")))
        XCTAssertTrue(Filter.isLocalNetwork(v6("fe80::1", scope: "bridge0")))
        for tunnel in ["utun3", "ipsec0", "feth2847", "awdl0"] {
            XCTAssertFalse(Filter.isLocalNetwork(v6("fe80::1", scope: tunnel)), tunnel)
        }
        XCTAssertFalse(Filter.isLocalNetwork(v4("169.254.1.2", scope: "utun3")))
    }

    func testScopesParsedFromRealEndpoints() {
        // lo0 exists on every Mac, so the scope resolves to an interface.
        let scoped = NWEndpoint.hostPort(host: .ipv6(IPv6Address("fe80::1%lo0")!), port: 5000)
        XCTAssertEqual(BonjourSyncTransport.address(of: scoped)?.scope, "lo0")
        XCTAssertFalse(BonjourSyncTransport.isLocalNetwork(scoped), "loopback isn't the local network")
        XCTAssertNil(BonjourSyncTransport.address(of: .service(name: "x", type: "_glance-sync._tcp",
                                                               domain: "local.", interface: nil)))
    }

    // MARK: - Connections

    func testConnectionsOverWiFiAndThunderboltBridgeAreAccepted() {
        XCTAssertTrue(Filter.isLocalRoute(local: v4("192.168.1.10"), remote: v4("192.168.1.20"),
                                          pathInterface: "en0", interfaces: mac))
        XCTAssertTrue(Filter.isLocalRoute(local: v6("::ffff:192.168.1.10"), remote: v4("192.168.1.20"),
                                          pathInterface: nil, interfaces: mac), "mapped, no path interface")
        XCTAssertTrue(Filter.isLocalRoute(local: v4("169.254.20.2"), remote: v4("169.254.20.3"),
                                          pathInterface: "bridge0", interfaces: mac))
        XCTAssertTrue(Filter.isLocalRoute(local: v6("fe80::aa", scope: "bridge0"), remote: v6("fe80::bb", scope: "bridge0"),
                                          pathInterface: "bridge0", interfaces: mac))
        XCTAssertTrue(Filter.isLocalRoute(local: v6("2600:1700:e60:33b0::10"), remote: v6("2600:1700:e60:33b0::99"),
                                          pathInterface: "en0", interfaces: mac), "public IPv6 on this Mac's subnet")
    }

    func testConnectionsOverATunnelAreRefused() {
        // A split-tunnel VPN with a private range: the remote looks local,
        // but the connection runs over utun3.
        XCTAssertFalse(Filter.isLocalRoute(local: v4("10.8.0.2"), remote: v4("10.8.0.1"),
                                           pathInterface: nil, interfaces: mac))
        XCTAssertFalse(Filter.isLocalRoute(local: v4("192.168.1.10"), remote: v4("10.8.0.1"),
                                           pathInterface: "utun3", interfaces: mac), "a dialed connection's path names the tunnel")
        XCTAssertFalse(Filter.isLocalRoute(local: v6("fd7a:115c:a1e0::5"), remote: v6("fd7a:115c:a1e0::9"),
                                           pathInterface: nil, interfaces: mac), "Tailscale's unique local addresses")
        XCTAssertFalse(Filter.isLocalRoute(local: v4("192.168.192.5"), remote: v4("192.168.192.7"),
                                           pathInterface: nil, interfaces: mac), "ZeroTier")
        XCTAssertFalse(Filter.isLocalRoute(local: v6("fe80::aa", scope: "utun3"), remote: v6("fe80::bb", scope: "utun3"),
                                           pathInterface: nil, interfaces: mac), "link-local on a tunnel")
        XCTAssertFalse(Filter.isLocalRoute(local: v6("fe80::aa", scope: "en0"), remote: v6("fe80::bb", scope: "utun3"),
                                           pathInterface: nil, interfaces: mac), "peer scoped to a tunnel")
    }

    func testAcceptedConnectionsAreJudgedByTheirLocalAddressNotTheirPath() {
        // An accepted connection's path lists the listener's interfaces in
        // system order, not the one it arrived on: with a full-tunnel VPN up
        // (here reconnected as utun9 after a wake), the tunnel can come first.
        let listed = ["utun9", "en0", "lo0"]
        var interfaces = mac
        interfaces.append(iface("utun9", v4("10.20.0.7"), mask: mask32))
        let accepted = Filter.routeInterface(pathInterfaces: listed, outbound: false)
        XCTAssertNil(accepted)
        XCTAssertTrue(Filter.isLocalRoute(local: v4("192.168.1.10"), remote: v4("192.168.1.20"),
                                          pathInterface: accepted, interfaces: interfaces), "arrived on Wi-Fi")
        XCTAssertTrue(Filter.isLocalRoute(local: v6("fe80::aa", scope: "en0"), remote: v6("fe80::bb", scope: "en0"),
                                          pathInterface: accepted, interfaces: interfaces), "link-local on Wi-Fi")
        XCTAssertFalse(Filter.isLocalRoute(local: v4("10.20.0.7"), remote: v4("10.20.0.1"),
                                           pathInterface: accepted, interfaces: interfaces), "arrived on the VPN")
        XCTAssertFalse(Filter.isLocalRoute(local: v6("fe80::aa", scope: "utun9"), remote: v6("fe80::bb", scope: "utun9"),
                                           pathInterface: accepted, interfaces: interfaces), "link-local on the VPN")

        // A dialed connection's path names its route, so a tunnel there is refused.
        XCTAssertEqual(Filter.routeInterface(pathInterfaces: listed, outbound: true), "utun9")
        XCTAssertFalse(Filter.isLocalRoute(local: v4("192.168.1.10"), remote: v4("192.168.1.20"),
                                           pathInterface: Filter.routeInterface(pathInterfaces: listed, outbound: true),
                                           interfaces: interfaces))
        XCTAssertTrue(Filter.isLocalRoute(local: v4("192.168.1.10"), remote: v4("192.168.1.20"),
                                          pathInterface: Filter.routeInterface(pathInterfaces: ["en0"], outbound: true),
                                          interfaces: interfaces))
        XCTAssertNil(Filter.routeInterface(pathInterfaces: [], outbound: true), "the path says nothing")
    }

    func testAddressOnBothALocalInterfaceAndATunnelIsRefused() {
        var interfaces = mac
        interfaces.append(iface("utun5", v4("192.168.1.10"), mask: mask32))
        XCTAssertFalse(Filter.isLocalRoute(local: v4("192.168.1.10"), remote: v4("192.168.1.20"),
                                           pathInterface: "en0", interfaces: interfaces))
    }

    func testUnknownAddressesAreRefused() {
        XCTAssertFalse(Filter.isLocalRoute(local: v4("192.168.7.7"), remote: v4("192.168.1.20"),
                                           pathInterface: "en0", interfaces: mac), "not this Mac's address")
        XCTAssertFalse(Filter.isLocalRoute(local: nil, remote: v4("192.168.1.20"), pathInterface: "en0", interfaces: mac))
        XCTAssertFalse(Filter.isLocalRoute(local: v4("192.168.1.10"), remote: nil, pathInterface: "en0", interfaces: mac))
        XCTAssertFalse(Filter.isLocalRoute(local: v4("192.168.1.10"), remote: v4("8.8.8.8"),
                                           pathInterface: "en0", interfaces: mac), "remote not on the local network")
        XCTAssertFalse(Filter.isLocalRoute(local: v4("127.0.0.1"), remote: v4("127.0.0.1"),
                                           pathInterface: "lo0", interfaces: mac), "loopback")
    }

    func testLinkLocalWithAnEmbeddedScopeMatchesThisMacsAddress() {
        // Some kernels report link-local addresses from getifaddrs with the
        // interface index in bytes 2-3 (fe80:4::aa).
        let interfaces = [iface("en0", v6("fe80:4::aa"), mask: mask64), iface("utun3", v6("fe80:9::cc"), mask: mask64)]
        XCTAssertTrue(Filter.isLocalRoute(local: v6("fe80::aa"), remote: v6("fe80::bb"),
                                          pathInterface: nil, interfaces: interfaces))
        XCTAssertFalse(Filter.isLocalRoute(local: v6("fe80::cc"), remote: v6("fe80::bb"),
                                           pathInterface: nil, interfaces: interfaces))
    }

    // MARK: - Discovery

    func testBrowseResultsOnTunnelsAreIgnoredOrDialedLocally() {
        XCTAssertEqual(Filter.browseRoute(interfaces: []), .asFound, "nothing says")
        XCTAssertEqual(Filter.browseRoute(interfaces: ["en0"]), .asFound)
        XCTAssertEqual(Filter.browseRoute(interfaces: ["en0", "bridge0"]), .asFound)
        XCTAssertEqual(Filter.browseRoute(interfaces: ["feth2847"]), .refused)
        XCTAssertEqual(Filter.browseRoute(interfaces: ["utun3", "awdl0"]), .refused)
        XCTAssertEqual(Filter.browseRoute(interfaces: ["feth2847", "en0"]), .viaInterface(at: 1))
        XCTAssertEqual(Filter.browseRoute(interfaces: ["bridge0", "utun3"]), .viaInterface(at: 0))
    }
}
