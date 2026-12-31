import SwiftUI

struct CrateDeviceControls: View {
    let session: CrateDeviceSession
    @State private var name = UIDevice.current.name

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("crateTitle").font(.headline)
            switch session.state {
            case .unpaired:
                TextField("crateDeviceName", text: $name)
                    .textFieldStyle(.roundedBorder)
                Button("beginPairing") { session.begin(name: name) }
                    .buttonStyle(.borderedProminent)
                    .disabled(name.isEmpty || session.setupBlocked)
            case .pending(let pairing, _):
                Text(verbatim: pairing.display_code)
                    .font(.largeTitle.bold().monospacedDigit())
                    .textSelection(.enabled)
                Text("crateApproval")
            case .paired(let device):
                Text(verbatim: device.name)
                Button("bridgeDisconnect", role: .destructive) { session.revoke() }
                    .accessibilityIdentifier("bridgeDisconnect")
            case .checking, .requesting, .revoking, .resetting:
                if !session.needsRetry { ProgressView() }
            }
            if session.canCancelPairing {
                Button("cancelPairing", role: .destructive) { session.cancelPairing() }
                    .accessibilityIdentifier("crateCancelPairing")
            }
            if let notice = session.notice {
                Text(LocalizedStringKey(notice)).font(.footnote)
                if session.needsRetry {
                    Button("retry") { session.retry() }
                }
            }
        }
        .buttonStyle(.borderless)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
