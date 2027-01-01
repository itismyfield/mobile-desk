import SwiftUI
import WidgetKit

struct ShareComposeView: View {
    @Bindable var model: ShareModel

    var body: some View {
        NavigationStack {
            Group {
                switch model.phase {
                case .loading:
                    ProgressView("shareLoading")
                case .ready:
                    form
                case .storageUnavailable:
                    ContentUnavailableView(
                        "shareUnavailableTitle",
                        systemImage: "externaldrive.badge.xmark",
                        description: Text("shareUnavailableBody")
                    )
                case .noAgents:
                    ContentUnavailableView(
                        "shareNoAgentsTitle",
                        systemImage: "person.crop.circle.badge.questionmark",
                        description: Text("shareNoAgentsBody")
                    )
                case .nothingToShare:
                    ContentUnavailableView(
                        "shareNothingTitle",
                        systemImage: "doc.questionmark",
                        description: Text("shareNothingBody")
                    )
                case .queuedOffline:
                    ContentUnavailableView {
                        Label("shareQueuedOfflineTitle", systemImage: "tray.and.arrow.down")
                    } description: {
                        Text("shareQueuedOfflineBody")
                    } actions: {
                        Button("done") { model.dismissAfterQueue() }
                            .buttonStyle(TouchTargetButtonStyle(.borderedProminent))
                    }
                case .revoked:
                    ContentUnavailableView {
                        Label("shareRevokedTitle", systemImage: "lock.slash")
                    } description: {
                        Text("shareRevokedBody")
                    } actions: {
                        Button("done") { model.cancel() }
                            .buttonStyle(TouchTargetButtonStyle(.borderedProminent))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: model.phase) { _, phase in
                if phase == .revoked { WidgetCenter.shared.reloadAllTimelines() }
            }
            .navigationTitle("shareTitle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if model.phase == .queuedOffline {
                        Button("done") { model.dismissAfterQueue() }
                    } else {
                        Button("cancel", role: .cancel) { model.cancel() }
                    }
                }
            }
            .alert("shareSaveFailedTitle", isPresented: $model.saveFailed) {
                Button("done", role: .cancel) {}
            } message: {
                Text("shareSaveFailedBody")
            }
            .alert("shareSendFailedTitle", isPresented: $model.sendFailed) {
                Button("retry") { model.sendNow() }
                Button("shareSendOnOpen") { model.save(.sendOnOpen) }
                Button("cancel", role: .cancel) {}
            } message: {
                Text("shareSendFailedBody")
            }
            .onChange(of: model.phase) { _, phase in
                switch phase {
                case .queuedOffline: AppHaptics.shared.replySent()
                case .revoked: AppHaptics.shared.replyFailed()
                default: break
                }
            }
            .onChange(of: model.saveFailed || model.sendFailed) { _, failed in
                if failed { AppHaptics.shared.replyFailed() }
            }
        }
    }

    private var form: some View {
        Form {
            Section("shareContentSection") {
                if let text = model.text {
                    Text(verbatim: text).lineLimit(4)
                }
                if let url = model.url {
                    Label { Text(verbatim: url).lineLimit(2) } icon: { Image(systemName: "link") }
                }
                ForEach(model.attachments, id: \.storedName) { attachment in
                    Label {
                        Text(verbatim: attachment.filename).lineLimit(1).truncationMode(.middle)
                    } icon: {
                        Image(systemName: attachment.mimeType.hasPrefix("image/") ? "photo" : "doc")
                    }
                }
                if model.skippedCount > 0 {
                    Label("shareSkippedFiles \(model.skippedCount)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Picker("shareAgent", selection: $model.selectedAgentID) {
                    ForEach(model.agents) { agent in
                        Text(verbatim: agent.name).tag(agent.id)
                    }
                }
                .pickerStyle(.navigationLink)
                TextField("shareNote", text: $model.note, axis: .vertical)
                    .lineLimit(1...5)
            }
            .disabled(model.isSending)
            Section {
                Button {
                    model.sendNow()
                } label: {
                    if model.isSending {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("shareSending")
                        }
                    } else {
                        Label(
                            model.canAttemptDirectSend ? "shareSendNow" : "shareSendOnOpen",
                            systemImage: "paperplane.fill"
                        )
                    }
                }
                if model.canSaveDraft {
                    Button {
                        model.save(.draft)
                    } label: {
                        Label("shareSaveDraft", systemImage: "square.and.pencil")
                    }
                }
            } footer: {
                if model.canAttemptDirectSend {
                    Text("shareDirectDeliveryHelp")
                } else {
                    Text(model.canSaveDraft ? "shareDeliveryHelp" : "shareAttachmentHelp")
                }
            }
            .disabled(!model.hasContent || model.isSending)
        }
    }
}
