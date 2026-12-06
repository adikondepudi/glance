import Foundation

/// A user-defined wellness reminder ("Drink water", "Stretch", ...) delivered
/// as a macOS notification on its own interval, alongside the built-in blink
/// and posture reminders. Saved as JSON under the `customReminders` key.
struct CustomReminder: Codable, Identifiable, Equatable {
    /// Most custom reminders a user can have.
    static let maxCount = 5
    /// Allowed interval, in minutes.
    static let intervalRange = 5...240
    static let defaultIcon = "bell.fill"
    /// A `SoundManager.builtInSounds` id.
    static let defaultSound = "chime"

    /// Curated SF Symbols offered in the editor.
    static let iconChoices: [String] = [
        "bell.fill", "drop.fill", "figure.flexibility", "wind",
        "figure.stand", "figure.walk", "eye", "cup.and.saucer.fill",
        "pills.fill", "leaf.fill", "sun.max.fill", "heart.fill",
    ]

    let id: UUID
    var title: String
    var message: String
    var icon: String
    var intervalMinutes: Int
    /// A `SoundManager.builtInSounds` id, or nil for a silent notification.
    var soundName: String?
    var enabled: Bool

    init(
        id: UUID = UUID(),
        title: String = "",
        message: String = "",
        icon: String = CustomReminder.defaultIcon,
        intervalMinutes: Int = 30,
        soundName: String? = CustomReminder.defaultSound,
        enabled: Bool = true
    ) {
        self.id = id
        self.title = title
        self.message = message
        self.icon = icon
        self.intervalMinutes = Self.clampedInterval(intervalMinutes)
        self.soundName = soundName
        self.enabled = enabled
    }

    /// Title shown in the notification and the settings list.
    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Reminder" : trimmed
    }

    /// The interval in seconds, clamped to `intervalRange`.
    var interval: TimeInterval {
        TimeInterval(Self.clampedInterval(intervalMinutes) * 60)
    }

    static func clampedInterval(_ minutes: Int) -> Int {
        min(max(minutes, intervalRange.lowerBound), intervalRange.upperBound)
    }

    /// "30 minutes", "1 hour, 30 minutes".
    static func intervalDescription(minutes: Int) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.hour, .minute]
        return formatter.string(from: TimeInterval(clampedInterval(minutes) * 60)) ?? "\(minutes) minutes"
    }

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case id, title, message, icon, intervalMinutes, soundName, enabled
        // Written by the first version of custom reminders.
        case legacyName = "name"
        case legacySoundEnabled = "soundEnabled"
    }

    /// Tolerant decoding: missing fields fall back to defaults, and reminders
    /// saved by the first version (`name`, `soundEnabled`) carry over.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decodeIfPresent(String.self, forKey: .title)
            ?? c.decodeIfPresent(String.self, forKey: .legacyName)
            ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        icon = try c.decodeIfPresent(String.self, forKey: .icon) ?? Self.defaultIcon
        intervalMinutes = Self.clampedInterval(try c.decodeIfPresent(Int.self, forKey: .intervalMinutes) ?? 30)
        if c.contains(.soundName) {
            soundName = try c.decodeIfPresent(String.self, forKey: .soundName)
        } else if let legacy = try c.decodeIfPresent(Bool.self, forKey: .legacySoundEnabled) {
            soundName = legacy ? Self.defaultSound : nil
        } else {
            soundName = Self.defaultSound
        }
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(message, forKey: .message)
        try c.encode(icon, forKey: .icon)
        try c.encode(intervalMinutes, forKey: .intervalMinutes)
        // Written even when nil so "no sound" survives a round trip.
        try c.encode(soundName, forKey: .soundName)
        try c.encode(enabled, forKey: .enabled)
    }
}

// MARK: - Presets

extension CustomReminder {
    enum Preset: CaseIterable, Identifiable {
        case drinkWater, stretch, breathe, standUp

        var id: Self { self }

        var title: String {
            switch self {
            case .drinkWater: return "Drink water"
            case .stretch: return "Stretch"
            case .breathe: return "Breathe"
            case .standUp: return "Stand up"
            }
        }

        var icon: String {
            switch self {
            case .drinkWater: return "drop.fill"
            case .stretch: return "figure.flexibility"
            case .breathe: return "wind"
            case .standUp: return "figure.stand"
            }
        }

        /// A new, enabled reminder for this preset.
        func makeReminder() -> CustomReminder {
            switch self {
            case .drinkWater:
                return CustomReminder(title: title, message: "Time for a glass of water.", icon: icon, intervalMinutes: 60)
            case .stretch:
                return CustomReminder(title: title, message: "Roll your shoulders and stretch your neck, back, and wrists.", icon: icon, intervalMinutes: 45)
            case .breathe:
                return CustomReminder(title: title, message: "Take three slow, deep breaths.", icon: icon, intervalMinutes: 30)
            case .standUp:
                return CustomReminder(title: title, message: "Stand up and move around for a minute.", icon: icon, intervalMinutes: 30)
            }
        }
    }
}

// MARK: - List editing

extension Array where Element == CustomReminder {
    var hasRoomForCustomReminder: Bool {
        count < CustomReminder.maxCount
    }

    /// Replaces the reminder with the same id, or appends a new one. Returns
    /// false, leaving the list untouched, when it's new and the list is
    /// already at `CustomReminder.maxCount`.
    @discardableResult
    mutating func upsert(_ reminder: CustomReminder) -> Bool {
        if let index = firstIndex(where: { $0.id == reminder.id }) {
            self[index] = reminder
            return true
        }
        guard hasRoomForCustomReminder else { return false }
        append(reminder)
        return true
    }
}
