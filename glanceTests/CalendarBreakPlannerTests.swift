import XCTest
@testable import glance

/// Pure tests for `CalendarBreakPlanner.decide` and `CalendarEvent.countsAsBusy`
/// — fixed dates, no EventKit, no UserDefaults.
final class CalendarBreakPlannerTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
    private func minutes(_ m: Double) -> TimeInterval { m * 60 }

    /// A busy event from `start` to `end`, in minutes after t0.
    private func event(_ start: Double, _ end: Double) -> CalendarEvent {
        CalendarEvent(start: at(minutes(start)), end: at(minutes(end)))
    }

    private func decide(
        _ events: [CalendarEvent],
        now: TimeInterval = 0,
        due: TimeInterval,
        duration: Int = 20,
        lead: Int = 300,
        notBefore: TimeInterval? = nil,
        allowEarlyStart: Bool = true
    ) -> CalendarBreakPlanner.Decision {
        CalendarBreakPlanner.decide(
            events: events,
            now: at(now),
            secondsUntilBreak: Int(due - now),
            breakDuration: duration,
            leadSeconds: lead,
            notBefore: notBefore.map(at),
            allowEarlyStart: allowEarlyStart
        )
    }

    // MARK: - Nothing to do

    func testNoEventsProceeds() {
        XCTAssertEqual(decide([], due: minutes(20)), .proceed)
    }

    func testBreakWellBeforeTheWindowProceeds() {
        // Event at 30, window opens at 25; break due at 20 and over by 20:20.
        XCTAssertEqual(decide([event(30, 60)], due: minutes(20)), .proceed)
    }

    func testBreakDueAtEventStartIsLeftToTheEventPause() {
        XCTAssertEqual(decide([event(20, 50)], due: minutes(20)), .proceed)
    }

    func testBreakDueDuringEventIsLeftToTheEventPause() {
        XCTAssertEqual(decide([event(10, 50)], due: minutes(20)), .proceed)
    }

    func testPastEventsAreIgnored() {
        XCTAssertEqual(decide([event(-60, -1)], due: minutes(20)), .proceed)
    }

    // MARK: - Event in progress

    func testEventInProgressHoldsUntilItEnds() {
        XCTAssertEqual(decide([event(-5, 25)], due: minutes(20)), .inEvent(until: at(minutes(25))))
    }

    func testEventStartingNowCountsAsInProgress() {
        XCTAssertEqual(decide([event(0, 30)], due: minutes(20)), .inEvent(until: at(minutes(30))))
    }

    func testEventEndingNowIsNoLongerInProgress() {
        XCTAssertEqual(decide([event(-30, 0)], due: minutes(20)), .proceed)
    }

    func testOverlappingEventsHoldUntilTheLatestEnd() {
        XCTAssertEqual(decide([event(-10, 15), event(-5, 40)], due: minutes(20)), .inEvent(until: at(minutes(40))))
    }

    func testInProgressEventStillPausesWhenLeadIsOff() {
        XCTAssertEqual(decide([event(-5, 25)], due: minutes(20), lead: 0), .inEvent(until: at(minutes(25))))
    }

    // MARK: - Start early

    func testBreakDueInWindowStartsWhenTheWindowOpens() {
        // Event at 23, window opens at 18; break due at 20.
        XCTAssertEqual(decide([event(23, 60)], due: minutes(20)), .startEarly(at: at(minutes(18))))
    }

    func testStartEarlyIsStableOnceApplied() {
        // After the countdown is brought forward to the window's opening, the
        // planner keeps asking for the same moment rather than drifting.
        let events = [event(23, 60)]
        XCTAssertEqual(decide(events, due: minutes(18)), .startEarly(at: at(minutes(18))))
        XCTAssertEqual(decide(events, now: minutes(10), due: minutes(18)), .startEarly(at: at(minutes(18))))
    }

    func testBreakDueExactlyAtWindowOpeningStartsThen() {
        XCTAssertEqual(decide([event(25, 60)], due: minutes(20)), .startEarly(at: at(minutes(20))))
    }

    func testBreakDueOneSecondBeforeEventStartsEarly() {
        XCTAssertEqual(decide([event(20, 60)], due: minutes(20) - 1), .startEarly(at: at(minutes(15))))
    }

    func testAlreadyInsideWindowStartsNow() {
        // Event added at the last minute: 3 minutes away, break due in 2.
        XCTAssertEqual(decide([event(3, 30)], due: minutes(2)), .startEarly(at: at(0)))
    }

    func testBreakExactlyFillingTheWindowStillStartsEarly() {
        // A 5-minute long break with a 5-minute lead finishes right at the start.
        XCTAssertEqual(decide([event(23, 60)], due: minutes(20), duration: 300), .startEarly(at: at(minutes(18))))
    }

    func testLongerLeadOpensTheWindowSooner() {
        XCTAssertEqual(decide([event(30, 60)], due: minutes(20), lead: 900), .startEarly(at: at(minutes(15))))
    }

    func testOnlyTheNextEventMatters() {
        // Break due at 20 falls in a later event's window (25), but the event
        // at 15 comes first and will pause the countdown before then.
        XCTAssertEqual(decide([event(25, 60), event(15, 18)], due: minutes(20)), .proceed)
    }

    func testEventsInAnyOrderPickTheSoonest() {
        XCTAssertEqual(decide([event(90, 120), event(23, 60), event(45, 50)], due: minutes(20)), .startEarly(at: at(minutes(18))))
    }

    // MARK: - Cooldown

    func testCooldownDelaysTheEarlyStartWhenItStillFits() {
        // Window opens at 18 but the cooldown runs until 19.
        XCTAssertEqual(decide([event(23, 60)], due: minutes(20), notBefore: minutes(19)), .startEarly(at: at(minutes(19))))
    }

    func testCooldownThatLeavesNoRoomHoldsInstead() {
        // Cooldown until 22:30 leaves room for a 20s break before 23:00;
        // cooldown until 22:45 doesn't, so it waits until the event ends.
        let events = [event(23, 60)]
        XCTAssertEqual(decide(events, now: minutes(18), due: minutes(22.5), notBefore: minutes(22.5)),
                       .startEarly(at: at(minutes(22.5))))
        XCTAssertEqual(decide(events, now: minutes(18), due: minutes(22.75), notBefore: minutes(22.75)),
                       .holdUntil(at(minutes(60))))
    }

    func testPastCooldownIsIgnored() {
        XCTAssertEqual(decide([event(23, 60)], due: minutes(20), notBefore: -minutes(5)), .startEarly(at: at(minutes(18))))
    }

    // MARK: - Skip ahead

    func testBreakTooLongForTheWindowHoldsOnceTheWindowOpens() {
        // 10-minute break, 5-minute lead: it can't finish before 23 even if
        // started at 18, so it waits until the event ends.
        let events = [event(23, 60)]
        XCTAssertEqual(decide(events, now: minutes(17), due: minutes(20), duration: 600), .proceed)
        XCTAssertEqual(decide(events, now: minutes(18), due: minutes(20), duration: 600), .holdUntil(at(minutes(60))))
    }

    func testBreakDueBeforeTheWindowThatWouldRunIntoTheEventHoldsWhenDue() {
        // 10-minute break due at 15 would run until 25, past the 23 start.
        let events = [event(23, 60)]
        XCTAssertEqual(decide(events, now: minutes(14), due: minutes(15), duration: 600), .proceed)
        XCTAssertEqual(decide(events, now: minutes(15), due: minutes(15), duration: 600), .holdUntil(at(minutes(60))))
    }

    func testBreakFinishingRightAtTheWindowProceeds() {
        // Due at 13 for 5 minutes: over at 18 when the window opens, well before 23.
        XCTAssertEqual(decide([event(23, 60)], due: minutes(13), duration: 300), .proceed)
    }

    func testPostponedCountdownIsHeldRatherThanBroughtForward() {
        let events = [event(23, 60)]
        XCTAssertEqual(decide(events, now: minutes(17), due: minutes(20), allowEarlyStart: false), .proceed)
        XCTAssertEqual(decide(events, now: minutes(18), due: minutes(20), allowEarlyStart: false), .holdUntil(at(minutes(60))))
    }

    func testPostponedCountdownClearOfTheEventProceeds() {
        XCTAssertEqual(decide([event(30, 60)], due: minutes(20), allowEarlyStart: false), .proceed)
    }

    // MARK: - A brought-forward break starting late

    private func late(_ events: [CalendarEvent], now: TimeInterval, duration: Int) -> CalendarBreakPlanner.Decision {
        CalendarBreakPlanner.decideLateEarlyStart(events: events, now: at(now), breakDuration: duration)
    }

    func testLateEarlyStartThatStillFitsProceeds() {
        // Planned for 18:00 with 5 minutes free; typing held it until 18:30.
        XCTAssertEqual(late([event(23, 60)], now: minutes(18.5), duration: 240), .proceed)
    }

    func testLateEarlyStartWithinTimerJitterProceeds() {
        // Fills 18:00-23:00 exactly and starts a fraction of a second late.
        XCTAssertEqual(late([event(23, 60)], now: minutes(18) + 0.4, duration: 300), .proceed)
        XCTAssertEqual(late([event(23, 60)], now: minutes(18) + 2, duration: 300), .proceed)
    }

    func testLateEarlyStartThatWouldRunIntoTheEventHolds() {
        XCTAssertEqual(late([event(23, 60)], now: minutes(18) + 3, duration: 300), .holdUntil(at(minutes(60))))
        XCTAssertEqual(late([event(23, 60)], now: minutes(18) + 60, duration: 300), .holdUntil(at(minutes(60))))
    }

    func testLateEarlyStartAfterTheEventBeganIsInEvent() {
        XCTAssertEqual(late([event(23, 60)], now: minutes(23), duration: 300), .inEvent(until: at(minutes(60))))
    }

    func testLateEarlyStartWithTheEventGoneProceeds() {
        XCTAssertEqual(late([], now: minutes(18), duration: 300), .proceed)
    }

    // MARK: - Lead off

    func testLeadOffNeverMovesTheBreak() {
        XCTAssertEqual(decide([event(21, 60)], due: minutes(20), lead: 0), .proceed)
        XCTAssertEqual(decide([event(21, 60)], due: minutes(20), duration: 600, lead: 0), .proceed)
    }

    // MARK: - Which events are busy

    func testBusyFilter() {
        let base = CalendarEvent(start: at(0), end: at(minutes(30)))
        XCTAssertTrue(base.countsAsBusy)

        var e = base
        e.isAllDay = true
        XCTAssertFalse(e.countsAsBusy, "all-day events don't hold breaks")

        e = base
        e.availability = .free
        XCTAssertFalse(e.countsAsBusy, "events marked free don't hold breaks")

        e = base
        e.isDeclined = true
        XCTAssertFalse(e.countsAsBusy, "declined invitations don't hold breaks")

        e = base
        e.isCanceled = true
        XCTAssertFalse(e.countsAsBusy, "canceled events don't hold breaks")

        e = base
        e.end = e.start
        XCTAssertFalse(e.countsAsBusy, "zero-length events don't hold breaks")

        for availability: CalendarEvent.Availability in [.busy, .tentative, .unavailable, .notSupported] {
            e = base
            e.availability = availability
            XCTAssertTrue(e.countsAsBusy, "\(availability) counts as busy")
        }
    }
}
