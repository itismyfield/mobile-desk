import SwiftUI

struct CrateDeviceControls: View {
    let session: CrateDeviceSession
    @State private var name = UIDevice.current.name
    @State private var awaitingResult = false
    @FocusState private var editingName: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("crateTitle").font(.headline)
            switch session.state {
            case .unpaired:
                TextField("crateDeviceName", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($editingName)
                    .background {
                        Color.clear
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                            .onTapGesture { editingName = true }
                    }
                Button("beginPairing") {
                    awaitingResult = true
                    session.begin(name: name)
                }
                .buttonStyle(TouchTargetButtonStyle(.borderedProminent))
                .tint(.accentFill)
                .disabled(name.isEmpty || session.setupBlocked)
            case .pending(let pairing, _):
                Text(verbatim: pairing.display_code)
                    .font(.largeTitle.bold().monospacedDigit())
                    .textSelection(.enabled)
                Text("crateApproval")
            case .paired(let device):
                Text(verbatim: device.name)
                Button("bridgeDisconnect", role: .destructive) {
                    awaitingResult = true
                    session.revoke()
                }
                .accessibilityIdentifier("bridgeDisconnect")
            case .checking, .requesting, .revoking, .resetting:
                if !session.needsRetry { ProgressView() }
            }
            if session.canCancelPairing {
                Button("cancelPairing", role: .destructive) {
                    awaitingResult = false
                    session.cancelPairing()
                    AppHaptics.shared.replySent()
                }
                .accessibilityIdentifier("crateCancelPairing")
            }
            if let notice = session.notice {
                Text(LocalizedStringKey(notice)).font(.footnote)
                if session.needsRetry {
                    Button("retry") {
                        awaitingResult = true
                        session.retry()
                    }
                }
            }
        }
        .buttonStyle(TouchTargetButtonStyle(.borderless))
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: session.state) { old, new in
            switch (old, new) {
            case (_, .pending), (_, .paired), (.revoking, .unpaired), (.resetting, .unpaired):
                finish(AppHaptics.shared.replySent)
            default: break
            }
        }
        .onChange(of: session.notice) { _, notice in
            let rejected = ["crateDMFailed", "pairingEnded", "crateRejected", "crateConflict", "crateInvalidName"]
            if session.needsRetry || rejected.contains(notice ?? "") {
                finish(AppHaptics.shared.replyFailed)
            }
        }
    }

    private func finish(_ feedback: () -> Void) {
        guard awaitingResult else { return }
        awaitingResult = false
        feedback()
    }
}
