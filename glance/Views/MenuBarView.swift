import SwiftUI

struct MenuBarView: View {
    @EnvironmentObject var breakManager: BreakManager
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var sync: SyncCoordinator
    @ObservedObject private var updateManager = UpdateManager.shared
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(spacing: 0) {
            if updateManager.updateAvailable {
                updateBanner
                Divider()
            }
            timerSection
            Divider()
            if sync.isRunning && !sync.onlinePeers.isEmpty {
                otherMacsSection
                Divider()
            }
            actionsSection
            Divider()
            footerSection
        }
        .frame(width: 280)
    }

    private var updateBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: isUpdateFailed ? "exclamationmark.triangle.fill" : "arrow.down.circle.fill")
                .foregroundStyle(isUpdateFailed ? .orange : .blue)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(updateBannerTitle)
                    .font(.caption.weight(.medium))
                switch updateManager.installState {
                case .downloading(let fraction):
                    if let fraction {
                        ProgressView(value: fraction)
                            .controlSize(.small)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                    }
                case .failed(let failure):
                    Text(failure.message)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                default:
                    EmptyView()
                }
            }
            Spacer()
            switch updateManager.installState {
            case .idle:
                Button("Update") {
                    updateManager.updateNow()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            case .ready:
                Button("Install Now") {
                    updateManager.updateNow()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            case .failed:
                Button("Open Release Page") {
                    updateManager.openReleasePage()
                }
                .controlSize(.small)
            case .verifying, .installing:
                ProgressView()
                    .controlSize(.small)
            case .downloading:
                EmptyView()
            }
            if updateManager.installState != .installing {
                Button {
                    updateManager.dismissUpdate()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss update")
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var isUpdateFailed: Bool {
        if case .failed = updateManager.installState { return true }
        return false
    }

    private var updateBannerTitle: String {
        let version = updateManager.latestVersion
        switch updateManager.installState {
        case .idle:
            return String(localized: "Glance \(version) available")
        case .downloading:
            return String(localized: "Downloading Glance \(version)…", comment: "Argument is a version number")
        case .verifying:
            return String(localized: "Verifying Glance \(version)…", comment: "Argument is a version number; checking the download's code signature")
        case .ready:
            return String(localized: "Glance \(version) is ready to install", comment: "Argument is a version number; the update is downloaded and verified")
        case .installing:
            return String(localized: "Installing Glance \(version)…", comment: "Argument is a version number")
        case .failed:
            return String(localized: "Couldn't update Glance", comment: "An update failed to download or install")
        }
    }

    private var stateIcon: String {
        switch breakManager.state {
        case .working, .reminding: return "eye"
        case .onBreak: return "eye.slash"
        case .paused, .smartPaused: return "pause.circle"
        case .idle: return "moon"
        case .outsideSchedule: return "clock.badge.xmark"
        }
    }

    private var stateDescription: String {
        switch breakManager.state {
        case .working: return String(localized: "Working", comment: "Current state, shown in the menu bar popover")
        case .reminding: return String(localized: "Break coming up", comment: "Current state, shown in the menu bar popover")
        case .onBreak(let isLong): return isLong ? String(localized: "Long break", comment: "Current state, shown in the menu bar popover") : String(localized: "Short break", comment: "Current state, shown in the menu bar popover")
        case .paused: return String(localized: "Paused", comment: "Current state, shown in the menu bar popover")
        case .smartPaused(let reason): return String(localized: "Paused — \(reason)", comment: "Argument is why breaks are paused, e.g. Meeting or Call")
        case .idle: return String(localized: "Idle", comment: "Current state, shown in the menu bar popover")
        case .outsideSchedule: return String(localized: "Outside schedule", comment: "Current state, shown in the menu bar popover")
        }
    }

    // MARK: - Timer

    private var timerSection: some View {
        VStack(spacing: 8) {
            // Same spacing as the outer stack, so wrapping changes nothing on
            // screen — it lets VoiceOver read the countdown as one element.
            VStack(spacing: 8) {
                switch breakManager.state {
                case .working, .reminding:
                    Text(breakManager.formattedTimeUntilBreak)
                        .font(.system(size: 24, weight: .medium).monospacedDigit())

                    Text(stateDescription)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    ProgressView(value: workProgress)
                        .tint(.accentColor)

                case .onBreak:
                    Text(breakManager.formattedBreakTimeRemaining)
                        .font(.system(size: 24, weight: .medium).monospacedDigit())
                        .foregroundColor(.accentColor)

                    Text(stateDescription)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    ProgressView(value: breakManager.breakProgress)
                        .tint(.accentColor)

                default:
                    Image(systemName: stateIcon)
                        .font(.title2)
                        .foregroundStyle(.secondary)

                    Text(stateDescription)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(stateDescription)
            .accessibilityValue(timerAccessibilityValue)
            .accessibilityAddTraits(.updatesFrequently)

            HStack(spacing: 12) {
                Label(breakManager.shortBreakCount.formatted(), systemImage: "arrow.clockwise")
                    .help("Breaks taken")
                    .accessibilityLabel("Breaks taken: \(breakManager.shortBreakCount)")
                Label(formatDuration(breakManager.totalScreenTime), systemImage: "desktopcomputer")
                    .help("Screen time")
                    .accessibilityLabel("Screen time: \(formatDuration(breakManager.totalScreenTime))")
                Label(StatsManager.shared.todayStats.screenScore.formatted(), systemImage: "chart.bar")
                    .help("Screen Score")
                    .accessibilityLabel("Screen Score: \(StatsManager.shared.todayStats.screenScore)")
            }
            .font(.caption)
            .foregroundStyle(.tertiary)

            // Pomodoro cycle counter
            if settings.timerMode == .pomodoro {
                Text(breakManager.formattedPomodoroCycle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            // Time since last break (#1)
            if case .working = breakManager.state {
                Text(breakManager.formattedTimeSinceLastBreak)
                    .font(.caption2)
                    .foregroundStyle(.quaternary)
            }
        }
        .padding()
    }

    private var timerAccessibilityValue: String {
        switch breakManager.state {
        case .working, .reminding:
            return String(localized: "\(Accessibility.spokenDuration(breakManager.secondsUntilBreak)) until your next break", comment: "VoiceOver value; argument is a spoken duration")
        case .onBreak:
            if breakManager.isAwaitingBackToWork { return String(localized: "Finished", comment: "VoiceOver value when the break countdown has ended") }
            let remaining = max(0, breakManager.currentBreakDuration - breakManager.secondsIntoBreak)
            return String(localized: "\(Accessibility.spokenDuration(remaining)) left", comment: "VoiceOver value; argument is a spoken duration")
        default:
            return ""
        }
    }

    private var workProgress: Double {
        let totalMinutes = settings.timerMode == .pomodoro
            ? settings.pomodoroWorkMinutes
            : settings.shortBreakInterval
        let total = Double(totalMinutes * 60)
        guard total > 0 else { return 0 }
        let progress = 1.0 - (Double(breakManager.secondsUntilBreak) / total)
        return min(max(progress, 0), 1)
    }

    // MARK: - Other Macs

    private var otherMacsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Other Macs")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            ForEach(sync.onlinePeers) { peer in
                HStack {
                    Text(peer.name)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer()
                    Text(peer.countdown?.displayText ?? "—")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Actions

    private var actionsSection: some View {
        VStack(spacing: 6) {
            if breakManager.state == .paused || breakManager.isPausedByUser {
                Button {
                    breakManager.resumeByUser()
                } label: {
                    Label("Resume", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                Button {
                    breakManager.startBreakNow()
                } label: {
                    Label("Take a Break", systemImage: "eye")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                HStack(spacing: 6) {
                    Menu("Pause") {
                        Button("Pause for 5 min") { breakManager.pauseTemporarily(seconds: 300) }
                        Button("Pause for 15 min") { breakManager.pauseTemporarily(seconds: 900) }
                        Button("Pause for 30 min") { breakManager.pauseTemporarily(seconds: 1800) }
                        Button("Pause for 1 hour") { breakManager.pauseTemporarily(seconds: 3600) }
                        Divider()
                        Button("Pause indefinitely") { breakManager.pauseByUser() }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(!breakManager.canPauseNow)

                    if settings.longBreakEnabled && !isOnBreakOrCountdown {
                        Button("Long Break") {
                            breakManager.startLongBreakNow()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .controlSize(.regular)
            }
        }
        .padding()
    }

    private var isOnBreakOrCountdown: Bool {
        switch breakManager.state {
        case .onBreak: return true
        default: return false
        }
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack {
            settingsButton

            Spacer()

            Button {
                NSApp.terminate(nil)
            } label: {
                Text("Quit")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var settingsButton: some View {
        Button {
            NotificationCenter.default.post(name: .dismissPopover, object: nil)
            openSettings()
            NSApp.activate(ignoringOtherApps: true)
        } label: {
            Label("Settings…", systemImage: "gear")
        }
        .buttonStyle(.borderless)
    }

    // MARK: - Helpers

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let hours = Int(seconds) / 3600
        let mins = (Int(seconds) % 3600) / 60
        if hours > 0 {
            return String(localized: "\(hours)h \(mins)m", comment: "Compact duration in hours and minutes")
        }
        return String(localized: "\(mins)m", comment: "Compact duration in minutes")
    }
}

#Preview {
    MenuBarView()
        .environmentObject(BreakManager.shared)
        .environmentObject(AppSettings.shared)
        .environmentObject(SyncCoordinator(
            transport: BonjourSyncTransport(),
            deviceID: { DeviceID(UUID()) },
            deviceName: "Preview Mac",
            appVersion: "",
            countdown: { SyncCountdown(phase: .working, secondsRemaining: 600) },
            keyStore: InMemorySyncKeyStore(),
            pairedPeerStore: InMemoryPairedPeerStore()
        ))
}
