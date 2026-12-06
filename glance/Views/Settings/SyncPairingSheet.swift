import SwiftUI

extension View {
    /// Shows the pairing flow (an incoming request, or the code to compare)
    /// whenever one is in progress, whichever Settings tab is open.
    func syncPairingSheet() -> some View {
        modifier(SyncPairingSheet())
    }
}

private struct SyncPairingSheet: ViewModifier {
    @EnvironmentObject var sync: SyncCoordinator

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(
            get: { sync.pairing != nil },
            set: { if !$0 { sync.cancelPairing() } }
        )) {
            SyncPairingView()
                .environmentObject(sync)
        }
    }
}

struct SyncPairingView: View {
    @EnvironmentObject var sync: SyncCoordinator

    var body: some View {
        VStack(spacing: 14) {
            if let state = sync.pairing {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 32))
                    .foregroundStyle(Color.accentColor)

                Text(title(state))
                    .font(.headline)
                    .multilineTextAlignment(.center)

                if let code = state.code {
                    Text(Self.formatted(code))
                        .font(.system(size: 44, weight: .semibold, design: .monospaced))
                        .accessibilityLabel(code.map(String.init).joined(separator: " "))
                        .padding(.vertical, 4)
                }

                Text(message(state))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                if isWaiting(state) {
                    ProgressView()
                        .controlSize(.small)
                }

                buttons(state)
                    .padding(.top, 6)
            }
        }
        .padding(24)
        .frame(width: 380)
    }

    @ViewBuilder
    private func buttons(_ state: SyncPairingState) -> some View {
        HStack {
            switch state.phase {
            case .incomingRequest:
                Button("Ignore", role: .cancel) { sync.cancelPairing() }
                    .keyboardShortcut(.cancelAction)
                Button("Pair") { sync.acceptPairingRequest() }
                    .keyboardShortcut(.defaultAction)
            case .comparing:
                Button("Cancel", role: .cancel) { sync.cancelPairing() }
                    .keyboardShortcut(.cancelAction)
                Button("Codes Match") { sync.confirmPairingCode() }
                    .keyboardShortcut(.defaultAction)
            case .waitingForPeer, .waitingForPeerConfirmation:
                Button("Cancel", role: .cancel) { sync.cancelPairing() }
                    .keyboardShortcut(.cancelAction)
            case .paired, .failed:
                Button("Done") { sync.cancelPairing() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func title(_ state: SyncPairingState) -> String {
        let name = state.peerName
        switch state.phase {
        case .incomingRequest: return "“\(name)” wants to sync with this Mac"
        case .waitingForPeer: return "Pairing with “\(name)”"
        case .comparing, .waitingForPeerConfirmation: return "Do the codes match?"
        case .paired: return "Paired with “\(name)”"
        case .failed: return "Couldn't pair with “\(name)”"
        }
    }

    private func message(_ state: SyncPairingState) -> String {
        let name = state.peerName
        switch state.phase {
        case .incomingRequest:
            return "Only pair if you started this on \(name). Next, you'll compare a code on both Macs."
        case .waitingForPeer:
            return state.role == .initiator
                ? "Choose Pair on \(name) to continue."
                : "Waiting for \(name)…"
        case .comparing:
            return "Check that \(name) shows the same code. If it doesn't, cancel: something else may be on the network."
        case .waitingForPeerConfirmation:
            return "Now choose Codes Match on \(name)."
        case .paired:
            return "These Macs now see each other's countdowns, over an encrypted connection."
        case .failed(let failure):
            return failureMessage(failure, name: name) + " Nothing was saved."
        }
    }

    private func failureMessage(_ failure: SyncPairingFailure, name: String) -> String {
        switch failure {
        case .declined: return "\(name) didn't accept, or is busy. Try again in a minute."
        case .cancelled: return "Pairing was cancelled on \(name)."
        case .timedOut: return "Pairing took too long."
        case .connectionLost: return "Lost the connection to \(name)."
        case .verificationFailed: return "The two Macs couldn't verify each other."
        case .couldNotSave: return "The pairing couldn't be saved to the keychain."
        }
    }

    private func isWaiting(_ state: SyncPairingState) -> Bool {
        switch state.phase {
        case .waitingForPeer, .waitingForPeerConfirmation: return true
        default: return false
        }
    }

    /// "123456" → "123 456", easier to compare at a glance.
    static func formatted(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }
}
