import SwiftUI

/// The panes of the settings window, in sidebar order.
enum SettingsPane: String, CaseIterable, Identifiable {
    case stats, general, breaks, smartPause, schedule, sync, wellness, appearance, sounds, automations

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .stats: "Stats"
        case .general: "General"
        case .breaks: "Breaks"
        case .smartPause: "Smart Pause"
        case .schedule: "Schedule"
        case .sync: "Sync"
        case .wellness: "Wellness"
        case .appearance: "Appearance"
        case .sounds: "Sounds"
        case .automations: "Automations"
        }
    }

    var systemImage: String {
        switch self {
        case .stats: "chart.bar"
        case .general: "gear"
        case .breaks: "timer"
        case .smartPause: "brain.head.profile"
        case .schedule: "calendar"
        case .sync: "arrow.triangle.2.circlepath"
        case .wellness: "heart"
        case .appearance: "paintbrush"
        case .sounds: "speaker.wave.2"
        case .automations: "bolt"
        }
    }
}

/// A sidebar rather than toolbar tabs: ten panes overflow a toolbar at any
/// reasonable window width (more so in longer languages), and a sidebar is
/// how System Settings presents many panes.
struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var selection: SettingsPane? = .general

    var body: some View {
        NavigationSplitView {
            List(SettingsPane.allCases, selection: $selection) { pane in
                Label(pane.title, systemImage: pane.systemImage)
                    .tag(pane)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            let pane = selection ?? .general
            paneView(pane)
                .navigationTitle(pane.title)
        }
        .frame(width: 820, height: 540)
        .syncPairingSheet()
        .environmentObject(settings)
    }

    @ViewBuilder
    private func paneView(_ pane: SettingsPane) -> some View {
        switch pane {
        case .stats: StatsTab()
        case .general: GeneralTab()
        case .breaks: BreaksTab()
        case .smartPause: SmartPauseTab()
        case .schedule: ScheduleTab()
        case .sync: SyncTab()
        case .wellness: WellnessTab()
        case .appearance: AppearanceTab()
        case .sounds: SoundsTab()
        case .automations: AutomationTab()
        }
    }
}
