import Foundation

/// Decides when the sync transport rebuilds its listener, browser and
/// connections. Network.framework objects can go quietly dead across sleep or
/// when the Mac's interfaces change, so the transport starts over after a
/// wake, when the set of usable interfaces or the network's status changes,
/// and a little while after its listener or browser fails.
///
/// Wakes and network changes tend to come in bursts (Wi-Fi rejoining after a
/// wake, a VPN coming up), so they collapse into one restart `debounce`
/// seconds after the last of them. Pure: the caller passes the time in, runs
/// a timer for `deadline`, and asks `fire(now:)` when it goes off.
struct SyncRestartPolicy {
    static let defaultDebounce: TimeInterval = 2
    /// How long a failed listener or browser waits before the restart.
    static let failureDelay: TimeInterval = 5

    /// The parts of a network path that matter for a restart.
    struct Path: Equatable {
        /// The network is usable (`NWPath.Status.satisfied`).
        var isSatisfied: Bool
        /// Names of the usable interfaces. Peer-to-peer Wi-Fi (`awdl*`,
        /// `llw*`) is left out: sync doesn't use it, and it comes and goes
        /// with AirDrop and the like.
        var interfaces: Set<String>

        init(isSatisfied: Bool, interfaces: [String]) {
            self.isSatisfied = isSatisfied
            self.interfaces = Set(interfaces.filter { !Self.isPeerToPeer($0) })
        }

        static func isPeerToPeer(_ interfaceName: String) -> Bool {
            interfaceName.hasPrefix("awdl") || interfaceName.hasPrefix("llw")
        }
    }

    let debounce: TimeInterval
    /// When the pending restart is due; nil when none is.
    private(set) var deadline: TimeInterval?
    /// The last path seen; nil until the first one arrives.
    private(set) var lastPath: Path?

    init(debounce: TimeInterval = SyncRestartPolicy.defaultDebounce) {
        self.debounce = debounce
    }

    /// Forgets the pending restart and the last path, for a transport that
    /// starts from scratch.
    mutating func reset() {
        deadline = nil
        lastPath = nil
    }

    /// The Mac woke from sleep.
    mutating func systemDidWake(now: TimeInterval) {
        deadline = now + debounce
    }

    /// A path update. The first one only records where things stand (the
    /// transport is built for it); after that, only a change in status or in
    /// the set of interfaces schedules a restart. Returns whether it did.
    @discardableResult
    mutating func pathUpdated(_ path: Path, now: TimeInterval) -> Bool {
        defer { lastPath = path }
        guard let lastPath, lastPath != path else { return false }
        deadline = now + debounce
        return true
    }

    /// The listener or browser failed. Keeps an earlier restart if one is
    /// already pending.
    mutating func componentFailed(now: TimeInterval) {
        deadline = min(deadline ?? .infinity, now + Self.failureDelay)
    }

    /// Whether the pending restart is due at `now`. Clears it if so, so each
    /// one fires once.
    mutating func fire(now: TimeInterval) -> Bool {
        guard let deadline, now >= deadline else { return false }
        self.deadline = nil
        return true
    }
}
