import Foundation
import Combine
import AppKit
import CoreGraphics
import Darwin

enum BreakState: Equatable {
    case working
    case reminding          // pre-break notification shown
    case onBreak(isLong: Bool)
    case paused
    case smartPaused(reason: String)
    case idle
    case outsideSchedule
}

@MainActor
class BreakManager: ObservableObject {
    static let shared = BreakManager()

    @Published var state: BreakState = .working {
        didSet {
            // Leaving idle any way other than returnFromAway() (a pause, or a
            // break or timer reset from the menu, a shortcut or an intent)
            // still closes the idle stretch in the stats log.
            if oldValue == .idle, state != .idle, awayStartedAt != nil {
                awayStartedAt = nil
                stats.recordIdleEnded()
            }
            // Leaving a break by any route (back to work, pause, reset) ends
            // any wait on a finished one.
            if case .onBreak = state { return }
            isAwaitingBackToWork = false
            breakCountdownFinishedAt = nil
            currentBreakID = nil
        }
    }
    @Published var secondsUntilBreak: Int = 0
    @Published var secondsIntoBreak: Int = 0
    @Published var currentBreakDuration: Int = 0
    @Published var shortBreakCount: Int = 0
    @Published var totalScreenTime: TimeInterval = 0
    /// True while the user has paused breaks. Derived from `state` rather than
    /// stored, so every way out of `.paused` (Resume, starting a break from the
    /// context menu / shortcut / Start Break intent, a timer reset) clears it.
    /// A stored flag used to stay true after those, leaving the menu showing a
    /// Resume button that did nothing and Smart Pause disabled.
    var isPausedByUser: Bool { state == .paused }
    @Published var currentMessage: String = ""
    @Published var isMovementBreak: Bool = false
    @Published var secondsSinceLastBreak: Int = 0
    @Published var breaksSkippedCount: Int = 0
    @Published var postponeCountToday: Int = 0
    @Published var pomodoroCycle: Int = 0
    /// Breaks finished since the last long one (interval mode). Drives the
    /// long-break cadence; reset by a long break, by shortening one with
    /// "Make it quick", or by time away at least as long as a long break.
    @Published private(set) var breaksSinceLongBreak: Int = 0
    /// The user chose "Make it quick" for the upcoming long break, so it runs
    /// as a short one. Cleared whenever a fresh countdown starts.
    @Published private(set) var nextBreakDowngraded = false
    /// The break's countdown has finished but "Keep the break up until I end
    /// it" is on, so the overlay waits for "Back to work". The break already
    /// counts as completed — see `breakCountdownDidFinish(isLong:)`. Cleared
    /// whenever the state leaves `.onBreak`.
    @Published private(set) var isAwaitingBackToWork = false

    private let settings = AppSettings.shared
    private let smartPause = SmartPauseManager.shared
    private let calendar = CalendarManager.shared
    private let idleDetector = IdleDetector.shared
    private let automation = AutomationManager.shared
    private let focusBridge = FocusBridgeManager.shared
    private let sound = SoundManager.shared
    private let stats = StatsManager.shared

    private var workTimer: Timer?
    private var breakTimer: Timer?
    private var reminderDismissTimer: Timer?
    private var pauseResumeTimer: Timer?
    private var watchdogTimer: Timer?
    private var typingDelayRetries = 0
    private var sessionStartDate = Date()
    private var wasSmartPaused = false
    private var smartPauseMonitorTimer: Timer?
    private var idleMonitorTimer: Timer?
    private var lastResetDate: Date = Date()
    private var previousIdleDuration: TimeInterval = 0
    private var lastTriggeredScheduledBreaks: Set<UUID> = []
    private var lastScheduledBreakCheckMinute: Int = -1
    private var settingsObserver: AnyCancellable?
    private var lastTimerMode: String = ""
    private var lastWorkInterval: Int = 0
    private var lastPomodoroWork: Int = 0
    // Guards showPreBreakReminder() so it fires once per approach to a break
    // rather than on every tick while secondsUntilBreak <= the lead time.
    private var reminderShownForCurrentCountdown = false
    /// The running break replaces a long break the user made quick from the
    /// heads-up; ending it restarts the long-break cadence.
    private var currentBreakIsDowngraded = false
    /// When the current stretch away from the Mac (idle or sleep) began.
    private var awayStartedAt: Date?
    /// When the running break's countdown finished, while the overlay waits
    /// for "Back to work".
    private var breakCountdownFinishedAt: Date?
    /// A break that couldn't finish before the next calendar event is held
    /// until that event ends.
    private var calendarHoldUntil: Date?
    /// The cooldown after a pause also applies to bringing a break forward
    /// for an upcoming event.
    private var calendarEarliestEarlyStart: Date?
    /// When the current countdown was brought forward to, so its break fits
    /// before an event. Cleared whenever the countdown is replaced.
    private var calendarEarlyStart: Date?
    /// The user postponed the current countdown, so it's never brought
    /// forward for an event — only held until after it.
    private var countdownPostponedByUser = false

    /// Reports this Mac's break transitions to sync, which mirrors them to
    /// the user's other Macs. Nil unless sync is on, so it changes nothing
    /// otherwise.
    var onLocalEvent: ((BreakLocalEvent) -> Void)?
    /// Identifies the break on screen across Macs. Nil when not on a break.
    private(set) var currentBreakID: UUID?
    /// True while a transition from another Mac is being applied, so it
    /// isn't reported back out as this Mac's own.
    private var isApplyingRemoteEvent = false

    private init() {
        // Snapshot current settings so we can detect changes
        lastTimerMode = settings.timerModeRaw
        lastWorkInterval = settings.shortBreakInterval
        lastPomodoroWork = settings.pomodoroWorkMinutes

        resetWorkTimer()
        startIdleMonitoring()
        startSmartPauseMonitoring()
        startSystemSleepMonitoring()
        startWatchdog()
        observeSettingsChanges()
        restoreStatsFromDisk()
    }

    // Timers scheduled via Timer.scheduledTimer only fire in the default run loop
    // mode, which pauses while a menu or popover is tracking. Use .common so the
    // countdown never silently stalls.
    private func repeatingTimer(every interval: TimeInterval, _ action: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            Task { @MainActor in action() }
        }
        // Under unit tests we never want this actually firing on the run loop —
        // tests drive ticks manually via tick()/breakTick() for determinism.
        if !Self.disableAutomaticTimersForTesting {
            RunLoop.main.add(timer, forMode: .common)
        }
        return timer
    }

    private func restoreStatsFromDisk() {
        let today = stats.todayStats
        shortBreakCount = today.breaksCompleted
        // Same position in the cadence the old count-based formula implied.
        breaksSinceLongBreak = shortBreakCount % (settings.longBreakInterval + 1)
        totalScreenTime = TimeInterval(today.screenTimeMinutes * 60)
    }

    private func observeSettingsChanges() {
        settingsObserver = settings.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                // Defer to next run loop so the new values are committed
                DispatchQueue.main.async {
                    self?.handleSettingsChanged()
                }
            }
    }

    private func handleSettingsChanged() {
        let newTimerMode = settings.timerModeRaw
        let newWorkInterval = settings.shortBreakInterval
        let newPomodoroWork = settings.pomodoroWorkMinutes

        let modeChanged = newTimerMode != lastTimerMode
        let intervalChanged = newWorkInterval != lastWorkInterval
        let pomodoroChanged = newPomodoroWork != lastPomodoroWork

        lastTimerMode = newTimerMode
        lastWorkInterval = newWorkInterval
        lastPomodoroWork = newPomodoroWork

        // Only reset if we're in the working state and a timing setting actually changed
        guard state == .working || state == .reminding else { return }

        if modeChanged {
            resetWorkTimer()
        } else if settings.timerMode == .pomodoro && pomodoroChanged {
            resetWorkTimer()
        } else if settings.timerMode == .interval && intervalChanged {
            resetWorkTimer()
        }
    }

    // MARK: - Work Timer

    /// A fresh work countdown for the current timer mode, in seconds.
    private var fullWorkIntervalSeconds: Int {
        settings.timerMode == .pomodoro ? settings.pomodoroWorkMinutes * 60 : settings.shortBreakInterval * 60
    }

    /// The countdown to resume with after a manual or Smart Pause: the time
    /// left when paused, at least the cooldown so a break doesn't fire right
    /// away, and never more than a fresh interval. Timing changes only restart
    /// a running countdown, so one shortened while paused applies here.
    private func countdownAfterPause() -> Int {
        min(max(secondsUntilBreak, settings.smartPauseCooldown), fullWorkIntervalSeconds)
    }

    func resetWorkTimer() {
        secondsUntilBreak = fullWorkIntervalSeconds
        reminderShownForCurrentCountdown = false
        nextBreakDowngraded = false
        countdownPostponedByUser = false
        calendarHoldUntil = nil
        calendarEarlyStart = nil

        sessionStartDate = Date()
        state = .working
        NotificationCenter.default.post(name: .enteredWorkingState, object: nil)
        startWorkTimer()
    }

    /// Restarts the 1-second work timer without resetting the countdown.
    private func startWorkTimer() {
        workTimer?.invalidate()
        workTimer = repeatingTimer(every: 1.0) { [weak self] in self?.workTimerTick() }
    }

    private func workTimerTick() {
        guard state == .working || state == .reminding else { return }

        // Daily reset check
        checkDailyReset()

        // Check schedule
        if !isWithinSchedule() {
            state = .outsideSchedule
            workTimer?.invalidate()
            NotificationCenter.default.post(name: .enteredOutsideSchedule, object: nil)
            scheduleNextScheduleCheck()
            return
        }

        secondsUntilBreak -= 1
        totalScreenTime += 1
        secondsSinceLastBreak += 1

        // A scheduled break starting this tick replaces the countdown's own.
        if checkScheduledBreaks() { return }

        // Pre-break reminder — fire once we're within the lead time (not just on an
        // exact tick match, which can be skipped by a postpone landing below it),
        // guarded so it doesn't re-fire every second afterward.
        if settings.showPreBreakReminder && !reminderShownForCurrentCountdown
            && secondsUntilBreak <= settings.preBreakReminderSeconds && state == .working {
            reminderShownForCurrentCountdown = true
            showPreBreakReminder()
        }

        if secondsUntilBreak <= 0 {
            startBreakSequence()
        }
    }

    private func checkDailyReset() {
        if !Calendar.current.isDate(lastResetDate, inSameDayAs: Date()) {
            lastResetDate = Date()
            breaksSkippedCount = 0
            postponeCountToday = 0
        }
    }

    // MARK: - Pre-Break Reminder

    /// Re-arms the shown-once reminder flag whenever secondsUntilBreak is pushed
    /// back out past the lead time (postpone, smart pause resume) so it shows
    /// again on the way back down. If the new value is still inside (or at) the
    /// lead time, the flag is left untouched: if it was already true (the
    /// reminder was showing and got postponed a short amount) it correctly stays
    /// suppressed, and if it was still false (postponed straight into the lead
    /// window without ever having been shown) the very next tick will show it.
    private func rearmReminderIfBeyondLeadTime(for newSecondsUntilBreak: Int) {
        if newSecondsUntilBreak > settings.preBreakReminderSeconds {
            reminderShownForCurrentCountdown = false
        }
    }

    private func showPreBreakReminder() {
        state = .reminding
        currentMessage = randomMessage()
        NotificationCenter.default.post(name: .showBreakReminder, object: nil)

        // A heads-up can come back before the previous one's auto-dismiss has
        // fired (postpone, pause, Smart Pause, a timing change); that stale
        // timer would close the new heads-up early.
        reminderDismissTimer?.invalidate()
        let timer = Timer(timeInterval: TimeInterval(settings.reminderVisibleDuration), repeats: false) { [weak self] _ in
            Task { @MainActor in
                if self?.state == .reminding {
                    NotificationCenter.default.post(name: .dismissBreakReminder, object: nil)
                    self?.state = .working
                }
            }
        }
        // Under unit tests the auto-dismiss is created but never scheduled —
        // tests assert the .reminding transition synchronously and don't want
        // a real-time timer flipping state back to .working mid-suite.
        if !Self.disableAutomaticTimersForTesting {
            RunLoop.main.add(timer, forMode: .default)
        }
        reminderDismissTimer = timer
    }

    // MARK: - Break Sequence

    private func startBreakSequence(isRetry: Bool = false) {
        // Never start (or smart-pause) a break on top of one already running.
        if case .onBreak = state { return }
        // A pending retry is only valid while we're still in the limbo it created:
        // if the user paused, went idle, or a fresh work timer is running, abandon it.
        if isRetry {
            guard state == .working || state == .reminding, workTimer?.isValid != true else {
                typingDelayRetries = 0
                return
            }
        }

        // A busy event may have started, or this break may need to wait for
        // one, since the last smart-pause check.
        if let reason = calendarPauseReason() {
            typingDelayRetries = 0
            enterSmartPause(reason: reason)
            return
        }

        workTimer?.invalidate()
        reminderDismissTimer?.invalidate()
        NotificationCenter.default.post(name: .dismissBreakReminder, object: nil)

        if settings.delayWhileTyping && isActiveInputDelayNeeded() && typingDelayRetries < 20 {
            // Delay briefly and retry (capped at ~1 minute of deferral)
            typingDelayRetries += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.startBreakSequence(isRetry: true)
            }
            return
        }
        typingDelayRetries = 0

        startNextAutomaticBreak()
    }

    /// Starts the break the cadence calls for — long or short, honoring a
    /// "Make it quick" choice from the heads-up.
    private func startNextAutomaticBreak() {
        let isLong = nextBreakIsLong
        let downgraded = isLongBreakDue && !isLong
        currentMessage = randomMessage(isLong: isLong)
        startBreak(isLong: isLong)
        currentBreakIsDowngraded = downgraded
    }

    func startBreak(isLong: Bool, durationOverride: Int? = nil) {
        startBreak(isLong: isLong, durationOverride: durationOverride, id: UUID(), alreadyElapsed: 0)
    }

    /// - Parameters:
    ///   - id: The break's ID across Macs: new for this Mac's own breaks, the
    ///     other Mac's for a mirrored one.
    ///   - alreadyElapsed: How far into the break it starts, for a break
    ///     mirrored from a Mac where it began earlier.
    private func startBreak(isLong: Bool, durationOverride: Int?, id: UUID, alreadyElapsed: Int) {
        let duration: Int
        if let durationOverride {
            duration = durationOverride
        } else if settings.timerMode == .pomodoro {
            duration = isLong ? settings.pomodoroLongBreakSeconds : settings.pomodoroShortBreakSeconds
        } else {
            duration = isLong ? settings.longBreakDuration : settings.shortBreakDuration
        }
        currentBreakDuration = duration
        secondsIntoBreak = min(max(alreadyElapsed, 0), duration)
        currentBreakIsDowngraded = false
        isAwaitingBackToWork = false
        breakCountdownFinishedAt = nil
        isMovementBreak = isLong && settings.movementBreaksEnabled
        state = .onBreak(isLong: isLong)
        currentBreakID = id

        // Stats: record break started
        stats.recordBreakStarted(isLong: isLong)

        // Per-break-type sounds
        if settings.soundSettingsMigrated {
            let shouldPlay = isLong ? settings.playSoundLongBreakStart : settings.playSoundShortBreakStart
            if shouldPlay {
                let soundName = isLong ? settings.selectedSoundLongBreakStart : settings.selectedSoundShortBreakStart
                sound.playSound(named: soundName)
            }
        } else if settings.playSoundOnBreakStart {
            sound.playBreakSound()
        }

        // Run automations
        let trigger: AutomationAction.AutomationTrigger = isLong ? .longBreakStart : .breakStart
        automation.runAutomations(for: trigger)

        // Sync a Focus mode across devices (no-op unless enabled in Settings)
        focusBridge.breakDidStart()

        // Lock screen if enabled (with mode check)
        if settings.lockOnBreak {
            let mode = settings.lockOnBreakMode
            let shouldLock = mode == .all || (mode == .longOnly && isLong) || (mode == .shortOnly && !isLong)
            if shouldLock {
                lockScreen()
            }
        }

        NotificationCenter.default.post(name: .showBreakOverlay, object: isLong)

        breakTimer?.invalidate()
        breakTimer = repeatingTimer(every: 1.0) { [weak self] in self?.breakTimerTick(isLong: isLong) }

        publishLocal(.breakStarted(id: id, isLong: isLong, duration: duration,
                                   remaining: duration - secondsIntoBreak, message: currentMessage))
    }

    private func breakTimerTick(isLong: Bool) {
        // A break timer outliving its break must not end whatever came next.
        guard case .onBreak = state, !isAwaitingBackToWork else { return }
        secondsIntoBreak += 1

        if secondsIntoBreak >= currentBreakDuration {
            breakCountdownDidFinish(isLong: isLong)
        }
    }

    /// The break's countdown ran out (or "Make it quick" trimmed it to
    /// nothing). Normally that ends the break. With "Keep the break up until
    /// I end it", the break is counted as completed right here — stats,
    /// cadence, pomodoro cycle, movement verification and the end sound all
    /// happen exactly once, at countdown end, just as they would without the
    /// setting — but the overlay stays up until `backToWork()`, and only then
    /// does the work countdown start.
    ///
    /// While it waits the state stays `.onBreak`, so idle detection and
    /// sleep handling (which only act on `.working`/`.reminding`) leave it
    /// alone: coming back from lunch or waking the Mac still shows the
    /// finished overlay rather than silently restarting the countdown, which
    /// is the whole point of the setting. Nothing ticks while it waits, so
    /// nothing can be counted twice.
    private func breakCountdownDidFinish(isLong: Bool) {
        defer { NotificationCenter.default.post(name: .breakCountdownFinished, object: nil) }
        guard settings.keepBreakUntilEnded else {
            endBreak(isLong: isLong)
            return
        }
        breakTimer?.invalidate()
        recordBreakCompletion(isLong: isLong, wasSkipped: false)
        breakCountdownFinishedAt = Date()
        isAwaitingBackToWork = true
        if let id = currentBreakID { publishLocal(.breakEnded(id: id, ending: .completed)) }
    }

    /// "Back to work" on a finished break: ends it and starts the work
    /// countdown now.
    func backToWork() {
        guard isAwaitingBackToWork, case .onBreak(let isLong) = state else { return }
        endBreak(isLong: isLong, wasSkipped: false, ending: .backToWork)
    }

    /// Ends the current break.
    ///
    /// - Parameter wasSkipped: true when this end was triggered by a mid-break
    ///   skip (`skipCurrentBreak()`) rather than the break running its full
    ///   duration (or the watchdog's dead-timer fallback). Skips — pre-break
    ///   via `skipBreak()` or mid-break via `skipCurrentBreak()` — should have
    ///   identical effects on the consecutive-skip streak, so a skip-driven end
    ///   must NOT clear `breaksSkippedCount` the way a genuinely completed
    ///   break does.
    ///
    /// On a finished break waiting for "Back to work" the completion was
    /// already recorded, so this only leaves the break.
    func endBreak(isLong: Bool, wasSkipped: Bool = false) {
        endBreak(isLong: isLong, wasSkipped: wasSkipped, ending: wasSkipped ? .skipped : .completed)
    }

    /// - Parameter ending: How the break ended, as reported to other Macs.
    private func endBreak(isLong: Bool, wasSkipped: Bool, ending: BreakEnding) {
        let endedID = currentBreakID
        breakTimer?.invalidate()

        if isAwaitingBackToWork {
            creditLingeringOnFinishedBreak()
        } else {
            recordBreakCompletion(isLong: isLong, wasSkipped: wasSkipped)
        }

        let trigger: AutomationAction.AutomationTrigger = isLong ? .longBreakEnd : .breakEnd
        automation.runAutomations(for: trigger)

        // Sync a Focus mode across devices (no-op unless enabled in Settings)
        focusBridge.breakDidEnd()

        // Reset wellness timers after break if enabled
        if settings.resetWellnessAfterBreak {
            WellnessManager.shared.resetTimers()
        }

        NotificationCenter.default.post(name: .dismissBreakOverlay, object: nil)
        if let endedID { publishLocal(.breakEnded(id: endedID, ending: ending)) }
        resetWorkTimer()
    }

    /// Lingering on a finished break is time away too: if the countdown plus
    /// the wait reaches a long break's length, it counts as one — the same
    /// rule `returnFromAway()` applies to idle and sleep, which can't fire
    /// while the overlay is up.
    private func creditLingeringOnFinishedBreak() {
        guard let finishedAt = breakCountdownFinishedAt,
              settings.timerMode == .interval, settings.longBreakEnabled else { return }
        let timeAway = TimeInterval(secondsIntoBreak) + Date().timeIntervalSince(finishedAt)
        if timeAway >= TimeInterval(settings.longBreakDuration) {
            breaksSinceLongBreak = 0
        }
    }

    /// Everything that makes a break count: the end sound, counters, the
    /// long-break cadence, pomodoro cycle, stats and movement verification.
    /// Runs exactly once per break — from `endBreak` or, when the overlay is
    /// kept up, from `breakCountdownDidFinish`.
    private func recordBreakCompletion(isLong: Bool, wasSkipped: Bool) {
        // Per-break-type sounds
        if settings.soundSettingsMigrated {
            let shouldPlay = isLong ? settings.playSoundLongBreakEnd : settings.playSoundShortBreakEnd
            if shouldPlay {
                let soundName = isLong ? settings.selectedSoundLongBreakEnd : settings.selectedSoundShortBreakEnd
                sound.playSound(named: soundName)
            }
        } else if settings.playSoundOnBreakEnd {
            sound.playBreakSound()
        }

        // A skip isn't a break taken: `shortBreakCount` is "Breaks taken" and is
        // restored from the completed count at launch. The long-break cadence
        // below still advances either way.
        if !wasSkipped {
            shortBreakCount += 1
        }
        secondsSinceLastBreak = 0
        if isLong || currentBreakIsDowngraded {
            breaksSinceLongBreak = 0
        } else {
            breaksSinceLongBreak += 1
        }
        currentBreakIsDowngraded = false

        // Pomodoro cycle tracking
        if settings.timerMode == .pomodoro {
            pomodoroCycle += 1
            stats.recordFocusCycleCompleted()
        }

        // Stats — skipCurrentBreak() already recorded the skip; recording a
        // completion too would count one break twice and skew the
        // completed / (completed + skipped) rate.
        if !wasSkipped {
            stats.recordBreakCompleted(isLong: isLong)
        }
        recordMovementVerificationIfNeeded(wasSkipped: wasSkipped)
        isMovementBreak = false

        // Reset consecutive skip counter on a genuinely completed break — but
        // not when this end was itself a skip (see `endBreak`'s `wasSkipped` doc).
        if !wasSkipped {
            breaksSkippedCount = 0
        }
    }

    // MARK: - User Actions

    func skipBreak() {
        // Mid-break skips must go through skipCurrentBreak so the break timer is stopped
        if case .onBreak = state {
            skipCurrentBreak()
            return
        }
        if settings.skipDifficulty == .hardcore { return }
        reminderDismissTimer?.invalidate()
        breaksSkippedCount += 1
        stats.recordBreakSkipped()
        NotificationCenter.default.post(name: .dismissBreakReminder, object: nil)
        NotificationCenter.default.post(name: .dismissBreakOverlay, object: nil)
        resetWorkTimer()
    }

    func skipCurrentBreak() {
        guard case .onBreak(let isLong) = state else { return }
        // A finished break isn't skipped, and even hardcore lets you leave it.
        if isAwaitingBackToWork {
            backToWork()
            return
        }
        // Every skip path honors the difficulty, not just the overlay's button:
        // Double-Escape calls this directly, and Balanced holds skips for a
        // break's first 3 seconds.
        guard canSkip else { return }
        breaksSkippedCount += 1
        stats.recordBreakSkipped()
        endBreak(isLong: isLong, wasSkipped: true)
    }

    func endBreakEarly() {
        guard case .onBreak(let isLong) = state else { return }
        guard settings.allowEarlyEnd else { return }
        let progress = Double(secondsIntoBreak) / Double(currentBreakDuration)
        guard progress >= settings.earlyEndThreshold else { return }
        endBreak(isLong: isLong, wasSkipped: false, ending: .endedEarly)
    }

    /// Pushes the upcoming break back. Only an upcoming break can be postponed:
    /// the global ⌘⇧1/⌘⇧5 shortcuts reach here in any state, and mid-break this
    /// used to flip to `.working` while the break timer kept running (its
    /// completion then wiped the postponed countdown), or silently end a pause.
    /// A running break is extended with `snoozeBreak(extraSeconds:)` instead.
    /// The daily limit is enforced here too, not just by disabled buttons.
    func postponeBreak(seconds: Int) {
        guard state == .working || state == .reminding, canPostpone else { return }
        workTimer?.invalidate()
        NotificationCenter.default.post(name: .dismissBreakReminder, object: nil)
        postponeCountToday += 1
        stats.recordBreakPostponed()
        countdownPostponedByUser = true
        calendarEarlyStart = nil
        secondsUntilBreak = seconds
        rearmReminderIfBeyondLeadTime(for: seconds)
        state = .working
        startWorkTimer()
    }

    func startBreakNow() {
        if case .onBreak = state { return }
        workTimer?.invalidate()
        reminderDismissTimer?.invalidate()
        NotificationCenter.default.post(name: .dismissBreakReminder, object: nil)
        startNextAutomaticBreak()
    }

    // MARK: - Long breaks on the user's terms

    /// Whether the cadence says the next automatic break is a long one,
    /// before any "Make it quick" choice.
    var isLongBreakDue: Bool {
        if settings.timerMode == .pomodoro {
            return (pomodoroCycle + 1) % settings.pomodoroLongBreakAfter == 0
        }
        return settings.longBreakEnabled && breaksSinceLongBreak >= settings.longBreakInterval
    }

    /// Whether the next automatic break will actually run long.
    var nextBreakIsLong: Bool {
        isLongBreakDue && !nextBreakDowngraded
    }

    /// Hardcore means no way out of a break, including shortening one.
    var canMakeBreaksQuick: Bool {
        settings.skipDifficulty != .hardcore
    }

    var shortBreakSecondsForCurrentMode: Int {
        settings.timerMode == .pomodoro ? settings.pomodoroShortBreakSeconds : settings.shortBreakDuration
    }

    var longBreakSecondsForCurrentMode: Int {
        settings.timerMode == .pomodoro ? settings.pomodoroLongBreakSeconds : settings.longBreakDuration
    }

    /// "Make it quick" on the heads-up: the upcoming long break runs as a
    /// short one. It isn't re-offered at the next break — the cadence starts
    /// over as if it had been taken.
    func makeNextBreakQuick() {
        guard canMakeBreaksQuick, isLongBreakDue else { return }
        guard state == .working || state == .reminding else { return }
        nextBreakDowngraded = true
    }

    /// Whether the running break is a long one that can still be shortened.
    var canMakeCurrentBreakQuick: Bool {
        guard canMakeBreaksQuick, !isAwaitingBackToWork,
              case .onBreak(isLong: true) = state else { return false }
        return currentBreakDuration > shortBreakSecondsForCurrentMode
    }

    /// "Make it quick" during a long break: trims it to a short break's
    /// length. It stays a long break otherwise, so long-break-end sounds and
    /// automations still pair with the long-break-start ones that already ran.
    func makeCurrentBreakQuick() {
        guard canMakeCurrentBreakQuick, case .onBreak(let isLong) = state else { return }
        isMovementBreak = false
        currentBreakDuration = shortBreakSecondsForCurrentMode
        if let id = currentBreakID {
            publishLocal(.breakShortened(id: id, remaining: max(0, currentBreakDuration - secondsIntoBreak)))
        }
        if secondsIntoBreak >= currentBreakDuration {
            breakCountdownDidFinish(isLong: isLong)
        }
    }

    func startLongBreakNow() {
        if case .onBreak = state { return }
        workTimer?.invalidate()
        reminderDismissTimer?.invalidate()
        NotificationCenter.default.post(name: .dismissBreakReminder, object: nil)
        currentMessage = randomMessage(isLong: true)
        startBreak(isLong: true)
    }

    /// Whether a manual pause (⌘⇧P, the menus, the Pause intents) is allowed
    /// now. Pausing mid-break takes the break down untaken, so it's a skip and
    /// honors the skip difficulty: no pausing out of a Hardcore break, or out
    /// of a Balanced one in its first 3 seconds. A finished break waiting for
    /// Back to work can always be paused.
    var canPauseNow: Bool {
        if case .onBreak = state { return canSkip }
        return true
    }

    func pauseByUser() {
        guard canPauseNow else { return }
        // A manual pause cancels any scheduled auto-resume from pauseTemporarily
        pauseResumeTimer?.invalidate()
        pauseResumeTimer = nil
        workTimer?.invalidate()
        breakTimer?.invalidate()
        if isAwaitingBackToWork {
            // The finished break was taken: leave what Back to work would — a
            // fresh countdown, and long-break credit for the time lingered.
            // Otherwise the zero left from when it came due resumes into a
            // cooldown-length countdown.
            creditLingeringOnFinishedBreak()
            secondsUntilBreak = fullWorkIntervalSeconds
            nextBreakDowngraded = false
            countdownPostponedByUser = false
        }
        if case .onBreak(let isLong) = state {
            abandonBreakForPause(isLong: isLong)
        }
        state = .paused
        NotificationCenter.default.post(name: .dismissBreakOverlay, object: nil)
        NotificationCenter.default.post(name: .dismissBreakReminder, object: nil)
    }

    /// Pausing mid-break (⌘⇧P, the Pause intents) takes the overlay down
    /// without ending the break, so undo what `startBreak` switched on: send
    /// the break-end automations and Focus signal to pair with the start ones
    /// that already ran. Otherwise the break Focus stays on across every
    /// synced device until some later break ends. No end sound — this isn't
    /// "break over, back to work".
    ///
    /// A break paused before its countdown ended wasn't taken, so it's logged
    /// as skipped: every logged break start then has exactly one outcome (the
    /// activity chart otherwise shows "on break" until a later break ends).
    /// Stats only — the skip streak, cadence and Breaks taken are left alone.
    /// A finished break waiting for Back to work already logged its completion.
    private func abandonBreakForPause(isLong: Bool) {
        if let id = currentBreakID { publishLocal(.breakEnded(id: id, ending: .paused)) }
        if !isAwaitingBackToWork {
            stats.recordBreakSkipped()
        }
        automation.runAutomations(for: isLong ? .longBreakEnd : .breakEnd)
        focusBridge.breakDidEnd()
        isMovementBreak = false
        currentBreakIsDowngraded = false
    }

    func pauseTemporarily(seconds: Int) {
        guard canPauseNow else { return }
        pauseByUser()
        guard !Self.disableAutomaticTimersForTesting else { return }
        let timer = Timer(timeInterval: TimeInterval(seconds), repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.resumeByUser()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pauseResumeTimer = timer
    }

    /// Resumes from a manual pause with the time that was remaining when
    /// paused, floored at `smartPauseCooldown` and capped at a fresh interval
    /// (`countdownAfterPause()`) — exactly the same "restore, don't restart"
    /// behavior as `resumeFromSmartPause()`. `secondsUntilBreak`
    /// is left untouched by `pauseByUser()`, so it still holds the countdown
    /// from the moment the user paused.
    ///
    /// Unlike `resumeFromSmartPause()`, a manual pause can be entered from
    /// `.outsideSchedule` (smart pause can't — it only triggers from
    /// `.working`/`.reminding`), so this still posts `.enteredWorkingState`
    /// even though it isn't starting a fresh interval: `WindDownManager`
    /// listens for that notification to stop an in-progress wind-down cycle,
    /// and pausing/resuming through an off-hours wind-down must still turn it
    /// off once we're back to working.
    func resumeByUser() {
        guard state == .paused else { return }
        pauseResumeTimer?.invalidate()
        pauseResumeTimer = nil
        secondsUntilBreak = countdownAfterPause()
        calendarEarlyStart = nil
        calendarEarliestEarlyStart = calendar.now().addingTimeInterval(TimeInterval(settings.smartPauseCooldown))
        rearmReminderIfBeyondLeadTime(for: secondsUntilBreak)
        state = .working
        NotificationCenter.default.post(name: .enteredWorkingState, object: nil)
        startWorkTimer()
    }

    func snoozeBreak(extraSeconds: Int) {
        guard case .onBreak = state, !isAwaitingBackToWork else { return }
        currentBreakDuration += extraSeconds
        postponeCountToday += 1
        stats.recordBreakPostponed()
        if let id = currentBreakID {
            publishLocal(.breakExtended(id: id, remaining: currentBreakDuration - secondsIntoBreak))
        }
    }

    var canPostpone: Bool {
        let max = settings.maxPostponesPerDay
        if max == 0 { return true } // unlimited
        return postponeCountToday < max
    }

    var formattedTimeSinceLastBreak: String {
        let mins = secondsSinceLastBreak / 60
        if mins < 1 { return String(localized: "Just started", comment: "Time since the last break, under a minute") }
        return String(localized: "\(mins)m without a break", comment: "Minutes since the last break, abbreviated")
    }

    // MARK: - Smart Pause

    private func startSmartPauseMonitoring() {
        smartPauseMonitorTimer?.invalidate()
        smartPauseMonitorTimer = repeatingTimer(every: 5.0) { [weak self] in self?.checkSmartPause() }

        // Detectors that can tell the moment something changes (the
        // microphone turning on) check right away instead of waiting.
        NotificationCenter.default.addObserver(forName: .smartPauseConditionsChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard !Self.disableAutomaticTimersForTesting else { return }
                self?.checkSmartPause()
            }
        }
    }

    private var canSmartPause: Bool {
        !isPausedByUser && (state == .working || state == .reminding || isSmartPaused)
    }

    private func checkSmartPause() {
        guard canSmartPause else { return }
        applySmartPause(activityReason: smartPause.currentPauseReason())
    }

    /// Pauses for detected activity or a calendar event, or resumes once
    /// neither applies.
    private func applySmartPause(activityReason: String?) {
        guard canSmartPause else { return }

        if let reason = activityReason ?? calendarPauseReason() {
            enterSmartPause(reason: reason)
        } else if isSmartPaused {
            resumeFromSmartPause()
        }
    }

    /// The "activity detected" half of `checkSmartPause()`, split out so tests
    /// can drive it without depending on the real system checks in
    /// `SmartPauseManager` (meeting/video/recording detection).
    func enterSmartPause(reason: String) {
        if !isSmartPaused {
            workTimer?.invalidate()
            NotificationCenter.default.post(name: .dismissBreakReminder, object: nil)
            wasSmartPaused = true
        }
        state = .smartPaused(reason: reason)
    }

    /// The "activity ended" half of `checkSmartPause()` — resume with the time
    /// that was remaining, but leave at least the cooldown so a break doesn't
    /// fire right after a meeting. Split out so tests can drive it directly.
    func resumeFromSmartPause() {
        guard isSmartPaused else { return }
        wasSmartPaused = false
        secondsUntilBreak = countdownAfterPause()
        calendarEarlyStart = nil
        calendarEarliestEarlyStart = calendar.now().addingTimeInterval(TimeInterval(settings.smartPauseCooldown))
        rearmReminderIfBeyondLeadTime(for: secondsUntilBreak)
        state = .working
        startWorkTimer()
    }

    private var isSmartPaused: Bool {
        if case .smartPaused = state { return true }
        return false
    }

    // MARK: - Calendar-Aware Breaks

    /// The calendar half of smart pause. Returns a reason while a busy event
    /// is in progress, or while a break that couldn't finish before the next
    /// event is held until that event ends. While working, it also brings a
    /// break forward so it finishes before an event rather than starting
    /// right before it.
    private func calendarPauseReason() -> String? {
        guard settings.calendarPauseEnabled else {
            calendarHoldUntil = nil
            calendarEarlyStart = nil
            return nil
        }

        let now = calendar.now()
        let events = calendar.busyEvents()
        let breakDuration = nextBreakIsLong ? longBreakSecondsForCurrentMode : shortBreakSecondsForCurrentMode
        let decision = CalendarBreakPlanner.decide(
            events: events,
            now: now,
            secondsUntilBreak: secondsUntilBreak,
            breakDuration: breakDuration,
            leadSeconds: settings.calendarLeadMinutes * 60,
            notBefore: calendarEarliestEarlyStart,
            allowEarlyStart: !countdownPostponedByUser
        )

        if case .inEvent = decision { return String(localized: "Calendar Event", comment: "Why breaks are paused; shown in the menu bar") }
        if let until = calendarHoldUntil {
            if now < until { return String(localized: "Upcoming Event", comment: "Why breaks are paused; shown in the menu bar") }
            calendarHoldUntil = nil
        }

        // A break already brought forward to fit before an event starts once
        // its countdown runs out, even a fraction of a second after the
        // planned start, when re-planning from scratch would find it no
        // longer fits. But if "Delay while typing" held it long enough that
        // it would now run into the event, it waits until after the event
        // instead of covering the screen as the event begins.
        if calendarEarlyStart != nil && secondsUntilBreak <= 0 {
            let late = CalendarBreakPlanner.decideLateEarlyStart(events: events, now: now, breakDuration: breakDuration)
            guard case .holdUntil(let end) = late else { return nil }
            calendarEarlyStart = nil
            calendarHoldUntil = end
            return String(localized: "Upcoming Event", comment: "Why breaks are paused; shown in the menu bar")
        }

        switch decision {
        case .proceed, .inEvent:
            return nil
        case .holdUntil(let end):
            calendarHoldUntil = end
            return String(localized: "Upcoming Event", comment: "Why breaks are paused; shown in the menu bar")
        case .startEarly(let start):
            if state == .working || state == .reminding {
                let seconds = max(0, Int(start.timeIntervalSince(now).rounded(.up)))
                secondsUntilBreak = min(secondsUntilBreak, seconds)
                calendarEarlyStart = start
            }
            return nil
        }
    }

    // MARK: - Idle Detection

    private func startIdleMonitoring() {
        idleMonitorTimer?.invalidate()
        idleMonitorTimer = repeatingTimer(every: 5.0) { [weak self] in self?.checkIdle() }
    }

    private func checkIdle() {
        guard settings.idleDetectionEnabled else { return }
        guard state == .working || state == .reminding || state == .idle else { return }

        let idleTime = idleDetector.systemIdleTime
        if idleTime >= TimeInterval(settings.idleThresholdSeconds) {
            if state != .idle {
                previousIdleDuration = 0
                workTimer?.invalidate()
                state = .idle
                awayStartedAt = Date().addingTimeInterval(-idleTime)
                stats.recordIdleStarted()
            }
            previousIdleDuration = idleTime
        } else if state == .idle {
            // Returned from idle — silently reset timer
            returnFromAway()
        }
    }

    /// Back from idle or sleep. Time away at least as long as a long break
    /// counts as one, so coming back from lunch doesn't leave a long break
    /// owed a couple of breaks later.
    private func returnFromAway() {
        stats.recordIdleEnded()
        if let start = awayStartedAt,
           settings.timerMode == .interval, settings.longBreakEnabled,
           Date().timeIntervalSince(start) >= TimeInterval(settings.longBreakDuration) {
            breaksSinceLongBreak = 0
        }
        awayStartedAt = nil
        resetWorkTimer()
    }

    // MARK: - System Sleep/Lock Detection

    private func startSystemSleepMonitoring() {
        let workspace = NSWorkspace.shared.notificationCenter

        // Screen off / lid close
        workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSystemSleep() }
        }

        // System going to sleep
        workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSystemSleep() }
        }

        // Screen lock
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleSystemSleep() }
        }

        // Wake / screen on
        workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWake() }
        }

        workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWake() }
        }

        // Screen unlock
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWake() }
        }
    }

    private func handleSystemSleep() {
        guard settings.idleDetectionEnabled else { return }
        guard state == .working || state == .reminding else { return }

        workTimer?.invalidate()
        reminderDismissTimer?.invalidate()
        NotificationCenter.default.post(name: .dismissBreakReminder, object: nil)
        previousIdleDuration = 0
        state = .idle
        awayStartedAt = Date()
        stats.recordIdleStarted()
    }

    private func handleSystemWake() {
        guard settings.idleDetectionEnabled else { return }
        guard state == .idle else { return }

        returnFromAway()
    }

    // MARK: - Scheduled Breaks

    /// Starts a scheduled break due this minute. Returns whether one started.
    @discardableResult
    private func checkScheduledBreaks() -> Bool {
        let scheduled = settings.scheduledBreaks.filter { $0.enabled }
        guard !scheduled.isEmpty else { return false }

        let now = Calendar.current.dateComponents([.weekday, .hour, .minute], from: Date())
        guard let weekday = now.weekday, let hour = now.hour, let minute = now.minute else { return false }

        let currentMinute = hour * 60 + minute

        // Only check once per minute
        guard currentMinute != lastScheduledBreakCheckMinute else { return false }
        lastScheduledBreakCheckMinute = currentMinute

        // Reset triggered set at midnight
        if currentMinute == 0 {
            lastTriggeredScheduledBreaks.removeAll()
        }

        for sb in scheduled {
            let breakMinute = sb.hour * 60 + sb.minute
            guard breakMinute == currentMinute else { continue }
            guard sb.activeDays.contains(weekday) else { continue }
            guard !lastTriggeredScheduledBreaks.contains(sb.id) else { continue }

            lastTriggeredScheduledBreaks.insert(sb.id)
            // Route through the normal break path so sounds, stats, automations,
            // and lock-on-break all apply to scheduled breaks too
            workTimer?.invalidate()
            reminderDismissTimer?.invalidate()
            NotificationCenter.default.post(name: .dismissBreakReminder, object: nil)

            let isLong = sb.durationSeconds >= 120
            currentMessage = sb.name.isEmpty ? randomMessage(isLong: isLong) : sb.name
            startBreak(isLong: isLong, durationOverride: sb.durationSeconds)
            return true
        }
        return false
    }

    // MARK: - Pomodoro

    var pomodoroLongBreakAfter: Int {
        settings.pomodoroLongBreakAfter
    }

    var formattedPomodoroCycle: String {
        let current = (pomodoroCycle % settings.pomodoroLongBreakAfter) + 1
        return String(localized: "Cycle \(current)/\(settings.pomodoroLongBreakAfter)", comment: "Pomodoro cycle progress, e.g. Cycle 2/4")
    }

    // MARK: - Schedule

    private func isWithinSchedule() -> Bool {
        let schedule = settings.officeHours
        guard schedule.enabled else { return true }

        let now = Calendar.current.dateComponents([.weekday, .hour, .minute], from: Date())
        guard let weekday = now.weekday, let hour = now.hour, let minute = now.minute else { return true }

        guard schedule.activeDays.contains(weekday) else { return false }

        let currentMinutes = hour * 60 + minute
        let startMinutes: Int
        let endMinutes: Int

        if schedule.usePerDaySchedule, let daySchedule = schedule.perDaySchedules[weekday] {
            startMinutes = daySchedule.startHour * 60 + daySchedule.startMinute
            endMinutes = daySchedule.endHour * 60 + daySchedule.endMinute
        } else {
            startMinutes = schedule.startHour * 60 + schedule.startMinute
            endMinutes = schedule.endHour * 60 + schedule.endMinute
        }

        // Handle past-midnight schedules (e.g. 22:00 - 02:00)
        if endMinutes <= startMinutes {
            return currentMinutes >= startMinutes || currentMinutes < endMinutes
        }

        return currentMinutes >= startMinutes && currentMinutes < endMinutes
    }

    private func scheduleNextScheduleCheck() {
        guard !Self.disableAutomaticTimersForTesting else { return }
        let timer = Timer(timeInterval: 60, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // If the user paused or started a manual break meanwhile, stop —
                // the normal state transitions take over from there.
                guard self.state == .outsideSchedule else { return }
                if self.isWithinSchedule() {
                    self.resetWorkTimer()
                } else {
                    self.scheduleNextScheduleCheck()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    // MARK: - Watchdog

    // Self-heal: if a state says a timer should be running but it died (e.g. a
    // missed transition or an exception path), restart it instead of staying
    // stuck until the app is relaunched.
    private func startWatchdog() {
        watchdogTimer = repeatingTimer(every: 30) { [weak self] in self?.watchdogCheck() }
    }

    private func watchdogCheck() {
        switch state {
        case .working, .reminding:
            if workTimer?.isValid != true && typingDelayRetries == 0 {
                startWorkTimer()
            }
        case .onBreak(let isLong):
            // A finished break waiting for "Back to work" has no timer on purpose.
            if breakTimer?.isValid != true && !isAwaitingBackToWork {
                endBreak(isLong: isLong)
            }
        case .paused, .smartPaused, .idle, .outsideSchedule:
            break
        }
    }

    // MARK: - Helpers

    /// Picks the message to show for the next break. When `isLong` and
    /// movement breaks are enabled, this draws from the user-editable movement
    /// prompt pool (`settings.movementMessages`) instead of the normal custom
    /// message list — short breaks (the default `isLong: false`) and long
    /// breaks with the feature off are untouched.
    private func randomMessage(isLong: Bool = false) -> String {
        if isLong && settings.movementBreaksEnabled {
            return settings.movementMessages.randomElement() ?? String(localized: "Stand up and move for a few minutes", comment: "Default movement break prompt")
        }
        let messages = settings.customMessages
        return messages.randomElement() ?? String(localized: "Look away and rest your eyes", comment: "Default break message")
    }

    /// How much idle time right at break end is tolerated as "just reaching
    /// back for the mouse/keyboard" rather than proof the user never left —
    /// see `recordMovementVerificationIfNeeded`.
    private static let movementVerificationGraceSeconds: TimeInterval = 15

    /// For a movement long break that just ended, records (via StatsManager)
    /// whether the user actually stepped away.
    ///
    /// Verification is input-idle only, matching the app's no-camera,
    /// on-device privacy stance: if `IdleDetector`'s idle time at break end is
    /// at least the break's total elapsed time minus a ~15s grace period,
    /// there was essentially no keyboard/mouse input for the whole break.
    ///
    /// `secondsIntoBreak` — not `currentBreakDuration` — is used as the
    /// elapsed time. `secondsIntoBreak` is a plain per-second counter that
    /// runs continuously from the moment the break starts; `snoozeBreak(extraSeconds:)`
    /// only raises the `currentBreakDuration` threshold `breakTimerTick`
    /// compares it against, it never resets or otherwise adjusts
    /// `secondsIntoBreak` itself. So whether or not the break was snoozed
    /// mid-way, by the time it ends `secondsIntoBreak` already equals the
    /// true wall-clock time spent on break.
    ///
    /// No-op for short breaks, breaks started while movement breaks are
    /// disabled, and skipped breaks (`wasSkipped`) — a skip isn't "ran to
    /// completion", so there's nothing honest to verify.
    private func recordMovementVerificationIfNeeded(wasSkipped: Bool) {
        guard isMovementBreak, !wasSkipped else { return }

        let elapsed = TimeInterval(secondsIntoBreak)
        let idleTime = idleDetector.systemIdleTime
        let moved = idleTime >= max(0, elapsed - Self.movementVerificationGraceSeconds)

        stats.recordMovementBreak(moved: moved)
        // TODO: garden credit for verified movement once garden merges
    }

    /// The single gate behind `settings.delayWhileTyping`: true if the user is
    /// actively typing, mid-drag, or dictating, in which case
    /// `startBreakSequence` defers rather than interrupting them.
    private func isActiveInputDelayNeeded() -> Bool {
        return isUserTyping() || isUserDragging() || isDictationActive()
    }

    private func isUserTyping() -> Bool {
        // Check if any key has been pressed recently (last 2 seconds)
        let idleTime = idleDetector.systemIdleTime
        return idleTime < 2
    }

    /// True while a mouse button is physically held down (i.e. a drag is in
    /// progress). `CGEventSource.buttonState` reads the hardware button state
    /// directly — unlike a `CGEventTap`, it needs no Accessibility permission
    /// or other entitlement, so this is safe to call unconditionally.
    private func isUserDragging() -> Bool {
        CGEventSource.buttonState(.combinedSessionState, button: .left)
            || CGEventSource.buttonState(.combinedSessionState, button: .right)
    }

    /// True while macOS Dictation is actively listening. Dictation's
    /// input-method helper, `DictationIM` (`/System/Library/Input
    /// Methods/DictationIM.app`), is registered with launchd as an on-demand
    /// mach service (see its LaunchAgent property list) rather than a
    /// resident daemon — it is absent from the process list at idle and only
    /// appears while a dictation session is actually active. That makes it a
    /// signal specific to Dictation, unlike raw microphone-in-use (already
    /// used for meeting detection in `SmartPauseManager`), which would
    /// otherwise be indistinguishable from a call.
    private func isDictationActive() -> Bool {
        runningProcessNames().contains("DictationIM")
    }

    /// Enumerates current process names via `sysctl(KERN_PROC_ALL)` — the
    /// same permissionless mechanism `ps`/`top` use to list every process on
    /// the system, requiring no entitlements or permission prompts.
    private func runningProcessNames() -> Set<String> {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }

        let count = size / MemoryLayout<kinfo_proc>.stride
        var procList = [kinfo_proc](repeating: kinfo_proc(), count: count)
        guard sysctl(&mib, u_int(mib.count), &procList, &size, nil, 0) == 0 else { return [] }

        let actualCount = size / MemoryLayout<kinfo_proc>.stride
        var names = Set<String>()
        names.reserveCapacity(actualCount)
        for i in 0..<actualCount {
            let comm = procList[i].kp_proc.p_comm
            let name = withUnsafeBytes(of: comm) { rawBuffer -> String in
                let ptr = rawBuffer.baseAddress!.assumingMemoryBound(to: CChar.self)
                return String(cString: ptr)
            }
            names.insert(name)
        }
        return names
    }

    private func lockScreen() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = ["displaysleepnow"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            // Intentional: lock screen is best-effort
        }
    }

    var breakProgress: Double {
        guard currentBreakDuration > 0 else { return 0 }
        return min(1, Double(secondsIntoBreak) / Double(currentBreakDuration))
    }

    var canSkip: Bool {
        // Leaving a finished break is always allowed — hardcore only insists
        // on finishing the countdown.
        if isAwaitingBackToWork { return true }
        switch settings.skipDifficulty {
        case .hardcore: return false
        case .balanced:
            if case .onBreak = state {
                return secondsIntoBreak >= 3
            }
            return true
        case .casual: return true
        }
    }

    var canEndEarly: Bool {
        guard settings.allowEarlyEnd else { return false }
        return breakProgress >= settings.earlyEndThreshold
    }

    var formattedTimeUntilBreak: String {
        let mins = secondsUntilBreak / 60
        let secs = secondsUntilBreak % 60
        return String(format: "%d:%02d", mins, secs)
    }

    var formattedBreakTimeRemaining: String {
        let remaining = max(0, currentBreakDuration - secondsIntoBreak)
        let mins = remaining / 60
        let secs = remaining % 60
        if mins > 0 {
            return String(format: "%d:%02d", mins, secs)
        }
        return String(localized: "\(secs)s", comment: "Seconds left in a break, abbreviated")
    }

    // MARK: - Breaks Mirrored from Other Macs

    private func publishLocal(_ event: BreakLocalEvent) {
        guard !isApplyingRemoteEvent else { return }
        onLocalEvent?(event)
    }

    var runningBreak: RunningBreak? {
        guard let id = currentBreakID, case .onBreak(let isLong) = state else { return nil }
        return RunningBreak(id: id, isLong: isLong, duration: currentBreakDuration,
                            remaining: max(0, currentBreakDuration - secondsIntoBreak),
                            message: currentMessage, isAwaitingBackToWork: isAwaitingBackToWork)
    }

    /// Applies a break transition from another Mac through the same paths
    /// this Mac's own transitions take, minus the checks that gate this
    /// Mac's controls (skip difficulty, the early-end threshold): the user
    /// already chose on the other Mac. Sounds, automations, stats and this
    /// Mac's "Keep the break up until I end it" all apply as usual. Never
    /// reported back through `onLocalEvent`.
    func applyRemote(_ event: RemoteBreakEvent) {
        isApplyingRemoteEvent = true
        defer { isApplyingRemoteEvent = false }

        switch event {
        case let .start(id, isLong, duration, remaining, message):
            guard state == .working || state == .reminding, duration > 0, remaining > 0 else { return }
            workTimer?.invalidate()
            reminderDismissTimer?.invalidate()
            NotificationCenter.default.post(name: .dismissBreakReminder, object: nil)
            currentMessage = message.isEmpty ? randomMessage(isLong: isLong) : message
            startBreak(isLong: isLong, durationOverride: duration, id: id,
                       alreadyElapsed: duration - min(remaining, duration))

        case let .adopt(id, duration, remaining):
            // Same overlay, same stats entry: only the ID and timing change.
            guard runningBreak != nil, !isAwaitingBackToWork, remaining > 0 else { return }
            currentBreakID = id
            currentBreakDuration = max(duration, remaining)
            secondsIntoBreak = currentBreakDuration - remaining

        case let .extend(id, remaining):
            retimeMirroredBreak(id: id, remaining: remaining)

        case let .shorten(id, remaining):
            guard currentBreakID == id, !isAwaitingBackToWork else { return }
            isMovementBreak = false
            retimeMirroredBreak(id: id, remaining: remaining)

        case let .end(id, ending):
            guard currentBreakID == id, case .onBreak(let isLong) = state else { return }
            endMirroredBreak(isLong: isLong, ending: ending)
        }
    }

    private func retimeMirroredBreak(id: UUID, remaining: Int) {
        guard currentBreakID == id, !isAwaitingBackToWork, case .onBreak(let isLong) = state else { return }
        currentBreakDuration = secondsIntoBreak + max(0, remaining)
        if remaining <= 0 {
            breakCountdownDidFinish(isLong: isLong)
        }
    }

    private func endMirroredBreak(isLong: Bool, ending: BreakEnding) {
        switch ending {
        case .completed:
            // The countdown is over everywhere; this Mac's own "Keep the
            // break up until I end it" decides whether the overlay waits.
            guard !isAwaitingBackToWork else { return }
            breakTimer?.invalidate()
            secondsIntoBreak = max(secondsIntoBreak, currentBreakDuration)
            breakCountdownDidFinish(isLong: isLong)
        case .skipped:
            if isAwaitingBackToWork {
                endBreak(isLong: isLong, wasSkipped: false, ending: ending)
            } else {
                breaksSkippedCount += 1
                stats.recordBreakSkipped()
                endBreak(isLong: isLong, wasSkipped: true, ending: ending)
            }
        case .endedEarly, .backToWork:
            endBreak(isLong: isLong, wasSkipped: false, ending: ending)
        case .paused:
            // Taken down without being taken, as a pause does here. Only the
            // break is mirrored: this Mac goes back to work, not to paused.
            breakTimer?.invalidate()
            abandonBreakForPause(isLong: isLong)
            NotificationCenter.default.post(name: .dismissBreakOverlay, object: nil)
            resetWorkTimer()
        }
    }

    // MARK: - Testing Support
    //
    // These hooks exist so glanceTests can drive the state machine
    // deterministically — never sleeping on real wall-clock timers and never
    // racing the shared instance's own background timers. They have no effect
    // on the shipped app: `disableAutomaticTimersForTesting` defaults to false
    // and every other helper here just re-exposes existing private logic.

    /// When true, none of BreakManager's periodic/delayed timers are actually
    /// scheduled on the run loop — callers must drive ticks manually via
    /// `tick()` / `breakTick()`. Only ever set by test code.
    static var disableAutomaticTimersForTesting = false

    /// Stops every timer owned by the shared instance and restores a clean
    /// `.working` state based on current settings, so each test starts from a
    /// known, deterministic baseline. Also flips
    /// `disableAutomaticTimersForTesting` on for the remainder of the process.
    func resetForTesting() {
        Self.disableAutomaticTimersForTesting = true

        workTimer?.invalidate()
        breakTimer?.invalidate()
        reminderDismissTimer?.invalidate()
        pauseResumeTimer?.invalidate()
        watchdogTimer?.invalidate()
        smartPauseMonitorTimer?.invalidate()
        idleMonitorTimer?.invalidate()

        typingDelayRetries = 0
        wasSmartPaused = false
        isMovementBreak = false
        breaksSkippedCount = 0
        postponeCountToday = 0
        pomodoroCycle = 0
        shortBreakCount = 0
        breaksSinceLongBreak = 0
        currentBreakIsDowngraded = false
        awayStartedAt = nil
        calendarEarliestEarlyStart = nil
        secondsSinceLastBreak = 0
        lastTriggeredScheduledBreaks.removeAll()
        lastScheduledBreakCheckMinute = -1
        onLocalEvent = nil

        resetWorkTimer()
    }

    /// Advances the work/reminder countdown by one simulated second — the same
    /// logic the real 1-second work timer calls in production.
    func tick() {
        workTimerTick()
    }

    /// Advances the break countdown by one simulated second, if currently on a
    /// break — the same logic the real 1-second break timer calls in
    /// production. No-op otherwise.
    func breakTick() {
        guard case .onBreak(let isLong) = state else { return }
        breakTimerTick(isLong: isLong)
    }

    /// Runs the retry a "Delay while typing" deferral schedules 3s later.
    func retryDeferredBreakForTesting() {
        startBreakSequence(isRetry: true)
    }

    /// The pending pre-break reminder auto-dismiss (created but never
    /// scheduled under tests).
    var reminderDismissTimerForTesting: Timer? { reminderDismissTimer }

    /// Runs one pass of the idle monitor — the same check the real 5-second
    /// idle timer makes. Pair with `IdleDetector.idleTimeOverrideForTesting`.
    func checkIdleForTesting() {
        checkIdle()
    }

    /// Runs one pass of the 30-second self-heal watchdog.
    func runWatchdogForTesting() {
        watchdogCheck()
    }

    /// Pretends the finished break has been waiting `seconds` longer than it
    /// has, for the lingering-counts-as-a-long-break rule.
    func backdateFinishedBreakForTesting(by seconds: TimeInterval) {
        breakCountdownFinishedAt = breakCountdownFinishedAt?.addingTimeInterval(-seconds)
    }

    /// Runs one pass of the smart-pause monitor with `activityReason`
    /// standing in for the real system detectors, so only the calendar
    /// logic (fed by `CalendarManager`'s testing overrides) is live.
    func checkSmartPauseForTesting(activityReason: String? = nil) {
        applySmartPause(activityReason: activityReason)
    }
}

extension BreakManager: BreakControlling {
    var longBreakSeconds: Int { longBreakSecondsForCurrentMode }
}

// MARK: - Notification Names

extension Notification.Name {
    static let showBreakReminder = Notification.Name("showBreakReminder")
    static let dismissBreakReminder = Notification.Name("dismissBreakReminder")
    static let showBreakOverlay = Notification.Name("showBreakOverlay")
    static let dismissBreakOverlay = Notification.Name("dismissBreakOverlay")
    /// The break's countdown ran out — the break either ended or, with "Keep
    /// the break up until I end it", waits for "Back to work"
    /// (`BreakManager.isAwaitingBackToWork`).
    static let breakCountdownFinished = Notification.Name("breakCountdownFinished")
    static let showPostureReminder = Notification.Name("showPostureReminder")
    static let showBlinkReminder = Notification.Name("showBlinkReminder")
    static let dismissPopover = Notification.Name("dismissPopover")
    /// A smart-pause detector saw a change worth checking right away.
    static let smartPauseConditionsChanged = Notification.Name("smartPauseConditionsChanged")
}
