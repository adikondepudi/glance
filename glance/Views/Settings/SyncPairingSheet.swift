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
                // Deliberately no default button, and disabled for a moment:
                // Return pressed in another app must never accept a pairing.
                Button("Pair") { sync.acceptPairingRequest() }
                    .disabled(!state.canRespond)
            case .comparing:
                Button("Cancel", role: .cancel) { sync.cancelPairing() }
                    .keyboardShortcut(.cancelAction)
                Button("Codes Match") { sync.confirmPairingCode() }
                    .disabled(!state.canRespond)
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
        case .incomingRequest: return String(localized: "“\(name)” wants to sync with this Mac", comment: "Pairing sheet title; argument is the other Mac's name")
        case .waitingForPeer: return String(localized: "Pairing with “\(name)”", comment: "Pairing sheet title; argument is the other Mac's name")
        case .comparing, .waitingForPeerConfirmation: return String(localized: "Do the codes match?", comment: "Pairing sheet title while comparing the 6-digit security code shown on both Macs")
        case .paired: return String(localized: "Paired with “\(name)”", comment: "Pairing sheet title; argument is the other Mac's name")
        case .failed: return String(localized: "Couldn't pair with “\(name)”", comment: "Pairing sheet title; argument is the other Mac's name")
        }
    }

    private func message(_ state: SyncPairingState) -> String {
        let name = state.peerName
        switch state.phase {
        case .incomingRequest:
            return String(localized: "Only pair if you started this on \(name). Next, you'll compare a code on both Macs.", comment: "Pairing sheet message; argument is the other Mac's name")
        case .waitingForPeer:
            if state.isPairAgain {
                return String(localized: "Choose Pair Again on \(name) to continue.", comment: "Pairing sheet message while re-pairing with a Mac that still holds an old pairing (it gets no prompt); argument is its name")
            }
            guard state.role == .initiator else {
                return String(localized: "Waiting for \(name)…", comment: "Pairing sheet message; argument is the other Mac's name")
            }
            return String(localized: "Choose Pair on \(name) to continue.", comment: "Pairing sheet message; argument is the other Mac's name")
        case .comparing:
            return String(localized: "Check that \(name) shows the same code. If it doesn't, cancel: something else may be on the network.", comment: "Security check while pairing: the user compares the 6-digit code shown here with the one on the other Mac (argument is its name). Keep the warning explicit.")
        case .waitingForPeerConfirmation:
            return String(localized: "Now choose Codes Match on \(name).", comment: "Pairing sheet message; argument is the other Mac's name")
        case .paired:
            return String(localized: "These Macs now see each other's countdowns, over an encrypted connection.", comment: "Pairing succeeded")
        case .failed(let failure):
            return String(localized: "\(failureMessage(failure, name: name)) Nothing was saved.", comment: "Pairing failed; argument is the reason, a full sentence")
        }
    }

    private func failureMessage(_ failure: SyncPairingFailure, name: String) -> String {
        switch failure {
        case .declined: return String(localized: "\(name) didn't accept, or is busy. Try again in a minute.", comment: "Why pairing failed; argument is the other Mac's name")
        case .cancelled: return String(localized: "Pairing was cancelled on \(name).", comment: "Why pairing failed; argument is the other Mac's name")
        case .timedOut: return String(localized: "Pairing took too long.", comment: "Why pairing failed")
        case .connectionLost: return String(localized: "Lost the connection to \(name).", comment: "Why pairing failed; argument is the other Mac's name")
        case .verificationFailed: return String(localized: "The two Macs couldn't verify each other.", comment: "Why pairing failed")
        case .couldNotSave: return String(localized: "The pairing couldn't be saved to the keychain.", comment: "Why pairing failed")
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
