import SwiftUI
import UniformTypeIdentifiers

struct SmartPauseTab: View {
    @EnvironmentObject var settings: AppSettings
    @ObservedObject private var calendarManager = CalendarManager.shared

    var body: some View {
        Form {
            Section("Automatic Pause") {
                Toggle("Camera in Use", isOn: $settings.detectMeetings)
                    .help("Pauses breaks when your camera is active (meetings, video calls, recording)")

                Toggle("Microphone in Use", isOn: $settings.detectMicrophone)
                    .help("Pauses breaks when an app is using your microphone, including audio-only calls")

                if settings.detectMicrophone {
                    Text("Catches audio-only calls, like FaceTime Audio or iPhone calls on your Mac. Dictation and voice recording also pause breaks. Glance never listens; it only checks whether the microphone is on.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle("Video Playback", isOn: $settings.detectVideoPlayback)

                if settings.detectVideoPlayback {
                    Text("Detects native video apps and fullscreen browsers. For windowed browser video, add your browser as a Deep Focus app.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Picker("Detection mode", selection: Binding(
                        get: { settings.videoPlaybackMode },
                        set: { settings.videoPlaybackMode = $0 }
                    )) {
                        ForEach(SmartPauseVideoMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                }

                Toggle("Screen Recording & Sharing", isOn: $settings.detectScreenRecording)
                Toggle("Screenshot Tools", isOn: $settings.detectScreenshots)
                    .help("Pauses breaks when screenshot tools like CleanShot X or Shottr are active")
                Toggle("Fullscreen Gaming", isOn: $settings.detectFullscreenGaming)
            }

            calendarSection

            Section("Deep Focus Apps") {
                Text("Breaks are paused when these apps are active.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ForEach(settings.deepFocusApps) { app in
                    HStack {
                        if let icon = appIcon(for: app.bundleIdentifier) {
                            Image(nsImage: icon)
                                .resizable()
                                .frame(width: 20, height: 20)
                                .accessibilityHidden(true)
                        }

                        Text(app.name)

                        Spacer()

                        Picker("" as String, selection: Binding(
                            get: { app.mode },
                            set: { newMode in
                                var apps = settings.deepFocusApps
                                if let idx = apps.firstIndex(where: { $0.id == app.id }) {
                                    apps[idx] = DeepFocusApp(name: app.name, bundleIdentifier: app.bundleIdentifier, mode: newMode)
                                    settings.deepFocusApps = apps
                                }
                            }
                        )) {
                            ForEach(DeepFocusMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .frame(width: 180)
                        .accessibilityLabel("Mode for \(app.name)")

                        Button(role: .destructive) {
                            settings.deepFocusApps.removeAll { $0.id == app.id }
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(app.name)")
                    }
                }

                Button("Add an App...") {
                    pickApp()
                }
            }

            Section("Cooldown") {
                HStack {
                    Text("Delay after activity ends")
                    Picker("Delay after activity ends", selection: $settings.smartPauseCooldown) {
                        Text("No delay").tag(0)
                        Text("30 seconds").tag(30)
                        Text("1 minute").tag(60)
                        Text("2 minutes").tag(120)
                        Text("5 minutes").tag(300)
                    }
                    .labelsHidden()
                    .frame(width: 140)
                }

                Text("Prevents a break from starting immediately after an activity ends.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refreshCalendarAccess)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshCalendarAccess()
        }
    }

    // MARK: - Calendar

    private var calendarSection: some View {
        Section("Calendar") {
            Toggle("Pause During Calendar Events", isOn: Binding(
                get: { settings.calendarPauseEnabled },
                set: { isOn in
                    settings.calendarPauseEnabled = isOn
                    if isOn {
                        Task { await calendarManager.requestAccessIfNeeded() }
                    }
                }
            ))

            Text("Holds breaks while an event marks you as busy. Free, all-day, and declined events don't count.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if settings.calendarPauseEnabled {
                switch calendarManager.access {
                case .granted:
                    Picker("Start breaks early before events", selection: $settings.calendarLeadMinutes) {
                        Text("Off").tag(0)
                        Text("2 minutes").tag(2)
                        Text("5 minutes").tag(5)
                        Text("10 minutes").tag(10)
                        Text("15 minutes").tag(15)
                    }

                    if settings.calendarLeadMinutes > 0 {
                        Text("A break due this close to an event starts early so it's over in time. If it can't finish before the event, it waits until the event ends.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    DisclosureGroup {
                        ForEach(calendarManager.calendars) { calendar in
                            Toggle(isOn: calendarIncluded(calendar.id)) {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(Color(nsColor: calendar.color))
                                        .frame(width: 8, height: 8)
                                    Text(calendar.title)
                                    if !calendar.account.isEmpty {
                                        Text(calendar.account)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack {
                            Text("Calendars")
                            Spacer()
                            Text(includedCalendarsSummary)
                                .foregroundStyle(.secondary)
                        }
                    }

                case .denied:
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("Glance doesn't have access to your calendars. Allow it in System Settings → Privacy & Security → Calendars.")
                        Spacer()
                        Button("Open System Settings…") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                    .font(.caption)

                case .notDetermined:
                    HStack {
                        Text("Glance needs access to your calendars.")
                        Spacer()
                        Button("Allow Access…") {
                            Task { await calendarManager.requestAccessIfNeeded() }
                        }
                    }
                }

                Text("Glance only reads when events start and end and whether they mark you as busy. Event data never leaves your Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var includedCalendarsSummary: String {
        let excluded = Set(settings.calendarExcludedIDs)
        let total = calendarManager.calendars.count
        let included = calendarManager.calendars.filter { !excluded.contains($0.id) }.count
        return included == total
            ? String(localized: "All", comment: "All calendars are included")
            : String(localized: "\(included) of \(total)", comment: "Number of calendars included out of the total")
    }

    private func calendarIncluded(_ id: String) -> Binding<Bool> {
        Binding(
            get: { !settings.calendarExcludedIDs.contains(id) },
            set: { isIncluded in
                var excluded = settings.calendarExcludedIDs.filter { $0 != id }
                if !isIncluded { excluded.append(id) }
                settings.calendarExcludedIDs = excluded
            }
        )
    }

    private func refreshCalendarAccess() {
        guard settings.calendarPauseEnabled else { return }
        calendarManager.refreshAccess()
    }

    private func pickApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        if panel.runModal() == .OK, let url = panel.url {
            let bundle = Bundle(url: url)
            let name = bundle?.infoDictionary?["CFBundleName"] as? String
                ?? bundle?.infoDictionary?["CFBundleDisplayName"] as? String
                ?? url.deletingPathExtension().lastPathComponent
            let bundleID = bundle?.bundleIdentifier ?? url.lastPathComponent

            let app = DeepFocusApp(name: name, bundleIdentifier: bundleID, mode: .foreground)

            if !settings.deepFocusApps.contains(where: { $0.bundleIdentifier == bundleID }) {
                var apps = settings.deepFocusApps
                apps.append(app)
                settings.deepFocusApps = apps
            }
        }
    }

    private func appIcon(for bundleID: String) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}
