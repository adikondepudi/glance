import Foundation
import Security
import os.log

/// Why an update didn't install. The UI says which step failed and offers the
/// release page instead.
enum UpdateFailure: Error, Equatable {
    case download
    case verification
    case install
    /// This Mac can't run the build (macOS version or architecture). Never
    /// shown: background installs go quiet, Update opens the release page
    /// (see `UpdateRetryPolicy.outcome`).
    case incompatible

    var message: String {
        switch self {
        case .download:
            return String(localized: "The download didn't finish.", comment: "Why an update failed")
        case .verification:
            return String(localized: "The update couldn't be verified.", comment: "Why an update failed: its code signature or version didn't check out")
        case .install, .incompatible:
            return String(localized: "The update couldn't be installed.", comment: "Why an update failed")
        }
    }
}

/// A verified copy of the new app in a private directory in Glance's caches
/// folder, ready to be moved into place.
struct StagedUpdate: Equatable {
    let version: SemanticVersion
    let appURL: URL
    let workDirectory: URL

    var record: StagedUpdateRecord {
        StagedUpdateRecord(version: version.description, appPath: appURL.path, workDirectoryPath: workDirectory.path)
    }
}

/// The side effects of self-updating: fetching the release feed, downloading
/// and unpacking the DMG, checking code signatures, swapping the app bundle,
/// and the launch handshake that keeps the previous version until the new one
/// has started. Every decision lives in UpdateLogic.
///
/// Every install is run by the version being replaced, so this code ships
/// frozen into each release for its next update. How an install goes:
/// 1. Glance copies the verified update next to the app, checks its signature
///    and version again, checks the app on disk is still this version, and
///    swaps the two bundles in one atomic rename (`renamex_np` with
///    `RENAME_SWAP`) while holding the bundle lock exclusively. The previous
///    version stays next to the app as a hidden `.glance-old-*.app`; the
///    hidden paths are recorded so a later launch can clean up without
///    listing the app's folder. If anything fails before the swap, nothing
///    has changed.
/// 2. Glance records a `PendingUpdateLaunch`, starts `helperScript` and quits.
///    The helper never touches an app bundle: it waits for Glance to exit
///    (stopping it after `quitTimeout`), opens the new version, and waits for
///    it to confirm. If the new version can't even be opened (`open` fails
///    `openAttempts` times and no copy of it is running), the helper skips
///    the wait and goes straight to step 4, marking the attempt
///    `unopenedMarker` so the failure isn't held against the version for good.
/// 3. The new version confirms after running `launchConfirmationDelay`
///    seconds by renaming the handshake file `pending` to `confirmed`, then
///    deletes the previous version.
/// 4. If it hasn't confirmed `launchConfirmationWindow` seconds after being
///    opened, the helper claims the handshake instead (`pending` to
///    `rollback`) and runs the previous version's executable from its hidden
///    copy with `restoreArgument`. That copy locks the handshake file, claims
///    it (`rollback` to `restoring`), stops the new version, takes the bundle
///    lock, swaps itself back into place, marks the handshake `restored`, and
///    has a helper open it from there. If it can't, it hands the handshake
///    back (`restoring` to `pending`) and reopens the new version.
/// 5. A new version that finds `rollback` waits `rollbackGrace` to be stopped;
///    still running, the restore didn't happen, so it takes the handshake
///    (`rollback` to `confirmed`) and stays. It also takes over a `restoring`
///    whose lock nobody holds (the restorer died) if it's still in place.
/// Every step is a rename of the one handshake file, so exactly one side wins
/// each race, whatever the clocks say. Quitting never installs: a downloaded
/// update installs after Glance next starts, once the release feed still
/// offers it, through the same steps.
enum UpdateInstaller {
    static let workDirectoryPrefix = "glance-update."
    static let stagedSiblingPrefix = ".glance-update-"
    static let backupSiblingPrefix = ".glance-old-"
    /// The verified copy's name inside the work directory.
    static let stagedAppName = "Glance.app"
    /// Leftovers younger than this may belong to an update in progress.
    static let leftoverAge: TimeInterval = 10 * 60
    /// Passed to the previous version when it should put itself back.
    static let restoreArgument = "--restore-previous-version"
    /// The new version confirms it started after running this long…
    static let launchConfirmationDelay: TimeInterval = 10
    /// …and is restored over if it hasn't this many seconds after being opened.
    static let launchConfirmationWindow = 90
    /// How long a new version that finds a rollback claim waits to be stopped
    /// before deciding the restore isn't happening.
    static let rollbackGrace: TimeInterval = 30
    /// How long the helper waits for the copy that's quitting before it stops
    /// it with SIGKILL and goes on.
    static let quitTimeout = 20
    /// How many times the helper tries `open`, this many seconds apart (and
    /// once more after the last), before deciding the new version can't be
    /// opened: about 30 seconds in all.
    static let openAttempts = 5
    static let openRetrySpacing = 6
    /// Left in the handshake directory by the helper when `open` kept failing
    /// and it had the previous version put back: the new version never ran.
    /// Written by the helper and read by the restored copy — both the version
    /// being replaced — so not part of the handshake contract.
    static let unopenedMarker = "unopened"

    /// Part of the permanent contract described at `PendingUpdateLaunch`.
    enum HandshakeFile {
        static let pending = "pending"
        static let confirmed = "confirmed"
        static let rollback = "rollback"
        static let restoring = "restoring"
        static let restored = "restored"
    }

    /// Which step failed, for `log stream --predicate 'subsystem == "com.glance.app"'`.
    static let logger = Logger(subsystem: "com.glance.app", category: "Update")

    // MARK: Feed

    static func fetchRelease(from url: URL, allowLoopbackHTTP: Bool) async -> UpdateRelease? {
        guard UpdateURLPolicy.isAllowed(url, allowLoopbackHTTP: allowLoopbackHTTP) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 10
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let redirects = RedirectPolicy(allowLoopbackHTTP: allowLoopbackHTTP)
        guard let (data, response) = try? await session.data(for: request, delegate: redirects),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let finalURL = http.url, UpdateURLPolicy.isAllowed(finalURL, allowLoopbackHTTP: allowLoopbackHTTP)
        else { return nil }
        return ReleaseFeed.parse(data, allowLoopbackHTTP: allowLoopbackHTTP)
    }

    // MARK: Work directory

    /// Where updates are staged: Glance's folder in ~/Library/Caches. Unlike
    /// `$TMPDIR`, which macOS clears of files untouched for three days, it
    /// keeps a downloaded update until it's installed.
    static var stagingDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Caches")
        return caches.appendingPathComponent(UpdateSignature.bundleIdentifier, isDirectory: true)
    }

    /// The folders a work directory may be left in: the staging directory,
    /// and `$TMPDIR`, where development builds before 1.3.0 staged.
    static var leftoverDirectories: [URL] {
        [stagingDirectory, URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)]
    }

    /// A fresh directory only this user can read, in `directory`.
    static func makeWorkDirectory(in directory: URL = stagingDirectory) throws -> URL {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw UpdateFailure.download
        }
        let template = (directory.path as NSString).appendingPathComponent(workDirectoryPrefix + "XXXXXXXX")
        var buffer = Array(template.utf8CString)
        guard mkdtemp(&buffer) != nil else { throw UpdateFailure.download }
        let path = String(cString: buffer)
        // mkdtemp creates it 0700; be explicit anyway.
        chmod(path, 0o700)
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func removeWorkDirectory(_ url: URL) {
        guard url.lastPathComponent.hasPrefix(workDirectoryPrefix) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Removes the work directories an interrupted update may have left in
    /// `directory`, except anything changed in the last `leftoverAge` (another
    /// copy of Glance may be mid-install) and the paths in `keeping`.
    static func removeTemporaryLeftovers(keeping: [String], now: Date = Date(), in directory: URL) {
        let kept = Set(keeping.map(canonicalPath))
        for item in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where item.hasPrefix(workDirectoryPrefix) {
            removeIfOld(directory.appendingPathComponent(item), kept: kept, now: now)
        }
    }

    /// Removes hidden copies that swaps recorded next to `bundleURL` — never
    /// listing its folder, which in Desktop, Documents or Downloads would make
    /// macOS ask for access. Skips what's recent or in `keeping`. Returns the
    /// recorded paths that should stay recorded (still there).
    static func removeSiblingLeftovers(_ recorded: [String], of bundleURL: URL, keeping: [String],
                                       now: Date = Date()) -> [String] {
        let kept = Set((keeping + [bundleURL.path]).map(canonicalPath))
        let parent = canonicalPath(bundleURL.deletingLastPathComponent().path)
        var remaining: [String] = []
        for path in recorded {
            let url = URL(fileURLWithPath: path)
            let name = url.lastPathComponent
            // Only ever a hidden sibling of the app: a damaged record names nothing else.
            guard canonicalPath(url.deletingLastPathComponent().path) == parent, name.hasSuffix(".app"),
                  name.hasPrefix(stagedSiblingPrefix) || name.hasPrefix(backupSiblingPrefix),
                  FileManager.default.fileExists(atPath: path)
            else { continue }
            removeIfOld(url, kept: kept, now: now)
            if FileManager.default.fileExists(atPath: path), !remaining.contains(path) { remaining.append(path) }
        }
        return remaining
    }

    private static func removeIfOld(_ url: URL, kept: Set<String>, now: Date) {
        guard !kept.contains(canonicalPath(url.path)),
              let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              now.timeIntervalSince(modified) > leftoverAge
        else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// The staged update `record` names, if it's still there and where only
    /// Glance puts one: `Glance.app` in a work directory directly inside the
    /// staging directory. A record naming anything else is ignored.
    static func stagedUpdate(from record: StagedUpdateRecord, in directory: URL = stagingDirectory) -> StagedUpdate? {
        let work = URL(fileURLWithPath: record.workDirectoryPath, isDirectory: true)
        let app = URL(fileURLWithPath: record.appPath, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard let version = SemanticVersion(record.version),
              work.lastPathComponent.hasPrefix(workDirectoryPrefix),
              canonicalPath(work.deletingLastPathComponent().path) == canonicalPath(directory.path),
              canonicalPath(app.path) == canonicalPath(work.appendingPathComponent(stagedAppName).path),
              FileManager.default.fileExists(atPath: app.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return nil }
        return StagedUpdate(version: version, appURL: app, workDirectory: work)
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    // MARK: Download

    /// Downloads the DMG into `workDirectory` (under a fixed name — nothing
    /// from the feed becomes part of a path) and checks its size. Background
    /// downloads stay off expensive (cellular, hotspot) and constrained (Low
    /// Data Mode) networks; one the user asked for may use them.
    static func download(_ asset: UpdateRelease.Asset, into workDirectory: URL, allowLoopbackHTTP: Bool,
                         userInitiated: Bool, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        guard UpdateURLPolicy.isAllowed(asset.url, allowLoopbackHTTP: allowLoopbackHTTP) else {
            throw UpdateFailure.download
        }
        let destination = workDirectory.appendingPathComponent("Update.dmg")
        let delegate = DownloadDelegate(destination: destination, expectedSize: Int64(asset.size),
                                        allowLoopbackHTTP: allowLoopbackHTTP, progress: progress)
        let session = URLSession(configuration: downloadConfiguration(userInitiated: userInitiated),
                                 delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            delegate.continuation = continuation
            session.downloadTask(with: asset.url).resume()
        }
        return destination
    }

    static func downloadConfiguration(userInitiated: Bool) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 30 * 60
        configuration.allowsExpensiveNetworkAccess = userInitiated
        configuration.allowsConstrainedNetworkAccess = userInitiated
        return configuration
    }

    // MARK: Unpack and verify

    /// Checks the DMG's signature, mounts it read-only in the work directory,
    /// copies the app out, always detaches, then checks the copy's signature
    /// and version. Blocks while hdiutil and ditto run.
    static func unpack(dmg: URL, in workDirectory: URL, expectedVersion: SemanticVersion,
                       currentVersion: SemanticVersion, teamID: String) throws -> StagedUpdate {
        guard let dmgRequirement = UpdateSignature.developerIDRequirement(teamID: teamID, identifier: nil),
              isValidSignature(at: dmg, requirement: dmgRequirement, flags: [], network: .checkRevocation)
        else {
            logger.error("Disk image signature check failed")
            throw UpdateFailure.verification
        }

        let mountPoint = workDirectory.appendingPathComponent("mount", isDirectory: true)
        let staged = workDirectory.appendingPathComponent(stagedAppName, isDirectory: true)
        try? FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let attached = run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen",
                                                "-mountpoint", mountPoint.path, dmg.path], timeout: 120)
        var copied = false
        if attached, let app = singleApp(in: mountPoint) {
            copied = run("/usr/bin/ditto", [app.path, staged.path], timeout: 120)
        }
        // Detach even after a failed attach, in case it got partway.
        if !run("/usr/bin/hdiutil", ["detach", mountPoint.path], timeout: 60), attached {
            _ = run("/usr/bin/hdiutil", ["detach", "-force", mountPoint.path], timeout: 60)
        }
        try? FileManager.default.removeItem(at: dmg)
        guard copied else {
            logger.error("Unpacking the disk image failed (attached: \(attached))")
            throw UpdateFailure.install
        }

        guard verifyApp(at: staged, teamID: teamID, expectedVersion: expectedVersion, currentVersion: currentVersion,
                        network: .checkRevocation)
        else { throw UpdateFailure.verification }
        guard canRunOnThisMac(staged) else { throw UpdateFailure.incompatible }
        return StagedUpdate(version: expectedVersion, appURL: staged, workDirectory: workDirectory)
    }

    /// The one real `.app` directory at the top of the mounted image.
    private static func singleApp(in mountPoint: URL) -> URL? {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let items = (try? FileManager.default.contentsOfDirectory(at: mountPoint, includingPropertiesForKeys: keys)) ?? []
        let apps = items.filter { item in
            guard item.pathExtension == "app", let values = try? item.resourceValues(forKeys: Set(keys)) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }
        return apps.count == 1 ? apps[0] : nil
    }

    enum NetworkUse {
        /// Right after the download: also ask whether the certificate or
        /// notarization was revoked. If the revocation service can't be
        /// reached, the signature alone decides.
        case checkRevocation
        /// Just before the swap, possibly offline: the same copy already
        /// passed the revocation check.
        case offline
    }

    /// The app at `url` is signed by `teamID`'s Developer ID as com.glance.app
    /// (strict, nested code, every architecture), and its version is exactly
    /// the release's and newer than this one.
    static func verifyApp(at url: URL, teamID: String, expectedVersion: SemanticVersion,
                          currentVersion: SemanticVersion, network: NetworkUse) -> Bool {
        guard let requirement = UpdateSignature.developerIDRequirement(teamID: teamID,
                                                                       identifier: UpdateSignature.bundleIdentifier)
        else { return false }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        guard isValidSignature(at: url, requirement: requirement, flags: flags, network: network) else {
            logger.error("App signature check failed")
            return false
        }

        // Info.plist is sealed by the signature just checked.
        let infoURL = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: infoURL),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == UpdateSignature.bundleIdentifier,
              let versionString = info["CFBundleShortVersionString"] as? String,
              let version = SemanticVersion(versionString), version == expectedVersion, version > currentVersion
        else {
            logger.error("App identifier or version check failed (expected \(expectedVersion.description, privacy: .public))")
            return false
        }
        return true
    }

    private static func isValidSignature(at url: URL, requirement: String, flags: SecCSFlags, network: NetworkUse) -> Bool {
        let offline = flags.union(.noNetworkAccess)
        guard network == .checkRevocation else { return signatureStatus(at: url, requirement: requirement, flags: offline) == errSecSuccess }
        let status = signatureStatus(at: url, requirement: requirement,
                                     flags: flags.union(.enforceRevocationChecks))
        if status == errSecSuccess { return true }
        if UpdateSignature.isRevocation(status) {
            logger.error("The update's signing certificate or notarization was revoked (\(status))")
            return false
        }
        // Offline, or the revocation service is blocked or down: the signature
        // alone decides, as it did before revocation checking.
        logger.notice("Revocation check failed (\(status)); checking the signature alone")
        return signatureStatus(at: url, requirement: requirement, flags: offline) == errSecSuccess
    }

    /// A fresh SecStaticCode per check: Security caches a code object's
    /// validation, which would let one check answer for another's flags.
    private static func signatureStatus(at url: URL, requirement: String, flags: SecCSFlags) -> OSStatus {
        var staticCode: SecStaticCode?
        var compiled: SecRequirement?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess, let staticCode,
              SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess, let compiled
        else { return errSecCSStaticCodeNotFound }
        return SecStaticCodeCheckValidity(staticCode, flags, compiled)
    }

    // MARK: This copy

    /// The team of the Developer ID certificate this running copy is validly
    /// signed with, or nil (development, ad-hoc and unsigned builds), in which
    /// case Glance never installs updates itself.
    static func runningDeveloperIDTeam() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              let requirementString = UpdateSignature.developerIDRequirement(teamID: team,
                                                                             identifier: UpdateSignature.bundleIdentifier)
        else { return nil }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementString as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess
        else { return nil }
        return team
    }

    /// Whether the build at `app` can run on this Mac: its
    /// `LSMinimumSystemVersion` isn't newer than this macOS, and its executable
    /// has this Mac's architecture. False if either can't be read.
    /// `LSMinimumSystemVersionByArchitecture` is ignored: Glance doesn't set it.
    static func canRunOnThisMac(_ app: URL) -> Bool {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let architectures = Bundle(url: app)?.executableArchitectures?.map(\.intValue)
        else { return false }
        let minimum = info["LSMinimumSystemVersion"]
        guard minimum == nil || minimum is String else { return false }
        let canRun = UpdateCompatibility.canRun(minimumSystemVersion: minimum as? String, architectures: architectures,
                                                on: ProcessInfo.processInfo.operatingSystemVersion,
                                                machineArchitecture: UpdateCompatibility.machineArchitecture)
        if !canRun {
            logger.error("This Mac can't run the update (needs macOS \(minimum as? String ?? "?", privacy: .public), architectures \(architectures, privacy: .public))")
        }
        return canRun
    }

    static func installEligibility(of bundleURL: URL) -> InstallEligibility {
        let fileManager = FileManager.default
        let path = bundleURL.path
        var isDirectory: ObjCBool = false
        let exists = fileManager.fileExists(atPath: path, isDirectory: &isDirectory)
        let volume = try? bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeSupportsSwapRenamingKey])
        let readOnly = volume?.volumeIsReadOnly ?? true
        return InstallEligibility.evaluate(InstallLocationFacts(
            bundlePath: path,
            isDirectory: exists && isDirectory.boolValue,
            isOnReadOnlyVolume: readOnly,
            bundleWritable: fileManager.isWritableFile(atPath: path),
            contentsWritable: fileManager.isWritableFile(atPath: bundleURL.appendingPathComponent("Contents").path),
            parentWritable: fileManager.isWritableFile(atPath: bundleURL.deletingLastPathComponent().path),
            supportsSwapRenaming: volume?.volumeSupportsSwapRenaming ?? true
        ))
    }

    // MARK: Swap

    /// Refuses a swap: the app on disk is no longer the version that's
    /// running (another copy was installed meanwhile, say with Homebrew), so
    /// the staged update must not go over it.
    struct AppReplacedError: Error {}

    /// Refuses a swap: the staged copy is gone or damaged (say, cleared from
    /// the caches folder). Nothing is wrong with the update: download it again.
    struct StagedCopyUnusableError: Error {}

    /// Puts the staged update in place of the app at `target` in one atomic
    /// rename, keeping the previous app next to it as a hidden
    /// `.glance-old-*.app`. `recordSiblings` gets the hidden paths before
    /// they're created. `verify` checks the staged copy first (failing that,
    /// it's downloaded again: `StagedCopyUnusableError`) and the copy beside
    /// the app right before the swap; `canRun` checks this Mac can run it; and
    /// the app at `target` must still be `currentVersion` of Glance. Throws —
    /// with nothing changed — if any step before the swap fails. Blocks while
    /// ditto runs.
    static func swapIn(_ staged: StagedUpdate, replacing target: URL, currentVersion: SemanticVersion,
                       verify: (URL) -> Bool, canRun: (URL) -> Bool = UpdateInstaller.canRunOnThisMac,
                       recordSiblings: ([URL]) -> Void,
                       token: String = UUID().uuidString) throws -> PendingUpdateLaunch {
        let fileManager = FileManager.default
        let eligibility = installEligibility(of: target)
        guard eligibility == .eligible else {
            logger.error("Can't replace the app here: \(String(describing: eligibility), privacy: .public)")
            throw UpdateFailure.install
        }
        guard verify(staged.appURL) else {
            logger.notice("The staged update is missing or damaged; it will be downloaded again")
            throw StagedCopyUnusableError()
        }
        guard canRun(staged.appURL) else { throw UpdateFailure.incompatible }
        let parent = target.deletingLastPathComponent()
        let incoming = parent.appendingPathComponent(stagedSiblingPrefix + token + ".app", isDirectory: true)
        let previous = parent.appendingPathComponent(backupSiblingPrefix + token + ".app", isDirectory: true)
        let handshake = staged.workDirectory.appendingPathComponent(HandshakeFile.pending)
        guard fileManager.createFile(atPath: handshake.path, contents: nil) else {
            logger.error("Creating the launch handshake failed")
            throw UpdateFailure.install
        }
        recordSiblings([incoming, previous])
        // Same folder as the app, so the swap is a rename on one volume.
        guard run("/usr/bin/ditto", [staged.appURL.path, incoming.path], timeout: 120) else {
            logger.error("Copying the update next to the app failed")
            try? fileManager.removeItem(at: incoming)
            throw UpdateFailure.install
        }
        // ditto keeps the build's dates; date the copy now so another copy's
        // leftover sweep leaves it alone.
        touch(incoming)
        guard verify(incoming) else {
            logger.error("The copy next to the app failed verification")
            try? fileManager.removeItem(at: incoming)
            throw UpdateFailure.verification
        }
        guard isGlance(at: target, version: currentVersion) else {
            logger.error("The app on disk is no longer \(currentVersion.description, privacy: .public); not replacing it")
            try? fileManager.removeItem(at: incoming)
            throw AppReplacedError()
        }
        guard exchange(incoming, target) else {
            logger.error("Swapping the app failed (errno \(errno))")
            try? fileManager.removeItem(at: incoming)
            throw UpdateFailure.install
        }
        // `incoming` now holds the previous version.
        let kept = rename(incoming.path, previous.path) == 0 ? previous : incoming
        touch(kept)
        try? fileManager.removeItem(at: staged.appURL)
        return PendingUpdateLaunch(version: staged.version.description, previousVersion: currentVersion.description,
                                   appPath: target.path, previousAppPath: kept.path,
                                   handshakePath: staged.workDirectory.path)
    }

    /// Whether the bundle at `url` says it's Glance `version`. Not a security
    /// check (the Info.plist isn't verified here): it keeps a swap or restore
    /// from going over a different copy than the one it means to replace.
    static func isGlance(at url: URL, version: SemanticVersion) -> Bool {
        guard let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == UpdateSignature.bundleIdentifier,
              let versionString = info["CFBundleShortVersionString"] as? String
        else { return false }
        return SemanticVersion(versionString) == version
    }

    /// Swaps two directories in one atomic rename: both exist afterwards,
    /// whatever happens.
    static func exchange(_ first: URL, _ second: URL) -> Bool {
        renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0
    }

    /// Takes back a swap whose relaunch couldn't be arranged: the previous
    /// version returns to the app's path and the new one is deleted.
    static func undoSwap(_ pending: PendingUpdateLaunch) -> Bool {
        guard isPreviousCopy(pending),
              exchange(URL(fileURLWithPath: pending.previousAppPath), URL(fileURLWithPath: pending.appPath))
        else { return false }
        removePreviousCopy(pending)
        return true
    }

    /// The recorded previous copy is a hidden sibling of the app made by
    /// `swapIn` — never anything else a damaged record might name.
    static func isPreviousCopy(_ pending: PendingUpdateLaunch) -> Bool {
        let app = URL(fileURLWithPath: pending.appPath).standardizedFileURL
        let previous = URL(fileURLWithPath: pending.previousAppPath).standardizedFileURL
        let name = previous.lastPathComponent
        return previous.deletingLastPathComponent().path == app.deletingLastPathComponent().path
            && name.hasSuffix(".app") && (name.hasPrefix(backupSiblingPrefix) || name.hasPrefix(stagedSiblingPrefix))
    }

    static func removePreviousCopy(_ pending: PendingUpdateLaunch) {
        guard isPreviousCopy(pending) else { return }
        try? FileManager.default.removeItem(atPath: pending.previousAppPath)
    }

    private static func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    // MARK: Launch handshake

    enum LaunchConfirmation: Equatable {
        /// This new version stays; the previous one was deleted.
        case confirmed
        /// The helper claimed a rollback, or the previous version is putting
        /// itself back: keep running, and check again after `rollbackGrace`.
        case waiting
        /// The previous version is back in place: quit.
        case restored
    }

    /// Whether the helper opened the new version before having the previous
    /// one put back: false if it left `unopenedMarker`, and when that can't be
    /// told (the handshake folder is gone or isn't one of ours), so a version
    /// that may never have run is retried after a while, not skipped for good.
    static func newVersionWasOpened(_ pending: PendingUpdateLaunch) -> Bool {
        let handshake = URL(fileURLWithPath: pending.handshakePath, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard handshake.lastPathComponent.hasPrefix(workDirectoryPrefix),
              FileManager.default.fileExists(atPath: handshake.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return false }
        return !FileManager.default.fileExists(atPath: handshake.appendingPathComponent(unopenedMarker).path)
    }

    /// Called by the new version once it has run for a little while, and
    /// again while it's `.waiting`. With `reclaimRollback` (after waiting
    /// `rollbackGrace`), it takes back a rollback claim nobody acted on.
    /// Every decision is an atomic rename of the handshake file or made under
    /// the restorer's lock, never a clock.
    static func confirmLaunch(_ pending: PendingUpdateLaunch, reclaimRollback: Bool) -> LaunchConfirmation {
        let handshake = URL(fileURLWithPath: pending.handshakePath, isDirectory: true)
        func path(_ file: String) -> String { handshake.appendingPathComponent(file).path }
        func confirmed() -> LaunchConfirmation {
            removePreviousCopy(pending)
            return .confirmed
        }
        guard handshake.lastPathComponent.hasPrefix(workDirectoryPrefix) else { return confirmed() }
        let fileManager = FileManager.default
        // The file may be renamed under us between looks; try again then.
        for _ in 0..<4 {
            if rename(path(HandshakeFile.pending), path(HandshakeFile.confirmed)) == 0 { return confirmed() }
            if fileManager.fileExists(atPath: path(HandshakeFile.rollback)) {
                guard reclaimRollback else { return .waiting }
                if rename(path(HandshakeFile.rollback), path(HandshakeFile.confirmed)) == 0 { return confirmed() }
                continue
            }
            if fileManager.fileExists(atPath: path(HandshakeFile.restoring)) {
                let claim = open(path(HandshakeFile.restoring), O_RDONLY | O_CLOEXEC)
                guard claim >= 0 else { continue }
                defer { close(claim) }
                // The restorer holds this lock from before its claim until
                // it's done: busy means it's at work.
                guard flock(claim, LOCK_EX | LOCK_NB) == 0 else { return .waiting }
                guard let version = SemanticVersion(pending.version),
                      isGlance(at: URL(fileURLWithPath: pending.appPath), version: version)
                else { return .restored }
                // The restorer died before swapping: this version is still in place.
                if rename(path(HandshakeFile.restoring), path(HandshakeFile.confirmed)) == 0 { return confirmed() }
                continue
            }
            if fileManager.fileExists(atPath: path(HandshakeFile.restored)) { return .restored }
            if !fileManager.fileExists(atPath: path(HandshakeFile.pending)) {
                // Confirmed earlier, or the handshake was cleaned away with the
                // temporary folder: either way nobody can restore.
                return confirmed()
            }
        }
        return .waiting
    }

    enum RestoreOutcome: Equatable {
        /// The previous version is back at the app's path.
        case restored
        /// Nothing stopped or swapped: the new version kept itself, or the
        /// bundles aren't the ones the record names (any claim was handed back).
        case notNeeded
        /// Stopped the new version but couldn't put the previous one back
        /// (another account runs Glance from the bundle, or the swap failed):
        /// the handshake went back to the new version, to be reopened.
        case handedBack
    }

    /// Run by the previous version from its hidden copy after the new one
    /// didn't confirm. Locks and claims the rollback, checks both bundles are
    /// the versions the record names, stops the new version
    /// (`stopNewVersion`), takes the bundle lock exclusively (`lockApp`, as a
    /// swap does), and swaps itself back to the app's path.
    static func restorePrevious(_ pending: PendingUpdateLaunch, stopNewVersion: () -> Void,
                                lockApp: (URL) -> BundleLock?) -> RestoreOutcome {
        let app = URL(fileURLWithPath: pending.appPath)
        let previous = URL(fileURLWithPath: pending.previousAppPath)
        let handshake = URL(fileURLWithPath: pending.handshakePath, isDirectory: true)
        func path(_ file: String) -> String { handshake.appendingPathComponent(file).path }
        guard isPreviousCopy(pending), handshake.lastPathComponent.hasPrefix(workDirectoryPrefix),
              let version = SemanticVersion(pending.version),
              let previousVersion = SemanticVersion(pending.previousVersion)
        else { return .notNeeded }

        // Lock first, then claim: whenever `restoring` exists, its lock is held
        // until it's renamed again, so a free lock means the restorer died.
        let claim = open(path(HandshakeFile.rollback), O_RDONLY | O_CLOEXEC)
        guard claim >= 0 else { return .notNeeded }
        defer { close(claim) }
        guard flock(claim, LOCK_EX | LOCK_NB) == 0,
              rename(path(HandshakeFile.rollback), path(HandshakeFile.restoring)) == 0
        else { return .notNeeded }

        func handBack() { _ = rename(path(HandshakeFile.restoring), path(HandshakeFile.pending)) }
        // Never stop or replace a copy someone installed meanwhile.
        guard isGlance(at: app, version: version), isGlance(at: previous, version: previousVersion) else {
            logger.error("The app or its previous copy isn't the version the update recorded; not restoring")
            handBack()
            return .notNeeded
        }
        stopNewVersion()
        let lock = lockApp(app)
        defer { lock?.release() }
        guard lock != nil, isGlance(at: app, version: version), exchange(previous, app) else {
            logger.error("Putting the previous version back failed (locked: \(lock != nil), errno \(errno))")
            handBack()
            return .handedBack
        }
        _ = rename(path(HandshakeFile.restoring), path(HandshakeFile.restored))
        logger.notice("Put \(pending.previousVersion, privacy: .public) back after \(pending.version, privacy: .public) didn't start")
        return .restored
    }

    /// The bundle lock on `app`, exclusively, waiting up to ten seconds for a
    /// stopped copy to exit. nil if another copy (say in another account)
    /// keeps running from it.
    static func lockExclusively(_ app: URL) -> BundleLock? {
        let lock = BundleLock(bundleURL: app)
        for attempt in 0..<100 {
            if lock.lockExclusive() { return lock }
            if attempt < 99 { usleep(100_000) }
        }
        return nil
    }

    // MARK: Helper

    /// Starts the helper for this process: once it exits, open `target`, and
    /// with `watch`, run `restorer` to put the previous version back if
    /// `target` doesn't confirm in time.
    static func spawnHelper(target: URL, restorer: URL?, handshake: URL, watch: Bool) -> Bool {
        let arguments = helperArguments(pid: getpid(), opener: "/usr/bin/open", target: target, restorer: restorer,
                                        handshake: handshake, watch: watch, window: launchConfirmationWindow,
                                        quitTimeout: quitTimeout, openRetrySpacing: openRetrySpacing)
        guard spawnDetached("/bin/sh", ["-c", helperScript, "glance-update"] + arguments) else {
            logger.error("Starting the update helper failed")
            return false
        }
        return true
    }

    /// The previous version's executable inside its hidden copy — the same
    /// build as this running copy, so the same executable name.
    static func restorer(for pending: PendingUpdateLaunch, executableName: String) -> URL {
        URL(fileURLWithPath: pending.previousAppPath, isDirectory: true)
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent(executableName)
    }

    /// The helper's arguments. Same-version only (the version being replaced
    /// starts the helper and is the restorer), so free to change.
    static func helperArguments(pid: pid_t, opener: String, target: URL, restorer: URL?, handshake: URL,
                                watch: Bool, window: Int, quitTimeout: Int, openRetrySpacing: Int) -> [String] {
        [String(pid), opener, target.path, restorer?.path ?? "", handshake.path, watch ? "1" : "0", String(window),
         restoreArgument, String(quitTimeout), String(openRetrySpacing)]
    }

    /// Run by `/bin/sh -c` with the paths as positional parameters — they're
    /// only ever expanded inside double quotes, never parsed as shell code.
    /// $1 pid to wait for, $2 the `open` tool, $3 app to open, $4 the previous
    /// version's executable in its hidden copy, $5 handshake directory, $6 "1"
    /// to watch for the launch confirmation, $7 seconds to wait for it, $8 the
    /// argument that asks the previous version to put itself back, $9 seconds
    /// to wait for the pid before stopping it, ${10} seconds between tries of
    /// `open`.
    ///
    /// It never moves or deletes an app bundle (Glance does all of that, as
    /// itself): it waits for the pid to exit (after $9 seconds it sends it
    /// SIGKILL, and goes on regardless five seconds later), opens a new
    /// instance of the app in the background (`-n`: LaunchServices may still
    /// list the one that just quit; `-g`: no focus stolen), and with $6 waits
    /// for $5/confirmed. `open` is tried up to `openAttempts` times, ${10}
    /// seconds apart; it counts as opened anyway if, after a failure, one of
    /// this user's processes other than $1 runs from $3/Contents/MacOS/ (a
    /// fixed-string prefix match on its command line, never a pattern built
    /// from the path; `ps | grep` would match grep itself). If $5/confirmed
    /// doesn't appear in time, it renames $5/pending to $5/rollback — which
    /// fails if the new version confirmed at the same moment — and only then
    /// runs the previous version's executable directly (no LaunchServices,
    /// which needn't open a hidden app) to restore itself. If `open` never
    /// worked it does that at once, leaving `unopenedMarker`. Each step is
    /// logged with /usr/bin/logger (tag glance-update). Exits 0 unless it restored (2),
    /// restored a version it couldn't open (3), or couldn't open the app
    /// without watching (1).
    static let helperScript = """
        pid=$1 opener=$2 target=$3 restorer=$4 handshake=$5 watch=$6 window=$7 restore=$8 quit=$9 spacing=${10}
        say() { /usr/bin/logger -t glance-update "$1"; }
        running() {
            /bin/ps -xo pid=,command= | (
                while read -r p c; do
                    [ "$p" = "$pid" ] && continue
                    case $c in "$target/Contents/MacOS/"*) exit 0 ;; esac
                done
                exit 1
            )
        }
        n=0
        while kill -0 "$pid" 2>/dev/null; do
            if [ "$n" -eq $((quit * 10)) ]; then
                say "Glance didn't quit in $quit seconds; stopping it"
                kill -9 "$pid" 2>/dev/null
            fi
            if [ "$n" -gt $((quit * 10 + 50)) ]; then say "Glance still running; going on"; break; fi
            n=$((n + 1))
            /bin/sleep 0.1
        done
        tries=1
        until "$opener" -n -g "$target"; do
            /bin/sleep "$spacing"
            if running; then say "Opening Glance reported a failure, but it's running"; break; fi
            if [ "$tries" -ge \(openAttempts) ]; then
                say "Opening Glance failed $tries times"
                if [ "$watch" != 1 ]; then exit 1; fi
                /bin/mv -- "$handshake/pending" "$handshake/rollback" 2>/dev/null || exit 0
                /usr/bin/touch -- "$handshake/\(unopenedMarker)" 2>/dev/null
                say "Putting the previous version back"
                "$restorer" "$restore"
                exit 3
            fi
            tries=$((tries + 1))
        done
        if [ "$watch" != 1 ]; then say "Opened Glance"; exit 0; fi
        n=0
        while [ ! -e "$handshake/confirmed" ] && [ "$n" -lt $((window * 10)) ]; do
            n=$((n + 1))
            /bin/sleep 0.1
        done
        if [ -e "$handshake/confirmed" ]; then say "The new version confirmed it started"; /bin/rm -rf -- "$handshake"; exit 0; fi
        /bin/mv -- "$handshake/pending" "$handshake/rollback" 2>/dev/null || exit 0
        say "The new version didn't confirm it started; putting the previous version back"
        "$restorer" "$restore"
        exit 2
        """

    // MARK: Processes

    /// Runs a tool with an argument vector (no shell), stdin/stdout/stderr on
    /// /dev/null, and kills it after `timeout`. True if it exited 0.
    private static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return false }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = exited.wait(timeout: .now() + 10)
            return false
        }
        return process.terminationReason == .exit && process.terminationStatus == 0
    }

    /// Starts a process in its own session (so it outlives Glance), with no
    /// inherited file descriptors and a minimal environment.
    private static func spawnDetached(_ path: String, _ arguments: [String]) -> Bool {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, 2, "/dev/null", O_WRONLY, 0)

        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin:/usr/sbin:/sbin"), nil]
        defer { (argv + envp).forEach { free($0) } }

        var pid: pid_t = 0
        return posix_spawn(&pid, path, &fileActions, &attributes, argv, envp) == 0
    }
}

// MARK: - Bundle lock

/// An advisory lock (flock) on the app bundle's directory. Every running copy
/// of Glance, in any account, holds it shared; swapping the bundle needs it
/// exclusively, so Glance never replaces the app while another account (fast
/// user switching) is running it. Released when the process exits.
final class BundleLock {
    private let path: String
    private var descriptor: Int32 = -1

    init(bundleURL: URL) {
        path = bundleURL.path
    }

    deinit { release() }

    @discardableResult
    func lockShared() -> Bool {
        release()
        return lock(LOCK_SH)
    }

    /// Exclusively, without holding it shared first (the restorer).
    func lockExclusive() -> Bool {
        release()
        return lock(LOCK_EX)
    }

    /// Trades the shared lock for an exclusive one. False — holding the shared
    /// lock again — if another process holds it.
    func upgradeToExclusive() -> Bool {
        release()
        if lock(LOCK_EX) { return true }
        lock(LOCK_SH)
        return false
    }

    func release() {
        guard descriptor >= 0 else { return }
        close(descriptor)
        descriptor = -1
    }

    @discardableResult
    private func lock(_ operation: Int32) -> Bool {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        guard flock(fd, operation | LOCK_NB) == 0 else {
            close(fd)
            return false
        }
        descriptor = fd
        return true
    }
}

// MARK: - URLSession delegates

/// Refuses any redirect to a URL `UpdateURLPolicy` doesn't allow.
private class RedirectPolicy: NSObject, URLSessionTaskDelegate {
    let allowLoopbackHTTP: Bool

    init(allowLoopbackHTTP: Bool) {
        self.allowLoopbackHTTP = allowLoopbackHTTP
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if let url = request.url, UpdateURLPolicy.isAllowed(url, allowLoopbackHTTP: allowLoopbackHTTP) {
            completionHandler(request)
        } else {
            completionHandler(nil)
            task.cancel()
        }
    }
}

/// Streams the DMG to disk, reports progress, enforces HTTPS on every
/// redirect, and cancels if it grows past the size the feed promised.
private final class DownloadDelegate: RedirectPolicy, URLSessionDownloadDelegate, @unchecked Sendable {
    let destination: URL
    let expectedSize: Int64
    let progress: @Sendable (Double) -> Void
    var continuation: CheckedContinuation<Void, Error>?
    private var savedFile = false

    init(destination: URL, expectedSize: Int64, allowLoopbackHTTP: Bool, progress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.expectedSize = expectedSize
        self.progress = progress
        super.init(allowLoopbackHTTP: allowLoopbackHTTP)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten <= expectedSize else {
            downloadTask.cancel()
            return
        }
        progress(Double(totalBytesWritten) / Double(expectedSize))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file at `location` is deleted when this returns: check and move it now.
        guard let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200,
              let finalURL = response.url, UpdateURLPolicy.isAllowed(finalURL, allowLoopbackHTTP: allowLoopbackHTTP),
              let size = (try? FileManager.default.attributesOfItem(atPath: location.path))?[.size] as? NSNumber,
              size.int64Value == expectedSize
        else { return }
        savedFile = (try? FileManager.default.moveItem(at: location, to: destination)) != nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error == nil && savedFile {
            continuation?.resume()
        } else {
            let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            UpdateInstaller.logger.error("Download failed (HTTP \(status), error: \(error?.localizedDescription ?? "none", privacy: .public), saved: \(self.savedFile))")
            continuation?.resume(throwing: UpdateFailure.download)
        }
        continuation = nil
    }
}
