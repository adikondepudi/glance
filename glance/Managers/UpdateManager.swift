import Foundation
import AppKit

enum UpdateCheckState: Equatable {
    case idle
    case checking
    case upToDate
    case available(version: String)
    case error
}

/// Getting a newer version onto this Mac.
enum UpdateInstallState: Equatable {
    case idle
    /// `fraction` is nil until the first bytes arrive.
    case downloading(fraction: Double?)
    case verifying
    /// Verified and waiting: for a quiet moment, for quit, or for Install Now.
    case ready
    case installing
    case failed(UpdateFailure)
}

/// Checks GitHub for a newer release and installs it: on Update, or — with
/// "Install updates automatically" (off by default) — in the background,
/// swapping the app at a quiet moment or at quit. Only a copy signed with a
/// Developer ID, in a folder the user can write to, updates itself; anything
/// else (or any failure) falls back to opening the release page. See
/// `UpdateInstaller` for how the swap, launch confirmation and rollback work.
@MainActor
class UpdateManager: ObservableObject {
    static let shared = UpdateManager()

    @Published var checkState: UpdateCheckState = .idle
    @Published var updateAvailable: Bool = false
    @Published var latestVersion: String = ""
    @Published var releaseURL: URL?
    @Published private(set) var installState: UpdateInstallState = .idle

    private let currentVersion: SemanticVersion
    /// This copy's Developer ID team; nil for development and ad-hoc builds.
    private let teamID: String?
    private var checkTimer: Timer?
    private var quietMomentTimer: Timer?
    private var latestRelease: UpdateRelease?
    private var staged: StagedUpdate?
    private var prepareTask: Task<Void, Never>?
    private var installWhenReady = false
    private var failureHandler: ((UpdateFailure) -> Void)?
    private var handedOff = false
    private var systemIsPoweringOff = false
    /// The version being downloaded or installed.
    private var attemptVersion: SemanticVersion?
    /// The version that failed this session; shown as failed until a newer
    /// one appears.
    private var failedVersion: SemanticVersion?
    /// Held shared while running; exclusive while swapping the bundle.
    private var bundleLock: BundleLock?
    /// This is the new version, not yet confirmed as started.
    private var awaitingConfirmation: PendingUpdateLaunch?
    private var started = false

    private init() {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        currentVersion = SemanticVersion(version) ?? SemanticVersion(major: 0, minor: 0, patch: 0)
        teamID = UpdateInstaller.runningDeveloperIDTeam()
    }

    /// Called once at launch.
    func start() {
        guard !started else { return }
        started = true
        // Nothing from the test host: it shares the temporary folder and
        // defaults with an installed Glance, and must not check or clean up.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        let pending = UpdateRecords.pendingLaunch(in: .standard)
        UpdateInstaller.removeLeftovers(near: Bundle.main.bundleURL, keeping: pending)
        let lock = BundleLock(bundleURL: Bundle.main.bundleURL)
        lock.lockShared()
        bundleLock = lock
        handleLaunchAfterUpdate(pending)
        if let failed = UpdateRecords.failedUpdate(in: .standard),
           SemanticVersion(failed.version).map({ $0 <= currentVersion }) ?? true {
            UpdateRecords.setFailedUpdate(nil, in: .standard)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemIsPoweringOff = true }
        }

        // Check on launch after a short delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.checkForUpdates(silent: true)
        }
        // Check every 6 hours
        checkTimer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkForUpdates(silent: true)
            }
        }
    }

    /// Whether Update installs in place (true) or opens the release page.
    var canInstallInPlace: Bool {
        teamID != nil && UpdateInstaller.installEligibility(of: Bundle.main.bundleURL) == .eligible
    }

    private var installsAutomatically: Bool {
        AppSettings.shared.installUpdatesAutomatically && canInstallInPlace
    }

    /// Whether a background install of `version` is allowed: not if it failed
    /// recently (see `UpdateRetryPolicy`). Update always tries.
    private func mayInstallAutomatically(_ version: SemanticVersion) -> Bool {
        UpdateRetryPolicy.mayInstallAutomatically(version, after: UpdateRecords.failedUpdate(in: .standard), now: Date())
    }

    // MARK: Checking

    func checkForUpdates(silent: Bool = false, completion: ((UpdateCheckState) -> Void)? = nil) {
        checkState = .checking
        let feed = UpdateFeed.url
        let allowLoopbackHTTP = UpdateFeed.allowsLoopbackHTTP
        Task {
            let release = await UpdateInstaller.fetchRelease(from: feed, allowLoopbackHTTP: allowLoopbackHTTP)
            handleCheckResult(release, silent: silent, completion: completion)
        }
    }

    private func handleCheckResult(_ release: UpdateRelease?, silent: Bool,
                                   completion: ((UpdateCheckState) -> Void)?) {
        guard let release else {
            checkState = silent ? .idle : .error
            completion?(.error)
            return
        }
        releaseURL = release.pageURL ?? UpdateFeed.fallbackReleasePage

        guard release.version > currentVersion else {
            checkState = .upToDate
            completion?(.upToDate)
            // Auto-clear "up to date" message after 3 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                if self?.checkState == .upToDate {
                    self?.checkState = .idle
                }
            }
            return
        }

        // Mid-install, leave the update being installed alone.
        guard installState != .installing else {
            checkState = .available(version: latestVersion)
            completion?(.available(version: latestVersion))
            return
        }
        latestRelease = release
        latestVersion = release.version.description
        updateAvailable = true
        checkState = .available(version: latestVersion)

        // A newer release replaces one downloaded earlier.
        if let staged, staged.version != release.version {
            discardStaged()
            installState = .idle
        }
        // A newer release clears this session's failure. Background installs
        // skip a version that failed recently (Update still retries it).
        if case .failed = installState, release.version != failedVersion {
            installState = .idle
        }
        if installsAutomatically && installState == .idle && mayInstallAutomatically(release.version) {
            prepare()
        }
        completion?(.available(version: latestVersion))
    }

    // MARK: Actions

    /// The Update / Install Now button: installs and relaunches as soon as the
    /// update is downloaded and verified. Opens the release page instead if
    /// this copy can't update itself. `onFailure` runs if it fails.
    func updateNow(onFailure: ((UpdateFailure) -> Void)? = nil) {
        guard canInstallInPlace, latestRelease != nil else {
            openReleasePage()
            return
        }
        failureHandler = onFailure
        installWhenReady = true
        switch installState {
        case .ready:
            installStaged()
        case .idle, .failed:
            prepare()
        case .downloading, .verifying, .installing:
            break
        }
    }

    func openReleasePage() {
        NSWorkspace.shared.open(releaseURL ?? UpdateFeed.fallbackReleasePage)
    }

    func dismissUpdate() {
        updateAvailable = false
        checkState = .idle
    }

    /// The "Install updates automatically" toggle changed.
    func automaticInstallSettingChanged() {
        if installsAutomatically {
            if installState == .ready {
                startQuietMomentTimer()
            } else if installState == .idle, let release = latestRelease, release.version > currentVersion,
                      mayInstallAutomatically(release.version) {
                prepare()
            }
        } else {
            stopQuietMomentTimer()
        }
    }

    /// At quit, swaps in a downloaded update without relaunching — unless the
    /// Mac is shutting down or logging out, or another account is running
    /// Glance from this copy. The new version confirms when it next starts.
    func applicationWillTerminate() {
        // Quitting normally counts as having started.
        if let pending = awaitingConfirmation {
            awaitingConfirmation = nil
            _ = finishConfirmation(pending)
        }
        guard !handedOff, !systemIsPoweringOff, installsAutomatically, installState == .ready,
              let staged, let teamID else { return }
        let lock = bundleLock ?? BundleLock(bundleURL: Bundle.main.bundleURL)
        guard lock.upgradeToExclusive() else { return }
        do {
            let pending = try UpdateInstaller.swapIn(staged, replacing: Bundle.main.bundleURL, currentVersion: currentVersion) {
                UpdateInstaller.verifyApp(at: $0, teamID: teamID, expectedVersion: staged.version,
                                          currentVersion: self.currentVersion, network: .offline)
            }
            UpdateRecords.setPendingLaunch(pending, in: .standard)
            handedOff = true
        } catch {
            remember(error as? UpdateFailure ?? .install, of: staged.version)
            discardStaged()
        }
    }

    // MARK: Download, verify, install

    private func prepare() {
        guard prepareTask == nil, let release = latestRelease, let teamID else { return }
        guard let asset = release.asset else {
            // No DMG (yet): a background check just leaves Update to the user.
            if installWhenReady { fail(.download) }
            return
        }
        installState = .downloading(fraction: nil)
        attemptVersion = release.version
        let userInitiated = installWhenReady
        let version = release.version
        let current = currentVersion
        let allowLoopbackHTTP = UpdateFeed.allowsLoopbackHTTP
        prepareTask = Task {
            var workDirectory: URL?
            do {
                let directory = try UpdateInstaller.makeWorkDirectory()
                workDirectory = directory
                let dmg = try await UpdateInstaller.download(asset, into: directory, allowLoopbackHTTP: allowLoopbackHTTP,
                                                             userInitiated: userInitiated) { fraction in
                    Task { @MainActor [weak self] in self?.downloadProgressed(fraction) }
                }
                installState = .verifying
                let staged = try await Task.detached(priority: .utility) {
                    try UpdateInstaller.unpack(dmg: dmg, in: directory, expectedVersion: version,
                                               currentVersion: current, teamID: teamID)
                }.value
                prepared(staged)
            } catch {
                if let workDirectory { UpdateInstaller.removeWorkDirectory(workDirectory) }
                fail(error as? UpdateFailure ?? .download)
            }
        }
    }

    private func downloadProgressed(_ fraction: Double) {
        guard case .downloading = installState else { return }
        installState = .downloading(fraction: min(max(fraction, 0), 1))
    }

    private func prepared(_ update: StagedUpdate) {
        prepareTask = nil
        staged = update
        installState = .ready
        if installWhenReady {
            installStaged()
        } else if installsAutomatically {
            startQuietMomentTimer()
        }
    }

    /// Swaps the update in, starts the helper that relaunches Glance and
    /// watches the new version start, and quits. If anything fails first,
    /// nothing has changed and the user sees why.
    private func installStaged() {
        guard !handedOff, let staged, let teamID else { return }
        let lock = bundleLock ?? BundleLock(bundleURL: Bundle.main.bundleURL)
        bundleLock = lock
        guard lock.upgradeToExclusive() else {
            // Another account is running Glance from this copy: a quiet
            // moment waits; Update says it couldn't.
            UpdateInstaller.logger.notice("Glance is running from this copy in another account; not installing now")
            if installWhenReady { fail(.install, remember: false) }
            return
        }
        installState = .installing
        stopQuietMomentTimer()
        let target = Bundle.main.bundleURL
        let current = currentVersion
        Task {
            do {
                let pending = try await Task.detached(priority: .userInitiated) {
                    try UpdateInstaller.swapIn(staged, replacing: target, currentVersion: current) {
                        UpdateInstaller.verifyApp(at: $0, teamID: teamID, expectedVersion: staged.version,
                                                  currentVersion: current, network: .offline)
                    }
                }.value
                UpdateRecords.setPendingLaunch(pending, in: .standard)
                let helperStarted = UpdateInstaller.spawnHelper(
                    target: URL(fileURLWithPath: pending.appPath), previous: URL(fileURLWithPath: pending.previousAppPath),
                    handshake: URL(fileURLWithPath: pending.handshakePath), watch: true)
                if !helperStarted && UpdateInstaller.undoSwap(pending) {
                    UpdateRecords.setPendingLaunch(nil, in: .standard)
                    throw UpdateFailure.install
                }
                // Without a helper (and if the swap couldn't be undone) the new
                // version is in place and confirms whenever it's next opened.
                handedOff = true
                NSApp.terminate(nil)
            } catch {
                lock.lockShared()
                fail(error as? UpdateFailure ?? .install)
            }
        }
    }

    /// `remember: false` for a failure that says nothing about the version
    /// (another account running Glance).
    private func fail(_ failure: UpdateFailure, remember shouldRemember: Bool = true) {
        let userInitiated = installWhenReady
        prepareTask = nil
        installWhenReady = false
        stopQuietMomentTimer()
        discardStaged()
        if shouldRemember, let attemptVersion { remember(failure, of: attemptVersion) }
        if failure == .download && !userInitiated {
            // Offline, or only an expensive or Low Data network: the next
            // check tries again, quietly.
            installState = .idle
        } else {
            failedVersion = attemptVersion
            installState = .failed(failure)
        }
        failureHandler?(failure)
        failureHandler = nil
    }

    private func remember(_ failure: UpdateFailure, of version: SemanticVersion) {
        if let memory = UpdateRetryPolicy.memory(after: failure, of: version, now: Date()) {
            UpdateRecords.setFailedUpdate(memory, in: .standard)
        }
    }

    private func discardStaged() {
        if let staged { UpdateInstaller.removeWorkDirectory(staged.workDirectory) }
        staged = nil
    }

    // MARK: After an update

    /// Called first thing at launch, before any UI. If the helper opened this
    /// copy — the previous version, from its hidden copy next to the app —
    /// because the new version didn't start, puts it back in place, and exits
    /// so the helper can open it from there. Any other launch of a hidden copy
    /// just exits.
    static func restorePreviousVersionIfAsked() {
        let bundle = Bundle.main.bundleURL
        let version = SemanticVersion(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
        if CommandLine.arguments.contains(UpdateInstaller.restoreArgument),
           let pending = UpdateRecords.pendingLaunch(in: .standard), let version,
           UpdateLaunchRole.evaluate(pending, version: version, bundlePath: bundle.path,
                                     restoreRequested: true) == .restoringPrevious,
           UpdateInstaller.restorePrevious(pending) {
            // A new version that hung rather than crashed is still running.
            let app = URL(fileURLWithPath: pending.appPath).standardizedFileURL
            for running in NSRunningApplication.runningApplications(withBundleIdentifier: UpdateSignature.bundleIdentifier)
            where running.processIdentifier != getpid() && running.bundleURL?.standardizedFileURL.path == app.path {
                running.forceTerminate()
            }
            exit(0)
        }
        // Never keep running from a hidden copy.
        if bundle.lastPathComponent.hasPrefix(".glance-") { exit(0) }
    }

    private func handleLaunchAfterUpdate(_ pending: PendingUpdateLaunch?) {
        switch UpdateLaunchRole.evaluate(pending, version: currentVersion, bundlePath: Bundle.main.bundleURL.path,
                                         restoreRequested: false) {
        case .none, .restoringPrevious:
            break
        case .stale:
            UpdateRecords.setPendingLaunch(nil, in: .standard)
        case .newVersion:
            guard let pending else { return }
            awaitingConfirmation = pending
            // Confirm once this version has run for a little while, so a crash
            // right after launch still brings the previous version back.
            let timer = Timer(timeInterval: UpdateInstaller.launchConfirmationDelay, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.confirmLaunch(pending) }
            }
            RunLoop.main.add(timer, forMode: .common)
        case .restoredPrevious:
            guard let pending, let failed = SemanticVersion(pending.version) else { return }
            UpdateInstaller.logger.error("\(failed.description, privacy: .public) didn't start; the previous version was put back")
            UpdateInstaller.removePreviousCopy(pending)
            UpdateRecords.setPendingLaunch(nil, in: .standard)
            UpdateRecords.setFailedUpdate(UpdateRetryPolicy.memoryAfterFailedLaunch(of: failed), in: .standard)
            failedVersion = failed
            installState = .failed(.install)
        }
    }

    private func confirmLaunch(_ pending: PendingUpdateLaunch) {
        guard awaitingConfirmation != nil else { return }
        awaitingConfirmation = nil
        if finishConfirmation(pending) == .restoring {
            // Too late: the helper is putting the previous version back.
            NSApp.terminate(nil)
        }
    }

    private func finishConfirmation(_ pending: PendingUpdateLaunch) -> UpdateInstaller.LaunchConfirmation {
        let result = UpdateInstaller.confirmLaunch(pending)
        if result == .confirmed {
            UpdateInstaller.logger.notice("Updated to \(pending.version, privacy: .public)")
            UpdateRecords.setPendingLaunch(nil, in: .standard)
            UpdateRecords.setFailedUpdate(nil, in: .standard)
        }
        return result
    }

    // MARK: Quiet moments

    private func startQuietMomentTimer() {
        guard quietMomentTimer == nil else { return }
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.installIfQuiet() }
        }
        RunLoop.main.add(timer, forMode: .common)
        quietMomentTimer = timer
    }

    private func stopQuietMomentTimer() {
        quietMomentTimer?.invalidate()
        quietMomentTimer = nil
    }

    private func installIfQuiet() {
        guard installsAutomatically, installState == .ready else {
            stopQuietMomentTimer()
            return
        }
        let breaks = BreakManager.shared
        let settings = AppSettings.shared
        let quiet = UpdateInstallTiming.isQuietMoment(
            state: breaks.state,
            secondsUntilBreak: breaks.secondsUntilBreak,
            headsUpSeconds: settings.showPreBreakReminder ? settings.preBreakReminderSeconds : 0,
            systemIdle: IdleDetector.shared.systemIdleTime
        )
        if quiet { installStaged() }
    }
}
