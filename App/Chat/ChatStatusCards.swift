import SwiftUI

struct ChatOfflineBanner: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let model: ChatModel

    var body: some View {
        AdaptiveAccessibilityStack(horizontalSpacing: 12) {
            Image(systemName: "wifi.slash")
                .font(.body.weight(.semibold))
                .foregroundStyle(.warningText)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("chatOfflineReadOnlyTitle")
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if !dynamicTypeSize.isAccessibilitySize {
                    Text("chatOfflineReadOnlyBody")
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button("chatReconnectBridge") {
                model.refreshAll()
            }
            .buttonStyle(TouchTargetButtonStyle(TintedButtonStyle()))
            .controlSize(.small)
            .frame(minHeight: 44)
            .disabled(model.busy)
            .accessibilityIdentifier("reconnectBridge")
        }
        .padding(12)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.orange.opacity(0.24), lineWidth: 1)
        )
        .accessibilityIdentifier("bridgeStatus")
    }
}

struct ChatMissingSelectionBanner: View {
    let model: ChatModel
    @Binding var showingAgentPicker: Bool

    @ViewBuilder
    var body: some View {
        switch model.selectionState {
        case .missingAgent(let agentID):
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.warningText)
                    Text("bridgeSelectedAgentUnavailable")
                        .font(.subheadline.weight(.semibold))
                }
                Text(verbatim: agentID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondaryText)
                Button("chatChooseAnotherAgent") {
                    showingAgentPicker = true
                }
                .buttonStyle(TouchTargetButtonStyle(.borderedProminent))
                .tint(.accentFill)
                .frame(minHeight: 44)
                .accessibilityIdentifier("chooseAnotherAgent")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityIdentifier("missingSelectedAgentNotice")

        case .missingChannel(_, let channelID):
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.warningText)
                    Text("chatSelectedChannelUnavailable")
                        .font(.subheadline.weight(.semibold))
                }
                Text(verbatim: channelID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondaryText)
                Button("chatChooseAnotherChannel") {
                    showingAgentPicker = true
                }
                .buttonStyle(TouchTargetButtonStyle(.borderedProminent))
                .tint(.accentFill)
                .frame(minHeight: 44)
                .accessibilityIdentifier("chooseAnotherChannel")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityIdentifier("missingSelectedChannelNotice")

        case .none, .ready:
            EmptyView()
        }
    }
}

struct ChatNoticeBanner: View {
    let model: ChatModel
    let key: LocalizedStringKey

    var body: some View {
        let isOffline = model.offlineCache
        AdaptiveAccessibilityStack(horizontalSpacing: 8, verticalSpacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                if isOffline {
                    Image(systemName: "wifi.slash")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.warningText)
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                }

                Text(key)
                    .font(.footnote)
                    .foregroundStyle(isOffline ? Color.primary : Color.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("status")
            }

            HStack(spacing: 4) {
                if isOffline {
                    Button("chatReconnectBridge") {
                        model.refreshAll()
                    }
                    .buttonStyle(TouchTargetButtonStyle(TintedButtonStyle()))
                    .controlSize(.small)
                    .frame(minHeight: 44)
                    .disabled(model.busy)
                    .accessibilityIdentifier("reconnectBridge")
                }

                Button {
                    model.notice = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondaryText)
                        .frame(minWidth: 44, minHeight: 44, alignment: .center)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("chatDismissNotice"))
                .accessibilityIdentifier("dismissNotice")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        .background(
            isOffline ? Color.orange.opacity(0.10) : Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 12)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(
                    isOffline ? Color.orange.opacity(0.28) : Color(uiColor: .separator).opacity(0.4),
                    lineWidth: 1
                )
        )
    }
}

struct ChatNoSearchMatches: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.title2)
                .foregroundStyle(.secondaryText)
                .accessibilityHidden(true)
            Text("chatSearchNoMatchesTitle")
                .font(.headline)
            Text("chatSearchNoMatchesBody")
                .font(.subheadline)
                .foregroundStyle(.secondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .padding(.horizontal, 20)
        .accessibilityIdentifier("chatSearchEmptyState")
    }
}

struct ChatEmptyConversation: View {
    @Environment(\.locale) private var locale
    let model: ChatModel

    var body: some View {
        VStack(spacing: 12) {
            AgentBotAvatarView(agentID: model.selectedAgent?.id ?? model.selectedAgentID ?? "agent", status: model.selectedAgentStatus, size: 56)
            Text("chatEmptyConversationTitle")
                .font(.headline)
            if let title = model.selectedAgent?.title(locale) {
                Text(String(format: String(localized: "chatEmptyConversationPrompt %@", locale: locale), title))
                    .font(.subheadline)
                    .foregroundStyle(.secondaryText)
                    .multilineTextAlignment(.center)
            } else {
                Text("bridgeNoMessages")
                    .font(.subheadline)
                    .foregroundStyle(.secondaryText)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .padding(.horizontal, 20)
    }
}

struct ChatWorkingStatus: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: ChatModel

    var body: some View {
        AdaptiveAccessibilityStack(horizontalSpacing: 10, verticalSpacing: 8) {
            HStack(spacing: 10) {
                if reduceMotion {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                Text("waiting")
                    .font(.footnote)
                    .foregroundStyle(.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button(role: .destructive) {
                Task { await model.stopActiveReply() }
            } label: {
                Text(model.stoppingReply ? "chatStoppingReply" : "chatStopReply")
                    .font(.footnote.weight(.medium))
            }
            .buttonStyle(TouchTargetButtonStyle(TintedButtonStyle()))
            .controlSize(.small)
            .frame(minHeight: 44)
            .disabled(model.stoppingReply || model.offlineCache)
            .accessibilityIdentifier("stopReply")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct ChatDateSeparator: View {
    let label: String

    var body: some View {
        HStack(spacing: 12) {
            VStack { Divider() }
            Text(verbatim: label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            VStack { Divider() }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("chatDateSeparator")
    }
}
