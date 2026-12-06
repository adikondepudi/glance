import SwiftUI

struct SyncTab: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var sync: SyncCoordinator

    var body: some View {
        Form {
            Section {
                Toggle("Sync with my other Macs", isOn: $settings.syncEnabled)
                Text("Local network only. Nothing leaves your network.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if settings.syncEnabled {
                Section("This Mac") {
                    TextField("Name", text: $settings.syncDeviceName,
                              prompt: Text(SyncDeviceName.computerName))
                }

                Section("Breaks") {
                    Toggle("Show breaks from my other Macs", isOn: $settings.syncShowRemoteBreaks)
                    Text("A break that starts on another Mac starts here too, with the same time left, and skipping or ending it on any Mac ends it everywhere. Breaks from other Macs don't show while this Mac is paused, idle or outside its schedule.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Nearby Macs") {
                    if sync.peers.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Looking for other Macs running glance…")
                                .foregroundStyle(.secondary)
                        }
                        Text("Turn on sync in glance on your other Macs too. If one still doesn't show up, make sure glance is allowed in System Settings → Privacy & Security → Local Network.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(sync.peers) { peer in
                            peerRow(peer)
                        }
                    }
                }

                Section {
                    Text("Any Mac on this network running glance with sync on can see this Mac's name and countdown, and share breaks with it — nothing else.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func peerRow(_ peer: SyncPeer) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor(peer.status))
                .frame(width: 8, height: 8)
            Text(peer.name)
            Spacer()
            Text(statusText(peer))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    private func statusColor(_ status: SyncPeer.Status) -> Color {
        switch status {
        case .online: return .green
        case .connecting: return .gray
        case .unreachable: return .orange
        case .needsUpdate: return .red
        }
    }

    private func statusText(_ peer: SyncPeer) -> String {
        switch peer.status {
        case .online: return peer.countdown?.displayText ?? "Connected"
        case .connecting: return "Connecting…"
        case .unreachable: return "Unreachable"
        case .needsUpdate: return "Needs a glance update"
        }
    }
}
