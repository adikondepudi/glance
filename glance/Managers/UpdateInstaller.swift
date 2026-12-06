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
/// and unpacking the DMG, checking code signatures, and handing the swap to a
/// helper that runs after Glance quits. Every decision lives in UpdateLogic.
/// Nothing here runs in tests except `helperScript` (on dummy directories) and
/// `runningDeveloperIDTeam()`.
enum UpdateInstaller {
    static let workDirectoryPrefix = "glance-update."
    static let stagedSiblingPrefix = ".glance-update-"
    static let backupSiblingPrefix = ".glance-old-"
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
    /// directories, and staged or old copies next to the app.
    static func removeLeftovers(near bundleURL: URL) {
        let fileManager = FileManager.default
        let temporary = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        for item in (try? fileManager.contentsOfDirectory(atPath: temporary.path)) ?? []
        where item.hasPrefix(workDirectoryPrefix) {
            try? fileManager.removeItem(at: temporary.appendingPathComponent(item))
        }
        let parent = bundleURL.deletingLastPathComponent()
        guard fileManager.isWritableFile(atPath: parent.path) else { return }
        for item in (try? fileManager.contentsOfDirectory(atPath: parent.path)) ?? []
        where item.hasSuffix(".app") && (item.hasPrefix(stagedSiblingPrefix) || item.hasPrefix(backupSiblingPrefix)) {
            try? fileManager.removeItem(at: parent.appendingPathComponent(item))
        }
    }

    // MARK: Download

    /// Downloads the DMG into `workDirectory` (under a fixed name — nothing
    /// from the feed becomes part of a path) and checks its size.
    static func download(_ asset: UpdateRelease.Asset, into workDirectory: URL, allowLoopbackHTTP: Bool,
                         progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        guard UpdateURLPolicy.isAllowed(asset.url, allowLoopbackHTTP: allowLoopbackHTTP) else {
            throw UpdateFailure.download
        }
        let destination = workDirectory.appendingPathComponent("Update.dmg")
        let delegate = DownloadDelegate(destination: destination, expectedSize: Int64(asset.size),
                                        allowLoopbackHTTP: allowLoopbackHTTP, progress: progress)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 30 * 60
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            delegate.continuation = continuation
            session.downloadTask(with: asset.url).resume()
        }
        return destination
    }

    // MARK: Unpack and verify

    /// Checks the DMG's signature, mounts it read-only in the work directory,
    /// copies the app out, always detaches, then checks the copy's signature
    /// and version. Blocks while hdiutil and ditto run.
    static func unpack(dmg: URL, in workDirectory: URL, expectedVersion: SemanticVersion,
                       currentVersion: SemanticVersion, teamID: String) throws -> StagedUpdate {
        guard let dmgRequirement = UpdateSignature.developerIDRequirement(teamID: teamID, identifier: nil),
              isValidSignature(at: dmg, requirement: dmgRequirement, flags: [])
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

        guard verifyApp(at: staged, teamID: teamID, expectedVersion: expectedVersion, currentVersion: currentVersion)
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

    /// The app at `url` is signed by `teamID`'s Developer ID as com.glance.app
    /// (strict, nested code, every architecture), and its version is exactly
    /// the release's and newer than this one.
    static func verifyApp(at url: URL, teamID: String, expectedVersion: SemanticVersion,
                          currentVersion: SemanticVersion) -> Bool {
        guard let requirement = UpdateSignature.developerIDRequirement(teamID: teamID,
                                                                       identifier: UpdateSignature.bundleIdentifier)
        else { return false }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        guard isValidSignature(at: url, requirement: requirement, flags: flags) else {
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

    private static func isValidSignature(at url: URL, requirement: String, flags: SecCSFlags) -> Bool {
        var staticCode: SecStaticCode?
        var compiled: SecRequirement?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess, let staticCode,
              SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess, let compiled
        else { return false }
        return SecStaticCodeCheckValidity(staticCode, flags, compiled) == errSecSuccess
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

    // MARK: Hand-off

    /// Copies the staged app next to the running one (same directory, so the
    /// final move is a rename on one volume), checks that copy's signature and
    /// version again, and starts the helper that swaps it in once this process
    /// exits. The caller must quit right after. Blocks briefly.
    static func handOff(_ staged: StagedUpdate, replacing bundleURL: URL, teamID: String,
                        currentVersion: SemanticVersion, relaunch: Bool) throws {
        let eligibility = installEligibility(of: bundleURL)
        guard eligibility == .eligible else {
            logger.error("Can't replace the app here: \(String(describing: eligibility), privacy: .public)")
            throw UpdateFailure.install
        }
        let parent = bundleURL.deletingLastPathComponent()
        let token = UUID().uuidString
        let sibling = parent.appendingPathComponent(stagedSiblingPrefix + token + ".app", isDirectory: true)
        let backup = parent.appendingPathComponent(backupSiblingPrefix + token + ".app", isDirectory: true)

        guard run("/usr/bin/ditto", [staged.appURL.path, sibling.path], timeout: 120) else {
            logger.error("Copying the update next to the app failed")
            try? FileManager.default.removeItem(at: sibling)
            throw UpdateFailure.install
        }
        guard verifyApp(at: sibling, teamID: teamID, expectedVersion: staged.version, currentVersion: currentVersion) else {
            try? FileManager.default.removeItem(at: sibling)
            throw UpdateFailure.verification
        }
        let arguments = helperArguments(pid: getpid(), target: bundleURL, staged: sibling, backup: backup,
                                        workDirectory: staged.workDirectory, relaunch: relaunch)
        guard spawnDetached("/bin/sh", ["-c", helperScript, "glance-update"] + arguments) else {
            logger.error("Starting the install helper failed")
            try? FileManager.default.removeItem(at: sibling)
            throw UpdateFailure.install
        }
        logger.notice("Handed off the install of \(staged.version.description, privacy: .public)")
    }

    static func helperArguments(pid: pid_t, target: URL, staged: URL, backup: URL,
                                workDirectory: URL, relaunch: Bool) -> [String] {
        [String(pid), target.path, staged.path, backup.path, workDirectory.path, relaunch ? "1" : "0"]
    }

    /// Run by `/bin/sh -c` with the paths as positional parameters — they're
    /// only ever expanded inside double quotes, never parsed as shell code.
    /// $1 pid to wait for, $2 app to replace, $3 verified new app (a sibling
    /// of $2), $4 unused sibling path for the old app, $5 work directory to
    /// delete, $6 "1" to open the app afterwards. Waits up to two minutes for
    /// the pid to exit, swaps the apps with two renames, puts the old app back
    /// if the second fails, deletes the old copy and the temporary files, and
    /// relaunches. Exits 0 only if the new app is in place.
    static let helperScript = """
        pid=$1 target=$2 staged=$3 backup=$4 work=$5 relaunch=$6
        n=0
        while kill -0 "$pid" 2>/dev/null; do
            n=$((n + 1))
            if [ "$n" -gt 1200 ]; then /bin/rm -rf -- "$staged" "$work"; exit 1; fi
            /bin/sleep 0.1
        done
        status=1
        if [ -d "$staged" ] && [ ! -e "$backup" ] && /bin/mv -- "$target" "$backup"; then
            if [ ! -e "$target" ] && /bin/mv -- "$staged" "$target"; then
                status=0
                /bin/rm -rf -- "$backup"
            else
                /bin/mv -- "$backup" "$target"
            fi
        fi
        /bin/rm -rf -- "$staged" "$work"
        if [ "$relaunch" = 1 ]; then /usr/bin/open "$target"; fi
        exit $status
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
