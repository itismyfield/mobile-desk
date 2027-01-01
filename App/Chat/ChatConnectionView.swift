import SwiftUI

struct ChatConnectionView: View {
    @Environment(\.locale) private var locale
    @AppStorage("speechLocale") private var speechLocale = ""
    @AppStorage("finishOnPause") private var finishOnPause = false
    @AppStorage("chatAutoplay") private var autoplay = false

    @FocusState private var editingAddress: Bool
    @Bindable var model: ChatModel
    let voice: Voice
    let catchUpStore: CatchUpStore
    let crate: CrateDeviceSession?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if catchUpStore.showsBundleBanner {
                    CatchUpBundleBanner(store: catchUpStore)
                }

                VStack(alignment: .leading, spacing: 14) {
                    Label("bridgeConnectionTitle", systemImage: "laptopcomputer.and.iphone")
                        .font(.headline)

                    Text("bridgePairToChat")
                        .font(.subheadline)
                        .foregroundStyle(.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    WrappingTextField(label: "bridgeAddress", placeholder: "bridgeAddressPlaceholder", text: $model.bridgeAddress, focused: $editingAddress)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(minHeight: 44)
                        .background {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Color(uiColor: .tertiarySystemFill))
                                .onTapGesture { editingAddress = true }
                        }
                        .disabled(model.busy || model.pairing != nil)
                        .accessibilityIdentifier("bridgeAddress")

                    Text("bridgeConnectionFooter")
                        .font(.footnote)
                        .foregroundStyle(.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("bridgeConnectionFooter")

                    if let pairing = model.pairing {
                        LabeledContent("bridgePairingCode", value: pairing.displayCode)
                            .font(.headline.monospacedDigit())
                            .accessibilityIdentifier("pairingCode")
                        Text(pairing.approved ? "approvedPairing" : "bridgePairingHint")
                            .font(.footnote)
                            .foregroundStyle(.secondaryText)
                        HStack(spacing: 12) {
                            Button(pairing.approved ? "finishPairing" : "checkApproval") {
                                if pairing.approved {
                                    model.redeem(pairing)
                                } else {
                                    model.checkStatus(pairing)
                                }
                            }
                            .buttonStyle(TouchTargetButtonStyle(.borderedProminent))
                            .tint(.accentFill)
                            .frame(minHeight: 44)
                            .disabled(model.busy)
                            .accessibilityIdentifier("pairingAction")

                            Spacer()

                            Button("cancelPairing", role: .destructive) {
                                model.cancel(pairing)
                            }
                            .buttonStyle(TouchTargetButtonStyle(.automatic))
                            .frame(minHeight: 44)
                            .disabled(model.busy)
                            .accessibilityIdentifier("cancelPairing")
                        }
                    } else {
                        Button("beginPairing") {
                            model.beginPairing()
                        }
                        .buttonStyle(TouchTargetButtonStyle(.borderedProminent))
                        .tint(.accentFill)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .disabled(model.busy || model.bridgeAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("beginPairing")
                    }

                    if let notice = model.notice {
                        Text(notice)
                            .font(.footnote)
                            .foregroundStyle(.secondaryText)
                            .accessibilityIdentifier("status")
                    }
                }
                .padding(16)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))

                if let crate {
                    CrateDeviceControls(session: crate)
                        .padding(16)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
                }
                voiceSettingsCard
            }
            .padding(16)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var voiceSettingsCard: some View {
        let selectedLang = Voice.dictationLanguage(speechLocale)
        return VStack(alignment: .leading, spacing: 12) {
            Text("voice")
                .font(.headline)

            Toggle("autoplay", isOn: $autoplay)

            MenuPickerField(
                title: "spoken",
                selection: Binding(get: { selectedLang }, set: { speechLocale = $0 }),
                value: Text(verbatim: locale.localizedString(forIdentifier: selectedLang) ?? selectedLang)
            ) {
                ForEach(Voice.languages.supported, id: \.self) { id in
                    Text(verbatim: locale.localizedString(forIdentifier: id) ?? id).tag(id)
                }
            }
            .disabled(voice.listening)
            .accessibilityIdentifier("dictationLanguage")

            Toggle("finishOnPause", isOn: $finishOnPause)
                .disabled(voice.listening)
                .accessibilityIdentifier("finishOnPause")

            Text("finishOnPauseHelp")
                .font(.footnote)
                .foregroundStyle(.secondaryText)
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }
}
