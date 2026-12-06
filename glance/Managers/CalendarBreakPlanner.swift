import Foundation

/// The only parts of a calendar event Glance looks at. Titles, notes,
/// locations, and attendee details are never read into this.
struct CalendarEvent: Equatable {
    enum Availability: Equatable {
        case notSupported, busy, free, tentative, unavailable
    }

    var start: Date
    var end: Date
    var isAllDay = false
    var availability: Availability = .busy
    /// The user declined the invitation.
    var isDeclined = false
    var isCanceled = false
    var calendarID = ""

    /// Whether the event should hold breaks: a timed event that marks the
    /// user as anything but free, that they haven't declined.
    var countsAsBusy: Bool {
        end > start && !isAllDay && availability != .free && !isDeclined && !isCanceled
    }
}

/// Decides how an upcoming break should fit around busy calendar events.
/// Pure: the caller injects the events and the clock.
enum CalendarBreakPlanner {
    enum Decision: Equatable {
        /// Nothing to change.
        case proceed
        /// A busy event is in progress; hold breaks until it ends.
        case inEvent(until: Date)
        /// The break would come due just before an event: bring it forward
        /// so it starts at this moment and finishes before the event.
        case startEarly(at: Date)
        /// The break can't finish before the next event even if started
        /// early: hold it until that event ends.
        case holdUntil(Date)
    }

    /// - Parameters:
    ///   - events: busy events only (see `CalendarEvent.countsAsBusy`).
    ///   - secondsUntilBreak: the current countdown to the next break.
    ///   - breakDuration: how long that break will run, in seconds.
    ///   - leadSeconds: how close to an event's start a break may come due
    ///     before it's moved. 0 turns pre-event handling off.
    ///   - notBefore: earliest moment an early break may start (the cooldown
    ///     after a pause still applies).
    ///   - allowEarlyStart: false once the user postponed this countdown, so
    ///     the break is never brought back sooner than they asked; a
    ///     conflicting break is held until after the event instead.
    static func decide(
        events: [CalendarEvent],
        now: Date,
        secondsUntilBreak: Int,
        breakDuration: Int,
        leadSeconds: Int,
        notBefore: Date? = nil,
        allowEarlyStart: Bool = true
    ) -> Decision {
        let inProgress = events.filter { $0.start <= now && now < $0.end }
        if let end = inProgress.map(\.end).max() {
            return .inEvent(until: end)
        }

        guard leadSeconds > 0,
              let next = events.filter({ $0.start > now }).min(by: { $0.start < $1.start })
        else { return .proceed }

        let due = now.addingTimeInterval(TimeInterval(max(secondsUntilBreak, 0)))
        let duration = TimeInterval(max(breakDuration, 0))
        let windowStart = next.start.addingTimeInterval(-TimeInterval(leadSeconds))

        // A break that comes due once the event has started is the event's
        // pause to handle.
        guard due < next.start else { return .proceed }

        let dueInWindow = due >= windowStart
        let runsIntoEvent = due.addingTimeInterval(duration) > next.start
        guard dueInWindow || runsIntoEvent else { return .proceed }

        if allowEarlyStart {
            let earlyStart = max(windowStart, now, notBefore ?? now)
            if earlyStart <= due && earlyStart.addingTimeInterval(duration) <= next.start {
                return .startEarly(at: earlyStart)
            }
        }

        // Skip ahead. Hold from the moment the break would have started —
        // its window opening, or its natural due time if that's sooner.
        return now >= min(due, windowStart) ? .holdUntil(next.end) : .proceed
    }

    /// For a break already brought forward (`startEarly`) whose start came
    /// later than planned — the 1-second timer lands a fraction of a second
    /// late, or "Delay while typing" held it for a few seconds. It still
    /// starts as long as it finishes before the event, give or take
    /// `jitterSeconds`. Otherwise it's held until the event ends, rather than
    /// covering the screen as the event begins.
    static func decideLateEarlyStart(
        events: [CalendarEvent],
        now: Date,
        breakDuration: Int,
        jitterSeconds: Int = 2
    ) -> Decision {
        let inProgress = events.filter { $0.start <= now && now < $0.end }
        if let end = inProgress.map(\.end).max() {
            return .inEvent(until: end)
        }
        guard let next = events.filter({ $0.start > now }).min(by: { $0.start < $1.start }) else {
            return .proceed
        }
        let finish = now.addingTimeInterval(TimeInterval(max(breakDuration, 0)))
        let latestFinish = next.start.addingTimeInterval(TimeInterval(max(jitterSeconds, 0)))
        return finish <= latestFinish ? .proceed : .holdUntil(next.end)
    }
}
