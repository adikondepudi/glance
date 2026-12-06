import Foundation

/// What the user is doing, as far as wellness reminders care. Derived from
/// `BreakManager.state` on every reminder tick.
enum ReminderActivity: Equatable {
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

/// Anything `ReminderScheduler` can count down.
protocol SchedulableReminder: Identifiable, Equatable {
    /// Working time between firings, in seconds.
    var interval: TimeInterval { get }
    var enabled: Bool { get }
}

extension CustomReminder: SchedulableReminder {}

/// The built-in blink and posture reminders as the scheduler sees them. Their
/// settings keep living in their own keys (`blinkReminderEnabled`,
/// `blinkReminderInterval`, `postureReminderEnabled`, `postureReminderInterval`).
struct BuiltInReminder: SchedulableReminder {
    enum Kind: String, CaseIterable {
        case blink, posture
    }

    let kind: Kind
    var intervalMinutes: Int
    var enabled: Bool

    var id: Kind { kind }
    var interval: TimeInterval { TimeInterval(max(intervalMinutes, 1) * 60) }

    static func blink(every minutes: Int, enabled: Bool = true) -> BuiltInReminder {
        BuiltInReminder(kind: .blink, intervalMinutes: minutes, enabled: enabled)
    }

    static func posture(every minutes: Int, enabled: Bool = true) -> BuiltInReminder {
        BuiltInReminder(kind: .posture, intervalMinutes: minutes, enabled: enabled)
    }

    /// Blink and posture as currently configured.
    static func current(from settings: AppSettings) -> [BuiltInReminder] {
        [
            .blink(every: settings.blinkReminderInterval, enabled: settings.blinkReminderEnabled),
            .posture(every: settings.postureReminderInterval, enabled: settings.postureReminderEnabled),
        ]
    }
}

typealias CustomReminderScheduler = ReminderScheduler<CustomReminder>
typealias BuiltInReminderScheduler = ReminderScheduler<BuiltInReminder>

/// Pure countdown logic behind wellness reminders (built-in blink/posture and
/// custom ones), kept free of timers, notifications, and UserDefaults so it
/// can be unit-tested with a fake clock.
///
/// Each enabled reminder counts down only while the user is working.
/// `WellnessManager` calls `tick(_:)` every few seconds with the current
/// `ReminderActivity` and delivers whatever comes due. Changes made between
/// ticks count from the previous tick, so timing is exact to within one tick.
struct ReminderScheduler<Reminder: SchedulableReminder> {
    typealias Activity = ReminderActivity

    /// A gap between ticks longer than this means the Mac slept (or the timer
    /// was starved), which counts as stepping away.
    static var defaultMaxTickGap: TimeInterval { 120 }

    private let clock: () -> Date
    private let maxTickGap: TimeInterval
    /// Enabled reminders, in list order.
    private var reminders: [Reminder] = []
    private var remaining: [Reminder.ID: TimeInterval] = [:]
    private var lastTick: Date?

    init(clock: @escaping () -> Date = Date.init, maxTickGap: TimeInterval = defaultMaxTickGap) {
        self.clock = clock
        self.maxTickGap = maxTickGap
    }

    /// Syncs with the saved list. New, re-enabled, and edited reminders start
    /// a fresh full interval; unchanged ones keep their progress; disabled and
    /// deleted ones are dropped.
    mutating func update(_ list: [Reminder]) {
        let previous = Dictionary(uniqueKeysWithValues: reminders.map { ($0.id, $0) })
        var nextRemaining: [Reminder.ID: TimeInterval] = [:]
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
    mutating func tick(_ activity: Activity) -> [Reminder] {
        tick(activity, at: clock())
    }

    /// `tick(_:)` at an explicit time instead of the injected clock.
    mutating func tick(_ activity: Activity, at now: Date) -> [Reminder] {
        let elapsed = lastTick.map { now.timeIntervalSince($0) } ?? 0
        lastTick = now

        if activity == .away || elapsed > maxTickGap {
            restartAll()
            return []
        }
        guard activity == .active, elapsed > 0 else { return [] }

        var due: [Reminder] = []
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
    func timeRemaining(for id: Reminder.ID) -> TimeInterval? {
        remaining[id]
    }

    /// When `id` will fire if the user keeps working without interruption.
    func nextFireDate(for id: Reminder.ID) -> Date? {
        remaining[id].map { clock().addingTimeInterval($0) }
    }
}
