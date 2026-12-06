import XCTest
@testable import glance

/// State-machine tests for `BreakManager`.
///
/// These run *hosted* inside the real com.glance.app process (TEST_HOST), so
/// `BreakManager.shared` / `AppSettings.shared` / `StatsManager.shared` are the
/// exact same singletons — and the exact same UserDefaults domain — the
/// developer's installed app uses. Two things make that safe here:
///
/// 1. Every test drives the state machine by calling `tick()` / `breakTick()`
///    (and a couple of other small testing hooks on `BreakManager`) instead of
///    waiting on real timers. `resetForTesting()` also permanently disables
///    BreakManager's own background timers for the process, so there's no
///    race between "the real 1-second timer" and "the test calling tick()
///    manually".
/// 2. `setUp`/`tearDown` snapshot and restore every UserDefaults key a test
///    touches (`UserDefaultsSandbox`), and `StatsManager`'s on-disk
///    persistence is redirected to a scratch directory for the process — so
///    nothing here can leave the developer's real settings or stats history
///    changed after the run.
@MainActor
final class BreakManagerTests: XCTestCase {

    /// Every UserDefaults(.standard) key any test in this file reads or
    /// writes via `AppSettings`.
    private static let settingsKeys: [String] = [
        "shortBreakInterval", "shortBreakDuration",
        "longBreakEnabled", "longBreakInterval", "longBreakDuration", "movementBreaksEnabled",
        "timerModeRaw", "pomodoroWorkMinutes", "pomodoroShortBreakSeconds",
        "pomodoroLongBreakSeconds", "pomodoroLongBreakAfter",
        "skipDifficulty", "maxPostponesPerDay",
        "delayWhileTyping", "lockOnBreak", "keepBreakUntilEnded",
        "allowEarlyEnd", "earlyEndThreshold",
        "showPreBreakReminder", "preBreakReminderSeconds",
        "smartPauseCooldown",
        "playSoundOnBreakStart", "playSoundOnBreakEnd",
        "playSoundShortBreakStart", "playSoundShortBreakEnd",
        "playSoundLongBreakStart", "playSoundLongBreakEnd",
        "officeHours", "scheduledBreaks", "automations",
        "hasCompletedOnboarding", "customMessages", "movementMessages",
        "idleDetectionEnabled", "idleThresholdSeconds", "reminderVisibleDuration",
        "focusSyncEnabled", "focusSyncStartShortcut", "focusSyncEndShortcut",
        "resetWellnessAfterBreak", "blinkReminderEnabled", "blinkReminderInterval",
        "postureReminderEnabled", "postureReminderInterval", "customReminders",
        "calendarPauseEnabled", "calendarLeadMinutes", "calendarExcludedIDs",
    ]

    /// Redirects StatsManager's on-disk persistence to a per-run scratch
    /// directory exactly once for the whole test process. BreakManager
    /// records a stats event as a side effect of nearly every transition
    /// tested here (break started/completed/skipped/postponed, focus cycle
    /// completed, ...) and StatsManager saves to disk on a real 5s timer, so
    /// without this a slow test run risks overwriting the developer's real
    /// today's-stats JSON file (same com.glance.app Application Support
    /// directory as the installed app).
    private static let redirectStatsToScratch: Void = {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("glanceTests-stats-\(UUID().uuidString)", isDirectory: true)
        StatsManager.statsDirectoryOverrideForTesting = scratch
    }()

    private var sandbox: UserDefaultsSandbox!
    private var settings: AppSettings!
    private var bm: BreakManager!

    override func setUp() {
        super.setUp()
        _ = Self.redirectStatsToScratch

        settings = AppSettings.shared
        sandbox = UserDefaultsSandbox()
        sandbox.track(Self.settingsKeys)

        // Baseline: neutralize everything that would otherwise reach out to
        // the real system (lock the screen, play audible sounds, run the
        // developer's real AppleScript/shell automations, gate ticks behind
        // real office hours / scheduled breaks) or depend on live keyboard
        // activity / wall-clock timing. Individual tests override specific
        // values on top of this as needed.
        settings.longBreakEnabled = false
        settings.movementBreaksEnabled = false
        settings.timerModeRaw = TimerMode.interval.rawValue
        settings.skipDifficultyRaw = SkipDifficulty.casual.rawValue
        settings.maxPostponesPerDay = 0
        settings.delayWhileTyping = false
        settings.lockOnBreak = false
        settings.keepBreakUntilEnded = false
        settings.showPreBreakReminder = false
        settings.playSoundOnBreakStart = false
        settings.playSoundOnBreakEnd = false
        settings.playSoundShortBreakStart = false
        settings.playSoundShortBreakEnd = false
        settings.playSoundLongBreakStart = false
        settings.playSoundLongBreakEnd = false
        settings.automations = []
        // Never run the developer's real Focus shortcuts from a test.
        settings.focusSyncEnabled = false
        settings.scheduledBreaks = []
        settings.officeHours = OfficeHoursSchedule() // enabled = false
        settings.calendarPauseEnabled = false
        settings.hasCompletedOnboarding = true
        // Fixed, known custom message list — movement-break tests assert
        // messages come from (or don't come from) this exact set, so it must
        // not depend on whatever the developer has configured for real.
        settings.customMessages = [
            "Look at something 20 feet away",
            "Blink and breathe deeply",
            "Stretch your shoulders",
            "Rest your eyes, you deserve it",
        ]
        // Same reasoning for the (user-editable) movement prompt pool.
        settings.movementMessages = AppSettings.defaultMovementMessages

        bm = BreakManager.shared
        bm.resetForTesting()
    }

    override func tearDown() {
        bm.resetForTesting()
        sandbox.restoreAll()
        IdleDetector.idleTimeOverrideForTesting = nil
        FocusBridgeManager.runShortcutOverrideForTesting = nil
        CalendarManager.shared.sourceOverrideForTesting = nil
        CalendarManager.shared.nowOverrideForTesting = nil
        bm = nil
        settings = nil
        sandbox = nil
        super.tearDown()
    }

    // MARK: - working -> reminding -> onBreak

    func testWorkingToRemindingToOnBreakTransition() {
        settings.shortBreakInterval = 1 // 60s
        settings.showPreBreakReminder = true
        settings.preBreakReminderSeconds = 5
        bm.resetForTesting()

        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, 60)

        for _ in 0..<55 { bm.tick() }
        XCTAssertEqual(bm.state, .reminding, "the pre-break reminder should show once the countdown reaches preBreakReminderSeconds")
        XCTAssertEqual(bm.secondsUntilBreak, 5)

        for _ in 0..<5 { bm.tick() }
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "the countdown reaching zero should start the break")
        XCTAssertEqual(bm.secondsUntilBreak, 0)
    }

    // MARK: - break countdown completing -> working with a fresh interval

    func testBreakCompletingReturnsToWorkingWithFreshInterval() {
        settings.shortBreakInterval = 3 // 180s
        settings.shortBreakDuration = 3 // seconds
        bm.resetForTesting()

        bm.startBreak(isLong: false)
        XCTAssertEqual(bm.state, .onBreak(isLong: false))
        let startingShortBreakCount = bm.shortBreakCount

        bm.breakTick()
        bm.breakTick()
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "shouldn't end before the duration elapses")

        bm.breakTick() // 3rd second reaches shortBreakDuration
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, settings.shortBreakInterval * 60, "should start a brand-new full interval, not resume a leftover countdown")
        XCTAssertEqual(bm.shortBreakCount, startingShortBreakCount + 1)
    }

    // MARK: - skip honors its limits

    func testSkipBreakHonorsHardcoreDifficulty() {
        settings.shortBreakInterval = 5
        bm.resetForTesting()
        bm.tick()
        let before = bm.secondsUntilBreak

        settings.skipDifficultyRaw = SkipDifficulty.hardcore.rawValue
        bm.skipBreak()
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, before, "hardcore skip difficulty must block skipping entirely")
        XCTAssertEqual(bm.breaksSkippedCount, 0)

        settings.skipDifficultyRaw = SkipDifficulty.casual.rawValue
        bm.skipBreak()
        XCTAssertEqual(bm.breaksSkippedCount, 1)
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, settings.shortBreakInterval * 60, "a successful skip resets to a fresh interval")
    }

    func testSkipCurrentBreakHonorsHardcoreDifficulty() {
        settings.shortBreakInterval = 5
        settings.shortBreakDuration = 20
        bm.resetForTesting()

        settings.skipDifficultyRaw = SkipDifficulty.hardcore.rawValue
        bm.startBreak(isLong: false)
        let shortBreakCountBefore = bm.shortBreakCount
        bm.skipBreak() // mid-break skip routes through skipCurrentBreak
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "hardcore should block mid-break skipping too")
        XCTAssertEqual(bm.shortBreakCount, shortBreakCountBefore, "a blocked skip must not end the break")
        XCTAssertEqual(bm.breaksSkippedCount, 0, "a blocked skip must not count either")

        settings.skipDifficultyRaw = SkipDifficulty.casual.rawValue
        bm.skipBreak()
        XCTAssertEqual(bm.state, .working, "a successful mid-break skip ends the break and returns to working")
        XCTAssertEqual(bm.shortBreakCount, shortBreakCountBefore, "a skipped break isn't a break taken")
        XCTAssertEqual(bm.breaksSinceLongBreak, 1, "the skipped break still advances the long-break cadence")
        // Fixed semantics (was previously dead code): endBreak() no longer
        // unconditionally zeroes breaksSkippedCount out from under a mid-break
        // skip — skipCurrentBreak()'s increment now actually sticks, the same
        // as a before-break skipBreak() increment does.
        XCTAssertEqual(bm.breaksSkippedCount, 1, "a mid-break skip must increment the consecutive-skip streak, not have it immediately reset to 0")
    }

    // MARK: - breaksSkippedCount: pre-break and mid-break skips share semantics

    /// `breaksSkippedCount` is a "consecutive skips in a row" streak (surfaced
    /// in BreakReminderView / BreakOverlayView as "You've skipped N breaks in a
    /// row"). Both skip entry points — `skipBreak()` before a break starts and
    /// `skipCurrentBreak()` mid-break — must contribute to that same streak,
    /// and only an actually-completed break should clear it.
    func testMidBreakSkipAndPreBreakSkipShareConsecutiveSkipStreak() {
        settings.shortBreakInterval = 5
        settings.shortBreakDuration = 20
        bm.resetForTesting()

        bm.skipBreak() // pre-break skip
        XCTAssertEqual(bm.breaksSkippedCount, 1)

        bm.startBreak(isLong: false)
        bm.skipCurrentBreak() // mid-break skip
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.breaksSkippedCount, 2, "consecutive skips across both skip paths should accumulate")

        bm.startBreak(isLong: false)
        for _ in 0..<20 { bm.breakTick() } // let this one run to completion
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.breaksSkippedCount, 0, "a break that actually completes (not skipped) should reset the streak")
    }

    /// The day's stats count a mid-break skip once, as a skip. It used to be
    /// recorded as both skipped and completed (and bump "Breaks taken"), so
    /// one skipped break read as a 50% completion rate.
    func testMidBreakSkipIsRecordedAsSkippedNotCompleted() {
        settings.shortBreakDuration = 20
        bm.resetForTesting()
        let today = { StatsManager.shared.todayStats }
        let completedBefore = today().breaksCompleted
        let skippedBefore = today().breaksSkipped

        bm.startBreak(isLong: false)
        bm.breakTick()
        bm.skipCurrentBreak()

        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(today().breaksSkipped, skippedBefore + 1)
        XCTAssertEqual(today().breaksCompleted, completedBefore, "a skipped break must not also be recorded as completed")
        XCTAssertEqual(bm.shortBreakCount, 0, "Breaks taken must not count a skip")

        bm.startBreak(isLong: false)
        for _ in 0..<20 { bm.breakTick() }
        XCTAssertEqual(today().breaksCompleted, completedBefore + 1, "a break that runs its course is still recorded as completed")
        XCTAssertEqual(bm.shortBreakCount, 1)
    }

    // MARK: - postpone honors its limits

    func testPostponeHonorsMaxPerDayLimit() {
        settings.maxPostponesPerDay = 2
        bm.resetForTesting()

        XCTAssertTrue(bm.canPostpone)

        bm.postponeBreak(seconds: 30)
        XCTAssertEqual(bm.postponeCountToday, 1)
        XCTAssertEqual(bm.secondsUntilBreak, 30)
        XCTAssertEqual(bm.state, .working)
        XCTAssertTrue(bm.canPostpone)

        bm.postponeBreak(seconds: 30)
        XCTAssertEqual(bm.postponeCountToday, 2)
        XCTAssertFalse(bm.canPostpone, "should stop allowing postpones once the daily max is reached")

        // The global ⌘⇧1/⌘⇧5 shortcuts call postponeBreak directly, with no
        // disabled button in front of them — the limit must hold there too.
        bm.postponeBreak(seconds: 300)
        XCTAssertEqual(bm.postponeCountToday, 2, "a postpone past the daily max must be refused")
        XCTAssertEqual(bm.secondsUntilBreak, 30, "a refused postpone must not move the countdown")
    }

    /// ⌘⇧1/⌘⇧5 work in every state. Mid-break, postponing used to flip the
    /// state to `.working` while the break timer kept running; when that timer
    /// reached the break's length it "completed" the break and reset the
    /// countdown the postpone had just set. From a pause it silently resumed.
    func testPostponeOnlyAppliesToAnUpcomingBreak() {
        settings.shortBreakInterval = 10 // 600s
        settings.shortBreakDuration = 20
        bm.resetForTesting()

        bm.startBreakNow()
        for _ in 0..<5 { bm.breakTick() }
        bm.postponeBreak(seconds: 300)
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "a running break can't be postponed (snooze extends it instead)")
        XCTAssertEqual(bm.postponeCountToday, 0, "a refused postpone must not count against the daily limit")

        for _ in 0..<15 { bm.breakTick() }
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, 600)

        bm.pauseByUser()
        bm.postponeBreak(seconds: 60)
        XCTAssertEqual(bm.state, .paused, "postponing must not silently end a pause")
        XCTAssertEqual(bm.postponeCountToday, 0)
    }

    func testPostponeIsUnlimitedWhenMaxIsZero() {
        settings.maxPostponesPerDay = 0
        bm.resetForTesting()

        for _ in 0..<10 { bm.postponeBreak(seconds: 10) }

        XCTAssertEqual(bm.postponeCountToday, 10)
        XCTAssertTrue(bm.canPostpone, "0 means unlimited postpones regardless of how many were used")
    }

    // MARK: - pause / resume

    func testPauseFreezesCountdownAndResumeReturnsToWorking() {
        settings.shortBreakInterval = 10 // 600s
        settings.smartPauseCooldown = 120
        bm.resetForTesting()

        for _ in 0..<37 { bm.tick() }
        let remainingAtPause = bm.secondsUntilBreak
        XCTAssertEqual(remainingAtPause, 600 - 37)

        bm.pauseByUser()
        XCTAssertEqual(bm.state, .paused)
        XCTAssertTrue(bm.isPausedByUser)
        XCTAssertEqual(bm.secondsUntilBreak, remainingAtPause, "pausing must not itself change the countdown")

        // While paused, ticks are ignored entirely — the countdown stays frozen.
        bm.tick()
        bm.tick()
        XCTAssertEqual(bm.secondsUntilBreak, remainingAtPause, "the countdown must stay frozen for as long as we're paused")

        bm.resumeByUser()
        XCTAssertEqual(bm.state, .working)
        XCTAssertFalse(bm.isPausedByUser)
        // Fixed behavior: resuming a manual pause must restore the countdown
        // that was remaining, not discard it for a brand-new full interval —
        // exactly like resumeFromSmartPause() already does.
        XCTAssertEqual(bm.secondsUntilBreak, remainingAtPause, "resume must preserve the pre-pause countdown, not reset to a fresh interval")

        // The work timer is functional again post-resume.
        bm.tick()
        XCTAssertEqual(bm.secondsUntilBreak, remainingAtPause - 1, "ticks should resume decrementing the countdown after resume")
    }

    // MARK: - manual pause/resume numeric continuity, floored at cooldown

    func testResumeByUserRestoresExactRemainingTimeWhenAboveCooldown() {
        settings.shortBreakInterval = 10 // 600s
        settings.smartPauseCooldown = 120
        bm.resetForTesting()

        for _ in 0..<50 { bm.tick() } // 550 remaining, comfortably above the cooldown
        XCTAssertEqual(bm.secondsUntilBreak, 550)

        bm.pauseByUser()
        XCTAssertEqual(bm.secondsUntilBreak, 550, "pausing must not itself change the countdown")

        bm.resumeByUser()
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, 550, "plenty of time was left, so it should carry over unchanged")
    }

    func testResumeByUserFloorsRemainingTimeAtCooldown() {
        settings.shortBreakInterval = 10 // 600s
        settings.smartPauseCooldown = 120
        bm.resetForTesting()

        for _ in 0..<595 { bm.tick() } // only 5s remaining, well under the cooldown
        XCTAssertEqual(bm.secondsUntilBreak, 5)

        bm.pauseByUser()
        bm.resumeByUser()

        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, settings.smartPauseCooldown, "should be floored at the cooldown instead of resuming with almost no time left, same as resumeFromSmartPause()")
    }

    // MARK: - leaving a pause any other way than Resume

    /// The context menu's "Start Break", ⌘⇧B / ⌘⇧L and the Start Break intent
    /// all stay available while paused, and the Reset Timer intent can run at
    /// any time. Each leaves `.paused` without going through `resumeByUser()`,
    /// so the paused flag must not outlive the paused state — otherwise the
    /// menu keeps offering a Resume button that no-ops (it requires `.paused`).
    func testStartingABreakWhilePausedEndsThePause() {
        settings.shortBreakInterval = 10
        settings.shortBreakDuration = 20
        bm.resetForTesting()

        bm.pauseByUser()
        XCTAssertTrue(bm.isPausedByUser)

        bm.startBreakNow()
        XCTAssertEqual(bm.state, .onBreak(isLong: false))
        XCTAssertFalse(bm.isPausedByUser, "starting a break ends the pause")

        for _ in 0..<20 { bm.breakTick() }
        XCTAssertEqual(bm.state, .working)
        XCTAssertFalse(bm.isPausedByUser, "after the break we're working, not paused")

        bm.pauseByUser()
        bm.resetWorkTimer() // Reset Timer intent while paused
        XCTAssertEqual(bm.state, .working)
        XCTAssertFalse(bm.isPausedByUser, "a timer reset ends the pause too")

        // Pause/resume still works normally afterward.
        bm.pauseByUser()
        XCTAssertTrue(bm.isPausedByUser)
        bm.resumeByUser()
        XCTAssertEqual(bm.state, .working)
        XCTAssertFalse(bm.isPausedByUser)
    }

    /// ⌘⇧P / the Pause intents work mid-break. The pause takes the overlay
    /// down, so the break-end Focus signal must go out; it used to be skipped,
    /// leaving the break Focus on across every synced device.
    func testPausingMidBreakSendsBreakEndedFocusSignal() {
        settings.focusSyncEnabled = true
        settings.focusSyncStartShortcut = "Test Break Started"
        settings.focusSyncEndShortcut = "Test Break Ended"
        settings.longBreakEnabled = true
        settings.movementBreaksEnabled = true
        var ran: [String] = []
        FocusBridgeManager.runShortcutOverrideForTesting = { ran.append($0) }
        bm.resetForTesting()

        bm.startLongBreakNow()
        XCTAssertEqual(ran, ["Test Break Started"])
        XCTAssertTrue(bm.isMovementBreak)

        bm.pauseByUser()
        XCTAssertEqual(bm.state, .paused)
        XCTAssertEqual(ran, ["Test Break Started", "Test Break Ended"], "pausing mid-break must turn the break Focus back off")
        XCTAssertFalse(bm.isMovementBreak, "the abandoned break is no longer a movement break")

        bm.resumeByUser()
        bm.pauseByUser() // pausing while working sends nothing
        XCTAssertEqual(ran.count, 2)
    }

    func testResetTimerIntentDoesNotInterruptARunningBreak() async {
        settings.shortBreakInterval = 10
        settings.shortBreakDuration = 20
        bm.resetForTesting()

        bm.startBreakNow()
        for _ in 0..<5 { bm.breakTick() }

        do {
            _ = try await ResetTimerIntent().perform()
            XCTFail("the Reset Timer intent should refuse to run mid-break")
        } catch {
            XCTAssertEqual(error as? GlanceIntentError, .notWorking)
        }
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "the running break must be left alone")
        XCTAssertEqual(bm.secondsIntoBreak, 5)
    }

    // MARK: - smart pause resume, floored at cooldown

    func testSmartPauseResumeKeepsRemainingTimeWhenAboveCooldown() {
        settings.shortBreakInterval = 10 // 600s
        settings.smartPauseCooldown = 120
        bm.resetForTesting()

        for _ in 0..<50 { bm.tick() } // 550 remaining, comfortably above the cooldown
        XCTAssertEqual(bm.secondsUntilBreak, 550)

        bm.enterSmartPause(reason: "Meeting")
        XCTAssertEqual(bm.state, .smartPaused(reason: "Meeting"))
        XCTAssertEqual(bm.secondsUntilBreak, 550, "entering smart pause must not itself change the countdown")

        bm.resumeFromSmartPause()
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, 550, "plenty of time was left, so it should carry over unchanged")
    }

    func testSmartPauseResumeFloorsRemainingTimeAtCooldown() {
        settings.shortBreakInterval = 10 // 600s
        settings.smartPauseCooldown = 120
        bm.resetForTesting()

        for _ in 0..<595 { bm.tick() } // only 5s remaining, well under the cooldown
        XCTAssertEqual(bm.secondsUntilBreak, 5)

        bm.enterSmartPause(reason: "Meeting")
        bm.resumeFromSmartPause()

        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, settings.smartPauseCooldown, "should be floored at the cooldown instead of resuming with almost no time left")
    }

    // MARK: - long-break cadence

    func testLongBreakCadenceEveryNthBreakInIntervalMode() {
        settings.timerModeRaw = TimerMode.interval.rawValue
        settings.longBreakEnabled = true
        settings.longBreakInterval = 3 // every 4th break is long
        bm.resetForTesting()

        var observedIsLong: [Bool] = []
        for _ in 0..<8 {
            bm.startBreakNow()
            guard case .onBreak(let isLong) = bm.state else {
                XCTFail("expected to be on a break")
                return
            }
            observedIsLong.append(isLong)
            bm.endBreak(isLong: isLong)
        }

        XCTAssertEqual(observedIsLong, [false, false, false, true, false, false, false, true])
    }

    func testLongBreakCadenceInPomodoroMode() {
        settings.timerModeRaw = TimerMode.pomodoro.rawValue
        settings.pomodoroLongBreakAfter = 4
        bm.resetForTesting()

        var observedIsLong: [Bool] = []
        for _ in 0..<8 {
            bm.startBreakNow()
            guard case .onBreak(let isLong) = bm.state else {
                XCTFail("expected to be on a break")
                return
            }
            observedIsLong.append(isLong)
            bm.endBreak(isLong: isLong)
        }

        XCTAssertEqual(observedIsLong, [false, false, false, true, false, false, false, true])
        XCTAssertEqual(bm.pomodoroCycle, 8)
    }

    // MARK: - long breaks on the user's terms ("Make it quick", time away)

    /// Runs `count` automatic breaks to completion, returning which were long.
    private func runBreaks(_ count: Int) -> [Bool] {
        var observed: [Bool] = []
        for _ in 0..<count {
            bm.startBreakNow()
            guard case .onBreak(let isLong) = bm.state else {
                XCTFail("expected to be on a break")
                return observed
            }
            observed.append(isLong)
            bm.endBreak(isLong: isLong)
        }
        return observed
    }

    func testMakeNextBreakQuickRunsShortBreakAndRestartsCadence() {
        settings.longBreakEnabled = true
        settings.longBreakInterval = 3
        settings.shortBreakDuration = 20
        settings.longBreakDuration = 300
        bm.resetForTesting()

        XCTAssertEqual(runBreaks(3), [false, false, false])
        XCTAssertTrue(bm.isLongBreakDue)
        XCTAssertTrue(bm.nextBreakIsLong)

        bm.makeNextBreakQuick()
        XCTAssertTrue(bm.isLongBreakDue, "the cadence still says long; only this break is downgraded")
        XCTAssertFalse(bm.nextBreakIsLong)

        bm.startBreakNow()
        XCTAssertEqual(bm.state, .onBreak(isLong: false))
        XCTAssertEqual(bm.currentBreakDuration, 20)
        bm.endBreak(isLong: false)

        XCTAssertEqual(bm.breaksSinceLongBreak, 0, "a declined long break isn't re-offered at the very next break")
        XCTAssertFalse(bm.nextBreakDowngraded, "the choice applies to one break only")
        XCTAssertEqual(runBreaks(4), [false, false, false, true])
    }

    func testMakeNextBreakQuickIsANoOpWhenNoLongBreakIsDue() {
        settings.longBreakEnabled = true
        settings.longBreakInterval = 3
        bm.resetForTesting()

        bm.makeNextBreakQuick()
        XCTAssertFalse(bm.nextBreakDowngraded)
    }

    func testMakeNextBreakQuickInPomodoroMode() {
        settings.timerModeRaw = TimerMode.pomodoro.rawValue
        settings.pomodoroLongBreakAfter = 2
        settings.pomodoroShortBreakSeconds = 300
        settings.pomodoroLongBreakSeconds = 900
        bm.resetForTesting()

        XCTAssertEqual(runBreaks(1), [false])
        bm.makeNextBreakQuick()
        bm.startBreakNow()
        XCTAssertEqual(bm.state, .onBreak(isLong: false))
        XCTAssertEqual(bm.currentBreakDuration, 300)
        bm.endBreak(isLong: false)

        XCTAssertEqual(runBreaks(2), [false, true], "pomodoro cycles keep counting, so the next long break lands on its usual cycle")
    }

    func testMakeCurrentBreakQuickTrimsLongBreakToShortLength() {
        settings.longBreakEnabled = true
        settings.longBreakInterval = 3
        settings.shortBreakDuration = 20
        settings.longBreakDuration = 300
        bm.resetForTesting()

        bm.startLongBreakNow()
        for _ in 0..<5 { bm.breakTick() }
        XCTAssertTrue(bm.canMakeCurrentBreakQuick)

        bm.makeCurrentBreakQuick()
        XCTAssertEqual(bm.state, .onBreak(isLong: true), "stays a long break so long-break-end hooks still pair with long-break-start")
        XCTAssertEqual(bm.currentBreakDuration, 20)
        XCTAssertFalse(bm.canMakeCurrentBreakQuick, "can only be shortened once")

        for _ in 0..<15 { bm.breakTick() }
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.breaksSinceLongBreak, 0)
    }

    func testMakeCurrentBreakQuickPastShortLengthEndsTheBreakNow() {
        settings.longBreakEnabled = true
        settings.shortBreakDuration = 20
        settings.longBreakDuration = 300
        bm.resetForTesting()

        bm.startLongBreakNow()
        for _ in 0..<25 { bm.breakTick() }
        bm.makeCurrentBreakQuick()
        XCTAssertEqual(bm.state, .working)
    }

    func testMakeItQuickIsUnavailableInHardcore() {
        settings.longBreakEnabled = true
        settings.longBreakInterval = 2
        settings.shortBreakDuration = 20
        settings.longBreakDuration = 300
        settings.skipDifficultyRaw = SkipDifficulty.hardcore.rawValue
        bm.resetForTesting()

        _ = runBreaks(2)
        bm.makeNextBreakQuick()
        XCTAssertFalse(bm.nextBreakDowngraded)

        bm.startBreakNow()
        XCTAssertEqual(bm.state, .onBreak(isLong: true))
        XCTAssertFalse(bm.canMakeCurrentBreakQuick)
        bm.makeCurrentBreakQuick()
        XCTAssertEqual(bm.currentBreakDuration, 300)
    }

    func testTimeAwayAtLeastALongBreakCountsAsOne() {
        settings.longBreakEnabled = true
        settings.longBreakInterval = 3
        settings.longBreakDuration = 300
        settings.idleDetectionEnabled = true
        settings.idleThresholdSeconds = 60
        bm.resetForTesting()

        _ = runBreaks(3)
        XCTAssertTrue(bm.isLongBreakDue)

        IdleDetector.idleTimeOverrideForTesting = 400 // away since 400 s ago
        bm.checkIdleForTesting()
        XCTAssertEqual(bm.state, .idle)

        IdleDetector.idleTimeOverrideForTesting = 0 // back at the keyboard
        bm.checkIdleForTesting()
        XCTAssertEqual(bm.state, .working)
        XCTAssertFalse(bm.isLongBreakDue, "coming back from lunch shouldn't leave a long break owed")
        XCTAssertEqual(bm.breaksSinceLongBreak, 0)
    }

    func testShortTimeAwayKeepsLongBreakDue() {
        settings.longBreakEnabled = true
        settings.longBreakInterval = 3
        settings.longBreakDuration = 300
        settings.idleDetectionEnabled = true
        settings.idleThresholdSeconds = 60
        bm.resetForTesting()

        _ = runBreaks(3)
        IdleDetector.idleTimeOverrideForTesting = 90
        bm.checkIdleForTesting()
        XCTAssertEqual(bm.state, .idle)
        IdleDetector.idleTimeOverrideForTesting = 0
        bm.checkIdleForTesting()

        XCTAssertEqual(bm.state, .working)
        XCTAssertTrue(bm.isLongBreakDue)
    }

    // MARK: - manual break start doesn't stack a second break

    func testStartBreakNowDoesNotStackASecondBreakWhileAlreadyOnBreak() {
        settings.shortBreakDuration = 20
        bm.resetForTesting()

        bm.startBreakNow()
        guard case .onBreak(let isLong) = bm.state else {
            XCTFail("expected to be on a break")
            return
        }

        bm.breakTick()
        bm.breakTick()
        XCTAssertEqual(bm.secondsIntoBreak, 2)

        // A second manual break-start request mid-break must be a no-op.
        bm.startBreakNow()
        XCTAssertEqual(bm.state, .onBreak(isLong: isLong))
        XCTAssertEqual(bm.secondsIntoBreak, 2, "starting a break while already on one must not reset/restack the running break")

        bm.startLongBreakNow()
        XCTAssertEqual(bm.secondsIntoBreak, 2, "startLongBreakNow must also refuse to stack a break on top of a running one")
    }

    // MARK: - Movement breaks

    /// Counts `.movementBreak` stats events recorded strictly after `mark` —
    /// isolates each test's own recording from anything already in
    /// `todayStats` (StatsManager's on-disk redirect is process-wide, not
    /// per-test).
    private func movementEventsRecorded(since mark: Int) -> [StatsEvent] {
        Array(StatsManager.shared.todayStats.events.suffix(from: mark))
            .filter { $0.type == .movementBreak }
    }

    func testMovementBreakUsesUserEditedPromptPool() {
        settings.longBreakEnabled = true
        settings.movementBreaksEnabled = true
        settings.movementMessages = ["March in place for a minute"]
        bm.resetForTesting()

        bm.startLongBreakNow()

        XCTAssertEqual(bm.currentMessage, "March in place for a minute",
                       "a movement break should draw its prompt from the user-editable movementMessages pool")
    }

    func testMovementBreakNaturalCompletionWithFullIdleRecordsMoved() {
        settings.longBreakEnabled = true
        settings.movementBreaksEnabled = true
        settings.longBreakDuration = 30 // seconds — comfortably above the grace period
        bm.resetForTesting()

        IdleDetector.idleTimeOverrideForTesting = 9999 // no keyboard/mouse input at all during the break

        bm.startLongBreakNow()
        XCTAssertTrue(bm.isMovementBreak, "an enabled movement break should be flagged as such once it starts")
        XCTAssertFalse(settings.customMessages.contains(bm.currentMessage), "a movement break's prompt should come from the built-in movement pool, not the custom message list")

        let mark = StatsManager.shared.todayStats.events.count
        for _ in 0..<30 { bm.breakTick() } // run the break to natural completion

        XCTAssertEqual(bm.state, .working, "the break should have ended naturally")
        let movementEvents = movementEventsRecorded(since: mark)
        XCTAssertEqual(movementEvents.count, 1, "a completed movement long break should record exactly one movement verification event")
        XCTAssertEqual(movementEvents.first?.moved, true, "idle for essentially the whole break should verify as moved")
    }

    func testMovementBreakNaturalCompletionWithInputNearEndRecordsNotMoved() {
        settings.longBreakEnabled = true
        settings.movementBreaksEnabled = true
        settings.longBreakDuration = 30
        bm.resetForTesting()

        IdleDetector.idleTimeOverrideForTesting = 2 // typed 2 seconds ago — recently active at the mouse/keyboard

        bm.startLongBreakNow()
        let mark = StatsManager.shared.todayStats.events.count
        for _ in 0..<30 { bm.breakTick() }

        XCTAssertEqual(bm.state, .working)
        let movementEvents = movementEventsRecorded(since: mark)
        XCTAssertEqual(movementEvents.count, 1)
        XCTAssertEqual(movementEvents.first?.moved, false, "recent input right before break end should fail movement verification")
    }

    func testSkippedMovementBreakRecordsNoMovementEvent() {
        settings.longBreakEnabled = true
        settings.movementBreaksEnabled = true
        settings.longBreakDuration = 30
        bm.resetForTesting()

        IdleDetector.idleTimeOverrideForTesting = 9999 // fully idle — but a skip must still record nothing

        bm.startLongBreakNow()
        XCTAssertTrue(bm.isMovementBreak)
        let mark = StatsManager.shared.todayStats.events.count

        bm.skipCurrentBreak()

        XCTAssertEqual(bm.state, .working)
        XCTAssertTrue(movementEventsRecorded(since: mark).isEmpty, "a skipped movement break must not record a verification outcome")
    }

    func testMovementBreaksDisabledLeavesLongBreakMessagesOnNormalPool() {
        settings.longBreakEnabled = true
        settings.movementBreaksEnabled = false
        bm.resetForTesting()

        bm.startLongBreakNow()

        XCTAssertFalse(bm.isMovementBreak, "movement breaks disabled should never flag a break as a movement break")
        XCTAssertTrue(settings.customMessages.contains(bm.currentMessage), "with movement breaks disabled, long breaks should still draw from the normal custom message pool")

        let mark = StatsManager.shared.todayStats.events.count
        bm.endBreak(isLong: true)
        XCTAssertTrue(movementEventsRecorded(since: mark).isEmpty, "no movement verification should be recorded when the feature is disabled")
    }

    /// Regression test for the elapsed-time math: a mid-break snooze extends
    /// `currentBreakDuration`, not `secondsIntoBreak`, so verification must
    /// measure against the break's true total elapsed time (original duration
    /// + snooze), never the stale pre-snooze duration.
    func testMovementBreakVerificationUsesElapsedTimeIncludingSnoozeExtension() {
        settings.longBreakEnabled = true
        settings.movementBreaksEnabled = true
        settings.longBreakDuration = 10 // short original duration
        bm.resetForTesting()

        // Idle for 20s: more than the original 10s duration (so a buggy
        // implementation comparing against the stale pre-snooze duration
        // would wrongly call this "moved"), but well short of the true 40s
        // elapsed once the snooze is accounted for.
        IdleDetector.idleTimeOverrideForTesting = 20

        bm.startLongBreakNow()
        for _ in 0..<8 { bm.breakTick() } // most of the way through the original 10s
        bm.snoozeBreak(extraSeconds: 30) // currentBreakDuration: 10 -> 40

        let mark = StatsManager.shared.todayStats.events.count
        for _ in 0..<32 { bm.breakTick() } // 8 + 32 = 40, reaching the extended duration

        XCTAssertEqual(bm.state, .working, "the snoozed break should have ended naturally")
        let movementEvents = movementEventsRecorded(since: mark)
        XCTAssertEqual(movementEvents.count, 1)
        XCTAssertEqual(movementEvents.first?.moved, false, "verification must use the true elapsed time (40s) including the snooze extension, not the original pre-snooze duration (10s)")
    }

    // MARK: - Keep the break up until I end it

    private func eventCount(_ type: StatsEventType, since mark: Int) -> Int {
        StatsManager.shared.todayStats.events.suffix(from: mark).filter { $0.type == type }.count
    }

    func testKeepBreakUpWaitsForBackToWorkAndCountsOnce() {
        settings.keepBreakUntilEnded = true
        settings.shortBreakInterval = 5
        settings.shortBreakDuration = 3
        bm.resetForTesting()

        bm.startBreak(isLong: false)
        let countBefore = bm.shortBreakCount
        let mark = StatsManager.shared.todayStats.events.count
        for _ in 0..<3 { bm.breakTick() }

        XCTAssertEqual(bm.state, .onBreak(isLong: false), "the overlay stays up when the countdown ends")
        XCTAssertTrue(bm.isAwaitingBackToWork)
        XCTAssertEqual(bm.shortBreakCount, countBefore + 1, "the break counts as completed at countdown end")
        XCTAssertEqual(eventCount(.breakCompleted, since: mark), 1)
        XCTAssertTrue(bm.canSkip)
        XCTAssertFalse(bm.canMakeCurrentBreakQuick)

        // Nothing that can happen while it waits may count it again.
        for _ in 0..<10 { bm.breakTick() }
        bm.snoozeBreak(extraSeconds: 60)
        bm.runWatchdogForTesting()
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "the watchdog must not end a deliberately waiting break")
        XCTAssertEqual(bm.secondsIntoBreak, 3)
        XCTAssertEqual(bm.currentBreakDuration, 3, "snooze is meaningless once the countdown is done")

        bm.backToWork()
        XCTAssertEqual(bm.state, .working)
        XCTAssertFalse(bm.isAwaitingBackToWork)
        XCTAssertEqual(bm.secondsUntilBreak, 5 * 60, "the work countdown starts fresh when the user ends the break")
        XCTAssertEqual(bm.shortBreakCount, countBefore + 1)
        XCTAssertEqual(eventCount(.breakCompleted, since: mark), 1, "recorded exactly once")
        XCTAssertEqual(eventCount(.breakSkipped, since: mark), 0)

        bm.backToWork() // no-op once back at work
        XCTAssertEqual(bm.shortBreakCount, countBefore + 1)
    }

    func testBreakStillAutoDismissesWithSettingOff() {
        settings.shortBreakDuration = 3
        bm.resetForTesting()

        bm.startBreak(isLong: false)
        for _ in 0..<3 { bm.breakTick() }
        XCTAssertEqual(bm.state, .working)
        XCTAssertFalse(bm.isAwaitingBackToWork)
    }

    func testHardcoreMustFinishCountdownButCanThenLeave() {
        settings.keepBreakUntilEnded = true
        settings.skipDifficultyRaw = SkipDifficulty.hardcore.rawValue
        settings.shortBreakDuration = 3
        bm.resetForTesting()

        bm.startBreak(isLong: false)
        bm.breakTick()
        bm.backToWork()
        bm.skipCurrentBreak()
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "hardcore still requires finishing the countdown")
        XCTAssertFalse(bm.isAwaitingBackToWork)

        bm.breakTick()
        bm.breakTick()
        XCTAssertTrue(bm.isAwaitingBackToWork)
        let mark = StatsManager.shared.todayStats.events.count
        bm.skipCurrentBreak() // double-Escape / Skip intent on a finished break
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.breaksSkippedCount, 0, "leaving a finished break isn't a skip")
        XCTAssertEqual(eventCount(.breakSkipped, since: mark), 0)
        XCTAssertEqual(eventCount(.breakCompleted, since: mark), 0, "already counted at countdown end")
    }

    func testIdleAndEarlyEndWhileWaitingDoNotDoubleCount() {
        settings.keepBreakUntilEnded = true
        settings.idleDetectionEnabled = true
        settings.idleThresholdSeconds = 60
        settings.allowEarlyEnd = true
        settings.earlyEndThreshold = 0.7
        settings.shortBreakDuration = 3
        bm.resetForTesting()

        bm.startBreak(isLong: false)
        for _ in 0..<3 { bm.breakTick() }
        let count = bm.shortBreakCount
        let mark = StatsManager.shared.todayStats.events.count

        IdleDetector.idleTimeOverrideForTesting = 3600 // walked away for an hour
        bm.checkIdleForTesting()
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "coming back still shows the finished overlay")
        XCTAssertTrue(bm.isAwaitingBackToWork)
        XCTAssertEqual(eventCount(.idleStarted, since: mark), 0)

        IdleDetector.idleTimeOverrideForTesting = 0
        bm.checkIdleForTesting()
        bm.endBreakEarly()
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.shortBreakCount, count)
        XCTAssertEqual(eventCount(.breakCompleted, since: mark), 0)
    }

    func testPauseWhileWaitingClearsTheWaitWithoutCountingAgain() {
        settings.keepBreakUntilEnded = true
        settings.shortBreakDuration = 3
        bm.resetForTesting()

        bm.startBreak(isLong: false)
        for _ in 0..<3 { bm.breakTick() }
        let count = bm.shortBreakCount

        bm.pauseByUser()
        XCTAssertEqual(bm.state, .paused)
        XCTAssertFalse(bm.isAwaitingBackToWork)
        bm.resumeByUser()
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.shortBreakCount, count)
    }

    func testMovementBreakIsVerifiedOnceAtCountdownEnd() {
        settings.keepBreakUntilEnded = true
        settings.longBreakEnabled = true
        settings.movementBreaksEnabled = true
        settings.longBreakDuration = 30
        bm.resetForTesting()
        IdleDetector.idleTimeOverrideForTesting = 9999

        bm.startLongBreakNow()
        let mark = StatsManager.shared.todayStats.events.count
        for _ in 0..<30 { bm.breakTick() }
        XCTAssertTrue(bm.isAwaitingBackToWork)
        XCTAssertEqual(movementEventsRecorded(since: mark).count, 1)
        XCTAssertEqual(movementEventsRecorded(since: mark).first?.moved, true)

        bm.backToWork()
        XCTAssertEqual(movementEventsRecorded(since: mark).count, 1, "Back to work must not verify again")
        XCTAssertEqual(bm.breaksSinceLongBreak, 0)
    }

    func testMakeItQuickPastShortLengthWaitsForBackToWork() {
        settings.keepBreakUntilEnded = true
        settings.longBreakEnabled = true
        settings.shortBreakDuration = 20
        settings.longBreakDuration = 300
        bm.resetForTesting()

        bm.startLongBreakNow()
        for _ in 0..<25 { bm.breakTick() }
        let count = bm.shortBreakCount
        bm.makeCurrentBreakQuick()
        XCTAssertEqual(bm.state, .onBreak(isLong: true), "trimming the countdown to nothing finishes it, like the countdown running out")
        XCTAssertTrue(bm.isAwaitingBackToWork)
        XCTAssertEqual(bm.shortBreakCount, count + 1)

        bm.backToWork()
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.shortBreakCount, count + 1)
        XCTAssertEqual(bm.breaksSinceLongBreak, 0)
    }

    func testPomodoroCycleAdvancesOnceWhenKeptUp() {
        settings.keepBreakUntilEnded = true
        settings.timerModeRaw = TimerMode.pomodoro.rawValue
        settings.pomodoroWorkMinutes = 25
        settings.pomodoroShortBreakSeconds = 300
        settings.pomodoroLongBreakAfter = 4
        bm.resetForTesting()

        bm.startBreakNow()
        for _ in 0..<300 { bm.breakTick() }
        XCTAssertTrue(bm.isAwaitingBackToWork)
        XCTAssertEqual(bm.pomodoroCycle, 1)
        bm.backToWork()
        XCTAssertEqual(bm.pomodoroCycle, 1)
        XCTAssertEqual(bm.secondsUntilBreak, 25 * 60)
    }

    func testLingeringOnFinishedBreakCountsAsLongBreak() {
        settings.keepBreakUntilEnded = true
        settings.longBreakEnabled = true
        settings.longBreakInterval = 3
        settings.shortBreakDuration = 20
        settings.longBreakDuration = 300
        bm.resetForTesting()

        // A short wait keeps the cadence where it was...
        bm.startBreakNow()
        for _ in 0..<20 { bm.breakTick() }
        bm.backdateFinishedBreakForTesting(by: 60)
        bm.backToWork()
        XCTAssertEqual(bm.breaksSinceLongBreak, 1)

        // ...but staying away at least a long break's length counts as one.
        bm.startBreakNow()
        for _ in 0..<20 { bm.breakTick() }
        bm.backdateFinishedBreakForTesting(by: 400)
        bm.backToWork()
        XCTAssertEqual(bm.breaksSinceLongBreak, 0)
        XCTAssertFalse(bm.isLongBreakDue)
    }

    // MARK: - wellness reminders after a break

    /// Puts blink (10 min), posture (30 min), and one 10-minute custom
    /// reminder 6 minutes into their countdowns, then completes a short break.
    private func completeBreakWithWellnessRunning() -> (wellness: WellnessManager, water: CustomReminder) {
        let wellness = WellnessManager.shared
        settings.blinkReminderEnabled = true
        settings.blinkReminderInterval = 10
        settings.postureReminderEnabled = true
        settings.postureReminderInterval = 30
        let water = CustomReminder(title: "Water", intervalMinutes: 10)
        settings.customReminders = [water]
        settings.shortBreakDuration = 3
        bm.resetForTesting()

        wellness.resetTimers()
        let start = Date()
        _ = wellness.tickForTesting(.away, at: start)
        for minute in 1...6 {
            _ = wellness.tickForTesting(.active, at: start + TimeInterval(minute * 60))
        }
        XCTAssertEqual(wellness.timeRemainingForTesting(.blink), 4 * 60)

        bm.startBreak(isLong: false)
        for _ in 0..<3 { bm.breakTick() }
        XCTAssertEqual(bm.state, .working)
        return (wellness, water)
    }

    func testCompletedBreakRestartsWellnessRemindersWhenEnabled() {
        settings.resetWellnessAfterBreak = true
        let (wellness, water) = completeBreakWithWellnessRunning()

        XCTAssertEqual(wellness.timeRemainingForTesting(.blink), 10 * 60)
        XCTAssertEqual(wellness.timeRemainingForTesting(.posture), 30 * 60)
        XCTAssertEqual(wellness.timeRemainingForTesting(customReminder: water.id), 10 * 60)
    }

    func testCompletedBreakKeepsWellnessCountdownsWhenResetIsOff() {
        settings.resetWellnessAfterBreak = false
        let (wellness, water) = completeBreakWithWellnessRunning()

        XCTAssertEqual(wellness.timeRemainingForTesting(.blink), 4 * 60)
        XCTAssertEqual(wellness.timeRemainingForTesting(.posture), 24 * 60)
        XCTAssertEqual(wellness.timeRemainingForTesting(customReminder: water.id), 4 * 60)
    }

    // MARK: - calendar-aware breaks

    private var calendarClock = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// A busy event `start`..`end` minutes after the simulated clock's origin.
    private func calendarEvent(_ start: Double, _ end: Double, calendarID: String = "") -> CalendarEvent {
        CalendarEvent(start: calendarClock.addingTimeInterval(start * 60),
                      end: calendarClock.addingTimeInterval(end * 60),
                      calendarID: calendarID)
    }

    private func useCalendar(_ events: [CalendarEvent], enabled: Bool = true, leadMinutes: Int = 5) {
        settings.calendarPauseEnabled = enabled
        settings.calendarLeadMinutes = leadMinutes
        settings.calendarExcludedIDs = []
        CalendarManager.shared.sourceOverrideForTesting = FakeCalendarSource(events)
        CalendarManager.shared.nowOverrideForTesting = calendarClock
    }

    /// Advances the simulated clock one second at a time, ticking whichever
    /// timer would be running and running the smart-pause check every 5s,
    /// like the app's own timers do. Real system detectors stay out of it.
    private func simulate(_ seconds: Int) {
        for _ in 0..<seconds {
            calendarClock.addTimeInterval(1)
            CalendarManager.shared.nowOverrideForTesting = calendarClock
            if case .onBreak = bm.state { bm.breakTick() } else { bm.tick() }
            if Int(calendarClock.timeIntervalSinceReferenceDate) % 5 == 0 {
                bm.checkSmartPauseForTesting()
            }
        }
    }

    func testCalendarEventHoldsBreaksThenResumesWithCooldown() {
        settings.shortBreakInterval = 20 // 1200s
        settings.smartPauseCooldown = 120
        bm.resetForTesting()
        useCalendar([calendarEvent(10, 40)], leadMinutes: 0)

        simulate(600)
        XCTAssertEqual(bm.state, .smartPaused(reason: "Calendar Event"))
        XCTAssertEqual(bm.secondsUntilBreak, 600)

        simulate(1795)
        XCTAssertEqual(bm.state, .smartPaused(reason: "Calendar Event"), "still in the event")

        simulate(5)
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, 600, "resumes with the time that was left")
    }

    func testBreakDueJustBeforeAnEventStartsEarlyAndFinishesBeforeIt() {
        settings.shortBreakInterval = 20 // due at 20:00
        settings.shortBreakDuration = 20
        bm.resetForTesting()
        useCalendar([calendarEvent(23, 60)]) // window opens at 18:00

        simulate(5)
        XCTAssertEqual(bm.secondsUntilBreak, 1075, "brought forward to start when the window opens")

        simulate(1074)
        XCTAssertEqual(bm.state, .working)
        simulate(1)
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "starts at 18:00")

        simulate(20)
        XCTAssertEqual(bm.state, .working, "over at 18:20, before the 23:00 event")

        simulate(280)
        XCTAssertEqual(bm.state, .smartPaused(reason: "Calendar Event"))
    }

    func testBreakThatCantFitBeforeAnEventWaitsUntilItEnds() {
        settings.shortBreakInterval = 20
        settings.shortBreakDuration = 600 // 10 minutes; the lead is 5
        settings.smartPauseCooldown = 300
        bm.resetForTesting()
        useCalendar([calendarEvent(23, 40)])

        simulate(1075)
        XCTAssertEqual(bm.state, .working)

        simulate(5)
        XCTAssertEqual(bm.state, .smartPaused(reason: "Upcoming Event"), "held from when the window opens")
        XCTAssertEqual(bm.secondsUntilBreak, 120)

        simulate(300)
        XCTAssertEqual(bm.state, .smartPaused(reason: "Calendar Event"))

        simulate(1020)
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, 300, "the cooldown applies after the event")
    }

    func testEventStartingBetweenChecksHoldsABreakDueInsideIt() {
        settings.shortBreakInterval = 20
        bm.resetForTesting()
        // Starts at 19:58, between the 19:55 and 20:00 checks.
        useCalendar([calendarEvent(20 - 2.0 / 60, 50)], leadMinutes: 0)

        simulate(1200)
        XCTAssertEqual(bm.state, .smartPaused(reason: "Calendar Event"), "the break due at 20:00 is held, not started")
    }

    func testPostponedBreakIsHeldForAnEventInsteadOfBroughtForward() {
        settings.shortBreakInterval = 20
        bm.resetForTesting()
        useCalendar([calendarEvent(30, 60)]) // window opens at 25:00

        simulate(1100)
        bm.postponeBreak(seconds: 600) // now due at 28:20, inside the window

        simulate(5)
        XCTAssertEqual(bm.secondsUntilBreak, 595, "never brought back sooner than the user asked")

        simulate(394)
        XCTAssertEqual(bm.state, .working)
        simulate(1)
        XCTAssertEqual(bm.state, .smartPaused(reason: "Upcoming Event"))
    }

    func testCalendarOffLeavesBreaksAlone() {
        settings.shortBreakInterval = 20
        bm.resetForTesting()
        useCalendar([calendarEvent(5, 15), calendarEvent(23, 60)], enabled: false)

        simulate(600)
        XCTAssertEqual(bm.state, .working, "no pause during the event")
        simulate(600)
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "not brought forward either")
    }

    func testExcludedCalendarsDontHoldBreaks() {
        settings.shortBreakInterval = 20
        bm.resetForTesting()
        useCalendar([calendarEvent(5, 15, calendarID: "work")], leadMinutes: 0)
        settings.calendarExcludedIDs = ["work"]

        simulate(600)
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, 600)
    }

    // MARK: - Audit round 2

    /// Breaks logged in today's stats since `mark`, limited to the given types
    /// (StatsManager's real screen-time timer may append unrelated events).
    private func loggedEvents(since mark: Int, _ types: Set<StatsEventType>) -> [StatsEventType] {
        StatsManager.shared.todayStats.events.suffix(from: mark).map(\.type).filter(types.contains)
    }

    private var statsMark: Int { StatsManager.shared.todayStats.events.count }

    /// Double-Escape calls skipCurrentBreak() directly. Balanced hides the
    /// Skip button for a break's first 3 seconds, and every skip path must
    /// respect that, not just the button.
    func testBalancedSkipWaitsThreeSecondsOnEveryPath() {
        settings.shortBreakDuration = 20
        settings.skipDifficultyRaw = SkipDifficulty.balanced.rawValue
        bm.resetForTesting()

        bm.startBreak(isLong: false)
        bm.skipCurrentBreak()
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "Balanced can't skip in a break's first 3 seconds")
        XCTAssertEqual(bm.breaksSkippedCount, 0)

        for _ in 0..<3 { bm.breakTick() }
        bm.skipCurrentBreak()
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.breaksSkippedCount, 1)
    }

    /// Pausing mid-break (⌘⇧P, the menus, the Pause intents) takes the break
    /// down untaken, so on Hardcore it must be as impossible as skipping.
    /// Once the countdown is over, pausing is allowed like Back to work.
    func testHardcoreBreakCannotBePausedUntilItsCountdownEnds() {
        settings.keepBreakUntilEnded = true
        settings.shortBreakDuration = 3
        settings.skipDifficultyRaw = SkipDifficulty.hardcore.rawValue
        bm.resetForTesting()

        bm.startBreak(isLong: false)
        XCTAssertFalse(bm.canPauseNow)
        bm.pauseByUser()
        bm.pauseTemporarily(seconds: 300)
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "no pausing out of a Hardcore break")
        XCTAssertFalse(bm.isPausedByUser)

        for _ in 0..<3 { bm.breakTick() }
        XCTAssertTrue(bm.isAwaitingBackToWork)
        XCTAssertTrue(bm.canPauseNow)
        bm.pauseByUser()
        XCTAssertEqual(bm.state, .paused, "a finished break can be paused")
    }

    func testBalancedBreakCanBePausedAfterThreeSeconds() {
        settings.shortBreakDuration = 20
        settings.skipDifficultyRaw = SkipDifficulty.balanced.rawValue
        bm.resetForTesting()

        bm.startBreak(isLong: false)
        bm.pauseByUser()
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "held like Skip for the first 3 seconds")

        for _ in 0..<3 { bm.breakTick() }
        bm.pauseByUser()
        XCTAssertEqual(bm.state, .paused)
    }

    func testPauseIntentRefusesAHardcoreBreak() async {
        settings.shortBreakDuration = 20
        settings.skipDifficultyRaw = SkipDifficulty.hardcore.rawValue
        bm.resetForTesting()
        bm.startBreak(isLong: false)

        do {
            _ = try await PauseBreaksIntent().perform()
            XCTFail("the Pause intent should refuse to end a Hardcore break")
        } catch {}
        XCTAssertEqual(bm.state, .onBreak(isLong: false))
    }

    /// Each heads-up arms a one-shot auto-dismiss. When the heads-up comes back
    /// before the earlier one's timer has fired (here: postponed by a minute
    /// with a 30s lead time and a 60s visible time), that stale timer must not
    /// survive to close the new heads-up early.
    func testReappearingReminderIsNotClosedByTheEarlierOnesTimer() {
        settings.shortBreakInterval = 10 // 600s
        settings.showPreBreakReminder = true
        settings.preBreakReminderSeconds = 30
        settings.reminderVisibleDuration = 60
        bm.resetForTesting()

        for _ in 0..<570 { bm.tick() }
        XCTAssertEqual(bm.state, .reminding)
        let firstDismiss = bm.reminderDismissTimerForTesting
        XCTAssertNotNil(firstDismiss)

        bm.postponeBreak(seconds: 60)
        for _ in 0..<30 { bm.tick() }
        XCTAssertEqual(bm.state, .reminding, "the heads-up comes back 30s before the postponed break")
        XCTAssertNotIdentical(bm.reminderDismissTimerForTesting, firstDismiss)
        XCTAssertEqual(firstDismiss?.isValid, false, "the first heads-up's auto-dismiss must not outlive it")
        XCTAssertEqual(bm.reminderDismissTimerForTesting?.isValid, true)
    }

    /// Timing changes only restart a running countdown; while paused they
    /// wait. Resuming must not bring back a remainder longer than the new
    /// interval — for a manual pause or a Smart Pause.
    func testResumeClampsTheRemainderToAShortenedInterval() {
        settings.shortBreakInterval = 30
        settings.smartPauseCooldown = 120
        bm.resetForTesting()
        for _ in 0..<60 { bm.tick() } // 1740s left

        bm.pauseByUser()
        settings.shortBreakInterval = 10
        bm.resumeByUser()
        XCTAssertEqual(bm.secondsUntilBreak, 600, "resume must not exceed the new 10-minute interval")

        settings.shortBreakInterval = 30
        bm.resetForTesting()
        for _ in 0..<60 { bm.tick() }
        bm.enterSmartPause(reason: "Meeting")
        settings.shortBreakInterval = 10
        bm.resumeFromSmartPause()
        XCTAssertEqual(bm.secondsUntilBreak, 600, "Smart Pause resume must not exceed the new interval either")

        // An unchanged interval still restores the exact remainder.
        for _ in 0..<100 { bm.tick() }
        bm.pauseByUser()
        bm.resumeByUser()
        XCTAssertEqual(bm.secondsUntilBreak, 500)
    }

    /// Every idle stretch the stats log opens must be closed, or the activity
    /// chart shows idle until the next screen-time minute. Pausing or starting
    /// a break while idle (from the menu or a shortcut before the 5s idle
    /// check notices the user is back) used to leave it open.
    func testLeavingIdleByPauseOrBreakClosesTheIdleStretch() {
        settings.idleDetectionEnabled = true
        settings.idleThresholdSeconds = 60
        settings.shortBreakDuration = 20
        bm.resetForTesting()
        let idleTypes: Set<StatsEventType> = [.idleStarted, .idleEnded]

        IdleDetector.idleTimeOverrideForTesting = 300
        var mark = statsMark
        bm.checkIdleForTesting()
        XCTAssertEqual(bm.state, .idle)
        bm.pauseByUser()
        XCTAssertEqual(loggedEvents(since: mark, idleTypes), [.idleStarted, .idleEnded], "pausing from idle must close the idle stretch")

        bm.resumeByUser()
        mark = statsMark
        bm.checkIdleForTesting()
        XCTAssertEqual(bm.state, .idle)
        bm.startBreakNow()
        XCTAssertEqual(loggedEvents(since: mark, idleTypes), [.idleStarted, .idleEnded], "starting a break from idle must close the idle stretch")

        // Coming back the normal way still logs exactly one end.
        for _ in 0..<20 { bm.breakTick() }
        mark = statsMark
        bm.checkIdleForTesting()
        XCTAssertEqual(bm.state, .idle)
        IdleDetector.idleTimeOverrideForTesting = 0
        bm.checkIdleForTesting()
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(loggedEvents(since: mark, idleTypes), [.idleStarted, .idleEnded])
    }

    /// A break paused before its countdown ends wasn't taken, so it's logged
    /// as skipped: every logged break start gets exactly one outcome. Without
    /// one, the activity chart kept showing "on break" until a later break
    /// ended. Stats only — the skip streak, cadence and Breaks taken stay as
    /// they were. A finished break waiting for Back to work already logged
    /// its completion, so pausing it adds nothing.
    func testBreakPausedMidwayIsLoggedAsSkipped() {
        settings.shortBreakDuration = 20
        bm.resetForTesting()
        let breakTypes: Set<StatsEventType> = [.breakStarted, .breakCompleted, .breakSkipped]

        var mark = statsMark
        bm.startBreak(isLong: false)
        for _ in 0..<5 { bm.breakTick() }
        bm.pauseByUser()
        XCTAssertEqual(loggedEvents(since: mark, breakTypes), [.breakStarted, .breakSkipped])
        XCTAssertEqual(bm.breaksSkippedCount, 0, "the consecutive-skip nudge isn't for pauses")
        XCTAssertEqual(bm.breaksSinceLongBreak, 0)
        XCTAssertEqual(bm.shortBreakCount, 0)

        settings.keepBreakUntilEnded = true
        bm.resumeByUser()
        mark = statsMark
        bm.startBreak(isLong: false)
        for _ in 0..<20 { bm.breakTick() }
        XCTAssertTrue(bm.isAwaitingBackToWork)
        bm.pauseByUser()
        XCTAssertEqual(loggedEvents(since: mark, breakTypes), [.breakStarted, .breakCompleted])
    }

    // MARK: - Cross-feature review

    /// With the default 5-minute lead, a 5-minute break brought forward fills
    /// the gap before the event exactly. The real 1s timer fires a fraction
    /// of a second after the planned start; re-planning at that moment found
    /// the break no longer fit and held it until after the event instead.
    func testBreakBroughtForwardStartsWhenTheTickLandsMidSecond() {
        settings.shortBreakInterval = 20 // due at 20:00
        settings.shortBreakDuration = 300 // fills the 18:00-23:00 gap exactly
        bm.resetForTesting()
        useCalendar([calendarEvent(23, 60)])
        calendarClock.addTimeInterval(0.4) // ticks land at x.4 seconds

        simulate(1079)
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, 1, "brought forward to 18:00")
        simulate(1)
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "the break brought forward starts at 18:00.4, not held for the event")

        simulate(300)
        XCTAssertEqual(bm.state, .smartPaused(reason: "Calendar Event"), "over by the event, which then holds the next one")
    }

    /// The same early start with "Delay while typing": the retries re-plan a
    /// few seconds after the planned start and must still start a break
    /// that still finishes before the event.
    func testBreakBroughtForwardStillStartsAfterATypingDelay() {
        settings.shortBreakInterval = 20
        settings.shortBreakDuration = 240 // leaves a minute before the event
        settings.delayWhileTyping = true
        bm.resetForTesting()
        useCalendar([calendarEvent(23, 60)])
        IdleDetector.idleTimeOverrideForTesting = 0.5 // typing

        simulate(1080) // due at 18:00 after being brought forward
        XCTAssertEqual(bm.state, .working, "deferred while typing")
        XCTAssertEqual(bm.secondsUntilBreak, 0)
        IdleDetector.idleTimeOverrideForTesting = 10 // stopped typing
        calendarClock.addTimeInterval(3)
        CalendarManager.shared.nowOverrideForTesting = calendarClock
        bm.retryDeferredBreakForTesting()
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "a break that still fits before the event isn't held")
    }

    /// When the typing delay pushes a brought-forward break far enough that
    /// it would run into the event, it waits until after the event rather
    /// than covering the screen as the event begins.
    func testBreakBroughtForwardIsHeldWhenATypingDelayPushesItIntoTheEvent() {
        settings.shortBreakInterval = 20
        settings.shortBreakDuration = 300 // fills the 18:00-23:00 gap exactly
        settings.smartPauseCooldown = 120
        settings.delayWhileTyping = true
        bm.resetForTesting()
        useCalendar([calendarEvent(23, 60)])
        IdleDetector.idleTimeOverrideForTesting = 0.5 // typing

        simulate(1080)
        XCTAssertEqual(bm.state, .working, "deferred while typing")
        IdleDetector.idleTimeOverrideForTesting = 10
        calendarClock.addTimeInterval(3)
        CalendarManager.shared.nowOverrideForTesting = calendarClock
        bm.retryDeferredBreakForTesting()
        XCTAssertEqual(bm.state, .smartPaused(reason: "Upcoming Event"), "would end 3s into the event, so it's held")

        simulate(297) // 23:00
        XCTAssertEqual(bm.state, .smartPaused(reason: "Calendar Event"))
        simulate(2220) // the event ends at 60:00
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, 120, "the cooldown applies after the event")
    }

    /// A finished kept-up break was taken. Pausing on it (⌘⇧P, Pause for N)
    /// must leave the same fresh countdown and lingering credit Back to work
    /// would — not the zero left from when the break came due, which resumed
    /// into a cooldown-length countdown.
    func testPausingAFinishedKeptUpBreakResumesWithAFreshInterval() {
        settings.keepBreakUntilEnded = true
        settings.shortBreakInterval = 20 // 1200s
        settings.shortBreakDuration = 20
        settings.smartPauseCooldown = 120
        settings.longBreakEnabled = true
        settings.longBreakInterval = 3
        settings.longBreakDuration = 300
        bm.resetForTesting()

        for _ in 0..<1200 { bm.tick() }
        XCTAssertEqual(bm.state, .onBreak(isLong: false))
        for _ in 0..<20 { bm.breakTick() }
        XCTAssertTrue(bm.isAwaitingBackToWork)
        XCTAssertEqual(bm.breaksSinceLongBreak, 1)
        bm.backdateFinishedBreakForTesting(by: 600) // lingered 10 more minutes

        let mark = statsMark
        bm.pauseByUser()
        bm.resumeByUser()
        XCTAssertEqual(bm.secondsUntilBreak, 1200, "a completed break earns a fresh interval, not the cooldown")
        XCTAssertEqual(bm.breaksSinceLongBreak, 0, "10 minutes away counts as the long break")
        XCTAssertEqual(loggedEvents(since: mark, [.breakSkipped, .breakCompleted]), [], "already logged as completed; pausing adds nothing")
    }

    /// The countdown reaching 0 on the tick a scheduled break starts must not
    /// start a second break on top of it (calendar off), or smart-pause the
    /// scheduled break for an event in progress (calendar on).
    func testScheduledBreakOnTheSameTickAsTheCountdownStartsOnce() {
        settings.shortBreakDuration = 20
        bm.resetForTesting()

        // Scheduled for this minute and the next, in case the clock rolls over.
        func scheduleNow() {
            let now = Date()
            settings.scheduledBreaks = [now, now.addingTimeInterval(60)].map { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                return ScheduledBreak(name: "Stretch", hour: c.hour!, minute: c.minute!,
                                      durationSeconds: 45, activeDays: Set(1...7))
            }
        }

        bm.postponeBreak(seconds: 1)
        scheduleNow()
        let mark = statsMark
        bm.tick()
        XCTAssertEqual(bm.state, .onBreak(isLong: false))
        XCTAssertEqual(bm.currentBreakDuration, 45, "the scheduled break is the one running")
        XCTAssertEqual(loggedEvents(since: mark, [.breakStarted]).count, 1, "exactly one break starts")

        settings.scheduledBreaks = []
        bm.resetForTesting()
        useCalendar([calendarEvent(-10, 30)], leadMinutes: 0) // in progress
        bm.postponeBreak(seconds: 1)
        scheduleNow()
        bm.tick()
        XCTAssertEqual(bm.state, .onBreak(isLong: false), "the scheduled break isn't smart-paused out from under itself")
        XCTAssertEqual(bm.currentBreakDuration, 45)
    }
}

@MainActor
private final class FakeCalendarSource: CalendarEventSource {
    var access: CalendarAccess = .granted
    let allEvents: [CalendarEvent]

    init(_ events: [CalendarEvent]) { allEvents = events }

    func requestAccess() async -> CalendarAccess { access }
    func calendars() -> [CalendarInfo] { [] }
    func events(from start: Date, to end: Date) -> [CalendarEvent] {
        allEvents.filter { $0.end > start && $0.start < end }
    }
}
