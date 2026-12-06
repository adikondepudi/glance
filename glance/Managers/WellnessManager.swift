import Foundation
import UserNotifications
import AppKit

@MainActor
class WellnessManager: ObservableObject {
    static let shared = WellnessManager()

    private let settings = AppSettings.shared
    private var blinkTimer: Timer?
    private var postureTimer: Timer?
    private var customReminderTimer: Timer?
    private var customScheduler = CustomReminderScheduler()
    private static let customReminderTickInterval: TimeInterval = 5

    func start() {
        requestNotificationPermission()
        resetTimers()
    }

    func resetTimers() {
        blinkTimer?.invalidate()
        postureTimer?.invalidate()

        if settings.blinkReminderEnabled {
            blinkTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(settings.blinkReminderInterval * 60), repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.showBlinkReminder()
                }
            }
        }

        if settings.postureReminderEnabled {
            postureTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(settings.postureReminderInterval * 60), repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.showPostureReminder()
                }
            }
        }

        resetCustomReminderTimers()
    }

    // MARK: - Custom Reminders

    /// Restarts every custom reminder's countdown: at launch, and after a
    /// break when "Reset wellness reminders after completing a break" is on.
    func resetCustomReminderTimers() {
        customScheduler.update(settings.customReminders)
        customScheduler.restartAll()
        startCustomReminderTimerIfNeeded()
    }

    /// Call after the saved list changes. New, re-enabled, and edited
    /// reminders start a fresh interval; the others keep counting.
    func customRemindersDidChange() {
        customScheduler.update(settings.customReminders)
        startCustomReminderTimerIfNeeded()
    }

    /// One shared timer drives every custom reminder; the scheduler decides
    /// what's due based on BreakManager's state, so custom reminders wait
    /// while paused, smart-paused, or on a break, and start over after idle
    /// or outside office hours.
    private func startCustomReminderTimerIfNeeded() {
        guard customReminderTimer == nil else { return }
        let timer = Timer(timeInterval: Self.customReminderTickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.customReminderTick() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        customReminderTimer = timer
    }

    private func customReminderTick() {
        // Hosted unit tests drive BreakManager by hand; never notify then.
        guard !BreakManager.disableAutomaticTimersForTesting else { return }
        let activity = CustomReminderScheduler.Activity(BreakManager.shared.state)
        for reminder in customScheduler.tick(activity) {
            showCustomReminder(reminder)
        }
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
            title: "Blink 👀",
            body: "Remember to blink! Keep your eyes moist and comfortable."
        )
    }

    private func showPostureReminder() {
        showNotification(
            title: "Posture Check 🧘",
            body: "Sit up straight, relax your shoulders, and adjust your screen."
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
}
