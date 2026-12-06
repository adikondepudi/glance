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
/// "Install updates automatically" — in the background, swapping the app at a
/// quiet moment or at quit. Only a copy signed with a Developer ID, in a
/// folder the user can write to, updates itself; anything else (or any
/// failure) falls back to opening the release page.
@MainActor
class UpdateManager: ObservableObject {
    static let shared = UpdateManager()

    @Published var checkState: UpdateCheckState = .idle
    @Published var updateAvailable: Bool = false
    @Published var latestVersion: String = ""
    @Published var releaseURL: URL?
    @Published private(set) var installState: UpdateInstallState = .idle

    /// The version the last hand-off installed, checked at the next launch.
    nonisolated static let attemptedVersionKey = "updateInstallAttemptVersion"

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
    /// A version whose install didn't take: not retried automatically.
    private var failedVersion: SemanticVersion?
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
        UpdateInstaller.removeLeftovers(near: Bundle.main.bundleURL)
        noteResultOfPreviousInstall()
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
        // Each check retries a failed update, unless installing that version
        // already failed once (no relaunch loops; Update still retries it).
        if case .failed = installState, release.version != failedVersion {
            installState = .idle
        }
        if installsAutomatically && installState == .idle && release.version != failedVersion {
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
            installStaged(relaunch: true)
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
                      release.version != failedVersion {
                prepare()
            }
        } else {
            stopQuietMomentTimer()
        }
    }

    /// At quit, installs a downloaded update without relaunching — unless the
    /// Mac is shutting down or logging out, which might cut the swap short.
    func applicationWillTerminate() {
        guard !handedOff, !systemIsPoweringOff, installsAutomatically, installState == .ready,
              let staged, let teamID else { return }
        do {
            try UpdateInstaller.handOff(staged, replacing: Bundle.main.bundleURL, teamID: teamID,
                                        currentVersion: currentVersion, relaunch: false)
            didHandOff(staged)
        } catch {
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
        let version = release.version
        let current = currentVersion
        let allowLoopbackHTTP = UpdateFeed.allowsLoopbackHTTP
        prepareTask = Task {
            var workDirectory: URL?
            do {
                let directory = try UpdateInstaller.makeWorkDirectory()
                workDirectory = directory
                let dmg = try await UpdateInstaller.download(asset, into: directory, allowLoopbackHTTP: allowLoopbackHTTP) { fraction in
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
            installStaged(relaunch: true)
        } else if installsAutomatically {
            startQuietMomentTimer()
        }
    }

    private func installStaged(relaunch: Bool) {
        guard !handedOff, let staged, let teamID else { return }
        installState = .installing
        stopQuietMomentTimer()
        let target = Bundle.main.bundleURL
        let current = currentVersion
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try UpdateInstaller.handOff(staged, replacing: target, teamID: teamID,
                                                currentVersion: current, relaunch: relaunch)
                }.value
                didHandOff(staged)
                NSApp.terminate(nil)
            } catch {
                fail(error as? UpdateFailure ?? .install)
            }
        }
    }

    private func didHandOff(_ update: StagedUpdate) {
        handedOff = true
        UserDefaults.standard.set(update.version.description, forKey: Self.attemptedVersionKey)
    }

    private func fail(_ failure: UpdateFailure) {
        prepareTask = nil
        installWhenReady = false
        stopQuietMomentTimer()
        discardStaged()
        installState = .failed(failure)
        failureHandler?(failure)
        failureHandler = nil
    }

    private func discardStaged() {
        if let staged { UpdateInstaller.removeWorkDirectory(staged.workDirectory) }
        staged = nil
    }

    /// If the last run handed off an install that didn't take, show it as
    /// failed and don't retry that version on its own.
    private func noteResultOfPreviousInstall() {
        let defaults = UserDefaults.standard
        guard let attempted = defaults.string(forKey: Self.attemptedVersionKey) else { return }
        defaults.removeObject(forKey: Self.attemptedVersionKey)
        if let version = SemanticVersion(attempted), version > currentVersion {
            failedVersion = version
            installState = .failed(.install)
        }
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
        if quiet { installStaged(relaunch: true) }
    }
}
