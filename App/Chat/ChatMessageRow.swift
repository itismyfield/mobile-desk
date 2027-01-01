import SwiftUI

struct MessageRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let message: BridgeMessage
    let card: AgentCardSession?
    let agent: BridgeAgent?
    let locale: Locale
    let isSpeaking: Bool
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
        if isUser {
            userBubbleRow
        } else {
            assistantProseRow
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
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .contextMenu {
                            copyAndShareMenuItems
                        }
                }

                HStack(spacing: 6) {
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
            .frame(maxWidth: 540, alignment: .trailing)
        }
    }

    private var assistantProseRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !message.attachments.isEmpty {
                MessageAttachmentsView(
                    attachments: message.attachments,
                    isUserBubble: false,
                    onPreviewImage: onPreviewImage
                )
            }

            if let card {
                AgentCardView(session: card) { source in
                    AnyView(MarkdownMessageText(source: source, font: CardFont.body))
                }
                .padding(.bottom, 4)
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

            AdaptiveAccessibilityStack(horizontalAlignment: .center, verticalAlignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                HStack(spacing: 10) {
                    if let formattedTime {
                        Text(verbatim: formattedTime)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let badge = channelBadgeText, (agent?.channels.count ?? 0) > 1 {
                        Text(verbatim: badge)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let model = message.model, !model.isEmpty {
                        Text(verbatim: model)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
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
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: 660, alignment: .leading)
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var copyAndShareMenuItems: some View {
        Button {
            #if canImport(UIKit)
            UIPasteboard.general.string = message.text
            #endif
        } label: {
            Label("chatCopyMessage", systemImage: "doc.on.doc")
        }
        ShareLink(item: message.text) {
            Label("chatShareMessage", systemImage: "square.and.arrow.up")
        }
    }
}
