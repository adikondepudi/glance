import Foundation
import Security
import os.log

/// Why an update didn't install. The UI says which step failed and offers the
/// release page instead.
enum UpdateFailure: Error, Equatable {
    case download
    case verification
    case install

    var message: String {
        switch self {
        case .download:
            return String(localized: "The download didn't finish.", comment: "Why an update failed")
        case .verification:
            return String(localized: "The update couldn't be verified.", comment: "Why an update failed: its code signature or version didn't check out")
        case .install:
            return String(localized: "The update couldn't be installed.", comment: "Why an update failed")
        }
    }
}

/// A verified copy of the new app in a private temporary directory, ready to
/// be moved into place.
struct StagedUpdate: Equatable {
    let version: SemanticVersion
    let appURL: URL
    let workDirectory: URL
}

/// The side effects of self-updating: fetching the release feed, downloading
/// and unpacking the DMG, checking code signatures, swapping the app bundle,
/// and the launch handshake that keeps the previous version until the new one
/// has started. Every decision lives in UpdateLogic.
///
/// How an install goes:
/// 1. Glance copies the verified update next to the app, checks its signature
///    and version again, and swaps the two bundles in one atomic rename
///    (`renamex_np` with `RENAME_SWAP`). The previous version stays next to the
///    app as a hidden `.glance-old-*.app`. If anything fails before the swap,
///    nothing has changed.
/// 2. Glance records a `PendingUpdateLaunch`, starts `helperScript` and quits.
///    The helper never touches an app bundle: it waits for Glance to exit,
///    opens the new version, and waits for it to confirm.
/// 3. The new version confirms after running `launchConfirmationDelay`
///    seconds by renaming the handshake file `pending` to `confirmed`, then
///    deletes the previous version.
/// 4. If it hasn't confirmed `launchConfirmationWindow` seconds after being
///    opened, the helper claims the handshake instead (`pending` to
///    `rollback`) and opens the previous version from its hidden copy with
///    `restoreArgument`. That copy swaps itself back into place, and the
///    helper it starts opens it from there.
/// Only one rename of `pending` can succeed, so the new version and the helper
/// never both win. At quit, step 1 runs without relaunching; the new version
/// confirms whenever it next starts.
enum UpdateInstaller {
    static let workDirectoryPrefix = "glance-update."
    static let stagedSiblingPrefix = ".glance-update-"
    static let backupSiblingPrefix = ".glance-old-"
    /// Leftovers younger than this may belong to an update in progress.
    static let leftoverAge: TimeInterval = 10 * 60
    /// Passed to the previous version when it should put itself back.
    static let restoreArgument = "--restore-previous-version"
    /// The new version confirms it started after running this long…
    static let launchConfirmationDelay: TimeInterval = 10
    /// …and is restored over if it hasn't this many seconds after being opened.
    static let launchConfirmationWindow = 90

    enum HandshakeFile {
        static let pending = "pending"
        static let confirmed = "confirmed"
        static let rollback = "rollback"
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

    /// A fresh directory only this user can read, under the per-user temporary
    /// directory.
    static func makeWorkDirectory() throws -> URL {
        let template = (NSTemporaryDirectory() as NSString).appendingPathComponent(workDirectoryPrefix + "XXXXXXXX")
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

    /// Removes what an interrupted update may have left: our temporary
    /// directories, and staged or old copies next to the app. Skips anything
    /// changed in the last `leftoverAge` (another copy of Glance may be
    /// mid-install) and whatever `pending` still needs.
    static func removeLeftovers(near bundleURL: URL, keeping pending: PendingUpdateLaunch?, now: Date = Date(),
                                temporaryDirectory: URL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)) {
        let fileManager = FileManager.default
        let kept = Set([pending?.handshakePath, pending?.previousAppPath, bundleURL.path].compactMap { $0.map(canonicalPath) })
        func removeIfOld(_ url: URL) {
            guard !kept.contains(canonicalPath(url.path)),
                  let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) > leftoverAge
            else { return }
            try? fileManager.removeItem(at: url)
        }
        for item in (try? fileManager.contentsOfDirectory(atPath: temporaryDirectory.path)) ?? []
        where item.hasPrefix(workDirectoryPrefix) {
            removeIfOld(temporaryDirectory.appendingPathComponent(item))
        }
        let parent = bundleURL.deletingLastPathComponent()
        guard fileManager.isWritableFile(atPath: parent.path) else { return }
        for item in (try? fileManager.contentsOfDirectory(atPath: parent.path)) ?? []
        where item.hasSuffix(".app") && (item.hasPrefix(stagedSiblingPrefix) || item.hasPrefix(backupSiblingPrefix)) {
            removeIfOld(parent.appendingPathComponent(item))
        }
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
        let staged = workDirectory.appendingPathComponent("Glance.app", isDirectory: true)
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

    static func installEligibility(of bundleURL: URL) -> InstallEligibility {
        let fileManager = FileManager.default
        let path = bundleURL.path
        var isDirectory: ObjCBool = false
        let exists = fileManager.fileExists(atPath: path, isDirectory: &isDirectory)
        let readOnly = (try? bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? true
        return InstallEligibility.evaluate(InstallLocationFacts(
            bundlePath: path,
            isDirectory: exists && isDirectory.boolValue,
            isOnReadOnlyVolume: readOnly,
            bundleWritable: fileManager.isWritableFile(atPath: path),
            contentsWritable: fileManager.isWritableFile(atPath: bundleURL.appendingPathComponent("Contents").path),
            parentWritable: fileManager.isWritableFile(atPath: bundleURL.deletingLastPathComponent().path)
        ))
    }

    // MARK: Swap

    /// Puts the staged update in place of the app at `target` in one atomic
    /// rename, keeping the previous app next to it as a hidden
    /// `.glance-old-*.app`. `verify` checks the copy beside the app right
    /// before the swap. Throws — with nothing changed — if any step before the
    /// swap fails. Blocks while ditto runs.
    static func swapIn(_ staged: StagedUpdate, replacing target: URL, currentVersion: SemanticVersion,
                       verify: (URL) -> Bool, token: String = UUID().uuidString) throws -> PendingUpdateLaunch {
        let fileManager = FileManager.default
        let eligibility = installEligibility(of: target)
        guard eligibility == .eligible else {
            logger.error("Can't replace the app here: \(String(describing: eligibility), privacy: .public)")
            throw UpdateFailure.install
        }
        let parent = target.deletingLastPathComponent()
        let incoming = parent.appendingPathComponent(stagedSiblingPrefix + token + ".app", isDirectory: true)
        let previous = parent.appendingPathComponent(backupSiblingPrefix + token + ".app", isDirectory: true)
        let handshake = staged.workDirectory.appendingPathComponent(HandshakeFile.pending)
        guard fileManager.createFile(atPath: handshake.path, contents: nil) else {
            logger.error("Creating the launch handshake failed")
            throw UpdateFailure.install
        }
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
        /// Too late: the helper is putting the previous version back.
        case restoring
    }

    /// Called by the new version once it has run for a little while. A
    /// rollback claim older than `leftoverAge` is a restore that never
    /// happened, so this version stays.
    static func confirmLaunch(_ pending: PendingUpdateLaunch, now: Date = Date()) -> LaunchConfirmation {
        let handshake = URL(fileURLWithPath: pending.handshakePath, isDirectory: true)
        let rollback = handshake.appendingPathComponent(HandshakeFile.rollback)
        if handshake.lastPathComponent.hasPrefix(workDirectoryPrefix),
           rename(handshake.appendingPathComponent(HandshakeFile.pending).path,
                  handshake.appendingPathComponent(HandshakeFile.confirmed).path) != 0,
           let claimed = try? rollback.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           now.timeIntervalSince(claimed) < leftoverAge {
            return .restoring
        }
        // Confirmed now — or long ago, or the handshake was cleaned away with
        // the temporary folder: either way nobody is restoring.
        removePreviousCopy(pending)
        return .confirmed
    }

    /// Run by the previous version, opened from its hidden copy after the new
    /// one didn't confirm: swaps itself back to the app's path and has the
    /// helper open it there once this process exits.
    static func restorePrevious(_ pending: PendingUpdateLaunch,
                                relaunch: (PendingUpdateLaunch) -> Bool = startRelaunchHelper) -> Bool {
        let app = URL(fileURLWithPath: pending.appPath)
        let previous = URL(fileURLWithPath: pending.previousAppPath)
        guard isPreviousCopy(pending), exchange(previous, app) else {
            logger.error("Putting the previous version back failed (errno \(errno))")
            // Hand the handshake back so the new version keeps itself.
            let handshake = URL(fileURLWithPath: pending.handshakePath)
            _ = rename(handshake.appendingPathComponent(HandshakeFile.rollback).path,
                       handshake.appendingPathComponent(HandshakeFile.pending).path)
            return false
        }
        logger.notice("Put \(pending.previousVersion, privacy: .public) back after \(pending.version, privacy: .public) didn't start")
        return relaunch(pending)
    }

    private static func startRelaunchHelper(_ pending: PendingUpdateLaunch) -> Bool {
        spawnHelper(target: URL(fileURLWithPath: pending.appPath), previous: URL(fileURLWithPath: pending.previousAppPath),
                    handshake: URL(fileURLWithPath: pending.handshakePath), watch: false)
    }

    // MARK: Helper

    /// Starts the helper for this process: once it exits, open `target`, and
    /// with `watch`, restore `previous` if `target` doesn't confirm in time.
    static func spawnHelper(target: URL, previous: URL, handshake: URL, watch: Bool) -> Bool {
        let arguments = helperArguments(pid: getpid(), opener: "/usr/bin/open", target: target, previous: previous,
                                        handshake: handshake, watch: watch, window: launchConfirmationWindow)
        guard spawnDetached("/bin/sh", ["-c", helperScript, "glance-update"] + arguments) else {
            logger.error("Starting the update helper failed")
            return false
        }
        return true
    }

    static func helperArguments(pid: pid_t, opener: String, target: URL, previous: URL, handshake: URL,
                                watch: Bool, window: Int) -> [String] {
        [String(pid), opener, target.path, previous.path, handshake.path, watch ? "1" : "0", String(window),
         restoreArgument]
    }

    /// Run by `/bin/sh -c` with the paths as positional parameters — they're
    /// only ever expanded inside double quotes, never parsed as shell code.
    /// $1 pid to wait for, $2 the `open` tool, $3 app to open, $4 hidden copy
    /// of the previous version, $5 handshake directory, $6 "1" to watch for
    /// the launch confirmation, $7 seconds to wait for it, $8 the argument
    /// that asks the previous version to put itself back.
    ///
    /// It never moves or deletes an app bundle (Glance does all of that, as
    /// itself): it waits up to two minutes for the pid to exit, opens the app,
    /// and with $6 waits for $5/confirmed. If that doesn't appear in time, it
    /// renames $5/pending to $5/rollback — which fails if the new version
    /// confirmed at the same moment — and only then opens the previous
    /// version to restore itself. Exits 0 unless it restored (2) or gave up
    /// waiting for the pid (1).
    static let helperScript = """
        pid=$1 opener=$2 target=$3 previous=$4 handshake=$5 watch=$6 window=$7 restore=$8
        n=0
        while kill -0 "$pid" 2>/dev/null; do
            n=$((n + 1))
            if [ "$n" -gt 1200 ]; then exit 1; fi
            /bin/sleep 0.1
        done
        "$opener" "$target"
        if [ "$watch" != 1 ]; then exit 0; fi
        n=0
        while [ ! -e "$handshake/confirmed" ] && [ "$n" -lt $((window * 10)) ]; do
            n=$((n + 1))
            /bin/sleep 0.1
        done
        if [ -e "$handshake/confirmed" ]; then /bin/rm -rf -- "$handshake"; exit 0; fi
        /bin/mv -- "$handshake/pending" "$handshake/rollback" 2>/dev/null || exit 0
        "$opener" -n "$previous" --args "$restore"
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
