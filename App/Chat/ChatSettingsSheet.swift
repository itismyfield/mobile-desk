import SwiftUI

struct ChatSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @AppStorage("speechLocale") private var speechLocale = ""
    @AppStorage("finishOnPause") private var finishOnPause = false
    @AppStorage("chatAutoplay") private var autoplay = false

    let model: ChatModel
    let voice: Voice
    let crate: CrateDeviceSession?

    var body: some View {
        let selectedLang = Voice.dictationLanguage(speechLocale)
        return NavigationStack {
            Form {
                Section {
                    Toggle("autoplay", isOn: $autoplay)
                    Picker("spoken", selection: Binding(get: { selectedLang }, set: { speechLocale = $0 })) {
                        ForEach(Voice.languages.supported, id: \.self) { id in
                            Text(verbatim: locale.localizedString(forIdentifier: id) ?? id).tag(id)
                        }
                    }
                    .disabled(voice.listening)
                    .accessibilityIdentifier("dictationLanguage")
                    Toggle("finishOnPause", isOn: $finishOnPause)
                        .disabled(voice.listening)
                        .accessibilityIdentifier("finishOnPause")
                } header: {
                    Text("voice")
                } footer: {
                    Text("finishOnPauseHelp")
                }

                Section {
                    HStack {
                        Label(
                            model.offlineCache ? "bridgeOfflineCache" : "bridgeConnected",
                            systemImage: model.offlineCache ? "wifi.slash" : "checkmark.circle.fill"
                        )
                        .foregroundStyle(model.offlineCache ? .warningText : .successText)
                        Spacer()
                    }
                    if !model.bridgeAddress.isEmpty {
                        Text(verbatim: model.bridgeAddress)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondaryText)
                    }
                    if crate == nil || crate?.state == .unpaired {
                        Button("bridgeDisconnect", role: .destructive) {
                            dismiss()
                            model.disconnectBridge()
                        }
                        .disabled(model.busy)
                        .accessibilityIdentifier("bridgeDisconnect")
                    }
                } header: {
                    Text("bridgeConnectionTitle")
                }
                if let crate {
                    Section {
                        CrateDeviceControls(session: crate)
                    }
                }
            }
            .navigationTitle("chatSettingsTitle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }.tint(.primary)
                }
            }
        }
    }
}
