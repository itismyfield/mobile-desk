import SwiftUI

struct ChatToolbar: ToolbarContent {
    let model: ChatModel
    let voice: Voice
    let locale: Locale
    @Binding var search: ChatSearchState
    @Binding var showingAgentPicker: Bool
    @Binding var showingSettingsSheet: Bool
    @Binding var showingModelPicker: Bool
    @Binding var showingNewConversationConfirm: Bool
    @FocusState.Binding var editing: Bool
    @FocusState.Binding var searchFocused: Bool

    @ToolbarContentBuilder
    var body: some ToolbarContent {
        if model.connected {
            ToolbarItem(placement: .principal) {
                Button {
                    voice.stop()
                    AppHaptics.shared.deckOpened()
                    showingAgentPicker = true
                } label: {
                    HStack(spacing: 8) {
                        AgentBotAvatarView(agentID: model.selectedAgent?.id ?? model.selectedAgentID ?? "agent", status: model.selectedAgentStatus, size: 28)

                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 5) {
                                Text(verbatim: model.selectedAgent?.title(locale) ?? model.selectedAgentID ?? "-")
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                if let agent = model.selectedAgent,
                                   agent.channels.count > 1,
                                   let channel = model.selectedChannel {
                                    Text(verbatim: channel.shortBadge)
                                        .font(.caption2.monospaced().weight(.semibold))
                                        .foregroundStyle(.accentText)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentFill.opacity(0.14), in: Capsule())
                                }

                                Image(systemName: "chevron.down")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondaryText)
                            }

                            if model.isSelectedAgentWorking {
                                Text("chatAgentStatusWorking")
                                    .font(.caption2)
                                    .foregroundStyle(.secondaryText)
                                    .lineLimit(1)
                            } else if let activeModel = model.currentConversationModel,
                                      !activeModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(verbatim: activeModel)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondaryText)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.agents.isEmpty)
                .accessibilityIdentifier("selectAgent")
                .accessibilityHint(Text("chatOpenAgentPickerHint"))
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                if editing {
                    Button("done") { editing = false }.tint(.primary)
                } else {
                    #if DEBUG
                    if ChatDemoMode.allowsSimulatedReply {
                        Button {
                            model.deliverSimulatedDemoReply()
                        } label: {
                            Image(systemName: "plus.bubble")
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .tint(.primary)
                        .accessibilityIdentifier("demoDeliverReply")
                    }
                    #endif

                    Button {
                        model.refreshAll()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(model.busy)
                    .accessibilityLabel(Text("chatRefreshAction"))
                    .tint(.primary)
                    .accessibilityIdentifier("refreshChat")

                    Menu {
                        Button {
                            search.isShowing = true
                            searchFocused = true
                        } label: {
                            Label("chatSearchAction", systemImage: "magnifyingglass")
                        }
                        .disabled(model.hasMissingSelection)
                        .accessibilityIdentifier("chatSearchButton")

                        Button {
                            showingNewConversationConfirm = true
                        } label: {
                            Label("chatNewConversationAction", systemImage: "square.and.pencil")
                        }
                        .disabled(model.hasMissingSelection || model.offlineCache || model.startingNewConversation)
                        .accessibilityIdentifier("chatNewConversationButton")

                        Button {
                            showingModelPicker = true
                        } label: {
                            Label {
                                Text(verbatim: modelMenuLabel)
                            } icon: {
                                Image(systemName: "cpu")
                            }
                        }
                        .disabled(model.hasMissingSelection || model.offlineCache)
                        .accessibilityIdentifier("chatChangeModelButton")

                        Button {
                            showingSettingsSheet = true
                        } label: {
                            Label("chatSettingsTitle", systemImage: "slider.horizontal.3")
                        }
                        .accessibilityIdentifier("chatSettings")
                    } label: {
                        Image(systemName: "ellipsis")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text("chatMoreAction"))
                    .tint(.primary)
                    .accessibilityIdentifier("chatMore")
                }
            }
        } else {
            ToolbarItem(placement: .principal) {
                Text(verbatim: "Mobile Desk")
                    .font(.headline)
            }
            ToolbarItem(placement: .topBarTrailing) {
                if editing {
                    Button("done") { editing = false }.tint(.primary)
                }
            }
        }
    }
    private var modelMenuLabel: String {
        let base = String(localized: "chatChangeModelAction", locale: locale)
        let current = model.currentConversationModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolved = current.isEmpty ? String(localized: "chatModelDefaultName", locale: locale) : current
        return "\(base) · \(resolved)"
    }
}

extension ChatModel {
    var selectedAgentStatus: AgentTaskStatus? {
        if isSelectedAgentWorking { return .inProgress }
        guard let agent = selectedAgent else { return nil }
        return AgentPickerMetrics.taskStatus(for: agent, activeTurnAgentID: activeTurnAgentID, in: cachedSnapshot)
    }
}
