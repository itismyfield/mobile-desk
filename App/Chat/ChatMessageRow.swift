import SwiftUI

struct MessageRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let message: BridgeMessage
    let agent: BridgeAgent?
    let locale: Locale
    let isSpeaking: Bool
    @Binding var expanded: Bool
    let onReadAloud: () -> Void
    let onPreviewImage: (String, Data) -> Void

    private var isUser: Bool {
        message.role == "user"
    }

    private var formattedTime: String? {
        ChatTimeline.timeLabel(message.createdAt, locale: locale)
    }

    private var channelBadgeText: String? {
        guard let channelID = message.channelID, !channelID.isEmpty else { return nil }
        if let matched = agent?.channel(for: channelID) {
            return matched.shortBadge
        }
        return nil
    }

    var body: some View {
        if isUser, let origin = message.origin {
            foldedRow(origin)
        } else if isUser {
            userBubbleRow
        } else {
            assistantProseRow
        }
    }

    private func foldedRow(_ origin: BridgeMessageOrigin) -> some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                if !message.attachments.isEmpty {
                    MessageAttachmentsView(
                        attachments: message.attachments,
                        isUserBubble: false,
                        onPreviewImage: onPreviewImage
                    )
                }
                if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(verbatim: message.text)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .contextMenu {
                            copyAndShareMenuItems
                        }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            AdaptiveAccessibilityStack(horizontalAlignment: .firstTextBaseline, horizontalSpacing: 8, verticalSpacing: 4) {
                originLabel(origin)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                if let badge = channelBadgeText, (agent?.channels.count ?? 0) > 1 {
                    Text(verbatim: badge)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                if let formattedTime {
                    Text(verbatim: formattedTime)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .disclosureGroupStyle(CardDisclosureStyle())
        .frame(maxWidth: 660, alignment: .leading)
    }

    private func originLabel(_ origin: BridgeMessageOrigin) -> Text {
        switch origin {
        case .routine(let name?): Text("chatOriginRoutineNamed \(name)")
        case .routine(nil): Text("chatOriginRoutine")
        case .agent: Text("chatOriginAgent")
        case .decision: Text("chatOriginDecision")
        }
    }

    private var userBubbleRow: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 6) {
                if !message.attachments.isEmpty {
                    MessageAttachmentsView(
                        attachments: message.attachments,
                        isUserBubble: true,
                        onPreviewImage: onPreviewImage
                    )
                }

                if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(verbatim: message.text)
                        .font(.body)
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.accentFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .contextMenu {
                            copyAndShareMenuItems
                        }
                }

                HStack(spacing: 6) {
                    if let badge = channelBadgeText, (agent?.channels.count ?? 0) > 1 {
                        Text(verbatim: badge)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondaryText)
                    }
                    if let formattedTime {
                        Text(verbatim: formattedTime)
                            .font(.caption2)
                            .foregroundStyle(.secondaryText)
                            .monospacedDigit()
                    }
                }
            }
            .frame(maxWidth: 540, alignment: .trailing)
        }
    }

    private var assistantProseRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            if dynamicTypeSize.isAccessibilitySize {
                assistantDetails
            }

            if !message.attachments.isEmpty {
                MessageAttachmentsView(
                    attachments: message.attachments,
                    isUserBubble: false,
                    onPreviewImage: onPreviewImage
                )
            }

            if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MarkdownMessageText(source: message.text)
                    .textSelection(.enabled)
                    .contextMenu {
                        copyAndShareMenuItems
                        Button {
                            onReadAloud()
                        } label: {
                            Label(isSpeaking ? "stop" : "read", systemImage: isSpeaking ? "stop.fill" : "speaker.wave.2")
                        }
                    }
            }

            if !dynamicTypeSize.isAccessibilitySize {
                assistantDetails
            }
        }
        .frame(maxWidth: 660, alignment: .leading)
        .padding(.vertical, 2)
    }

    private var assistantDetails: some View {
        AdaptiveAccessibilityStack(horizontalAlignment: .center, verticalAlignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            HStack(spacing: 10) {
                if let formattedTime {
                    Text(verbatim: formattedTime)
                        .font(.caption2)
                        .foregroundStyle(.secondaryText)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let badge = channelBadgeText, (agent?.channels.count ?? 0) > 1 {
                    Text(verbatim: badge)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let model = message.model, !model.isEmpty {
                    Text(verbatim: model)
                        .font(.caption2)
                        .foregroundStyle(.secondaryText)
                        .lineLimit(1)
                }
            }
            if !dynamicTypeSize.isAccessibilitySize {
                Spacer(minLength: 4)
            }
            if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    onReadAloud()
                } label: {
                    Label(isSpeaking ? "stop" : "read", systemImage: isSpeaking ? "stop.fill" : "speaker.wave.2")
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var copyAndShareMenuItems: some View {
        Button {
            #if canImport(UIKit)
            UIPasteboard.general.string = message.text
            #endif
            AppHaptics.shared.replySent()
        } label: {
            Label("chatCopyMessage", systemImage: "doc.on.doc")
        }
        ShareLink(item: message.text) {
            Label("chatShareMessage", systemImage: "square.and.arrow.up")
        }
    }
}
