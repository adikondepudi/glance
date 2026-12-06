import Foundation

/// Decides when the sync transport rebuilds its listener, browser and
/// connections. Network.framework objects can go quietly dead across sleep or
/// when the Mac's interfaces change, so the transport starts over after a
/// wake, when the set of local-network interfaces or the network's status
/// changes, and a while after its listener or browser fails.
///
/// Wakes and network changes tend to come in bursts (Wi-Fi rejoining after a
/// wake), so they collapse into one restart `debounce` seconds after the last
/// of them. VPNs and other tunnels coming and going change nothing: sync
/// never uses them. Failures back off, so a listener or browser that keeps
/// failing doesn't restart everything every few seconds. A restart that
/// comes due while a pairing is in progress waits for it (up to a limit),
/// since dropping the connection would fail the pairing. Pure: the caller
/// passes the time in, runs a timer for `deadline`, and asks `fire` when it
/// goes off.
struct SyncRestartPolicy {
    static let defaultDebounce: TimeInterval = 2
    /// How long a failed listener or browser waits before the restart, after
    /// the first failure in a row. Doubles with each one after that, up to
    /// `maxFailureDelay`.
    static let failureDelay: TimeInterval = 5
    static let maxFailureDelay: TimeInterval = 300
    /// A failure at least this long after the listener and browser were both
    /// last up starts a new streak (back to `failureDelay`).
    static let stableInterval: TimeInterval = 60
    /// Between taking the old listener and browser down and building new
    /// ones, so Bonjour has let go of the old registration and doesn't
    /// rename the new one.
    static let rebuildDelay: TimeInterval = 1
    /// While a pairing is in progress, a due restart is put off and looked at
    /// again this often, for at most `maxPairingDeferral` after it came due.
    static let pairingRecheckInterval: TimeInterval = 5
    static let maxPairingDeferral: TimeInterval = 90

    /// The parts of a network path that matter for a restart.
    struct Path: Equatable {
        /// The network is usable (`NWPath.Status.satisfied`).
        var isSatisfied: Bool
        /// Names of the usable interfaces that can carry sync. Tunnels,
        /// peer-to-peer Wi-Fi and loopback (`SyncInterfaceFilter.isLocal`)
        /// are left out: sync doesn't use them, and they come and go with
        /// VPNs, AirDrop and the like.
        var interfaces: Set<String>

        init(isSatisfied: Bool, interfaces: [String]) {
            self.isSatisfied = isSatisfied
            self.interfaces = Set(interfaces.filter(SyncInterfaceFilter.isLocal))
        }
    }

    let debounce: TimeInterval
    /// When the pending restart is due; nil when none is.
    private(set) var deadline: TimeInterval?
    /// The last path seen; nil until the first one arrives.
    private(set) var lastPath: Path?
    /// Listener and browser failures in a row.
    private(set) var failureStreak = 0
    /// Since when the listener and browser have both been up; nil when they
    /// aren't (yet).
    private var readySince: TimeInterval?
    /// When the pending restart first came due, if a pairing put it off.
    private var dueSince: TimeInterval?
    /// The pending restart follows a wake. Connections rarely survive sleep,
    /// so it doesn't wait for a pairing.
    private var followsWake = false

    init(debounce: TimeInterval = SyncRestartPolicy.defaultDebounce) {
        self.debounce = debounce
    }

    /// Forgets everything, for a transport that starts from scratch.
    mutating func reset() {
        self = SyncRestartPolicy(debounce: debounce)
    }

    /// The Mac woke from sleep.
    mutating func systemDidWake(now: TimeInterval) {
        deadline = now + debounce
        followsWake = true
    }

    /// A path update. The first one only records where things stand (the
    /// transport is built for it); after that, only a change in status or in
    /// the set of local-network interfaces schedules a restart. Returns
    /// whether it did.
    @discardableResult
    mutating func pathUpdated(_ path: Path, now: TimeInterval) -> Bool {
        defer { lastPath = path }
        guard let lastPath, lastPath != path else { return false }
        deadline = now + debounce
        return true
    }

    /// The listener and browser are both up.
    mutating func componentsReady(now: TimeInterval) {
        if readySince == nil { readySince = now }
    }

    /// The listener or browser failed. Schedules a restart after the
    /// streak's delay, unless an earlier one is already pending.
    mutating func componentFailed(now: TimeInterval) {
        if let readySince, now - readySince >= Self.stableInterval { failureStreak = 0 }
        readySince = nil
        failureStreak += 1
        deadline = min(deadline ?? .infinity, now + Self.failureDelay(afterFailures: failureStreak))
    }

    /// 5, 10, 20, 40 … seconds, at most `maxFailureDelay`.
    static func failureDelay(afterFailures failures: Int) -> TimeInterval {
        let doublings = Double(min(max(failures, 1) - 1, 16))
        return min(failureDelay * pow(2, doublings), maxFailureDelay)
    }

    /// Whether the pending restart should happen at `now`; clears it if so,
    /// so each one fires once. While `isPairing`, a restart that isn't for a
    /// wake is put off (`deadline` moves on) for up to `maxPairingDeferral`.
    mutating func fire(now: TimeInterval, isPairing: Bool = false) -> Bool {
        guard let deadline, now >= deadline else { return false }
        if isPairing, !followsWake {
            let dueSince = self.dueSince ?? deadline
            self.dueSince = dueSince
            let latest = dueSince + Self.maxPairingDeferral
            if now < latest {
                self.deadline = min(now + Self.pairingRecheckInterval, latest)
                return false
            }
        }
        self.deadline = nil
        dueSince = nil
        followsWake = false
        readySince = nil
        return true
    }
}

/// Bonjour renames a service ("<id> (2)") when its name is still taken, for
/// instance by this Mac's own registration from before a restart, or one a
/// Bonjour Sleep Proxy kept while it slept. Other Macs only accept a service
/// named after its DeviceID, so a renamed Mac is invisible to them. The
/// transport withdraws the renamed service and registers it again after a
/// delay, a bounded number of times per (re)start.
struct SyncRenamePolicy {
    static let retryDelays: [TimeInterval] = [2, 5, 15, 30, 60]

    private(set) var retries = 0

    /// Bonjour renamed the service. Returns how long to wait before
    /// registering it again, or nil once the retries are used up.
    mutating func renamed() -> TimeInterval? {
        guard retries < Self.retryDelays.count else { return nil }
        defer { retries += 1 }
        return Self.retryDelays[retries]
    }

    /// The transport (re)started: retries start over.
    mutating func reset() {
        retries = 0
    }

    /// Whether `registeredName`, the name Bonjour registered, isn't the one
    /// asked for (Bonjour names compare without regard to case).
    static func isRenamed(_ registeredName: String, expected: String) -> Bool {
        registeredName.caseInsensitiveCompare(expected) != .orderedSame
    }
}
