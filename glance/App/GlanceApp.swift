import SwiftUI
import UserNotifications
import AppKit
import Combine

/// The entry point. The previous version, run only to put itself back after
/// an update that didn't start, does that and exits before anything else —
/// break timers, stats, the menu bar — starts.
@main
enum GlanceMain {
    static func main() {
        UpdateManager.restorePreviousVersionIfAsked()
        GlanceApp.main()
    }
}

struct GlanceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            SettingsView()
                .environmentObject(AppSettings.shared)
                .environmentObject(appDelegate.sync)
        }
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var breakWindowControllers: [BreakWindowController] = []
    private var windDownWindowControllers: [WindDownWindowController] = []
    private var reminderWindow: ReminderWindowController?
    private var onboardingWindow: NSWindow?
    private let breakManager = BreakManager.shared
    private let wellness = WellnessManager.shared
    private let windDown = WindDownManager.shared
    private let stats = StatsManager.shared
    private let settings = AppSettings.shared
    private var eventMonitor: Any?
    private var clickMonitor: Any?
    private var escapeMonitor: Any?
    private var menuBarTimer: Timer?
    private var lastEscapeTime: Date?
    private var appNapActivity: NSObjectProtocol?
    private var overlayMismatchTicks = 0
    private var screenChangeDebounceTimer: Timer?
    private var syncSettingsObserver: AnyCancellable?
    private var syncPairingObserver: AnyCancellable?
    private let pairingPrompter = SyncPairingPrompter.live()

    /// Sync with the user's other Macs. Created on first use; stays idle (no
    /// network activity) until the user turns sync on.
    private(set) lazy var sync: SyncCoordinator = makeSyncCoordinator()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // First: a new version just installed schedules its launch
        // confirmation before anything else can go wrong.
        UpdateManager.shared.start()

        // Prevent App Nap from throttling our timers — the whole app is timers.
        // Does not prevent the system from sleeping.
        appNapActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Break timers must stay accurate"
        )

        setupMenuBar()
        setupNotificationObservers()
        setupSettingsWindowObserver()
        wellness.start()
        windDown.start()
        setupGlobalShortcuts()
        // Migrations wait until a new version is confirmed: if the previous
        // version is put back, it reads these settings as it left them.
        UpdateManager.shared.afterLaunchConfirmed { [weak self] in
            self?.migrateSoundSettings()
        }
        setupSync()

        // Onboarding (#11)
        if !settings.hasCompletedOnboarding {
            showOnboarding()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        sync.stop()
        stats.saveNow()
        UpdateManager.shared.applicationWillTerminate()
    }

    // MARK: - Mac Sync

    // The only place the sync code meets the real singletons: everything the
    // coordinator needs is handed to it here.
    private func makeSyncCoordinator() -> SyncCoordinator {
        let breaks = breakManager
        let coordinator = SyncCoordinator(
            transport: BonjourSyncTransport(),
            deviceID: { SyncIdentity.deviceID() },
            deviceName: SyncDeviceName.resolve(custom: settings.syncDeviceName),
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            countdown: {
                SyncCountdown(state: breaks.state,
                              secondsUntilBreak: breaks.secondsUntilBreak,
                              breakSecondsRemaining: breaks.currentBreakDuration - breaks.secondsIntoBreak)
            },
            keyStore: KeychainSyncKeyStore(),
            pairedPeerStore: UserDefaultsPairedPeerStore()
        )
        coordinator.mirrorBreaks(breaks, showsRemoteBreaks: { [settings] in settings.syncShowRemoteBreaks })
        return coordinator
    }

    private func setupSync() {
        applySyncSettings()
        syncSettingsObserver = settings.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                // Defer to the next run loop so the new values are committed.
                DispatchQueue.main.async {
                    self?.applySyncSettings()
                }
            }
        // Another Mac asked to pair: a notification, never focus. Clicking it
        // opens Settings, where the request waits for Pair or Ignore.
        UNUserNotificationCenter.current().delegate = self
        syncPairingObserver = sync.$pairing
            .receive(on: RunLoop.main)
            .sink { [weak self] pairing in
                self?.pairingPrompter.update(pairing)
            }
    }

    private func applySyncSettings() {
        sync.setDeviceName(SyncDeviceName.resolve(custom: settings.syncDeviceName))
        sync.setEnabled(settings.syncEnabled)
    }

    // MARK: - Sound Settings Migration

    private func migrateSoundSettings() {
        guard !settings.soundSettingsMigrated else { return }
        settings.playSoundShortBreakStart = settings.playSoundOnBreakStart
        settings.playSoundShortBreakEnd = settings.playSoundOnBreakEnd
        settings.playSoundLongBreakStart = settings.playSoundOnBreakStart
        settings.playSoundLongBreakEnd = settings.playSoundOnBreakEnd
        settings.selectedSoundShortBreakStart = settings.selectedSound
        settings.selectedSoundShortBreakEnd = settings.selectedSound
        settings.selectedSoundLongBreakStart = settings.selectedSound
        settings.selectedSoundLongBreakEnd = settings.selectedSound
        settings.soundSettingsMigrated = true
    }

    // MARK: - Menu Bar

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            let iconName = settings.menuBarIcon.rawValue
            button.image = NSImage(systemSymbolName: iconName, accessibilityDescription: "glance")
            button.image?.size = NSSize(width: 16, height: 16)
            button.imagePosition = .imageLeading
            button.action = #selector(handleStatusItemClick)
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        popover = NSPopover()
        popover.contentSize = NSSize(width: 280, height: 300)
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(
            rootView: MenuBarView()
                .environmentObject(breakManager)
                .environmentObject(AppSettings.shared)
                .environmentObject(sync)
        )

        // Update menu bar timer (.common mode so it keeps firing while menus/popovers track)
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateMenuBarTitle()
                self?.healOverlayStateMismatch()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        menuBarTimer = timer
    }

    // Self-heal for the classic "stuck full-screen overlay" failure: if the break
    // windows and the state machine disagree for a few consecutive seconds,
    // trust the state machine and fix the windows.
    @MainActor
    private func healOverlayStateMismatch() {
        let isOnBreak: Bool
        if case .onBreak = breakManager.state { isOnBreak = true } else { isOnBreak = false }

        let mismatch = (isOnBreak && breakWindowControllers.isEmpty) ||
                       (!isOnBreak && !breakWindowControllers.isEmpty)
        guard mismatch else {
            overlayMismatchTicks = 0
            return
        }

        overlayMismatchTicks += 1
        guard overlayMismatchTicks >= 3 else { return }
        overlayMismatchTicks = 0
        if isOnBreak {
            showBreakOverlay()
        } else {
            dismissBreakOverlay()
        }
    }

    @MainActor
    private var shownMenuBarIcon: String?
    private var menuBarIconApplied = false

    private func setMenuBarTitle(_ title: String) {
        guard statusItem.button?.title != title else { return }
        statusItem.button?.title = title
    }

    private func updateMenuBarTitle() {
        let style = settings.menuBarStyle
        let iconName = settings.menuBarIcon.rawValue

        // Icon visibility (#8, #15)
        // This runs every second; only touch the status item when something
        // visible changed, since each assignment re-lays out and redraws it.
        let wantedIcon = (style == .textOnly || !settings.showMenuBarIcon) ? nil : iconName
        if !menuBarIconApplied || wantedIcon != shownMenuBarIcon {
            menuBarIconApplied = true
            shownMenuBarIcon = wantedIcon
            if let wantedIcon {
                let img = NSImage(systemSymbolName: wantedIcon, accessibilityDescription: "glance")
                img?.size = NSSize(width: 16, height: 16)
                statusItem.button?.image = img
                statusItem.button?.imagePosition = .imageLeading
            } else {
                statusItem.button?.image = nil
            }
        }

        // Text visibility (#15)
        if style == .iconOnly {
            setMenuBarTitle("")
            return
        }

        guard settings.showMenuBarTimer else {
            setMenuBarTitle("")
            return
        }

        switch breakManager.state {
        case .working, .reminding:
            setMenuBarTitle(" \(breakManager.formattedTimeUntilBreak)")
        case .onBreak:
            setMenuBarTitle(" " + String(localized: "Break", comment: "Menu bar text while a break is in progress"))
        case .paused:
            setMenuBarTitle(" " + String(localized: "Paused", comment: "Menu bar text while breaks are paused"))
        case .smartPaused(let reason):
            setMenuBarTitle(" \(reason)")
        case .idle:
            setMenuBarTitle(" " + String(localized: "Idle", comment: "Menu bar text while the user is away"))
        case .outsideSchedule:
            setMenuBarTitle(" " + String(localized: "Off", comment: "Menu bar text outside scheduled work hours"))
        }
    }

    @objc private func handleStatusItemClick() {
        guard let event = NSApp.currentEvent else {
            togglePopover()
            return
        }

        if event.type == .rightMouseUp {
            showContextMenu()
        } else {
            togglePopover()
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()

        menu.addItem(NSMenuItem(title: String(localized: "Start Break", comment: "Menu bar icon right-click menu item"), action: #selector(contextStartBreak), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())

        // Check pause state on main actor
        let isPaused = MainActor.assumeIsolated { breakManager.isPausedByUser }
        if isPaused {
            menu.addItem(NSMenuItem(title: String(localized: "Resume", comment: "Menu bar icon right-click menu item"), action: #selector(contextResume), keyEquivalent: ""))
        } else {
            menu.addItem(NSMenuItem(title: String(localized: "Pause", comment: "Menu bar icon right-click menu item"), action: #selector(contextPause), keyEquivalent: ""))
        }

        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: String(localized: "Check for Updates…", comment: "Menu bar icon right-click menu item"), action: #selector(contextCheckForUpdates), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: String(localized: "Settings…", comment: "Menu bar icon right-click menu item"), action: #selector(contextOpenSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: String(localized: "Quit Glance", comment: "Menu bar icon right-click menu item"), action: #selector(contextQuit), keyEquivalent: "q"))

        for item in menu.items {
            item.target = self
        }

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func contextStartBreak() {
        Task { @MainActor in breakManager.startBreakNow() }
    }

    @objc private func contextPause() {
        Task { @MainActor in breakManager.pauseByUser() }
    }

    @objc private func contextResume() {
        Task { @MainActor in breakManager.resumeByUser() }
    }

    @objc private func contextCheckForUpdates() {
        Task { @MainActor in
            UpdateManager.shared.checkForUpdates { [weak self] state in
                self?.showUpdateAlert(state)
            }
        }
    }

    @MainActor private func showUpdateAlert(_ state: UpdateCheckState) {
        let alert = NSAlert()
        switch state {
        case .upToDate:
            let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
            alert.messageText = String(localized: "You're up to date")
            alert.informativeText = String(localized: "Glance \(current) is the latest version.", comment: "Argument is a version number")
            alert.alertStyle = .informational
        case .available(let version):
            let updates = UpdateManager.shared
            alert.messageText = String(localized: "Update Available")
            if updates.installState == .ready {
                alert.informativeText = String(localized: "Glance \(version) is ready to install", comment: "Argument is a version number; the update is downloaded and verified")
                alert.addButton(withTitle: String(localized: "Install Now", comment: "Button: install a downloaded update and relaunch"))
            } else {
                alert.informativeText = String(localized: "Glance \(version) is available.", comment: "Argument is a version number")
                alert.addButton(withTitle: String(localized: "Update"))
            }
            alert.addButton(withTitle: String(localized: "Later", comment: "Update alert button"))
            alert.alertStyle = .informational
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                updates.updateNow { [weak self] failure in
                    self?.showUpdateFailedAlert(failure)
                }
            }
            return
        case .error:
            alert.messageText = String(localized: "Update Check Failed")
            alert.informativeText = String(localized: "Could not check for updates. Please try again later.")
            alert.alertStyle = .warning
        default:
            return
        }
        alert.runModal()
    }

    @MainActor private func showUpdateFailedAlert(_ failure: UpdateFailure) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Couldn't update Glance", comment: "An update failed to download or install")
        alert.informativeText = failure.message
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Open Release Page", comment: "Button: open the release's web page to update by hand"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            UpdateManager.shared.openReleasePage()
        }
    }

    @objc private func contextOpenSettings() {
        showSettingsWindow()
    }

    private func showSettingsWindow() {
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setupSettingsWindowObserver() {
        // No-op: app stays as accessory (no dock icon) at all times
    }

    @objc private func contextQuit() {
        NSApp.terminate(nil)
    }

    @objc private func togglePopover() {
        if let button = statusItem.button {
            if popover.isShown {
                closePopover()
            } else {
                // Under Reduce Motion the popover appears without its zoom.
                popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                popover.contentViewController?.view.window?.makeKey()
                startClickMonitor()
            }
        }
    }

    private func closePopover() {
        popover.performClose(nil)
        stopClickMonitor()
    }

    private func startClickMonitor() {
        stopClickMonitor()
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            if self?.popover.isShown == true {
                self?.closePopover()
            }
        }
    }

    private func stopClickMonitor() {
        if let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
            clickMonitor = nil
        }
    }

    // MARK: - Notification Observers

    private func setupNotificationObservers() {
        NotificationCenter.default.addObserver(self, selector: #selector(handleDismissPopover), name: .dismissPopover, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleShowBreakOverlay(_:)), name: .showBreakOverlay, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleDismissBreakOverlay), name: .dismissBreakOverlay, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleBreakCountdownFinished), name: .breakCountdownFinished, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleShowBreakReminder), name: .showBreakReminder, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleDismissBreakReminder), name: .dismissBreakReminder, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleShowWindDown), name: .showWindDownOverlay, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleDismissWindDown), name: .dismissWindDownOverlay, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleScreenParametersChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    @objc private func handleDismissPopover() {
        closePopover()
    }

    @objc private func handleShowBreakOverlay(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.showBreakOverlay()
            self?.announceBreakStarted()
        }
    }

    private func announceBreakStarted() {
        guard case .onBreak(let isLong) = breakManager.state else { return }
        let duration = Accessibility.spokenDuration(breakManager.currentBreakDuration)
        let message = breakManager.currentMessage
        let announcement: String
        if breakManager.isMovementBreak {
            announcement = String(localized: "Movement break started, \(duration). \(message)", comment: "VoiceOver; arguments are the spoken duration and the break message")
        } else if isLong {
            announcement = String(localized: "Long break started, \(duration). \(message)", comment: "VoiceOver; arguments are the spoken duration and the break message")
        } else {
            announcement = String(localized: "Break started, \(duration). \(message)", comment: "VoiceOver; arguments are the spoken duration and the break message")
        }
        Accessibility.announce(announcement)
    }

    @objc private func handleDismissBreakOverlay() {
        DispatchQueue.main.async { [weak self] in
            self?.dismissBreakOverlay()
        }
    }

    @objc private func handleBreakCountdownFinished() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.breakManager.isAwaitingBackToWork else {
                Accessibility.announce(String(localized: "Break's over.", comment: "VoiceOver announcement"))
                return
            }
            Accessibility.announce(String(localized: "Break's over. Press Return to get back to work.", comment: "VoiceOver announcement"))
            // The finished overlay waits for "Back to work" — make sure it has
            // the keyboard so Return reaches it even if another app was
            // activated mid-break.
            guard let window = self.breakWindowControllers.first?.window else { return }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func handleShowBreakReminder() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.showReminderWindow()
            let spoken = Accessibility.spokenDuration(self.breakManager.secondsUntilBreak)
            Accessibility.announce(self.breakManager.nextBreakIsLong
                ? String(localized: "Long break in \(spoken).", comment: "VoiceOver; argument is a spoken duration")
                : String(localized: "Break in \(spoken).", comment: "VoiceOver; argument is a spoken duration"))
        }
    }

    @objc private func handleDismissBreakReminder() {
        DispatchQueue.main.async { [weak self] in
            self?.dismissReminderWindow()
        }
    }

    // MARK: - Wind Down Overlay

    @objc private func handleShowWindDown() {
        DispatchQueue.main.async { [weak self] in
            self?.showWindDownOverlay()
        }
    }

    @objc private func handleDismissWindDown() {
        DispatchQueue.main.async { [weak self] in
            self?.dismissWindDownOverlay()
        }
    }

    private func showWindDownOverlay() {
        dismissWindDownOverlay()
        for screen in NSScreen.screens {
            let controller = WindDownWindowController(screen: screen)
            controller.showWindow(nil)
            windDownWindowControllers.append(controller)
        }
    }

    private func dismissWindDownOverlay() {
        for controller in windDownWindowControllers {
            controller.close()
        }
        windDownWindowControllers.removeAll()
    }

    // MARK: - Break Overlay (all screens)

    private func showBreakOverlay() {
        dismissBreakOverlay()

        for screen in NSScreen.screens {
            let controller = BreakWindowController(screen: screen)
            controller.showWindow(nil)
            breakWindowControllers.append(controller)
        }

        // Make the overlay key and activate so keyboard events (double-Escape)
        // reach us instead of whatever app was frontmost.
        NSApp.activate(ignoringOtherApps: true)
        breakWindowControllers.first?.window?.makeKeyAndOrderFront(nil)

        // Double-escape to skip (#4)
        installEscapeMonitor()
    }

    private func dismissBreakOverlay() {
        for controller in breakWindowControllers {
            controller.close()
        }
        breakWindowControllers.removeAll()
        removeEscapeMonitor()
    }

    // MARK: - Screen Configuration Changes

    // Monitor plug/unplug (or resolution change) fires this, often several times
    // in a burst as the OS settles on a final configuration — debounce lightly
    // before reconciling. healOverlayStateMismatch() only cares whether
    // breakWindowControllers is empty vs. non-empty, and this never leaves it
    // empty for longer than a synchronous rebuild, so the two don't fight.
    @objc private func handleScreenParametersChanged() {
        screenChangeDebounceTimer?.invalidate()
        screenChangeDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.reconcileBreakOverlaysForScreenChange()
            }
        }
    }

    // Rebuilds the per-screen overlay windows to match the current
    // NSScreen.screens: screens that were added get a new overlay, screens that
    // were removed lose theirs, and every remaining window is re-framed to its
    // (possibly resized) screen. Only relevant while a break overlay is actually
    // showing — if the break already ended, dismissBreakOverlay() already
    // cleared breakWindowControllers and there's nothing to reconcile.
    private func reconcileBreakOverlaysForScreenChange() {
        guard !breakWindowControllers.isEmpty else { return }
        showBreakOverlay()
    }

    // MARK: - Double Escape (#4)

    private func installEscapeMonitor() {
        removeEscapeMonitor()
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event } // 53 = Escape
            let now = Date()
            if let last = self?.lastEscapeTime, now.timeIntervalSince(last) < 1.0 {
                // Double escape detected
                Task { @MainActor in
                    self?.breakManager.skipCurrentBreak()
                }
                self?.lastEscapeTime = nil
            } else {
                self?.lastEscapeTime = now
            }
            return event
        }
    }

    private func removeEscapeMonitor() {
        if let monitor = escapeMonitor {
            NSEvent.removeMonitor(monitor)
            escapeMonitor = nil
        }
        lastEscapeTime = nil
    }

    // MARK: - Reminder Window

    private func showReminderWindow() {
        dismissReminderWindow()
        reminderWindow = ReminderWindowController()
        reminderWindow?.showWindow(nil)
    }

    private func dismissReminderWindow() {
        reminderWindow?.close()
        reminderWindow = nil
    }

    // MARK: - Global Shortcuts

    private func setupGlobalShortcuts() {
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.modifierFlags.contains([.command, .shift]) else { return }
            // Resolve the key through the current keyboard layout so the
            // shortcuts follow the printed letters on non-US layouts.
            guard let shortcut = GlobalShortcut.match(
                unshifted: event.characters(byApplyingModifiers: .command),
                shifted: event.characters(byApplyingModifiers: [.command, .shift]),
                keyCode: event.keyCode
            ) else { return }

            Task { @MainActor in
                guard let breakManager = self?.breakManager else { return }
                switch shortcut {
                case .startBreak:
                    breakManager.startBreakNow()
                case .togglePause:
                    if breakManager.isPausedByUser {
                        breakManager.resumeByUser()
                    } else {
                        breakManager.pauseByUser()
                    }
                case .startLongBreak: // (#14)
                    breakManager.startLongBreakNow()
                case .postponeOneMinute: // (#14)
                    breakManager.postponeBreak(seconds: 60)
                case .postponeFiveMinutes: // (#14)
                    breakManager.postponeBreak(seconds: 300)
                }
            }
        }
    }

    // MARK: - Onboarding (#11)

    private func showOnboarding() {
        let onboardingView = OnboardingView(onComplete: { [weak self] in
            self?.onboardingWindow?.close()
            self?.onboardingWindow = nil
        })
        .environmentObject(settings)

        let hostingController = NSHostingController(rootView: onboardingView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = String(localized: "Welcome to Glance", comment: "Onboarding window title")
        window.styleMask = [.titled, .closable]
        window.center()
        window.isReleasedWhenClosed = false
        window.level = .floating

        onboardingWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - Pairing notifications

extension AppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.notification.request.identifier.hasPrefix(SyncPairingPrompter.notificationPrefix) {
            // The user clicked: opening (and activating) Settings is theirs to ask for.
            Task { @MainActor in self.showSettingsWindow() }
        }
        completionHandler()
    }

    /// Pairing requests show even while glance is frontmost; everything else
    /// keeps the default of not showing then.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler:
                                                @escaping (UNNotificationPresentationOptions) -> Void) {
        let isPairing = notification.request.identifier.hasPrefix(SyncPairingPrompter.notificationPrefix)
        completionHandler(isPairing ? [.banner, .sound] : [])
    }
}
