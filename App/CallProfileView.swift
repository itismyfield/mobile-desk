import SwiftUI
import UniformTypeIdentifiers

struct CallProfileView: View {
    let memoriesChanged: () -> Void

    @Environment(\.locale) private var locale
    @State private var profile = CallProfile()
    @State private var loadFailed = false
    @State private var editor: ProfileEdit?
    @State private var importing = false
    @State private var reading = false
    @State private var importFailed = false
    @State private var showingMemento = false

    var body: some View {
        NavigationStack {
            Group {
                if loadFailed {
                    ContentUnavailableView {
                        Label("profileReadFailed", systemImage: "lock")
                    } description: {
                        Text("profileReadHint")
                    } actions: {
                        Button("retry") {
                            load()
                            AppHaptics.shared.finished(!loadFailed)
                        }
                            .buttonStyle(TouchTargetButtonStyle(.automatic))
                    }
                } else {
                    settings.disabled(reading)
                }
            }
            .modifier(ProfilePrivacy())
            .navigationTitle("profileTitle")
        }
        .onAppear(perform: load)
        .sheet(item: $editor) { edit in
            ProfileEditor(profile: $profile, edit: edit)
        }
        .sheet(isPresented: $showingMemento) { MementoView(memoriesChanged: memoriesChanged) }
        .fileImporter(isPresented: $importing, allowedContentTypes: SkillFileDocument.readableContentTypes) { result in
            Task { @MainActor in
                reading = true
                defer { reading = false }
                do {
                    let url = try result.get()
                    let document = try await Task.detached { try SkillFileDocument.read(from: url) }.value
                    editor = .skill(profile.skills.count, document.draft())
                    AppHaptics.shared.replySent()
                } catch {
                    importFailed = true
                    AppHaptics.shared.replyFailed()
                }
            }
        }
        .alert("profileImportFailed", isPresented: $importFailed) {
            Button("done", role: .cancel) {}
        } message: {
            Text(verbatim: profileText("본문이 있는 UTF-8 Markdown 파일을 선택하세요.", "Choose a UTF-8 Markdown file with a body.", locale: locale))
        }
    }

    private var settings: some View {
        List {
            Section {
                Button { editor = .prompt } label: {
                    HStack {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("profileSystemPrompt")
                                    .foregroundStyle(.primary)
                                Text(profile.hasPrompt ? "profileCustomized" : "profileDefault")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondaryText)
                            }
                        } icon: {
                            Image(systemName: "text.alignleft")
                                .foregroundStyle(.tint)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.secondaryText)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(TouchTargetButtonStyle(.plain))
                .accessibilityIdentifier("profilePrompt")
            } footer: {
                Text("profileDelivery").foregroundStyle(.secondaryText)
            }

            Section {
                ForEach(Array(profile.skills.enumerated()), id: \.element.id) { index, skill in
                    Button { editor = .skill(index, skill) } label: {
                        HStack {
                            Text(verbatim: skill.title).foregroundStyle(.primary).lineLimit(2)
                            Spacer()
                            Text(skill.enabled ? "profileOn" : "profileOff")
                                .font(.subheadline).foregroundStyle(skill.enabled ? .activeText : Color.secondaryText)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondaryText)
                        }
                    }
                    .accessibilityIdentifier("profileSkill-\(index)")
                }
                Button("profileAdd", systemImage: "plus.circle") {
                    editor = .skill(profile.skills.count, CallSkill(title: "", steps: ""))
                }
                .accessibilityIdentifier("profileAdd")
                Button { importing = true } label: {
                    Label("profileImport", systemImage: "tray.and.arrow.down")
                        .fixedSize(horizontal: false, vertical: true)
                }
                    .accessibilityIdentifier("profileImport")
                if reading { ProgressView() }
                if profile.skills.count > 1 {
                    Button("profileOrder", systemImage: "arrow.up.arrow.down") { editor = .order }
                        .accessibilityIdentifier("profileOrder")
                }
            } header: {
                Text("profileSkills").foregroundStyle(.secondaryText)
            } footer: {
                Text(verbatim: profileText("새 스킬과 가져온 스킬은 켠 상태로 시작합니다.", "New and imported skills start enabled.", locale: locale))
                    .foregroundStyle(.secondaryText)
            }

            Section {
                Button("mementoTitle", systemImage: "brain") { showingMemento = true }
                    .accessibilityIdentifier("profileMemento")
            } footer: {
                Text(verbatim: profileText("통화를 시작할 때 저장된 기억을 ChatGPT에 보냅니다.", "Saved memories are sent to ChatGPT when you start a call.", locale: locale))
                    .foregroundStyle(.secondaryText)
            }
        }
    }

    private func load() {
        do {
            profile = try CallProfileStore.application().load()
            loadFailed = false
        } catch {
            loadFailed = true
        }
    }
}

private enum ProfileEdit: Identifiable {
    case prompt, order, skill(Int, CallSkill)

    var id: String {
        switch self {
        case .prompt: "prompt"
        case .order: "order"
        case .skill(_, let skill): skill.id.uuidString
        }
    }
}

private struct ProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Binding private var profile: CallProfile
    @State private var draft: CallProfile
    @State private var confirmingDiscard = false
    @State private var confirmingDelete = false
    @State private var exporting = false
    @State private var error: LocalizedStringKey?
    private let edit: ProfileEdit

    init(profile: Binding<CallProfile>, edit: ProfileEdit) {
        _profile = profile
        self.edit = edit
        var draft = profile.wrappedValue
        if case .skill(let index, let skill) = edit, index == draft.skills.count {
            draft.skills.append(skill)
        }
        _draft = State(initialValue: draft)
    }

    var body: some View {
        NavigationStack {
            fields
                .modifier(ProfilePrivacy())
                .navigationBarTitleDisplayMode(.inline)
                .scrollDismissesKeyboard(.interactively)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(draft == profile ? "done" : "cancel", role: .cancel) {
                            if case .prompt = edit, draft != profile {
                                confirmingDiscard = true
                            } else {
                                dismiss()
                            }
                        }
                        .tint(.primary)
                        .accessibilityIdentifier("profileCancel")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("profileSave") { save(draft) }
                            .tint(.primary)
                            .accessibilityIdentifier("profileSave")
                    }
                }
                .alert("autoDiscardTitle", isPresented: $confirmingDiscard) {
                    Button("autoDiscardConfirm", role: .destructive) { dismiss() }
                    Button("autoKeepEditing", role: .cancel) {}
                } message: {
                    Text("autoDiscardMessage")
                }
                .alert("profileSaveFailed", isPresented: Binding(
                    get: { error != nil }, set: { if !$0 { error = nil } }
                )) {
                    Button("done", role: .cancel) {}
                } message: {
                    if let error { Text(error) }
                }
        }
        .interactiveDismissDisabled()
    }

    @ViewBuilder private var fields: some View {
        switch edit {
        case .prompt:
            Form {
                Section {
                    TextField("profilePromptHint", text: $draft.systemPrompt, axis: .vertical)
                        .lineLimit(8...16)
                        .accessibilityLabel("profileSystemPrompt")
                        .accessibilityIdentifier("profilePromptText")
                } footer: {
                    Text("profilePromptHelp")
                }
            }
            .navigationTitle("profileSystemPrompt")
        case .order:
            List {
                ForEach(draft.skills) { skill in Text(verbatim: skill.title) }
                    .onMove { from, to in draft.skills.move(fromOffsets: from, toOffset: to) }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("profileOrder")
        case .skill(let index, _):
            skillForm(index)
        }
    }

    private func skillForm(_ index: Int) -> some View {
        let existing = index < profile.skills.count
        return Form {
            Section {
                TextField("profileSkillTitle", text: $draft.skills[index].title)
                    .accessibilityIdentifier("profileSkillTitle")
                TextField("profileSkillDescription", text: Binding(
                    get: { draft.skills[index].description ?? "" },
                    set: { draft.skills[index].description = $0.isEmpty ? nil : $0 }
                ), axis: .vertical)
                    .accessibilityIdentifier("profileSkillDescription")
                TextField("profileSteps", text: $draft.skills[index].steps, axis: .vertical)
                    .lineLimit(5...12)
                    .accessibilityIdentifier("profileSkillSteps")
            }
            Section {
                Toggle("profileUse", isOn: $draft.skills[index].enabled)
                    .accessibilityIdentifier("profileSkillEnabled")
            } footer: {
                Text("profileDelivery")
            }
            if existing {
                let original = profile.skills[index]
                Button("profileExport", systemImage: "tray.and.arrow.up") { exporting = true }
                    .disabled(draft.skills[index] != original)
                    .accessibilityIdentifier("profileExport")
                    .fileExporter(isPresented: $exporting, document: SkillFileDocument(skill: original),
                                  contentType: .skillMarkdown, defaultFilename: "SKILL.md") { result in
                        Task { @MainActor in
                            switch result {
                            case .success:
                                AppHaptics.shared.replySent()
                            case .failure:
                                error = "profileExportFailed"
                                AppHaptics.shared.replyFailed()
                            }
                        }
                    }
                Button("profileDelete", role: .destructive) { confirmingDelete = true }
                    .accessibilityIdentifier("profileDelete")
                    .alert("profileDeleteQuestion", isPresented: $confirmingDelete) {
                        Button("profileDelete", role: .destructive) {
                            var next = profile
                            next.skills.remove(at: index)
                            if save(next) { dismiss() }
                        }
                        .accessibilityIdentifier("profileConfirmDelete")
                        Button("cancel", role: .cancel) {}
                    } message: {
                        Text("profileDeleteHint")
                    }
            }
        }
        .navigationTitle(existing ? "profileEdit" : "profileAdd")
    }

    @discardableResult
    private func save(_ next: CallProfile) -> Bool {
        do {
            try CallProfileStore.application().save(next)
            profile = next
            AppHaptics.shared.replySent()
            return true
        } catch CallProfileError.invalidSkill {
            error = "profileInvalidSkill"
        } catch {
            self.error = "profileStorage"
        }
        AppHaptics.shared.replyFailed()
        return false
    }
}

struct ProfilePrivacy: ViewModifier {
    func body(content: Content) -> some View {
        content.privacySensitive()
    }
}

func profileText(_ korean: String, _ english: String, locale: Locale) -> String {
    locale.language.languageCode == "ko" ? korean : english
}
