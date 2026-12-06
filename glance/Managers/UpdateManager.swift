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
    /// Verified and waiting: for a quiet moment, the next launch, or Install Now.
    case ready
    case installing
    case failed(UpdateFailure)
}

/// Checks GitHub for a newer release and installs it: on Update, or — with
/// "Install updates automatically" (on by default) — in the background,
/// swapping the app at a quiet moment, or right after Glance starts if it quit
/// with an update downloaded. Only the version a recent check of the release
/// feed offers installs (see `UpdateInstallTiming.installGate`): an older
/// answer is checked again first, a staged update the feed no longer offers
/// (a newer release, or this one withdrawn) is deleted, and while the feed
/// can't be reached nothing installs. Every install is watched: a new version that doesn't
/// start is replaced by the previous one. Only a copy signed with a Developer
/// ID, in a folder the user can write to, updates itself; anything else (or
/// any failure) falls back to opening the release page. See `UpdateInstaller`
/// for how the swap, launch confirmation and rollback work.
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
    /// The version being downloaded or installed.
    private var attemptVersion: SemanticVersion?
    /// The version that failed this session; shown as failed until a newer
    /// one appears.
    private var failedVersion: SemanticVersion?
    /// Held shared while running; exclusive while swapping the bundle.
    private var bundleLock: BundleLock?
    /// This is the new version, not yet confirmed as started.
    private var awaitingConfirmation: PendingUpdateLaunch?
    /// Work held until this new version confirms its launch.
    private let afterConfirmation = LaunchConfirmationQueue()
    /// The latest version the release feed returned at the last successful
    /// check this session; nil before one. A staged update installs only if
    /// it's exactly this version, and the answer is fresh.
    private var feedVersion: SemanticVersion?
    /// When that check answered: wall-clock time, so it ages through sleep.
    private var feedAnsweredAt: Date?
    /// When the last check before an install started (see `checkBeforeInstall`).
    private var lastCheckBeforeInstall: Date?
    private var checkingBeforeInstall = false
    /// A version this Mac can't run, found this session: Update opens its
    /// release page rather than downloading it again.
    private var incompatibleVersion: SemanticVersion?
    /// A staged update from before the last quit installs as soon as the
    /// first check after launch confirms it.
    private var installAtLaunch = false
    /// Asks the feed again while a staged update waits for its word.
    private var feedRetryTimer: Timer?
    /// The version whose staged copy went missing and was downloaded again
    /// this session; a second time counts as a failed install.
    private var redownloadedVersion: SemanticVersion?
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
        let defaults = UserDefaults.standard
        let bundleURL = Bundle.main.bundleURL
        let pending = UpdateRecords.pendingLaunch(in: defaults)
        let lock = BundleLock(bundleURL: bundleURL)
        let locked = lock.lockShared()
        bundleLock = lock

        let stagedOnDisk = UpdateRecords.stagedUpdate(in: defaults).flatMap { UpdateInstaller.stagedUpdate(from: $0) }
        if stagedOnDisk == nil { UpdateRecords.setStagedUpdate(nil, in: defaults) }
        let needed = [pending?.handshakePath, pending?.previousAppPath, stagedOnDisk?.workDirectory.path, bundleURL.path]
            .compactMap { $0 }
        for directory in UpdateInstaller.leftoverDirectories {
            UpdateInstaller.removeTemporaryLeftovers(keeping: needed, in: directory)
        }
        // Holding the lock shared means no copy is swapping the bundle now.
        let siblings = UpdateRecords.siblingPaths(in: defaults)
        if locked && !siblings.isEmpty {
            let remaining = UpdateInstaller.removeSiblingLeftovers(siblings, of: bundleURL, keeping: needed)
            UpdateRecords.setSiblingPaths(remaining, in: defaults)
        }

        handleLaunchAfterUpdate(pending)
        if let failed = UpdateRecords.failedUpdate(in: defaults),
           SemanticVersion(failed.version).map({ $0 <= currentVersion }) ?? true {
            UpdateRecords.setFailedUpdate(nil, in: defaults)
        }
        if let stagedOnDisk { resumeStagedUpdate(stagedOnDisk) }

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

    /// Runs `work` once this launch is known to stay: at once, unless this is
    /// a new version still confirming its launch — then after it confirms,
    /// and never if the previous version is put back. For migrations that
    /// change settings or stats the previous version would read.
    func afterLaunchConfirmed(_ work: @escaping () -> Void) {
        afterConfirmation.run(work)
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
        // A staged update from before the last quit installs right after the
        // first check, if that check confirms it.
        let launchInstall = installAtLaunch
        installAtLaunch = false
        guard let release else {
            checkState = silent ? .idle : .error
            retryCheckWhileStagedUpdateWaits()
            completion?(.error)
            return
        }
        feedVersion = release.version
        feedAnsweredAt = Date()
        feedRetryTimer?.invalidate()
        feedRetryTimer = nil
        releaseURL = release.pageURL ?? UpdateFeed.fallbackReleasePage

        // The feed decides what installs: a staged copy of any other version
        // (a newer release, or this one withdrawn) goes. Mid-install, the
        // update being installed is left alone.
        if installState != .installing, let staged,
           UpdateInstallTiming.stagedUpdateDecision(staged: staged.version, feedLatest: release.version) == .discard {
            stopQuietMomentTimer()
            discardStaged()
            installState = .idle
        }

        guard release.version > currentVersion else {
            if installState != .installing {
                // Nothing newer (any longer): nothing to offer.
                latestRelease = nil
                updateAvailable = false
            }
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

        // A failure this session gives way to a newer release, or to the same
        // one once background installs may retry it (Update always retries).
        let mayInstall = mayInstallAutomatically(release.version)
        if case .failed = installState,
           UpdateRetryPolicy.failureGivesWay(to: release.version, failed: failedVersion,
                                             installsAutomatically: installsAutomatically,
                                             mayInstallAutomatically: mayInstall) {
            installState = .idle
        }
        if installsAutomatically && installState == .idle && mayInstall {
            prepare()
        } else if launchInstall && installsAutomatically && installState == .ready && staged?.version == release.version {
            installStaged()
        }
        completion?(.available(version: latestVersion))
    }

    /// The feed couldn't be reached while a staged update waits for its word:
    /// ask again in a quarter of an hour, not at the next six-hourly check.
    private func retryCheckWhileStagedUpdateWaits() {
        guard staged != nil, feedVersion == nil, feedRetryTimer == nil else { return }
        let timer = Timer(timeInterval: 15 * 60, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.feedRetryTimer = nil
                self?.checkForUpdates(silent: true)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        feedRetryTimer = timer
    }

    // MARK: Actions

    /// The Update / Install Now button: installs and relaunches as soon as the
    /// update is downloaded and verified. Opens the release page instead if
    /// this copy can't update itself. `onFailure` runs if it fails.
    func updateNow(onFailure: ((UpdateFailure) -> Void)? = nil) {
        guard canInstallInPlace, let release = latestRelease, release.version != incompatibleVersion else {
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

    /// Quitting never installs: an update downloaded by now stays on disk and
    /// installs the next time Glance starts (see `resumeStagedUpdate`), where
    /// the helper can watch the new version start.
    func applicationWillTerminate() {
        // Quitting normally counts as having started.
        if let pending = awaitingConfirmation {
            awaitingConfirmation = nil
            _ = finishConfirmation(pending, reclaimRollback: false)
        }
    }

    /// An update downloaded and verified before Glance last quit: with
    /// automatic installs on, keeps it to install as soon as the first check
    /// finds the feed still offers exactly this version (or, if that check
    /// fails or another account is running Glance, at a quiet moment after a
    /// check confirms it); otherwise lets it go. Never installs before a check.
    private func resumeStagedUpdate(_ update: StagedUpdate) {
        guard UpdateInstallTiming.installsStagedUpdateAtLaunch(
            update.version, currentVersion: currentVersion, installsAutomatically: installsAutomatically,
            mayInstallAutomatically: mayInstallAutomatically(update.version),
            confirmingLaunch: awaitingConfirmation != nil
        ) else {
            UpdateInstaller.removeWorkDirectory(update.workDirectory)
            UpdateRecords.setStagedUpdate(nil, in: .standard)
            return
        }
        staged = update
        attemptVersion = update.version
        latestVersion = update.version.description
        installState = .ready
        installAtLaunch = true
        startQuietMomentTimer()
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
        // The feed moved on while this downloaded: a newer release, or this
        // one withdrawn.
        guard UpdateInstallTiming.stagedUpdateDecision(staged: update.version, feedLatest: feedVersion) == .install else {
            UpdateInstaller.removeWorkDirectory(update.workDirectory)
            installState = .idle
            if let release = latestRelease, release.version != update.version,
               installWhenReady || (installsAutomatically && mayInstallAutomatically(release.version)) {
                prepare()
            } else {
                installWhenReady = false
                failureHandler = nil
            }
            return
        }
        staged = update
        UpdateRecords.setStagedUpdate(update.record, in: .standard)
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
        guard !handedOff, installState == .ready, let staged, let teamID else { return }
        // Only the release a fresh answer from the feed offers.
        switch UpdateInstallTiming.installGate(staged: staged.version, feedLatest: feedVersion,
                                               answeredAt: feedAnsweredAt, lastCheckBeforeInstall: lastCheckBeforeInstall,
                                               userInitiated: installWhenReady, now: Date()) {
        case .install:
            break
        case .checkFirst:
            checkBeforeInstall()
            return
        case .wait:
            return
        }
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
        let executableName = Bundle.main.executableURL?.lastPathComponent ?? "glance"
        Task {
            do {
                let pending = try await Task.detached(priority: .userInitiated) {
                    try UpdateInstaller.swapIn(staged, replacing: target, currentVersion: current, verify: {
                        UpdateInstaller.verifyApp(at: $0, teamID: teamID, expectedVersion: staged.version,
                                                  currentVersion: current, network: .offline)
                    }, recordSiblings: { siblings in
                        let defaults = UserDefaults.standard
                        UpdateRecords.setSiblingPaths(UpdateRecords.siblingPaths(in: defaults) + siblings.map(\.path),
                                                      in: defaults)
                    })
                }.value
                UpdateRecords.setPendingLaunch(pending, in: .standard)
                UpdateRecords.setStagedUpdate(nil, in: .standard)
                let helperStarted = UpdateInstaller.spawnHelper(
                    target: URL(fileURLWithPath: pending.appPath),
                    restorer: UpdateInstaller.restorer(for: pending, executableName: executableName),
                    handshake: URL(fileURLWithPath: pending.handshakePath), watch: true)
                if !helperStarted && UpdateInstaller.undoSwap(pending) {
                    UpdateRecords.setPendingLaunch(nil, in: .standard)
                    throw UpdateFailure.install
                }
                // Without a helper (and if the swap couldn't be undone) the new
                // version is in place and confirms whenever it's next opened.
                handedOff = true
                NSApp.terminate(nil)
            } catch is UpdateInstaller.StagedCopyUnusableError {
                lock.lockShared()
                downloadAgain(staged.version)
            } catch is UpdateInstaller.AppReplacedError {
                // Nothing wrong with the update: this copy is just out of date.
                lock.lockShared()
                fail(.install, remember: false)
            } catch {
                lock.lockShared()
                fail(error as? UpdateFailure ?? .install)
            }
        }
    }

    /// The feed's answer is too old to install from: ask again, and install
    /// only from the new answer — Update right away, an automatic install at
    /// the next quiet moment (`installIfQuiet` looks again now). A check that
    /// fails leaves nothing to install from: Update fails, an automatic
    /// install waits for its next allowed check.
    private func checkBeforeInstall() {
        guard !checkingBeforeInstall else { return }
        checkingBeforeInstall = true
        lastCheckBeforeInstall = Date()
        checkForUpdates(silent: !installWhenReady) { [weak self] result in
            guard let self else { return }
            self.checkingBeforeInstall = false
            switch self.installState {
            case .ready where self.installWhenReady:
                if result == .error {
                    self.fail(.download, remember: false)
                } else {
                    self.installStaged()
                }
            case .ready:
                if result != .error { self.installIfQuiet() }
            case .idle where self.installWhenReady && self.prepareTask == nil:
                // The feed moved on and the staged copy went: Update is the
                // user's to click again for whatever it offers now.
                self.installWhenReady = false
                self.failureHandler = nil
            default:
                break
            }
        }
    }

    /// The staged copy went missing or got damaged before it could install:
    /// download it again, without counting a failure — once per session; a
    /// second time does count, as a failed install.
    private func downloadAgain(_ version: SemanticVersion) {
        guard redownloadedVersion != version else {
            fail(.install)
            return
        }
        redownloadedVersion = version
        discardStaged()
        installState = .idle
        if installWhenReady || (installsAutomatically && mayInstallAutomatically(version)) {
            prepare()
        }
    }

    /// `remember: false` for a failure that says nothing about the version
    /// (another account running Glance, a different copy installed meanwhile).
    private func fail(_ failure: UpdateFailure, remember shouldRemember: Bool = true) {
        let userInitiated = installWhenReady
        prepareTask = nil
        installWhenReady = false
        stopQuietMomentTimer()
        discardStaged()
        if shouldRemember, let attemptVersion { remember(failure, of: attemptVersion) }
        if failure == .incompatible { incompatibleVersion = attemptVersion }
        let handler = failureHandler
        failureHandler = nil
        switch UpdateRetryPolicy.outcome(of: failure, userInitiated: userInitiated) {
        case .quiet:
            // Offline, or only an expensive or Low Data network: the next
            // check tries again, quietly. A build this Mac can't run waits
            // for a newer release.
            installState = .idle
        case .openReleasePage:
            installState = .idle
            openReleasePage()
        case .show:
            failedVersion = attemptVersion
            installState = .failed(failure)
            handler?(failure)
        }
    }

    private func remember(_ failure: UpdateFailure, of version: SemanticVersion) {
        if let memory = UpdateRetryPolicy.memory(after: failure, of: version, now: Date()) {
            UpdateRecords.setFailedUpdate(memory, in: .standard)
        }
    }

    private func discardStaged() {
        if let staged { UpdateInstaller.removeWorkDirectory(staged.workDirectory) }
        staged = nil
        UpdateRecords.setStagedUpdate(nil, in: .standard)
    }

    // MARK: After an update

    /// Called first thing at launch, before anything else starts (see
    /// `GlanceMain`). If the helper ran this copy — the previous version, from
    /// its hidden copy next to the app — because the new version didn't
    /// start, puts it back in place and exits, leaving a helper to open
    /// whichever version is at the app's path once it has. Any other launch
    /// of a hidden copy just exits.
    nonisolated static func restorePreviousVersionIfAsked() {
        let bundle = Bundle.main.bundleURL
        let version = SemanticVersion(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
        if CommandLine.arguments.contains(UpdateInstaller.restoreArgument),
           let pending = UpdateRecords.pendingLaunch(in: .standard), let version,
           UpdateLaunchRole.evaluate(pending, version: version, bundlePath: bundle.path,
                                     restoreRequested: true) == .restoringPrevious {
            let app = URL(fileURLWithPath: pending.appPath)
            let outcome = UpdateInstaller.restorePrevious(pending, stopNewVersion: {
                // A new version that hung rather than crashed is still running.
                let path = app.standardizedFileURL.path
                for running in NSRunningApplication.runningApplications(withBundleIdentifier: UpdateSignature.bundleIdentifier)
                where running.processIdentifier != getpid() && running.bundleURL?.standardizedFileURL.path == path {
                    running.forceTerminate()
                }
            }, lockApp: UpdateInstaller.lockExclusively)
            if outcome != .notNeeded {
                // Restored, or handed back after stopping the new version.
                _ = UpdateInstaller.spawnHelper(target: app, restorer: nil,
                                                handshake: URL(fileURLWithPath: pending.handshakePath), watch: false)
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
            afterConfirmation.hold()
            // Confirm once this version has run for a little while, so a crash
            // right after launch still brings the previous version back.
            scheduleConfirmation(pending, after: UpdateInstaller.launchConfirmationDelay, reclaimRollback: false)
        case .restoredPrevious:
            guard let pending, let failed = SemanticVersion(pending.version) else { return }
            // A version that couldn't even be opened is retried after a while;
            // one that was opened and didn't start, only for a newer release.
            let opened = UpdateInstaller.newVersionWasOpened(pending)
            UpdateInstaller.logger.error("\(failed.description, privacy: .public) \(opened ? "didn't start" : "couldn't be opened", privacy: .public); the previous version was put back")
            UpdateInstaller.removePreviousCopy(pending)
            UpdateRecords.setPendingLaunch(nil, in: .standard)
            UpdateRecords.setFailedUpdate(UpdateRetryPolicy.memoryAfterRestore(of: failed, opened: opened, now: Date()),
                                          in: .standard)
            failedVersion = failed
            installState = .failed(.install)
        }
    }

    private func scheduleConfirmation(_ pending: PendingUpdateLaunch, after delay: TimeInterval, reclaimRollback: Bool) {
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.confirmLaunch(pending, reclaimRollback: reclaimRollback) }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func confirmLaunch(_ pending: PendingUpdateLaunch, reclaimRollback: Bool) {
        guard awaitingConfirmation != nil else { return }
        switch finishConfirmation(pending, reclaimRollback: reclaimRollback) {
        case .confirmed:
            awaitingConfirmation = nil
            afterConfirmation.confirmed()
        case .waiting:
            // The helper gave up on this version and ran the previous one to
            // put itself back, which stops this copy. Still running after
            // `rollbackGrace`, the restore didn't happen: take the handshake
            // back and stay.
            scheduleConfirmation(pending, after: UpdateInstaller.rollbackGrace, reclaimRollback: true)
        case .restored:
            awaitingConfirmation = nil
            afterConfirmation.abandon()
            NSApp.terminate(nil)
        }
    }

    private func finishConfirmation(_ pending: PendingUpdateLaunch,
                                    reclaimRollback: Bool) -> UpdateInstaller.LaunchConfirmation {
        let result = UpdateInstaller.confirmLaunch(pending, reclaimRollback: reclaimRollback)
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
