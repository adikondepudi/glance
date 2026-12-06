import XCTest
import Combine
@testable import glance

/// `BreakManager`'s side of break mirroring: `onLocalEvent` fires exactly
/// once per transition, and `applyRemote` changes state without reporting
/// anything back. Same hosted-test discipline as `BreakManagerTests`.
@MainActor
final class BreakMirroringTests: XCTestCase {
    /// Counts break overlays put up while it's alive.
    private final class OverlayCounter {
        private(set) var count = 0
        private var subscription: AnyCancellable?

        init() {
            subscription = NotificationCenter.default.publisher(for: .showBreakOverlay)
                .sink { [weak self] _ in self?.count += 1 }
        }
    }

    private static let settingsKeys: [String] = [
        "shortBreakInterval", "shortBreakDuration",
        "longBreakEnabled", "longBreakInterval", "longBreakDuration", "movementBreaksEnabled",
        "timerModeRaw", "skipDifficulty", "maxPostponesPerDay",
        "delayWhileTyping", "lockOnBreak", "keepBreakUntilEnded",
        "allowEarlyEnd", "earlyEndThreshold", "showPreBreakReminder", "preBreakReminderSeconds",
        "playSoundOnBreakStart", "playSoundOnBreakEnd",
        "playSoundShortBreakStart", "playSoundShortBreakEnd",
        "playSoundLongBreakStart", "playSoundLongBreakEnd",
        "officeHours", "scheduledBreaks", "automations", "customMessages",
        "focusSyncEnabled", "resetWellnessAfterBreak", "calendarPauseEnabled",
    ]

    private static let redirectStatsToScratch: Void = {
        if StatsManager.statsDirectoryOverrideForTesting == nil {
            StatsManager.statsDirectoryOverrideForTesting = FileManager.default.temporaryDirectory
                .appendingPathComponent("glanceTests-stats-\(UUID().uuidString)", isDirectory: true)
        }
    }()

    private var sandbox: UserDefaultsSandbox!
    private var settings: AppSettings!
    private var bm: BreakManager!
    private var published: [BreakLocalEvent] = []

    override func setUp() {
        super.setUp()
        _ = Self.redirectStatsToScratch
        settings = AppSettings.shared
        sandbox = UserDefaultsSandbox()
        sandbox.track(Self.settingsKeys)

        settings.shortBreakInterval = 20
        settings.shortBreakDuration = 20
        settings.longBreakEnabled = false
        settings.longBreakDuration = 300
        settings.movementBreaksEnabled = false
        settings.timerModeRaw = TimerMode.interval.rawValue
        settings.skipDifficultyRaw = SkipDifficulty.casual.rawValue
        settings.maxPostponesPerDay = 0
        settings.delayWhileTyping = false
        settings.lockOnBreak = false
        settings.keepBreakUntilEnded = false
        settings.allowEarlyEnd = true
        settings.earlyEndThreshold = 0
        settings.showPreBreakReminder = false
        settings.playSoundOnBreakStart = false
        settings.playSoundOnBreakEnd = false
        settings.playSoundShortBreakStart = false
        settings.playSoundShortBreakEnd = false
        settings.playSoundLongBreakStart = false
        settings.playSoundLongBreakEnd = false
        settings.officeHours = OfficeHoursSchedule()
        settings.scheduledBreaks = []
        settings.automations = []
        settings.customMessages = ["Look at something 20 feet away"]
        settings.focusSyncEnabled = false
        settings.resetWellnessAfterBreak = false
        settings.calendarPauseEnabled = false

        bm = BreakManager.shared
        bm.resetForTesting()
        published = []
        bm.onLocalEvent = { [unowned self] in self.published.append($0) }
    }

    override func tearDown() {
        bm.resetForTesting()
        XCTAssertNil(bm.onLocalEvent, "resetForTesting clears the hook")
        sandbox.restoreAll()
        bm = nil
        settings = nil
        sandbox = nil
        super.tearDown()
    }

    private var statsEvents: [StatsEventType] {
        StatsManager.shared.todayStats.events.map(\.type)
    }

    private func breakTicks(_ count: Int) {
        for _ in 0..<count { bm.breakTick() }
    }

    // MARK: - onLocalEvent

    func testStartAndCompletionFireOnceEach() throws {
        bm.startBreakNow()
        let id = try XCTUnwrap(bm.runningBreak?.id)
        XCTAssertEqual(published, [.breakStarted(id: id, isLong: false, duration: 20, remaining: 20,
                                                 message: "Look at something 20 feet away")])

        breakTicks(19)
        XCTAssertEqual(published.count, 1, "ticks aren't transitions")
        breakTicks(1)
        XCTAssertEqual(bm.state, .working)
        XCTAssertNil(bm.runningBreak)
        XCTAssertEqual(published.last, .breakEnded(id: id, ending: .completed))
        XCTAssertEqual(published.count, 2)
        breakTicks(5)
        bm.runWatchdogForTesting()
        XCTAssertEqual(published.count, 2)
    }

    func testEachWayOfEndingReportsItsOwnEnding() throws {
        bm.startBreakNow()
        var id = try XCTUnwrap(bm.runningBreak?.id)
        bm.skipCurrentBreak()
        XCTAssertEqual(published.last, .breakEnded(id: id, ending: .skipped))

        bm.startBreakNow()
        id = try XCTUnwrap(bm.runningBreak?.id)
        breakTicks(5)
        bm.endBreakEarly()
        XCTAssertEqual(published.last, .breakEnded(id: id, ending: .endedEarly))

        bm.startBreakNow()
        id = try XCTUnwrap(bm.runningBreak?.id)
        bm.pauseByUser()
        XCTAssertEqual(published.last, .breakEnded(id: id, ending: .paused))
        bm.resumeByUser()

        XCTAssertEqual(published.filter { if case .breakEnded = $0 { return true }; return false }.count, 3)
        XCTAssertEqual(published.filter { if case .breakStarted = $0 { return true }; return false }.count, 3)
    }

    func testKeptUpBreakReportsCompletionThenBackToWork() throws {
        settings.keepBreakUntilEnded = true
        bm.startBreakNow()
        let id = try XCTUnwrap(bm.runningBreak?.id)
        breakTicks(20)
        XCTAssertTrue(bm.isAwaitingBackToWork)
        XCTAssertEqual(published.last, .breakEnded(id: id, ending: .completed))
        breakTicks(3)
        bm.runWatchdogForTesting()

        bm.skipCurrentBreak() // on a finished break this is Back to work
        XCTAssertEqual(published.last, .breakEnded(id: id, ending: .backToWork))
        XCTAssertEqual(published.count, 3)
    }

    func testSnoozeAndMakeItQuickReportTheNewTimeLeft() throws {
        settings.longBreakEnabled = true
        bm.startLongBreakNow()
        let id = try XCTUnwrap(bm.runningBreak?.id)
        breakTicks(10)

        bm.snoozeBreak(extraSeconds: 60)
        XCTAssertEqual(published.last, .breakExtended(id: id, remaining: 350))

        breakTicks(5)
        bm.makeCurrentBreakQuick() // 20 s short break, 15 s in
        XCTAssertEqual(published.last, .breakShortened(id: id, remaining: 5))

        breakTicks(5)
        XCTAssertEqual(published.last, .breakEnded(id: id, ending: .completed))
        XCTAssertEqual(published.count, 4)
    }

    func testMakingAnOverrunBreakQuickShortensThenCompletes() throws {
        settings.longBreakEnabled = true
        bm.startLongBreakNow()
        let id = try XCTUnwrap(bm.runningBreak?.id)
        breakTicks(30)
        bm.makeCurrentBreakQuick()
        XCTAssertEqual(Array(published.dropFirst()), [.breakShortened(id: id, remaining: 0),
                                                      .breakEnded(id: id, ending: .completed)])
    }

    // MARK: - applyRemote

    func testRemoteBreakShowsWithTheSendersTimeLeftAndIsNotReportedBack() throws {
        let overlays = OverlayCounter()
        let startsBefore = statsEvents.filter { $0 == .breakStarted }.count
        let id = UUID()

        bm.applyRemote(.start(id: id, isLong: false, duration: 20, remaining: 12, message: "Blink"))

        XCTAssertEqual(bm.state, .onBreak(isLong: false))
        XCTAssertEqual(bm.runningBreak, RunningBreak(id: id, isLong: false, duration: 20, remaining: 12,
                                                     message: "Blink", isAwaitingBackToWork: false))
        XCTAssertEqual(bm.formattedBreakTimeRemaining, "12s")
        XCTAssertEqual(overlays.count, 1)
        XCTAssertEqual(statsEvents.filter { $0 == .breakStarted }.count, startsBefore + 1, "this Mac showed it, so it counts it")

        bm.applyRemote(.extend(id: id, remaining: 70))
        XCTAssertEqual(bm.runningBreak?.remaining, 70)
        bm.applyRemote(.shorten(id: id, remaining: 4))
        XCTAssertEqual(bm.runningBreak?.remaining, 4)
        bm.applyRemote(.end(id: id, ending: .endedEarly))
        XCTAssertEqual(bm.state, .working)
        XCTAssertTrue(published.isEmpty, "nothing applied from another Mac is published again")

        // Its own countdown finishing is this Mac's transition, though.
        bm.applyRemote(.start(id: id, isLong: false, duration: 20, remaining: 2, message: "Blink"))
        breakTicks(2)
        XCTAssertEqual(published, [.breakEnded(id: id, ending: .completed)])
    }

    func testRemoteStartOnlyWhileWorking() {
        let id = UUID()
        bm.pauseByUser()
        bm.applyRemote(.start(id: id, isLong: false, duration: 20, remaining: 20, message: ""))
        XCTAssertEqual(bm.state, .paused)

        bm.resumeByUser()
        bm.startBreakNow()
        let own = bm.runningBreak?.id
        bm.applyRemote(.start(id: id, isLong: true, duration: 300, remaining: 300, message: ""))
        XCTAssertEqual(bm.runningBreak?.id, own, "a start never replaces a break; adopt does")

        bm.skipCurrentBreak()
        settings.showPreBreakReminder = true
        settings.preBreakReminderSeconds = 10
        bm.resetForTesting()
        for _ in 0..<(20 * 60 - 5) { bm.tick() }
        XCTAssertEqual(bm.state, .reminding)
        bm.applyRemote(.start(id: id, isLong: false, duration: 20, remaining: 20, message: ""))
        XCTAssertEqual(bm.runningBreak?.id, id, "the heads-up gives way")
        XCTAssertFalse(bm.currentMessage.isEmpty, "an empty message falls back to this Mac's own")
    }

    func testRemoteSkipIsHonoredEvenWhenThisMacIsHardcore() {
        settings.skipDifficultyRaw = SkipDifficulty.hardcore.rawValue
        let id = UUID()
        bm.applyRemote(.start(id: id, isLong: false, duration: 20, remaining: 20, message: ""))
        bm.skipCurrentBreak()
        XCTAssertEqual(bm.runningBreak?.id, id, "this Mac's own rules still apply to its own controls")

        let skipsBefore = statsEvents.filter { $0 == .breakSkipped }.count
        bm.applyRemote(.end(id: UUID(), ending: .skipped))
        XCTAssertEqual(bm.runningBreak?.id, id, "an end for another break is ignored")
        bm.applyRemote(.end(id: id, ending: .skipped))
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.breaksSkippedCount, 1)
        XCTAssertEqual(statsEvents.filter { $0 == .breakSkipped }.count, skipsBefore + 1)
        XCTAssertTrue(published.isEmpty)
    }

    func testRemoteCompletionFollowsThisMacsKeepUpSetting() {
        settings.keepBreakUntilEnded = true
        let id = UUID()
        bm.applyRemote(.start(id: id, isLong: false, duration: 20, remaining: 20, message: ""))
        breakTicks(19)
        bm.applyRemote(.end(id: id, ending: .completed))
        XCTAssertTrue(bm.isAwaitingBackToWork)
        XCTAssertEqual(bm.shortBreakCount, 1)

        bm.applyRemote(.end(id: id, ending: .completed))
        XCTAssertEqual(bm.shortBreakCount, 1, "completing twice counts once")
        bm.applyRemote(.end(id: id, ending: .backToWork))
        XCTAssertEqual(bm.state, .working)
        XCTAssertTrue(published.isEmpty)
    }

    func testRemotePauseTakesTheBreakDownWithoutPausingThisMac() {
        let id = UUID()
        bm.applyRemote(.start(id: id, isLong: false, duration: 20, remaining: 20, message: ""))
        bm.applyRemote(.end(id: id, ending: .paused))
        XCTAssertEqual(bm.state, .working)
        XCTAssertEqual(bm.secondsUntilBreak, 20 * 60)
        XCTAssertEqual(bm.shortBreakCount, 0)
        XCTAssertTrue(published.isEmpty)
    }

    func testAdoptKeepsTheOverlayAndTheStatsEntry() throws {
        let overlays = OverlayCounter()
        bm.startBreakNow()
        let startsAfterOwn = statsEvents.filter { $0 == .breakStarted }.count
        let winner = UUID()

        bm.applyRemote(.adopt(id: winner, duration: 25, remaining: 24))

        XCTAssertEqual(bm.runningBreak?.id, winner)
        XCTAssertEqual(bm.runningBreak?.remaining, 24)
        XCTAssertEqual(overlays.count, 1)
        XCTAssertEqual(statsEvents.filter { $0 == .breakStarted }.count, startsAfterOwn)

        bm.skipCurrentBreak()
        XCTAssertEqual(published.last, .breakEnded(id: winner, ending: .skipped),
                       "later transitions carry the adopted ID")
    }
}
