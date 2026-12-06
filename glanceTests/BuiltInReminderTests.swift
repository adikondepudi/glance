import XCTest
@testable import glance

/// Tests for the built-in blink and posture reminders: the pure
/// `BuiltInReminderScheduler` with a fake clock, and `WellnessManager`'s
/// wiring to their settings via its tick hook (nothing is delivered).
@MainActor
final class BuiltInReminderTests: XCTestCase {

    /// Every UserDefaults(.standard) key a test in this file touches.
    private static let settingsKeys = [
        "blinkReminderEnabled", "blinkReminderInterval",
        "postureReminderEnabled", "postureReminderInterval",
        "customReminders",
    ]

    private var now = Date(timeIntervalSinceReferenceDate: 2_000_000)
    private var scheduler: BuiltInReminderScheduler!
    private var sandbox: UserDefaultsSandbox!
    private var settings: AppSettings!
    private var wellness: WellnessManager!

    override func setUp() {
        super.setUp()
        scheduler = BuiltInReminderScheduler(clock: { Date.distantPast })
        sandbox = UserDefaultsSandbox()
        sandbox.track(Self.settingsKeys)
        settings = AppSettings.shared
        settings.customReminders = []
        wellness = WellnessManager.shared
        // Keep the app's real reminder timer from delivering or advancing
        // anything while tests drive WellnessManager by hand.
        BreakManager.disableAutomaticTimersForTesting = true
    }

    override func tearDown() {
        sandbox.restoreAll()
        wellness.resetTimers()
        super.tearDown()
    }

    // MARK: - Helpers

    /// Ticks the pure scheduler once a minute for `minutes` minutes and
    /// returns (minute, kind) for everything that fired.
    @discardableResult
    private func run(minutes: Int, _ activity: ReminderActivity = .active) -> [(minute: Int, kind: BuiltInReminder.Kind)] {
        var fired: [(Int, BuiltInReminder.Kind)] = []
        for minute in 1...minutes {
            now += 60
            for reminder in scheduler.tick(activity, at: now) {
                fired.append((minute, reminder.kind))
            }
        }
        return fired
    }

    /// Same, through WellnessManager (which re-reads settings every tick).
    @discardableResult
    private func runManager(minutes: Int, _ activity: ReminderActivity = .active) -> [(minute: Int, kind: BuiltInReminder.Kind)] {
        var fired: [(Int, BuiltInReminder.Kind)] = []
        for minute in 1...minutes {
            now += 60
            for kind in wellness.tickForTesting(activity, at: now).builtIns {
                fired.append((minute, kind))
            }
        }
        return fired
    }

    /// Restarts the manager's countdowns and pins its last tick to `now`.
    private func startManager() {
        wellness.resetTimers()
        _ = wellness.tickForTesting(.away, at: now)
    }

    private func minutes(_ fired: [(minute: Int, kind: BuiltInReminder.Kind)], _ kind: BuiltInReminder.Kind) -> [Int] {
        fired.filter { $0.kind == kind }.map(\.minute)
    }

    // MARK: - Scheduler: cadence and gating

    func testBlinkAndPostureFireOnTheirIntervals() {
        scheduler.update([.blink(every: 10), .posture(every: 30)])
        _ = scheduler.tick(.active, at: now)

        let fired = run(minutes: 30)
        XCTAssertEqual(minutes(fired, .blink), [10, 20, 30])
        XCTAssertEqual(minutes(fired, .posture), [30])
    }

    func testDisabledBuiltInNeverFires() {
        scheduler.update([.blink(every: 5, enabled: false), .posture(every: 15)])
        _ = scheduler.tick(.active, at: now)

        XCTAssertNil(scheduler.timeRemaining(for: .blink))
        XCTAssertEqual(minutes(run(minutes: 30), .blink), [])
    }

    func testBuiltInsHoldWhilePausedSmartPausedOrOnBreak() {
        let holdingStates: [BreakState] = [.paused, .smartPaused(reason: "Meeting"), .onBreak(isLong: false)]
        for state in holdingStates {
            scheduler = BuiltInReminderScheduler(clock: { Date.distantPast })
            scheduler.update([.blink(every: 10)])
            _ = scheduler.tick(.active, at: now)
            run(minutes: 4)

            XCTAssertTrue(run(minutes: 20, ReminderActivity(state)).isEmpty, "\(state) should hold")
            XCTAssertEqual(minutes(run(minutes: 6), .blink), [6], "\(state) should resume with 6 minutes left")
        }
    }

    func testBuiltInsRestartAfterIdleOrOutsideSchedule() {
        for state in [BreakState.idle, .outsideSchedule] {
            scheduler = BuiltInReminderScheduler(clock: { Date.distantPast })
            scheduler.update([.blink(every: 10)])
            _ = scheduler.tick(.active, at: now)
            run(minutes: 8)

            XCTAssertTrue(run(minutes: 2, ReminderActivity(state)).isEmpty)
            XCTAssertEqual(minutes(run(minutes: 10), .blink), [10], "\(state) should restart the countdown")
        }
    }

    func testBuiltInsRestartAfterSleep() {
        scheduler.update([.blink(every: 10), .posture(every: 30)])
        _ = scheduler.tick(.active, at: now)
        run(minutes: 8)

        now += 3 * 60 * 60
        XCTAssertTrue(scheduler.tick(.active, at: now).isEmpty)
        XCTAssertEqual(scheduler.timeRemaining(for: .blink), 10 * 60)
        XCTAssertEqual(scheduler.timeRemaining(for: .posture), 30 * 60)
    }

    // MARK: - WellnessManager wiring

    func testCurrentReadsTheExistingSettingsKeys() {
        settings.blinkReminderEnabled = true
        settings.blinkReminderInterval = 15
        settings.postureReminderEnabled = false
        settings.postureReminderInterval = 45

        XCTAssertEqual(BuiltInReminder.current(from: settings), [.blink(every: 15), .posture(every: 45, enabled: false)])
    }

    func testManagerFiresBuiltInsFromSettings() {
        settings.blinkReminderEnabled = true
        settings.blinkReminderInterval = 5
        settings.postureReminderEnabled = false
        startManager()

        let fired = runManager(minutes: 15)
        XCTAssertEqual(minutes(fired, .blink), [5, 10, 15])
        XCTAssertEqual(minutes(fired, .posture), [])
    }

    func testManagerHoldsBuiltInsWhileSuspended() {
        settings.blinkReminderEnabled = true
        settings.blinkReminderInterval = 10
        settings.postureReminderEnabled = false
        startManager()
        runManager(minutes: 7)

        XCTAssertTrue(runManager(minutes: 15, ReminderActivity(.paused)).isEmpty)
        XCTAssertEqual(minutes(runManager(minutes: 3), .blink), [3])
    }

    func testSettingChangedOutsideTheTabIsPickedUpOnTheNextTick() {
        // Onboarding flips these toggles without calling WellnessManager.
        settings.blinkReminderEnabled = false
        settings.postureReminderEnabled = false
        settings.postureReminderInterval = 15
        startManager()
        runManager(minutes: 3)
        XCTAssertNil(wellness.timeRemainingForTesting(.posture))

        settings.postureReminderEnabled = true
        XCTAssertEqual(minutes(runManager(minutes: 15), .posture), [15])
    }

    func testChangingOneBuiltInRestartsOnlyThatOne() {
        settings.blinkReminderEnabled = true
        settings.blinkReminderInterval = 10
        settings.postureReminderEnabled = true
        settings.postureReminderInterval = 30
        let water = CustomReminder(title: "Water", intervalMinutes: 10)
        settings.customReminders = [water]
        startManager()
        runManager(minutes: 6)

        settings.blinkReminderInterval = 15
        wellness.builtInRemindersDidChange()

        XCTAssertEqual(wellness.timeRemainingForTesting(.blink), 15 * 60)
        XCTAssertEqual(wellness.timeRemainingForTesting(.posture), 24 * 60)
        XCTAssertEqual(wellness.timeRemainingForTesting(customReminder: water.id), 4 * 60)
    }
}
