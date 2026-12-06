import Foundation
import SwiftUI
import Combine

// MARK: - Enums

enum SkipDifficulty: String, CaseIterable, Codable {
    case casual = "Casual"
    case balanced = "Balanced"
    case hardcore = "Hardcore"

    // Raw values are persisted in UserDefaults; show `displayName` in the UI.
    var displayName: String {
        switch self {
        case .casual: return String(localized: "Casual", comment: "Skip difficulty level")
        case .balanced: return String(localized: "Balanced", comment: "Skip difficulty level")
        case .hardcore: return String(localized: "Hardcore", comment: "Skip difficulty level")
        }
    }
}

enum MenuBarStyle: String, CaseIterable, Codable {
    case iconOnly = "Icon Only"
    case textOnly = "Text Only"
    case iconAndText = "Icon and Text"

    var displayName: String {
        switch self {
        case .iconOnly: return String(localized: "Icon Only", comment: "Menu bar display style")
        case .textOnly: return String(localized: "Text Only", comment: "Menu bar display style")
        case .iconAndText: return String(localized: "Icon and Text", comment: "Menu bar display style")
        }
    }
}

enum MenuBarIcon: String, CaseIterable, Codable {
    case eye = "eye"
    case timer = "timer"
    case sparkles = "sparkles"
    case leaf = "leaf"
    case heart = "heart"
    case circle = "circle"
}

enum TimerMode: String, CaseIterable, Codable {
    case interval = "Interval"
    case pomodoro = "Pomodoro"

    var displayName: String {
        switch self {
        case .interval: return String(localized: "Interval", comment: "Timer mode: breaks at a fixed interval")
        case .pomodoro: return String(localized: "Pomodoro", comment: "Timer mode: Pomodoro technique")
        }
    }
}

enum LockOnBreakMode: String, CaseIterable, Codable {
    case all = "All Breaks"
    case longOnly = "Long Breaks Only"
    case shortOnly = "Short Breaks Only"

    var displayName: String {
        switch self {
        case .all: return String(localized: "All Breaks", comment: "Which breaks lock the screen")
        case .longOnly: return String(localized: "Long Breaks Only", comment: "Which breaks lock the screen")
        case .shortOnly: return String(localized: "Short Breaks Only", comment: "Which breaks lock the screen")
        }
    }
}

enum SmartPauseVideoMode: String, CaseIterable, Codable {
    case frontmostOnly = "Frontmost Only"
    case background = "Running in Background Too"

    var displayName: String {
        switch self {
        case .frontmostOnly: return String(localized: "Frontmost Only", comment: "Video playback detection: only the frontmost app")
        case .background: return String(localized: "Running in Background Too", comment: "Video playback detection: background apps count too")
        }
    }
}

// Raw values match the strings already persisted by early releases
// ("gradient", "solid", "image") — do not rename or reorder existing cases.
enum BreakBackgroundStyle: String, CaseIterable, Codable {
    case gradient
    case solid
    case image
    case blur
    case animatedGradient

    var displayName: String {
        switch self {
        case .gradient: return String(localized: "Gradient", comment: "Break background style")
        case .solid: return String(localized: "Solid Color", comment: "Break background style")
        case .image: return String(localized: "Image", comment: "Break background style")
        case .blur: return String(localized: "Blurred Screen", comment: "Break background style")
        case .animatedGradient: return String(localized: "Animated Gradient", comment: "Break background style")
        }
    }
}

enum DeepFocusMode: String, CaseIterable, Codable {
    case foregroundFullscreen = "Foreground & Fullscreen"
    case foreground = "Foreground"
    case open = "When Open"

    var displayName: String {
        switch self {
        case .foregroundFullscreen: return String(localized: "Foreground & Fullscreen", comment: "When a deep focus app pauses breaks")
        case .foreground: return String(localized: "Foreground", comment: "When a deep focus app pauses breaks")
        case .open: return String(localized: "When Open", comment: "When a deep focus app pauses breaks")
        }
    }
}

struct DeepFocusApp: Codable, Identifiable, Equatable {
    var id: String { bundleIdentifier }
    let name: String
    let bundleIdentifier: String
    var mode: DeepFocusMode
}

struct DaySchedule: Codable, Equatable {
    var startHour: Int = 9
    var startMinute: Int = 0
    var endHour: Int = 18
    var endMinute: Int = 0
}

struct OfficeHoursSchedule: Codable {
    var enabled: Bool = false
    var activeDays: Set<Int> = [2, 3, 4, 5, 6] // Mon-Fri (Calendar weekday: Sun=1)
    var startHour: Int = 9
    var startMinute: Int = 0
    var endHour: Int = 18
    var endMinute: Int = 0
    var usePerDaySchedule: Bool = false
    var perDaySchedules: [Int: DaySchedule] = [:] // weekday -> schedule
}

struct AutomationAction: Codable, Identifiable {
    let id: UUID
    var name: String
    var script: String
    var isAppleScript: Bool // true = AppleScript, false = shell
    var trigger: AutomationTrigger
    var enabled: Bool

    enum AutomationTrigger: String, Codable, CaseIterable {
        case breakStart = "Break Start"
        case breakEnd = "Break End"
        case longBreakStart = "Long Break Start"
        case longBreakEnd = "Long Break End"

        var displayName: String {
            switch self {
            case .breakStart: return String(localized: "Break Start", comment: "Automation trigger")
            case .breakEnd: return String(localized: "Break End", comment: "Automation trigger")
            case .longBreakStart: return String(localized: "Long Break Start", comment: "Automation trigger")
            case .longBreakEnd: return String(localized: "Long Break End", comment: "Automation trigger")
            }
        }
    }

    init(name: String = "", script: String = "", isAppleScript: Bool = true, trigger: AutomationTrigger = .breakStart, enabled: Bool = true) {
        self.id = UUID()
        self.name = name
        self.script = script
        self.isAppleScript = isAppleScript
        self.trigger = trigger
        self.enabled = enabled
    }
}

// MARK: - Settings Manager

class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private var cancellable: AnyCancellable?

    private init() {
        cancellable = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
    }

    // MARK: Break Timing
    @AppStorage("shortBreakInterval") var shortBreakInterval: Int = 20 // minutes
    @AppStorage("shortBreakDuration") var shortBreakDuration: Int = 20 // seconds
    @AppStorage("longBreakEnabled") var longBreakEnabled: Bool = false
    @AppStorage("longBreakInterval") var longBreakInterval: Int = 3 // every N short breaks
    @AppStorage("longBreakDuration") var longBreakDuration: Int = 300 // seconds (5 min)
    @AppStorage("movementBreaksEnabled") var movementBreaksEnabled: Bool = false

    // MARK: Timer Mode (Pomodoro)
    @AppStorage("timerModeRaw") var timerModeRaw: String = TimerMode.interval.rawValue
    var timerMode: TimerMode {
        get { TimerMode(rawValue: timerModeRaw) ?? .interval }
        set { timerModeRaw = newValue.rawValue }
    }
    @AppStorage("pomodoroWorkMinutes") var pomodoroWorkMinutes: Int = 25
    @AppStorage("pomodoroShortBreakSeconds") var pomodoroShortBreakSeconds: Int = 300 // 5 min
    @AppStorage("pomodoroLongBreakSeconds") var pomodoroLongBreakSeconds: Int = 900 // 15 min
    @AppStorage("pomodoroLongBreakAfter") var pomodoroLongBreakAfter: Int = 4 // cycles

    // MARK: Skip Behavior
    @AppStorage("skipDifficulty") var skipDifficultyRaw: String = SkipDifficulty.casual.rawValue
    var skipDifficulty: SkipDifficulty {
        get { SkipDifficulty(rawValue: skipDifficultyRaw) ?? .casual }
        set { skipDifficultyRaw = newValue.rawValue }
    }

    // MARK: Postpone Limits
    @AppStorage("maxPostponesPerDay") var maxPostponesPerDay: Int = 0 // 0 = unlimited

    // MARK: Break Options
    @AppStorage("delayWhileTyping") var delayWhileTyping: Bool = true
    @AppStorage("allowEarlyEnd") var allowEarlyEnd: Bool = true
    @AppStorage("earlyEndThreshold") var earlyEndThreshold: Double = 0.7 // 70% through
    @AppStorage("lockOnBreak") var lockOnBreak: Bool = false
    /// When a break's countdown ends, keep the overlay up with a "Back to
    /// work" button instead of dismissing it; the work countdown starts when
    /// the user ends the break.
    @AppStorage("keepBreakUntilEnded") var keepBreakUntilEnded: Bool = false
    @AppStorage("lockOnBreakModeRaw") var lockOnBreakModeRaw: String = LockOnBreakMode.all.rawValue
    var lockOnBreakMode: LockOnBreakMode {
        get { LockOnBreakMode(rawValue: lockOnBreakModeRaw) ?? .all }
        set { lockOnBreakModeRaw = newValue.rawValue }
    }

    // MARK: Reminders
    @AppStorage("showPreBreakReminder") var showPreBreakReminder: Bool = true
    @AppStorage("preBreakReminderSeconds") var preBreakReminderSeconds: Int = 60
    @AppStorage("reminderVisibleDuration") var reminderVisibleDuration: Int = 10

    // MARK: Smart Pause
    @AppStorage("detectMeetings") var detectMeetings: Bool = true
    @AppStorage("detectVideoPlayback") var detectVideoPlayback: Bool = true
    @AppStorage("detectScreenshots") var detectScreenshots: Bool = false
    @AppStorage("videoPlaybackModeRaw") var videoPlaybackModeRaw: String = SmartPauseVideoMode.frontmostOnly.rawValue
    var videoPlaybackMode: SmartPauseVideoMode {
        get { SmartPauseVideoMode(rawValue: videoPlaybackModeRaw) ?? .frontmostOnly }
        set { videoPlaybackModeRaw = newValue.rawValue }
    }
    @AppStorage("detectScreenRecording") var detectScreenRecording: Bool = true
    @AppStorage("detectFullscreenGaming") var detectFullscreenGaming: Bool = true
    @AppStorage("smartPauseCooldown") var smartPauseCooldown: Int = 120 // seconds

    // MARK: Calendar-Aware Breaks
    @AppStorage("calendarPauseEnabled") var calendarPauseEnabled: Bool = false
    /// Breaks that would come due this close to a busy event start early instead. 0 = off.
    @AppStorage("calendarLeadMinutes") var calendarLeadMinutes: Int = 5
    /// Calendars the user turned off; every other calendar counts, including new ones.
    var calendarExcludedIDs: [String] {
        get { UserDefaults.standard.stringArray(forKey: "calendarExcludedIDs") ?? [] }
        set {
            UserDefaults.standard.set(newValue, forKey: "calendarExcludedIDs")
            objectWillChange.send()
        }
    }

    // MARK: Idle Detection
    @AppStorage("idleDetectionEnabled") var idleDetectionEnabled: Bool = true
    @AppStorage("idleThresholdSeconds") var idleThresholdSeconds: Int = 120

    // MARK: Wellness
    @AppStorage("blinkReminderEnabled") var blinkReminderEnabled: Bool = false
    @AppStorage("blinkReminderInterval") var blinkReminderInterval: Int = 10 // minutes
    @AppStorage("postureReminderEnabled") var postureReminderEnabled: Bool = false
    @AppStorage("postureReminderInterval") var postureReminderInterval: Int = 30 // minutes
    @AppStorage("resetWellnessAfterBreak") var resetWellnessAfterBreak: Bool = true

    // MARK: Appearance
    @AppStorage("breakBackgroundStyle") var breakBackgroundStyleRaw: String = BreakBackgroundStyle.gradient.rawValue
    var breakBackgroundStyle: BreakBackgroundStyle {
        get { BreakBackgroundStyle(rawValue: breakBackgroundStyleRaw) ?? .gradient }
        set { breakBackgroundStyleRaw = newValue.rawValue }
    }
    @AppStorage("breakGradientStart") var breakGradientStart: String = "#1a1a2e"
    @AppStorage("breakGradientEnd") var breakGradientEnd: String = "#16213e"
    @AppStorage("breakSolidColor") var breakSolidColor: String = "#1a1a2e"
    @AppStorage("breakImagePath") var breakImagePath: String = ""

    // MARK: Sound
    @AppStorage("playSoundOnBreakEnd") var playSoundOnBreakEnd: Bool = true
    @AppStorage("playSoundOnBreakStart") var playSoundOnBreakStart: Bool = false
    @AppStorage("selectedSound") var selectedSound: String = "chime" // built-in name or path
    @AppStorage("soundVolume") var soundVolume: Double = 0.7

    // MARK: Per-Break-Type Sounds
    @AppStorage("soundSettingsMigrated") var soundSettingsMigrated: Bool = false
    @AppStorage("playSoundShortBreakStart") var playSoundShortBreakStart: Bool = false
    @AppStorage("playSoundShortBreakEnd") var playSoundShortBreakEnd: Bool = true
    @AppStorage("playSoundLongBreakStart") var playSoundLongBreakStart: Bool = false
    @AppStorage("playSoundLongBreakEnd") var playSoundLongBreakEnd: Bool = true
    @AppStorage("selectedSoundShortBreakStart") var selectedSoundShortBreakStart: String = "chime"
    @AppStorage("selectedSoundShortBreakEnd") var selectedSoundShortBreakEnd: String = "chime"
    @AppStorage("selectedSoundLongBreakStart") var selectedSoundLongBreakStart: String = "chime"
    @AppStorage("selectedSoundLongBreakEnd") var selectedSoundLongBreakEnd: String = "chime"

    // MARK: General
    @AppStorage("launchAtLogin") var launchAtLogin: Bool = false
    @AppStorage("showMenuBarTimer") var showMenuBarTimer: Bool = true
    @AppStorage("showMenuBarIcon") var showMenuBarIcon: Bool = true
    @AppStorage("hasCompletedOnboarding") var hasCompletedOnboarding: Bool = false
    /// Download updates in the background and install them at a quiet moment
    /// or at quit (only copies signed with a Developer ID, in a writable
    /// folder). On by default; when off, Glance shows the update and Update
    /// installs it.
    @AppStorage("installUpdatesAutomatically") var installUpdatesAutomatically: Bool = true
    // askOnIdleReturn removed — idle always silently resets timer

    // MARK: Menu Bar Icon
    @AppStorage("menuBarIconRaw") var menuBarIconRaw: String = MenuBarIcon.eye.rawValue
    var menuBarIcon: MenuBarIcon {
        get { MenuBarIcon(rawValue: menuBarIconRaw) ?? .eye }
        set { menuBarIconRaw = newValue.rawValue }
    }

    // MARK: Wind Down
    @AppStorage("windDownEnabled") var windDownEnabled: Bool = false
    @AppStorage("windDownIntervalMinutes") var windDownIntervalMinutes: Int = 15
    @AppStorage("windDownMessage") var windDownMessageRaw: String = ""
    var windDownMessage: String? {
        get { windDownMessageRaw.isEmpty ? nil : windDownMessageRaw }
        set { windDownMessageRaw = newValue ?? "" }
    }
    @AppStorage("windDownEscalation") var windDownEscalation: Bool = true

    // MARK: Menu Bar Style
    @AppStorage("menuBarStyleRaw") var menuBarStyleRaw: String = MenuBarStyle.iconAndText.rawValue
    var menuBarStyle: MenuBarStyle {
        get { MenuBarStyle(rawValue: menuBarStyleRaw) ?? .iconAndText }
        set { menuBarStyleRaw = newValue.rawValue }
    }

    // MARK: Focus Sync (sync breaks to a Focus mode via the Shortcuts CLI)
    @AppStorage("focusSyncEnabled") var focusSyncEnabled: Bool = false
    @AppStorage("focusSyncStartShortcut") var focusSyncStartShortcut: String = "Glance Break Started"
    @AppStorage("focusSyncEndShortcut") var focusSyncEndShortcut: String = "Glance Break Ended"

    // MARK: Mac Sync (other Macs on the local network; DeviceID lives under "syncDeviceID")
    @AppStorage("syncEnabled") var syncEnabled: Bool = false
    @AppStorage("syncDeviceName") var syncDeviceName: String = "" // empty = this Mac's computer name
    @AppStorage("syncShowRemoteBreaks") var syncShowRemoteBreaks: Bool = true // breaks started on other Macs show here

    // MARK: Complex Settings (JSON-encoded in UserDefaults)

    var officeHours: OfficeHoursSchedule {
        get {
            guard let data = UserDefaults.standard.data(forKey: "officeHours"),
                  let schedule = try? JSONDecoder().decode(OfficeHoursSchedule.self, from: data) else {
                return OfficeHoursSchedule()
            }
            return schedule
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: "officeHours")
            }
            objectWillChange.send()
        }
    }

    var deepFocusApps: [DeepFocusApp] {
        get {
            guard let data = UserDefaults.standard.data(forKey: "deepFocusApps"),
                  let apps = try? JSONDecoder().decode([DeepFocusApp].self, from: data) else {
                return []
            }
            return apps
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: "deepFocusApps")
            }
            objectWillChange.send()
        }
    }

    var automations: [AutomationAction] {
        get {
            guard let data = UserDefaults.standard.data(forKey: "automations"),
                  let actions = try? JSONDecoder().decode([AutomationAction].self, from: data) else {
                return []
            }
            return actions
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: "automations")
            }
            objectWillChange.send()
        }
    }

    var customMessages: [String] {
        get {
            UserDefaults.standard.stringArray(forKey: "customMessages") ?? [
                String(localized: "Look at something 20 feet away", comment: "Default break message"),
                String(localized: "Blink and breathe deeply", comment: "Default break message"),
                String(localized: "Stretch your shoulders", comment: "Default break message"),
                String(localized: "Rest your eyes, you deserve it", comment: "Default break message")
            ]
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "customMessages")
            objectWillChange.send()
        }
    }

    static let defaultMovementMessages: [String] = [
        String(localized: "Walk a loop around your home", comment: "Default movement break prompt"),
        String(localized: "Refill your water bottle", comment: "Default movement break prompt"),
        String(localized: "10 bodyweight squats", comment: "Default movement break prompt"),
        String(localized: "Stretch your hip flexors — deep lunge, each side", comment: "Default movement break prompt"),
        String(localized: "Doorway chest stretch", comment: "Default movement break prompt"),
        String(localized: "Shoulder rolls and a neck stretch", comment: "Default movement break prompt"),
        String(localized: "Step outside for fresh air", comment: "Default movement break prompt"),
        String(localized: "Calf raises while you wait", comment: "Default movement break prompt"),
        String(localized: "Walk while you take that call", comment: "Default movement break prompt"),
        String(localized: "Touch your toes and hang for 30 seconds", comment: "Default movement break prompt")
    ]

    var movementMessages: [String] {
        get {
            UserDefaults.standard.stringArray(forKey: "movementMessages") ?? Self.defaultMovementMessages
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "movementMessages")
            objectWillChange.send()
        }
    }

    var excludedMicDevices: [String] {
        get { UserDefaults.standard.stringArray(forKey: "excludedMicDevices") ?? [] }
        set {
            UserDefaults.standard.set(newValue, forKey: "excludedMicDevices")
            objectWillChange.send()
        }
    }

    var excludedMeetingApps: [String] {
        get { UserDefaults.standard.stringArray(forKey: "excludedMeetingApps") ?? [] }
        set {
            UserDefaults.standard.set(newValue, forKey: "excludedMeetingApps")
            objectWillChange.send()
        }
    }

    var customReminders: [CustomReminder] {
        get {
            guard let data = UserDefaults.standard.data(forKey: "customReminders"),
                  let reminders = try? JSONDecoder().decode([CustomReminder].self, from: data) else {
                return []
            }
            return reminders
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: "customReminders")
            }
            objectWillChange.send()
        }
    }

    var scheduledBreaks: [ScheduledBreak] {
        get {
            guard let data = UserDefaults.standard.data(forKey: "scheduledBreaks"),
                  let breaks = try? JSONDecoder().decode([ScheduledBreak].self, from: data) else {
                return []
            }
            return breaks
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: "scheduledBreaks")
            }
            objectWillChange.send()
        }
    }
}
