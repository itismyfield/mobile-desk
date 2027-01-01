import SwiftUI

struct ChatModelPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let model: ChatModel
    @State private var customModel = ""

    private var isKorean: Bool {
        locale.language.languageCode?.identifier == "ko"
    }

    private var currentValue: String {
        let trimmed = model.currentConversationModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "default" : trimmed
    }

    private var options: [String] {
        model.availableConversationModels
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    AdaptiveAccessibilityStack(horizontalSpacing: 12, verticalSpacing: 4) {
                        Text(model.chosenConversationModel == nil ? "chatModelLastUsedLabel" : "chatModelCurrentLabel")
                            .font(.subheadline)
                            .foregroundStyle(.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(verbatim: displayName(for: currentValue))
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 44)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("chatCurrentModelRow")
                }

                Section {
                    ForEach(options, id: \.self) { option in
                        let selected = model.chosenConversationModel != nil
                            && option.caseInsensitiveCompare(currentValue) == .orderedSame
                        Button {
                            selectModel(option)
                        } label: {
                            HStack(spacing: 12) {
                                Text(verbatim: displayName(for: option))
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.tint)
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(model.changingModel || model.offlineCache || model.hasMissingSelection)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("chatModelOption_\(option)")
                    }
                } header: {
                    Text("chatModelChooseHeader")
                } footer: {
                    Text("chatModelScopeFooter")
                        .font(.footnote)
                        .lineSpacing(isKorean ? 3 : 0)
                }

                Section {
                    TextField("chatModelCustomPlaceholder", text: $customModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(customModel.isEmpty ? .subheadline : .subheadline.monospaced())
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("chatModelCustomField")

                    Button("chatModelApplyCustom") {
                        let trimmed = customModel.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        selectModel(trimmed)
                    }
                    .frame(minHeight: 44)
                    .disabled(
                        model.changingModel
                            || model.offlineCache
                            || model.hasMissingSelection
                            || customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                    .accessibilityIdentifier("chatModelApplyCustomButton")
                } header: {
                    Text("chatModelCustomHeader")
                }
            }
            .navigationTitle("chatModelPickerTitle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }.tint(.primary)
                }
            }
            .task {
                if let ids = model.activeConversationIDs {
                    model.refreshConversationSettings(agentID: ids.agentID, channelID: ids.channelID)
                }
            }
        }
    }

    private func displayName(for selector: String) -> String {
        if selector.caseInsensitiveCompare("default") == .orderedSame {
            return String(localized: "chatModelDefaultName", locale: locale)
        }
        return selector
    }

    private func selectModel(_ selector: String) {
        Task {
            let ok = await model.changeConversationModel(to: selector)
            if ok {
                dismiss()
            }
        }
    }
}
