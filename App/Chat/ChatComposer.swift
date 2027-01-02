import AVFAudio
import SwiftUI
import UIKit

struct ChatComposer: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Bindable var model: ChatModel
    let voice: Voice
    @Binding var showingPhotoPicker: Bool
    @Binding var showingFileImporter: Bool
    @FocusState.Binding var editing: Bool
    let onToggleDictation: () -> Void

    var body: some View {
        let blocked = AVAudioApplication.shared.recordPermission == .denied

        return VStack(spacing: 0) {
            Divider()

            VStack(alignment: .leading, spacing: 8) {
                if model.connected {
                    if let notice = model.notice {
                        ChatNoticeBanner(model: model, key: notice)
                            .padding(.horizontal, 12)
                            .padding(.top, 8)
                    } else if model.offlineCache {
                        ChatOfflineBanner(model: model)
                            .padding(.horizontal, 12)
                            .padding(.top, 8)
                    }
                }

                if voice.playing {
                    HStack {
                        Label("speechPlaying", systemImage: "speaker.wave.2.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.tint)
                        Spacer()
                        Button("stop") {
                            voice.stop()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(TouchTargetButtonStyle(.automatic))
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityIdentifier("stop")
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                }

                if let warning = voice.warning {
                    Text(warning)
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                        .padding(.horizontal, 12)
                        .padding(.top, 4)
                }

                if !model.pendingAttachments.isEmpty {
                    pendingAttachmentsStrip
                }

                if dynamicTypeSize.isAccessibilitySize && (horizontalSizeClass != .compact || !model.connected) {
                    VStack(alignment: .leading, spacing: 8) {
                        textField
                        HStack(spacing: 10) {
                            attachButton
                            Spacer(minLength: 0)
                            micButton(blocked: blocked)
                            sendButton
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                } else {
                    let stacked = dynamicTypeSize.isAccessibilitySize
                    let actions = stacked ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
                    HStack(alignment: stacked ? .center : .bottom, spacing: 6) {
                        attachButton
                        textField
                        actions {
                            micButton(blocked: blocked)
                            sendButton
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
            .frame(maxWidth: ReadableColumn.maxWidth)
            .frame(maxWidth: .infinity)
        }
        .background(.bar)
        .onChange(of: model.draft) {
            model.scheduleDraftPersist()
        }
    }

    @ViewBuilder
    private var attachButton: some View {
        if model.connected {
            Menu {
                Button {
                    editing = false
                    model.attachmentTargetConversation = model.currentConversationTarget
                    showingPhotoPicker = true
                } label: {
                    Label("chatAttachPhoto", systemImage: "photo.on.rectangle")
                }
                Button {
                    editing = false
                    model.attachmentTargetConversation = model.currentConversationTarget
                    showingFileImporter = true
                } label: {
                    Label("chatAttachFile", systemImage: "doc")
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(model.canAttach ? Color.primary : Color.secondary.opacity(0.5))
                    .frame(width: 44, height: 44)
                    .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                    .clipShape(Circle())
            }
            .disabled(!model.canAttach)
            .accessibilityLabel(Text("chatAttachMenuLabel"))
            .accessibilityIdentifier("attachMedia")
        }
    }

    private var maxLines: Int {
        if verticalSizeClass == .compact { return dynamicTypeSize.isAccessibilitySize ? 1 : 2 }
        return dynamicTypeSize.isAccessibilitySize ? 3 : 6
    }

    private var textField: some View {
        TextField("draft", text: $model.draft, prompt: Text("draft").foregroundStyle(.secondaryText), axis: .vertical)
            .lineLimit(1...maxLines)
            .focused($editing)
            .disabled(voice.listening || model.isSendingCurrentConversation || model.hasMissingSelection)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    .onTapGesture { editing = true }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5)
            )
            .accessibilityIdentifier("draft")
    }

    private func micButton(blocked: Bool) -> some View {
        Button {
            onToggleDictation()
        } label: {
            Image(systemName: voice.listening ? "stop.fill" : (blocked ? "mic.slash" : "mic"))
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(voice.listening ? Color.white : Color.primary)
                .frame(width: 44, height: 44)
                .background(
                    Circle()
                        .fill(voice.listening ? Color.dangerFill : Color(uiColor: .tertiarySystemFill))
                )
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(model.hasMissingSelection)
        .accessibilityLabel(voice.listening ? Text("stop") : Text("dictate"))
        .accessibilityValue(blocked ? Text("microphoneBlocked") : Text(verbatim: ""))
        .accessibilityIdentifier("dictate")
    }

    private var sendButton: some View {
        Button {
            model.sendDraft()
        } label: {
            Group {
                if model.isSendingCurrentConversation {
                    ProgressView()
                        .tint(.white)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(canSend ? Color.white : Color.secondaryText)
                }
            }
            .frame(width: 44, height: 44)
            .background(
                Circle()
                    .fill((canSend || model.isSendingCurrentConversation) ? Color.accentFill : Color(uiColor: .tertiarySystemFill))
            )
            .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .accessibilityLabel(Text("send"))
        .accessibilityIdentifier("send")
    }

    private var canSend: Bool {
        guard model.connected, !model.isSendingCurrentConversation, !voice.listening else { return false }
        guard case .ready = model.selectionState else { return false }
        return model.hasDraftOrAttachments
    }

    private var pendingAttachmentsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(model.pendingAttachments) { item in
                    ZStack(alignment: .topTrailing) {
                        if item.isImage, let image = platformImage(from: item.rawData) {
                            image
                                .resizable()
                                .scaledToFill()
                                .frame(width: 64, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .padding(.top, 8)
                                .padding(.trailing, 8)
                        } else {
                            HStack(spacing: 6) {
                                Image(systemName: AttachmentFormatting.symbolName(filename: item.filename, mimeType: item.mimeType))
                                    .foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: item.filename)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    Text(verbatim: AttachmentFormatting.byteCount(item.sizeBytes))
                                        .font(.caption2)
                                        .foregroundStyle(.secondaryText)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .frame(maxWidth: 180, minHeight: 52)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                            .padding(.top, 8)
                            .padding(.trailing, 8)
                        }

                        Button {
                            model.removePendingAttachment(id: item.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.body)
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color(uiColor: .systemGray))
                                .frame(width: 44, height: 44, alignment: .topTrailing)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(model.isSendingCurrentConversation)
                        .accessibilityLabel(Text("chatRemoveAttachment"))
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
        }
    }

    private func platformImage(from data: Data?) -> Image? {
        guard let data, let uiImage = UIImage(data: data) else { return nil }
        return Image(uiImage: uiImage)
    }
}
