import Foundation

/// Pure countdown logic behind custom wellness reminders, kept free of timers,
/// notifications, and UserDefaults so it can be unit-tested with a fake clock.
///
/// Each enabled reminder counts down only while the user is working.
/// `WellnessManager` calls `tick(_:)` every few seconds with the current
/// `Activity` (derived from `BreakManager.state`) and delivers whatever comes
/// due. Ticks may arrive while a reminder was added mid-period, so firing can
/// be up to one tick late; nothing fires early.
struct CustomReminderScheduler {
    enum Activity: Equatable {
        /// Working (or seeing the pre-break heads-up): countdowns run and due
        /// reminders fire.
        case active
        /// Paused, smart-paused, or on a break: countdowns hold where they are.
        case suspended
        /// Idle, asleep, or outside office hours: the user stepped away, so
        /// every countdown starts over from its full interval.
        case away

        init(_ state: BreakState) {
            switch state {
            case .working, .reminding:
                self = .active
            case .onBreak, .paused, .smartPaused:
                self = .suspended
            case .idle, .outsideSchedule:
                self = .away
            }
        }
    }

    /// A gap between ticks longer than this means the Mac slept (or the timer
    /// was starved), which counts as stepping away.
    static let defaultMaxTickGap: TimeInterval = 120

    private let clock: () -> Date
    private let maxTickGap: TimeInterval
    /// Enabled reminders, in list order.
    private var reminders: [CustomReminder] = []
    private var remaining: [UUID: TimeInterval] = [:]
    private var lastTick: Date?

    init(clock: @escaping () -> Date = Date.init, maxTickGap: TimeInterval = defaultMaxTickGap) {
        self.clock = clock
        self.maxTickGap = maxTickGap
    }

    /// Syncs with the saved list. New, re-enabled, and edited reminders start
    /// a fresh full interval; unchanged ones keep their progress; disabled and
    /// deleted ones are dropped.
    mutating func update(_ list: [CustomReminder]) {
        let previous = Dictionary(uniqueKeysWithValues: reminders.map { ($0.id, $0) })
        var nextRemaining: [UUID: TimeInterval] = [:]
        reminders = []
        for reminder in list where reminder.enabled && nextRemaining[reminder.id] == nil {
            reminders.append(reminder)
            if previous[reminder.id] == reminder, let left = remaining[reminder.id] {
                nextRemaining[reminder.id] = left
            } else {
                nextRemaining[reminder.id] = reminder.interval
            }
        }
        remaining = nextRemaining
    }

    /// Restarts every countdown from its full interval.
    mutating func restartAll() {
        for reminder in reminders {
            remaining[reminder.id] = reminder.interval
        }
    }

    /// Accounts for the time since the previous tick under `activity` and
    /// returns the reminders that came due, in list order.
    mutating func tick(_ activity: Activity) -> [CustomReminder] {
        let now = clock()
        let elapsed = lastTick.map { now.timeIntervalSince($0) } ?? 0
        lastTick = now

        if activity == .away || elapsed > maxTickGap {
            restartAll()
            return []
        }
        guard activity == .active, elapsed > 0 else { return [] }

        var due: [CustomReminder] = []
        for reminder in reminders {
            guard var left = remaining[reminder.id] else { continue }
            left -= elapsed
            if left <= 0 {
                due.append(reminder)
                left += reminder.interval
                // Never owe a burst of catch-up reminders.
                if left <= 0 { left = reminder.interval }
            }
            remaining[reminder.id] = left
        }
        return due
    }

    /// Working time left before `id` fires, or nil if it isn't scheduled.
    func timeRemaining(for id: UUID) -> TimeInterval? {
        remaining[id]
    }

    /// When `id` will fire if the user keeps working without interruption.
    func nextFireDate(for id: UUID) -> Date? {
        remaining[id].map { clock().addingTimeInterval($0) }
    }
}
