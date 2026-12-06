import XCTest
@testable import glance

/// Tests for custom wellness reminders: the pure `CustomReminderScheduler`
/// (driven by a fake clock, no timers), the `CustomReminder` model and its
/// JSON persistence, and the 5-reminder cap.
@MainActor
final class CustomReminderTests: XCTestCase {

    /// Every UserDefaults(.standard) key a test in this file touches.
    private static let settingsKeys = ["customReminders"]

    private final class TestClock {
        var now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        func advance(_ seconds: TimeInterval) { now += seconds }
    }

    private var clock: TestClock!
    private var scheduler: CustomReminderScheduler!
    private var sandbox: UserDefaultsSandbox!

    override func setUp() {
        super.setUp()
        clock = TestClock()
        let clock = self.clock!
        scheduler = CustomReminderScheduler(clock: { clock.now })
        sandbox = UserDefaultsSandbox()
        sandbox.track(Self.settingsKeys)
    }

    override func tearDown() {
        sandbox.restoreAll()
        super.tearDown()
    }

    /// Advances the clock `minutes` times by one minute, ticking with
    /// `activity` after each step, and returns the minute (1-based) at which
    /// each reminder fired.
    @discardableResult
    private func run(minutes: Int, _ activity: CustomReminderScheduler.Activity = .active) -> [(minute: Int, title: String)] {
        var fired: [(Int, String)] = []
        for minute in 1...minutes {
            clock.advance(60)
            for reminder in scheduler.tick(activity) {
                fired.append((minute, reminder.title))
            }
        }
        return fired
    }

    private func reminder(_ title: String, every minutes: Int, enabled: Bool = true) -> CustomReminder {
        CustomReminder(title: title, intervalMinutes: minutes, enabled: enabled)
    }

    // MARK: - Firing cadence

    func testFiresOnItsIntervalWhileWorking() {
        scheduler.update([reminder("Water", every: 10)])
        _ = scheduler.tick(.active) // baseline

        let fired = run(minutes: 35)
        XCTAssertEqual(fired.map(\.minute), [10, 20, 30])
        XCTAssertEqual(fired.map(\.title), ["Water", "Water", "Water"])
    }

    func testRemindersKeepIndependentCadences() {
        scheduler.update([reminder("Breathe", every: 5), reminder("Stretch", every: 15)])
        _ = scheduler.tick(.active)

        let fired = run(minutes: 15)
        XCTAssertEqual(fired.filter { $0.title == "Breathe" }.map(\.minute), [5, 10, 15])
        XCTAssertEqual(fired.filter { $0.title == "Stretch" }.map(\.minute), [15])
        // Same-tick reminders come back in list order.
        XCTAssertEqual(fired.suffix(2).map(\.title), ["Breathe", "Stretch"])
    }

    func testOverdueReminderFiresOnceWithoutCatchUpBurst() {
        let clock = self.clock!
        scheduler = CustomReminderScheduler(clock: { clock.now }, maxTickGap: .infinity)
        let water = reminder("Water", every: 10)
        scheduler.update([water])
        _ = scheduler.tick(.active)

        clock.advance(35 * 60)
        XCTAssertEqual(scheduler.tick(.active).count, 1)
        // Fired once, then a full interval from now.
        XCTAssertEqual(scheduler.timeRemaining(for: water.id), 10 * 60)
    }

    // MARK: - Disabled reminders

    func testDisabledReminderNeverFires() {
        let off = reminder("Off", every: 5, enabled: false)
        scheduler.update([off, reminder("On", every: 5)])
        _ = scheduler.tick(.active)

        XCTAssertNil(scheduler.timeRemaining(for: off.id))
        XCTAssertEqual(Set(run(minutes: 20).map(\.title)), ["On"])
    }

    func testReEnablingStartsAFreshInterval() {
        var water = reminder("Water", every: 10)
        scheduler.update([water])
        _ = scheduler.tick(.active)
        run(minutes: 8)

        water.enabled = false
        scheduler.update([water])
        run(minutes: 5)
        water.enabled = true
        scheduler.update([water])

        let fired = run(minutes: 10)
        XCTAssertEqual(fired.map(\.minute), [10])
    }

    // MARK: - Edits

    func testEditResetsNextFireTime() {
        var water = reminder("Water", every: 10)
        scheduler.update([water])
        _ = scheduler.tick(.active)
        run(minutes: 8)
        XCTAssertEqual(scheduler.timeRemaining(for: water.id), 2 * 60)

        water.intervalMinutes = 15
        scheduler.update([water])
        XCTAssertEqual(scheduler.nextFireDate(for: water.id), clock.now + 15 * 60)

        let fired = run(minutes: 16)
        XCTAssertEqual(fired.map(\.minute), [15])
    }

    func testEditingTitleOrSoundAlsoRestartsCountdown() {
        var water = reminder("Water", every: 10)
        scheduler.update([water])
        _ = scheduler.tick(.active)
        run(minutes: 6)

        water.title = "Hydrate"
        water.soundName = nil
        scheduler.update([water])
        XCTAssertEqual(scheduler.timeRemaining(for: water.id), 10 * 60)
    }

    func testEditingOneReminderLeavesOthersOnTrack() {
        var water = reminder("Water", every: 10)
        let breathe = reminder("Breathe", every: 10)
        scheduler.update([water, breathe])
        _ = scheduler.tick(.active)
        run(minutes: 4)

        water.message = "Glass of water"
        scheduler.update([water, breathe])

        XCTAssertEqual(scheduler.timeRemaining(for: breathe.id), 6 * 60)
        XCTAssertEqual(scheduler.timeRemaining(for: water.id), 10 * 60)
    }

    func testDeletedReminderIsUnscheduled() {
        let water = reminder("Water", every: 10)
        scheduler.update([water])
        scheduler.update([])
        XCTAssertNil(scheduler.timeRemaining(for: water.id))
        XCTAssertTrue(run(minutes: 20).isEmpty)
    }

    // MARK: - Pause / idle

    func testPauseHoldsTheCountdown() {
        scheduler.update([reminder("Water", every: 10)])
        _ = scheduler.tick(.active)
        run(minutes: 4)

        XCTAssertTrue(run(minutes: 30, .suspended).isEmpty)

        // Picks up with 6 minutes left, not a fresh 10 and not "already due".
        XCTAssertEqual(run(minutes: 6).map(\.minute), [6])
    }

    func testIdleRestartsTheCountdown() {
        scheduler.update([reminder("Water", every: 10)])
        _ = scheduler.tick(.active)
        run(minutes: 8)

        run(minutes: 3, .away)

        let fired = run(minutes: 10)
        XCTAssertEqual(fired.map(\.minute), [10])
    }

    func testLongGapBetweenTicksCountsAsAway() {
        let water = reminder("Water", every: 10)
        scheduler.update([water])
        _ = scheduler.tick(.active)
        run(minutes: 8)

        // Mac asleep for an hour: the first tick after wake reports .active
        // before BreakManager has caught up.
        clock.advance(60 * 60)
        XCTAssertTrue(scheduler.tick(.active).isEmpty)
        XCTAssertEqual(scheduler.timeRemaining(for: water.id), 10 * 60)
    }

    func testRestartAllResetsEveryCountdown() {
        let water = reminder("Water", every: 10)
        scheduler.update([water])
        _ = scheduler.tick(.active)
        run(minutes: 7)

        scheduler.restartAll()
        XCTAssertEqual(scheduler.timeRemaining(for: water.id), 10 * 60)
    }

    func testActivityFollowsBreakState() {
        typealias Activity = CustomReminderScheduler.Activity
        XCTAssertEqual(Activity(.working), .active)
        XCTAssertEqual(Activity(.reminding), .active)
        XCTAssertEqual(Activity(.onBreak(isLong: false)), .suspended)
        XCTAssertEqual(Activity(.paused), .suspended)
        XCTAssertEqual(Activity(.smartPaused(reason: "Meeting")), .suspended)
        XCTAssertEqual(Activity(.idle), .away)
        XCTAssertEqual(Activity(.outsideSchedule), .away)
    }

    // MARK: - Cap

    func testListIsCappedAtFiveReminders() {
        var list: [CustomReminder] = []
        for i in 1...CustomReminder.maxCount {
            XCTAssertTrue(list.upsert(reminder("R\(i)", every: 30)))
        }
        XCTAssertFalse(list.hasRoomForCustomReminder)

        let sixth = reminder("R6", every: 30)
        XCTAssertFalse(list.upsert(sixth))
        XCTAssertEqual(list.count, 5)
        XCTAssertFalse(list.contains { $0.id == sixth.id })

        // Editing an existing reminder still works at the cap.
        var edited = list[2]
        edited.title = "Edited"
        XCTAssertTrue(list.upsert(edited))
        XCTAssertEqual(list[2].title, "Edited")
        XCTAssertEqual(list.count, 5)
    }

    // MARK: - Model & persistence

    func testIntervalIsClampedToBounds() {
        XCTAssertEqual(CustomReminder(intervalMinutes: 1).intervalMinutes, 5)
        XCTAssertEqual(CustomReminder(intervalMinutes: 1_000).intervalMinutes, 240)
        var r = CustomReminder(intervalMinutes: 30)
        r.intervalMinutes = 0
        XCTAssertEqual(r.interval, 5 * 60)
    }

    func testPresetsAreValid() {
        let presets = CustomReminder.Preset.allCases.map { $0.makeReminder() }
        XCTAssertEqual(presets.map(\.title), ["Drink water", "Stretch", "Breathe", "Stand up"])
        for preset in presets {
            XCTAssertTrue(preset.enabled)
            XCTAssertTrue(CustomReminder.intervalRange.contains(preset.intervalMinutes))
            XCTAssertTrue(CustomReminder.iconChoices.contains(preset.icon))
            XCTAssertFalse(preset.message.isEmpty)
        }
        // Each tap makes a distinct reminder.
        XCTAssertNotEqual(CustomReminder.Preset.stretch.makeReminder().id,
                          CustomReminder.Preset.stretch.makeReminder().id)
    }

    func testRoundTripKeepsEveryFieldIncludingNoSound() throws {
        let original = CustomReminder(title: "Breathe", message: "Slowly", icon: "wind",
                                      intervalMinutes: 45, soundName: nil, enabled: false)
        let decoded = try JSONDecoder().decode(CustomReminder.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
        XCTAssertNil(decoded.soundName)
    }

    func testDecodesRemindersSavedByTheFirstVersion() throws {
        let id = UUID()
        let json = """
        [{"id":"\(id.uuidString)","name":"Water","message":"Drink","intervalMinutes":20,"soundEnabled":true,"enabled":true},
         {"id":"\(UUID().uuidString)","name":"Quiet","message":"","intervalMinutes":1,"soundEnabled":false,"enabled":false}]
        """
        let decoded = try JSONDecoder().decode([CustomReminder].self, from: Data(json.utf8))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].id, id)
        XCTAssertEqual(decoded[0].title, "Water")
        XCTAssertEqual(decoded[0].icon, CustomReminder.defaultIcon)
        XCTAssertEqual(decoded[0].soundName, CustomReminder.defaultSound)
        XCTAssertEqual(decoded[1].soundName, nil)
        XCTAssertEqual(decoded[1].intervalMinutes, 5)
        XCTAssertFalse(decoded[1].enabled)
    }

    func testSettingsPersistRemindersUnderOneKey() {
        let settings = AppSettings.shared
        let reminders = [CustomReminder.Preset.drinkWater.makeReminder(),
                         CustomReminder(title: "Eye drops", icon: "eye", intervalMinutes: 120, soundName: "bell")]
        settings.customReminders = reminders

        XCTAssertNotNil(UserDefaults.standard.data(forKey: "customReminders"))
        XCTAssertEqual(settings.customReminders, reminders)
    }
}
