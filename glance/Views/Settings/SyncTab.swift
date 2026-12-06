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
                if sync.networkStatus == .localNetworkDenied {
                    Section {
                        localNetworkDeniedHint
                    }
                }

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

                Section("Paired Macs") {
                    if sync.pairedPeers.isEmpty {
                        Text("No paired Macs yet. Pair one below to see its countdown here.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(sync.pairedPeers) { peer in
                            pairedRow(peer)
                        }
                    }
                }

                Section("Nearby, Not Paired") {
                    if sync.nearbyPeers.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Looking for other Macs running glance…")
                                .foregroundStyle(.secondary)
                        }
                        if sync.networkStatus != .localNetworkDenied {
                            Text("Turn on sync in glance on your other Macs too. If one still doesn't show up, make sure glance is allowed in System Settings → Privacy & Security → Local Network.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(sync.nearbyPeers) { peer in
                            nearbyRow(peer)
                        }
                    }
                }

                Section {
                    Text("Only Macs you pair can see this Mac's countdown or share breaks with it, and everything paired Macs send each other is encrypted. Other Macs on this network running glance with sync on see this Mac's name, nothing else.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// macOS 15 and later: glance is off in Privacy & Security → Local
    /// Network, so it can't find or reach any other Mac.
    private var localNetworkDeniedHint: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("glance isn't allowed to use the local network, so it can't find your other Macs. Allow it in System Settings → Privacy & Security → Local Network.")
            Spacer()
            Button("Open System Settings…") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        .font(.caption)
    }

    private func pairedRow(_ peer: SyncPeer) -> some View {
        HStack(spacing: 8) {
            statusDot(peer.status)
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.name)
                if peer.status == .needsPairing {
                    Group {
                        if peer.olderGlanceHoldsPairing {
                            Text("\(peer.name) has an older version of glance. Choose Pair Again here first, then on that Mac. Or update glance there.",
                                 comment: "Paired Mac that needs pairing again but runs an older glance, which only joins in if Pair Again is chosen here first; argument is its name")
                        } else {
                            Text("Needs attention. Choose Pair Again, then compare the codes on both Macs.")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            Text(pairedStatusText(peer))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            if peer.status == .needsPairing {
                Button("Pair Again") { sync.pair(with: peer.id) }
                    .disabled(!sync.canPair(with: peer.id))
            }
            Button("Unpair") { sync.unpair(peer.id) }
        }
    }

    private func nearbyRow(_ peer: SyncPeer) -> some View {
        HStack(spacing: 8) {
            statusDot(peer.status)
            Text(peer.name)
            Spacer()
            if peer.pairingProblem == .unfinishedHere {
                Text("Pairing didn't finish")
                    .foregroundStyle(.secondary)
            }
            if peer.status == .online {
                Button("Pair…") { sync.pair(with: peer.id) }
                    .disabled(!sync.canPair(with: peer.id))
            } else {
                Text(nearbyStatusText(peer.status))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func statusDot(_ status: SyncPeer.Status) -> some View {
        Circle()
            .fill(statusColor(status))
            .frame(width: 8, height: 8)
    }

    private func statusColor(_ status: SyncPeer.Status) -> Color {
        switch status {
        case .online: return .green
        case .connecting, .offline: return .gray
        case .unreachable, .needsPairing: return .orange
        case .needsUpdate: return .red
        }
    }

    private func pairedStatusText(_ peer: SyncPeer) -> String {
        switch peer.status {
        case .online: return peer.countdown?.displayText ?? String(localized: "Connected", comment: "Status of another Mac in the Sync settings")
        case .connecting: return String(localized: "Connecting…", comment: "Status of another Mac in the Sync settings")
        case .unreachable: return String(localized: "Unreachable", comment: "Status of another Mac in the Sync settings")
        case .needsUpdate: return String(localized: "Needs a glance update", comment: "Status of another Mac in the Sync settings")
        case .needsPairing: return problemText(peer.pairingProblem)
        case .offline: return String(localized: "Not nearby", comment: "Status of another Mac in the Sync settings")
        }
    }

    private func problemText(_ problem: SyncPairingProblem?) -> String {
        switch problem {
        case .keysDontMatch: return String(localized: "Pairings don't match", comment: "Status of a paired Mac in the Sync settings: both Macs hold a pairing with each other, but not the same one")
        case .missingKey: return String(localized: "Pairing key missing", comment: "Status of a paired Mac in the Sync settings: this Mac's key for it is gone from the keychain")
        case .couldNotVerify: return String(localized: "Couldn't verify that Mac", comment: "Status of a paired Mac in the Sync settings: it couldn't prove it holds the pairing")
        case .notPairedThere, .unfinishedHere, nil: return String(localized: "Not paired on that Mac", comment: "Status of another Mac in the Sync settings")
        }
    }

    private func nearbyStatusText(_ status: SyncPeer.Status) -> String {
        switch status {
        case .connecting: return String(localized: "Connecting…", comment: "Status of another Mac in the Sync settings")
        case .unreachable: return String(localized: "Unreachable", comment: "Status of another Mac in the Sync settings")
        case .needsUpdate: return String(localized: "Needs a glance update", comment: "Status of another Mac in the Sync settings")
        case .online, .needsPairing, .offline: return ""
        }
    }
}
