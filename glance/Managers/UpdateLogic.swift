import Foundation
import Security

// Pure decisions behind self-updating, kept free of networking, disk images and
// the filesystem so they can be unit tested. UpdateInstaller does the side
// effects; UpdateManager wires the two to the UI.

// MARK: - Versions

/// A release version, `MAJOR.MINOR.PATCH` with an optional pre-release suffix,
/// ordered by SemVer precedence: 1.10.0 > 1.9.0, and 1.3.0-beta.2 < 1.3.0.
/// A leading "v" (GitHub tags) and build metadata ("+…") are ignored; a
/// missing minor or patch number counts as 0.
struct SemanticVersion: Comparable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: [String]

    init(major: Int, minor: Int, patch: Int, prerelease: [String] = []) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    init?(_ string: String) {
        var text = Substring(string)
        if text.first == "v" || text.first == "V" { text = text.dropFirst() }
        if let plus = text.firstIndex(of: "+") { text = text[..<plus] }

        var prerelease: [String] = []
        if let dash = text.firstIndex(of: "-") {
            prerelease = text[text.index(after: dash)...]
                .split(separator: ".", omittingEmptySubsequences: false)
                .map(String.init)
            let allowed = Set("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-")
            guard prerelease.allSatisfy({ !$0.isEmpty && $0.allSatisfy(allowed.contains) }) else { return nil }
            text = text[..<dash]
        }

        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 9, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(part) else { return nil }
            numbers.append(number)
        }
        while numbers.count < 3 { numbers.append(0) }
        self.init(major: numbers[0], minor: numbers[1], patch: numbers[2], prerelease: prerelease)
    }

    var description: String {
        let core = "\(major).\(minor).\(patch)"
        return prerelease.isEmpty ? core : core + "-" + prerelease.joined(separator: ".")
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        let left = (lhs.major, lhs.minor, lhs.patch)
        let right = (rhs.major, rhs.minor, rhs.patch)
        if left != right { return left < right }
        // A pre-release sorts before its release.
        switch (lhs.prerelease.isEmpty, rhs.prerelease.isEmpty) {
        case (true, true): return false
        case (true, false): return false
        case (false, true): return true
        case (false, false): break
        }
        for (l, r) in zip(lhs.prerelease, rhs.prerelease) where l != r {
            switch (Int(l), Int(r)) {
            case let (a?, b?): return a < b      // numeric identifiers compare numerically
            case (.some, nil): return true       // numeric < alphanumeric
            case (nil, .some): return false
            case (nil, nil): return l < r        // ASCII order
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

// MARK: - Release feed

/// The newest release, as read from the GitHub "latest release" JSON.
struct UpdateRelease: Equatable {
    struct Asset: Equatable {
        let url: URL
        let size: Int
    }

    let version: SemanticVersion
    let pageURL: URL?
    /// The release's `Glance-X.Y.Z.dmg`, or nil if it has none we'd accept.
    let asset: Asset?
}

enum ReleaseFeed {
    /// Glance's DMG is about 10 MB; anything far bigger is not ours.
    static let maximumAssetSize = 200 * 1024 * 1024

    static func assetName(for version: SemanticVersion) -> String {
        "Glance-\(version).dmg"
    }

    private struct Release: Decodable {
        let tag_name: String
        let html_url: String?
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]?
    }

    private struct Asset: Decodable {
        let name: String
        let browser_download_url: String
        let size: Int
        let state: String?
    }

    /// Parses a GitHub release. Drafts, pre-releases and unparseable tags give
    /// nil. The asset is the one named exactly `Glance-<version>.dmg`, fully
    /// uploaded, of a plausible size, at a URL `UpdateURLPolicy` allows.
    static func parse(_ data: Data, allowLoopbackHTTP: Bool) -> UpdateRelease? {
        guard let release = try? JSONDecoder().decode(Release.self, from: data),
              release.draft != true, release.prerelease != true,
              let version = SemanticVersion(release.tag_name) else { return nil }

        let pageURL = release.html_url.flatMap(URL.init(string:)).flatMap {
            UpdateURLPolicy.isAllowed($0, allowLoopbackHTTP: allowLoopbackHTTP) ? $0 : nil
        }
        let expectedName = assetName(for: version)
        let asset = (release.assets ?? [])
            .first { $0.name == expectedName }
            .flatMap { asset -> UpdateRelease.Asset? in
                guard asset.state == nil || asset.state == "uploaded",
                      (1...maximumAssetSize).contains(asset.size),
                      let url = URL(string: asset.browser_download_url),
                      UpdateURLPolicy.isAllowed(url, allowLoopbackHTTP: allowLoopbackHTTP) else { return nil }
                return UpdateRelease.Asset(url: url, size: asset.size)
            }
        return UpdateRelease(version: version, pageURL: pageURL, asset: asset)
    }
}

/// Which URLs the updater talks to: HTTPS only. Debug builds pointed at a local
/// feed (see `UpdateFeed`) may also use plain HTTP to this Mac.
enum UpdateURLPolicy {
    static func isAllowed(_ url: URL, allowLoopbackHTTP: Bool) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        return allowLoopbackHTTP && scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(host)
    }
}

enum UpdateFeed {
    static let defaultURL = URL(string: "https://api.github.com/repos/adikondepudi/glance/releases/latest")!
    static let fallbackReleasePage = URL(string: "https://github.com/adikondepudi/glance/releases/latest")!

    /// The release feed to check.
    static var url: URL {
        #if DEBUG
        if let override = overrideURL { return override }
        #endif
        return defaultURL
    }

    /// Whether plain HTTP to this Mac is allowed — only in Debug builds using
    /// the feed override.
    static var allowsLoopbackHTTP: Bool {
        #if DEBUG
        return overrideURL != nil
        #else
        return false
        #endif
    }

    #if DEBUG
    /// Debug builds only: `defaults write com.glance.app debugUpdateFeedURL
    /// http://localhost:8000/latest.json` checks a local server serving
    /// GitHub-style release JSON instead of GitHub. Release builds have no
    /// such override.
    static let overrideDefaultsKey = "debugUpdateFeedURL"

    static var overrideURL: URL? {
        overrideURL(from: UserDefaults.standard.string(forKey: overrideDefaultsKey))
    }

    static func overrideURL(from string: String?) -> URL? {
        guard let string, let url = URL(string: string),
              UpdateURLPolicy.isAllowed(url, allowLoopbackHTTP: true) else { return nil }
        return url
    }
    #endif
}

// MARK: - Code signing

enum UpdateSignature {
    static let bundleIdentifier = "com.glance.app"

    /// Apple team IDs are ten uppercase letters or digits. Checked before a
    /// team goes into a requirement string, so it can't change its meaning.
    static func isValidTeamID(_ team: String) -> Bool {
        team.count == 10 && team.unicodeScalars.allSatisfy {
            ("A"..."Z").contains($0) || ("0"..."9").contains($0)
        }
    }

    /// A code requirement for something signed with a Developer ID
    /// Application certificate from `teamID` (Apple's anchor, the Developer ID
    /// intermediate and leaf markers, and the team as the leaf's OU), and, if
    /// given, with signing identifier `identifier`. nil for a malformed team.
    static func developerIDRequirement(teamID: String, identifier: String?) -> String? {
        guard isValidTeamID(teamID) else { return nil }
        var requirement = "anchor apple generic"
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"\(teamID)\""
        if let identifier {
            guard identifier.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else {
                return nil
            }
            requirement += " and identifier \"\(identifier)\""
        }
        return requirement
    }

    /// Whether a failed signature check with revocation checking means a
    /// certificate or notarization was revoked — as opposed to the revocation
    /// service being unreachable, which shouldn't block every update offline.
    static func isRevocation(_ status: OSStatus) -> Bool {
        [errSecCertificateRevoked, errSecCSRevokedNotarization, revokedCertificateLegacyStatus].contains(status)
    }

    /// CSSMERR_TP_CERT_REVOKED, which code signing still reports for a revoked
    /// certificate.
    static let revokedCertificateLegacyStatus: OSStatus = -2_147_409_652
}

// MARK: - Failed installs

/// A version whose install failed, remembered across launches so it isn't
/// retried on its own at every launch or check.
struct FailedUpdate: Codable, Equatable {
    let version: String
    let retryAfter: Date
}

enum UpdateRetryPolicy {
    /// How long a version that failed to verify or install waits before
    /// Glance tries it again on its own.
    static let retryDelay: TimeInterval = 3 * 24 * 60 * 60

    /// What to remember after `version` failed: nothing for a download that
    /// didn't finish (the next check tries again); for a failed check or
    /// install, wait `retryDelay`; a build this Mac can't run is never tried
    /// again on its own (a newer release is checked afresh).
    static func memory(after failure: UpdateFailure, of version: SemanticVersion, now: Date) -> FailedUpdate? {
        switch failure {
        case .download: return nil
        case .verification, .install: return FailedUpdate(version: version.description, retryAfter: now + retryDelay)
        case .incompatible: return FailedUpdate(version: version.description, retryAfter: .distantFuture)
        }
    }

    enum FailureOutcome: Equatable {
        /// Back to idle with nothing shown: a later check (or newer release)
        /// tries again, if `memory(after:of:now:)` allows.
        case quiet
        /// Show the failure, with the release page as the way forward.
        case show
        /// Open the release page instead of showing a failure.
        case openReleasePage
    }

    /// What the user sees after `failure`: a background download that didn't
    /// finish or a build this Mac can't run shows nothing; Update on a build
    /// this Mac can't run opens the release page (which says what it needs).
    static func outcome(of failure: UpdateFailure, userInitiated: Bool) -> FailureOutcome {
        switch failure {
        case .incompatible: return userInitiated ? .openReleasePage : .quiet
        case .download: return userInitiated ? .show : .quiet
        case .verification, .install: return .show
        }
    }

    /// A version that was installed but didn't start is never tried again on
    /// its own: only a newer release, or the user clicking Update, retries.
    static func memoryAfterFailedLaunch(of version: SemanticVersion) -> FailedUpdate {
        FailedUpdate(version: version.description, retryAfter: .distantFuture)
    }

    /// What to remember once the previous version is back in place: a version
    /// that was opened and didn't start is skipped for good (see
    /// `memoryAfterFailedLaunch`); one that couldn't even be opened says
    /// nothing about itself, so it waits `retryDelay` like a failed install.
    static func memoryAfterRestore(of version: SemanticVersion, opened: Bool, now: Date) -> FailedUpdate {
        opened ? memoryAfterFailedLaunch(of: version)
            : FailedUpdate(version: version.description, retryAfter: now + retryDelay)
    }

    /// Whether a failure shown this session gives way when the feed offers
    /// `release`: always for a different version; for the same one, once it
    /// may install in the background again, so it's retried without waiting
    /// for a relaunch.
    static func failureGivesWay(to release: SemanticVersion, failed: SemanticVersion?,
                                installsAutomatically: Bool, mayInstallAutomatically: Bool) -> Bool {
        release != failed || (installsAutomatically && mayInstallAutomatically)
    }

    /// Whether Glance may download and install `version` without being asked.
    static func mayInstallAutomatically(_ version: SemanticVersion, after failed: FailedUpdate?, now: Date) -> Bool {
        guard let failed, SemanticVersion(failed.version) == version else { return true }
        return now >= failed.retryAfter
    }
}

// MARK: - Launch after an update

/// Written by the copy that swaps an update in, read by the copies launched
/// after it, until the new version confirms it started (or the previous one
/// is put back).
///
/// A permanent contract: the version being replaced writes this record and
/// the version replacing it — any future version — reads it to confirm its
/// launch. Its JSON keys, `UpdateRecords.pendingLaunchKey`, the work
/// directory and sibling name prefixes and the handshake file names
/// (`UpdateInstaller.HandshakeFile`) must never change, or copies that are
/// mid-update are stranded: the new version never confirms and the previous
/// one is put back. `UpdateTests.testUpdateHandshakeContractIsPinned` pins them.
struct PendingUpdateLaunch: Codable, Equatable {
    /// The version swapped in, and the one it replaced.
    let version: String
    let previousVersion: String
    /// Where the app lives, and the hidden copy of the previous version next to it.
    let appPath: String
    let previousAppPath: String
    /// A private directory holding the launch handshake files (see
    /// `UpdateInstaller.confirmLaunch`). Wherever the version being replaced
    /// put it — `$TMPDIR` in development builds before 1.3.0, Glance's caches
    /// folder from 1.3.0 — the new version uses this path as recorded.
    let handshakePath: String
}

/// What this copy of Glance is, given a pending update launch.
enum UpdateLaunchRole: Equatable {
    /// Nothing pending.
    case none
    /// The new version: confirm once it has run for a little while.
    case newVersion
    /// The previous version, opened from its hidden copy because the new one
    /// didn't confirm: put itself back in place and relaunch from there.
    case restoringPrevious
    /// The previous version, back in place: the update failed.
    case restoredPrevious
    /// The record doesn't describe this copy (moved, replaced by hand): forget it.
    case stale

    static func evaluate(_ pending: PendingUpdateLaunch?, version: SemanticVersion, bundlePath: String,
                         restoreRequested: Bool) -> UpdateLaunchRole {
        guard let pending else { return .none }
        let path = URL(fileURLWithPath: bundlePath).standardizedFileURL.path
        let appPath = URL(fileURLWithPath: pending.appPath).standardizedFileURL.path
        let previousAppPath = URL(fileURLWithPath: pending.previousAppPath).standardizedFileURL.path
        let isNew = SemanticVersion(pending.version) == version
        let isPrevious = SemanticVersion(pending.previousVersion) == version
        if restoreRequested && isPrevious && path == previousAppPath { return .restoringPrevious }
        if path == appPath && isNew { return .newVersion }
        if path == appPath && isPrevious { return .restoredPrevious }
        return .stale
    }
}

/// A verified update waiting in Glance's caches folder, remembered so it can
/// be installed after Glance next starts. Only the version that wrote it acts
/// on it; any other just lets it go.
struct StagedUpdateRecord: Codable, Equatable {
    let version: String
    let appPath: String
    let workDirectoryPath: String
}

/// The updater's records in UserDefaults, as JSON.
enum UpdateRecords {
    /// Read across versions: see `PendingUpdateLaunch`.
    static let pendingLaunchKey = "updatePendingLaunch"
    /// Read across versions: a version that didn't start stays skipped.
    static let failedUpdateKey = "updateFailedVersion"
    static let stagedUpdateKey = "updateStagedVersion"
    /// The hidden copies next to the app that swaps created, so leftovers can
    /// be removed without listing the app's folder.
    static let siblingPathsKey = "updateSiblingPaths"

    static func stagedUpdate(in defaults: UserDefaults) -> StagedUpdateRecord? {
        decode(defaults.data(forKey: stagedUpdateKey))
    }

    static func setStagedUpdate(_ staged: StagedUpdateRecord?, in defaults: UserDefaults) {
        set(staged, forKey: stagedUpdateKey, in: defaults)
    }

    static func siblingPaths(in defaults: UserDefaults) -> [String] {
        decode(defaults.data(forKey: siblingPathsKey)) ?? []
    }

    static func setSiblingPaths(_ paths: [String], in defaults: UserDefaults) {
        set(paths.isEmpty ? nil : paths, forKey: siblingPathsKey, in: defaults)
    }

    static func pendingLaunch(in defaults: UserDefaults) -> PendingUpdateLaunch? {
        decode(defaults.data(forKey: pendingLaunchKey))
    }

    static func setPendingLaunch(_ pending: PendingUpdateLaunch?, in defaults: UserDefaults) {
        set(pending, forKey: pendingLaunchKey, in: defaults)
    }

    static func failedUpdate(in defaults: UserDefaults) -> FailedUpdate? {
        decode(defaults.data(forKey: failedUpdateKey))
    }

    static func setFailedUpdate(_ failed: FailedUpdate?, in defaults: UserDefaults) {
        set(failed, forKey: failedUpdateKey, in: defaults)
    }

    private static func decode<T: Decodable>(_ data: Data?) -> T? {
        data.flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private static func set<T: Encodable>(_ value: T?, forKey key: String, in defaults: UserDefaults) {
        if let value, let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}

// MARK: - Install location

/// What the updater knows about where the running app lives.
struct InstallLocationFacts: Equatable {
    var bundlePath: String
    var isDirectory: Bool
    var isOnReadOnlyVolume: Bool
    var bundleWritable: Bool
    var contentsWritable: Bool
    var parentWritable: Bool
    /// The volume can swap two directories in one rename (`RENAME_SWAP`).
    /// Unknown counts as yes: the swap itself then fails with nothing changed.
    var supportsSwapRenaming: Bool = true
}

enum InstallEligibility: Equatable {
    case eligible
    case notAnAppBundle
    /// Gatekeeper is running the app from a randomized read-only copy.
    case translocated
    case readOnlyVolume
    /// Replacing the app would need an administrator — we never ask.
    case notWritable
    /// The volume can't swap the app atomically.
    case noAtomicSwap

    static func evaluate(_ facts: InstallLocationFacts) -> InstallEligibility {
        guard facts.isDirectory, facts.bundlePath.hasSuffix(".app") else { return .notAnAppBundle }
        if facts.bundlePath.contains("/AppTranslocation/") { return .translocated }
        if facts.isOnReadOnlyVolume { return .readOnlyVolume }
        guard facts.bundleWritable, facts.contentsWritable, facts.parentWritable else { return .notWritable }
        guard facts.supportsSwapRenaming else { return .noAtomicSwap }
        return .eligible
    }
}

// MARK: - When to install

enum UpdateInstallTiming {
    /// How long the user must have left the keyboard and mouse alone.
    static let minimumIdle: TimeInterval = 120
    /// Keep clear of the pre-break heads-up by this much more.
    static let breakMargin = 60

    /// Whether an update downloaded and verified before Glance last quit is
    /// kept at launch, to install as soon as the release feed confirms it
    /// (see `stagedUpdateDecision`) — watched for a failed launch like any
    /// other install. Not while this copy is itself a new version that hasn't
    /// confirmed its launch yet.
    static func installsStagedUpdateAtLaunch(_ staged: SemanticVersion, currentVersion: SemanticVersion,
                                             installsAutomatically: Bool, mayInstallAutomatically: Bool,
                                             confirmingLaunch: Bool) -> Bool {
        installsAutomatically && mayInstallAutomatically && !confirmingLaunch && staged > currentVersion
    }

    enum StagedUpdateDecision: Equatable {
        /// No check has reached the feed this session: keep it, don't install.
        case wait
        /// The feed's latest release is exactly this version.
        case install
        /// The feed offers another version — newer, or older because this one
        /// was withdrawn: delete it.
        case discard
    }

    /// The release feed decides whether a staged update may install: only
    /// after a check this session returned exactly its version. `feedLatest`
    /// is the latest version the last successful check returned, or nil.
    static func stagedUpdateDecision(staged: SemanticVersion, feedLatest: SemanticVersion?) -> StagedUpdateDecision {
        guard let feedLatest else { return .wait }
        return feedLatest == staged ? .install : .discard
    }

    /// How long the feed's answer may stand behind an install. Wall-clock
    /// time, so a Mac that slept through a withdrawal asks again on waking.
    static let feedAnswerLifetime: TimeInterval = 10 * 60
    /// At most one check before an automatic install this often.
    static let checkBeforeInstallInterval: TimeInterval = 15 * 60

    /// Whether the last successful check (at `answeredAt`) is recent enough
    /// to install from. No answer, or one from the future (the clock moved
    /// back), is stale.
    static func isFeedAnswerFresh(answeredAt: Date?, now: Date) -> Bool {
        guard let answeredAt else { return false }
        let age = now.timeIntervalSince(answeredAt)
        return age >= 0 && age <= feedAnswerLifetime
    }

    enum InstallGate: Equatable {
        /// A fresh answer offers exactly this version.
        case install
        /// The answer is stale: check the feed, and install only from that.
        case checkFirst
        /// Don't install now: a fresh answer offers another version, or a
        /// check before an automatic install ran too recently.
        case wait
    }

    /// Whether a staged update installs now. It needs a fresh feed answer
    /// offering exactly its version; with a stale one it checks first — on
    /// Update every time, for an automatic install at most once per
    /// `checkBeforeInstallInterval` (`lastCheckBeforeInstall`; one from the
    /// future doesn't hold a check back). A failed check refreshes nothing.
    static func installGate(staged: SemanticVersion, feedLatest: SemanticVersion?, answeredAt: Date?,
                            lastCheckBeforeInstall: Date?, userInitiated: Bool, now: Date) -> InstallGate {
        if isFeedAnswerFresh(answeredAt: answeredAt, now: now) {
            return stagedUpdateDecision(staged: staged, feedLatest: feedLatest) == .install ? .install : .wait
        }
        if userInitiated { return .checkFirst }
        guard let lastCheckBeforeInstall else { return .checkFirst }
        let since = now.timeIntervalSince(lastCheckBeforeInstall)
        return since < 0 || since >= checkBeforeInstallInterval ? .checkFirst : .wait
    }

    /// Whether a downloaded update may install (and relaunch Glance) now:
    /// the user has been away for a couple of minutes, and no break, heads-up,
    /// smart pause or user pause would be interrupted. A relaunch forgets a
    /// pause, so a paused Glance waits until it's resumed or quit.
    static func isQuietMoment(state: BreakState, secondsUntilBreak: Int, headsUpSeconds: Int,
                              systemIdle: TimeInterval) -> Bool {
        guard systemIdle >= minimumIdle else { return false }
        switch state {
        case .idle, .outsideSchedule:
            return true
        case .working:
            return secondsUntilBreak > max(headsUpSeconds, 0) + breakMargin
        case .reminding, .onBreak, .smartPaused, .paused:
            return false
        }
    }
}

// MARK: - Compatibility

/// Whether a build can run on this Mac, from its Info.plist and executable.
/// Checked before the swap: a build this Mac can't run would be rolled back
/// after a failed launch and skipped for good.
enum UpdateCompatibility {
    /// `minimumSystemVersion` is the build's `LSMinimumSystemVersion` (none
    /// means no limit; one that can't be read refuses); `architectures` its
    /// executable's CPU types; `machineArchitecture` this Mac's native one.
    static func canRun(minimumSystemVersion: String?, architectures: [Int], on system: OperatingSystemVersion,
                       machineArchitecture: Int) -> Bool {
        guard architectures.contains(machineArchitecture) else { return false }
        guard let minimumSystemVersion else { return true }
        let parts = minimumSystemVersion.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return false }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 9, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(part) else { return false }
            numbers.append(number)
        }
        while numbers.count < 3 { numbers.append(0) }
        return (numbers[0], numbers[1], numbers[2])
            <= (system.majorVersion, system.minorVersion, system.patchVersion)
    }

    /// This Mac's native CPU type — arm64 on Apple silicon, even when this
    /// copy runs under Rosetta.
    static var machineArchitecture: Int {
        var isARM: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let found = sysctlbyname("hw.optional.arm64", &isARM, &size, nil, 0) == 0
        return found && isARM == 1 ? NSBundleExecutableArchitectureARM64 : NSBundleExecutableArchitectureX86_64
    }
}

// MARK: - After the launch is confirmed

/// Work that waits until this launch of a new version is confirmed, such as
/// settings migrations: if the previous version is put back, it must find its
/// settings as it left them. Without an update to confirm, work runs at once.
/// Used on the main thread only.
final class LaunchConfirmationQueue {
    /// nil once confirmed (or with nothing to confirm).
    private var waiting: [() -> Void]?

    /// This launch is a new version waiting to confirm.
    func hold() {
        if waiting == nil { waiting = [] }
    }

    func run(_ work: @escaping () -> Void) {
        if waiting != nil { waiting?.append(work) } else { work() }
    }

    /// Confirmed: run what waited.
    func confirmed() {
        let work = waiting ?? []
        waiting = nil
        work.forEach { $0() }
    }

    /// The previous version is being put back: this copy quits, and what
    /// waited never runs.
    func abandon() {
        if waiting != nil { waiting = [] }
    }
}
