import Foundation
import UserNotifications
import AppKit

@MainActor
class WellnessManager: ObservableObject {
    static let shared = WellnessManager()

    private let settings = AppSettings.shared
    /// One shared timer drives every wellness reminder. The schedulers decide
    /// what's due from BreakManager's state, so reminders wait while paused,
    /// smart-paused, or on a break, and start over after idle, sleep, or
    /// outside office hours.
    private var reminderTimer: Timer?
    private var builtInScheduler = BuiltInReminderScheduler()
    private var customScheduler = CustomReminderScheduler()
    private static let reminderTickInterval: TimeInterval = 5

    func start() {
        requestNotificationPermission()
        resetTimers()
    }

    /// Restarts every countdown, built-in and custom: at launch, and after a
    /// break when "Reset wellness reminders after completing a break" is on.
    func resetTimers() {
        builtInScheduler.update(BuiltInReminder.current(from: settings))
        builtInScheduler.restartAll()
        resetCustomReminderTimers()
    }

    /// Call after a blink or posture setting changes. Only the reminder that
    /// changed starts a fresh interval. (Ticks also pick up changes made
    /// elsewhere, e.g. during onboarding.)
    func builtInRemindersDidChange() {
        builtInScheduler.update(BuiltInReminder.current(from: settings))
        startReminderTimerIfNeeded()
    }

    // MARK: - Custom Reminders

    /// Restarts every custom reminder's countdown.
    func resetCustomReminderTimers() {
        customScheduler.update(settings.customReminders)
        customScheduler.restartAll()
        startReminderTimerIfNeeded()
    }

    /// Call after the saved list changes. New, re-enabled, and edited
    /// reminders start a fresh interval; the others keep counting.
    func customRemindersDidChange() {
        customScheduler.update(settings.customReminders)
        startReminderTimerIfNeeded()
    }

    // MARK: - Ticking

    private func startReminderTimerIfNeeded() {
        guard reminderTimer == nil else { return }
        let timer = Timer(timeInterval: Self.reminderTickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reminderTick() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        reminderTimer = timer
    }

    private func reminderTick() {
        // Hosted unit tests drive BreakManager by hand; never notify then.
        guard !BreakManager.disableAutomaticTimersForTesting else { return }
        let due = advanceReminders(ReminderActivity(BreakManager.shared.state), at: Date())
        for kind in due.builtIns {
            switch kind {
            case .blink: showBlinkReminder()
            case .posture: showPostureReminder()
            }
        }
        for reminder in due.custom {
            showCustomReminder(reminder)
        }
    }

    /// Syncs blink/posture with their settings, then advances both schedulers.
    private func advanceReminders(
        _ activity: ReminderActivity,
        at now: Date
    ) -> (builtIns: [BuiltInReminder.Kind], custom: [CustomReminder]) {
        builtInScheduler.update(BuiltInReminder.current(from: settings))
        let builtIns = builtInScheduler.tick(activity, at: now).map(\.kind)
        let custom = customScheduler.tick(activity, at: now)
        return (builtIns, custom)
    }

    private func showCustomReminder(_ reminder: CustomReminder) {
        // The notification itself is silent; the chosen sound plays through
        // SoundManager (same sounds and volume as breaks) once the
        // notification is accepted, so nothing plays if notifications are off.
        let sound = reminder.soundName
        showNotification(title: reminder.displayTitle, body: reminder.message, withSound: false) { delivered in
            guard delivered, let sound else { return }
            SoundManager.shared.playSound(named: sound)
        }
    }

    private func showBlinkReminder() {
        showNotification(
            title: String(localized: "Blink 👀", comment: "Blink reminder notification title"),
            body: String(localized: "Remember to blink! Keep your eyes moist and comfortable.", comment: "Blink reminder notification body")
        )
    }

    private func showPostureReminder() {
        showNotification(
            title: String(localized: "Posture Check 🧘", comment: "Posture reminder notification title"),
            body: String(localized: "Sit up straight, relax your shoulders, and adjust your screen.", comment: "Posture reminder notification body")
        )
    }

    private func showNotification(
        title: String,
        body: String,
        withSound: Bool = true,
        onDelivered: (@MainActor (Bool) -> Void)? = nil
    ) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if withSound {
            content.sound = .default
        }

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )

        guard let onDelivered else {
            UNUserNotificationCenter.current().add(request)
            return
        }
        UNUserNotificationCenter.current().add(request) { error in
            Task { @MainActor in onDelivered(error == nil) }
        }
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // MARK: - Testing hooks

    /// Advances the reminder schedulers like a real tick would, at an explicit
    /// time and activity, and returns what came due without delivering it.
    func tickForTesting(_ activity: ReminderActivity, at now: Date) -> (builtIns: [BuiltInReminder.Kind], custom: [CustomReminder]) {
        advanceReminders(activity, at: now)
    }

    func timeRemainingForTesting(_ kind: BuiltInReminder.Kind) -> TimeInterval? {
        builtInScheduler.timeRemaining(for: kind)
    }

    func timeRemainingForTesting(customReminder id: UUID) -> TimeInterval? {
        customScheduler.timeRemaining(for: id)
    }
}
