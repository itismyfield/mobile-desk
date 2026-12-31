import SwiftUI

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
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("shareTitle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel", role: .cancel) { model.cancel() }
                }
            }
            .alert("shareSaveFailedTitle", isPresented: $model.saveFailed) {
                Button("done", role: .cancel) {}
            } message: {
                Text("shareSaveFailedBody")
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
            Section {
                Button {
                    model.save(.sendOnOpen)
                } label: {
                    Label("shareSendOnOpen", systemImage: "paperplane.fill")
                }
                if model.canSaveDraft {
                    Button {
                        model.save(.draft)
                    } label: {
                        Label("shareSaveDraft", systemImage: "square.and.pencil")
                    }
                }
            } footer: {
                Text(model.canSaveDraft ? "shareDeliveryHelp" : "shareAttachmentHelp")
            }
            .disabled(!model.hasContent)
        }
    }
}
