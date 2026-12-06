import AppKit

/// Small VoiceOver helpers shared by the overlay, heads-up and menu bar views.
enum Accessibility {
    /// Asks VoiceOver (or any other assistive app) to speak `message` now.
    /// Silently does nothing when no assistive technology is listening.
    static func announce(_ message: String) {
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    private static let durationFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.zeroFormattingBehavior = .dropAll
        return formatter
    }()

    /// A countdown as words ("4 minutes, 30 seconds") — VoiceOver reads
    /// "4:30" digit by digit.
    static func spokenDuration(_ seconds: Int) -> String {
        let fallback = String(localized: "\(max(0, seconds)) seconds", comment: "Spoken duration")
        guard seconds > 0 else { return fallback }
        return durationFormatter.string(from: TimeInterval(seconds)) ?? fallback
    }
}
