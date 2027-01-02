import SwiftUI

struct MementoView: View {
    private enum CallStartMemoriesState {
        case idle
        case loading
        case loaded([MementoNote])
        case failed(LocalizedStringKey)
    }

    let memoriesChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var settings = MementoSettings()
    @State private var loaded = false
    @State private var callStartState = CallStartMemoriesState.idle
    @State private var callStartWork: Task<Void, Never>?
    @State private var callStartGeneration = 0
    @State private var query = ""
    @State private var queryResult: MementoQueryResult?
    @State private var composing = false
    @State private var draft = MementoNote(type: .fact, topic: "", content: "")
    @State private var work: Task<Void, Never>?
    @State private var status: LocalizedStringKey?
    @State private var success: LocalizedStringKey?
    @State private var pendingDelete: MementoNote?

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Form {
                    callStartSection

                    Section {
                        Picker("mementoTitle", selection: $composing) {
                            Text("mementoSearch").tag(false)
                            Text("mementoNew").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: composing) {
                            status = nil
                            success = nil
                        }
                    }

                    if !composing {
                        querySection
                    } else {
                        compose
                    }

                    if work != nil { ProgressView("mementoWorking") }
                    if let success {
                        Label(success, systemImage: "checkmark")
                            .id("mementoSucceeded")
                    }
                    if let status {
                        Text(status)
                            .foregroundStyle(.dangerText)
                            .accessibilityIdentifier("mementoStatus")
                            .id("mementoFailed")
                    }

                    connectionSection
                }
                .modifier(ProfilePrivacy())
                .disabled(work != nil)
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: status) {
                    if status != nil { proxy.scrollTo("mementoFailed", anchor: .top) }
                }
                .onChange(of: success) {
                    if success == "mementoSaved" { proxy.scrollTo("mementoSucceeded", anchor: .top) }
                }
            }
            .navigationTitle("mementoTitle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }.tint(.primary).accessibilityIdentifier("mementoClose")
                }
            }
        }
        .alert(
            profileText("이 기억을 영구 삭제할까요?", "Delete this memory permanently?", locale: locale),
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            presenting: pendingDelete
        ) { note in
            Button(deleteTitle("영구 삭제", "Delete permanently"), role: .destructive) {
                delete(note)
            }
            Button("cancel", role: .cancel) {
                pendingDelete = nil
            }
        } message: { note in
            Text(verbatim: profileText(
                "\(note.topic)\n삭제한 기억은 되돌릴 수 없습니다.",
                "\(note.topic)\nThis cannot be undone."
            , locale: locale))
        }
        .onAppear {
            guard !loaded else { return }
            do {
                settings = try MementoSettings.load()
                loaded = true
                if !settings.endpoint.isEmpty {
                    loadCallStartMemories()
                }
            } catch {
                status = MementoError.storage.message(locale: locale)
            }
        }
        .onDisappear {
            callStartWork?.cancel()
            work?.cancel()
        }
    }

    private var activeWorkspace: String {
        MementoSettings.normalizedWorkspace(settings.workspace)
    }

    private var callStartHeader: String {
        if case .loaded(let notes) = callStartState {
            return profileText("통화 시작 때 넣는 기억 · \(notes.count)개", "Loaded at call start · \(notes.count)", locale: locale)
        }
        return profileText("통화 시작 때 넣는 기억", "Loaded at call start", locale: locale)
    }

    private var callStartSection: some View {
        Section {
            if settings.endpoint.isEmpty {
                Text(verbatim: profileText("연결 주소를 설정하면 통화 시작 기억을 불러옵니다.", "Configure the endpoint to load call-start memories.", locale: locale))
                    .foregroundStyle(.secondaryText)
            } else {
                switch callStartState {
                case .idle, .loading:
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(verbatim: profileText("불러오는 중", "Loading", locale: locale))
                            .foregroundStyle(.secondaryText)
                    }
                    .accessibilityIdentifier("mementoCallStartLoading")
                case .failed(let detail):
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: profileText("불러오지 못했습니다.", "Could not load.", locale: locale))
                            .foregroundStyle(.dangerText)
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondaryText)
                        Button(profileText("다시 불러오기", "Retry", locale: locale)) {
                            loadCallStartMemories(pressed: true)
                        }
                        .disabled(callStartWork != nil || work != nil)
                    }
                    .accessibilityIdentifier("mementoCallStartError")
                case .loaded(let notes):
                    if notes.isEmpty {
                        Text(verbatim: profileText("아직 없습니다. 통화하면서 쌓입니다.", "None yet. They build up as you call.", locale: locale))
                            .foregroundStyle(.secondaryText)
                            .accessibilityIdentifier("mementoCallStartEmpty")
                    } else {
                        ForEach(Array(notes.enumerated()), id: \.offset) { _, item in
                            noteRow(item, allowDelete: true)
                        }
                    }
                    Button(profileText("새로고침", "Refresh", locale: locale)) {
                        loadCallStartMemories(pressed: true)
                    }
                    .disabled(callStartWork != nil || work != nil)
                    .accessibilityIdentifier("mementoCallStartRefresh")
                }
            }
        } header: {
            Text(verbatim: callStartHeader)
                .accessibilityIdentifier("mementoCallStartHeader")
        }
    }

    private var searchTerm: String? {
        guard !settings.endpoint.isEmpty else { return nil }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? nil : term
    }

    private var querySection: some View {
        Section {
            Text(verbatim: profileText(
                "통화 시작 때 넣지 않은 기억까지 포함해 찾습니다. 통화를 걸거나 ChatGPT로 보내지 않습니다.",
                "Searches across all existing memories, including ones not loaded at call start, without starting a call or sending to ChatGPT."
            , locale: locale))
            .font(.caption)
            .foregroundStyle(.secondaryText)

            TextField("mementoQuery", text: $query)
                .submitLabel(.search)
                .onSubmit(submitQuery)
                .accessibilityIdentifier("mementoQuery")
                .onChange(of: query) { clearQueryResult() }

            Button("mementoSearch", action: submitQuery)
                .disabled(searchTerm == nil)
                .accessibilityIdentifier("mementoSearch")

            if let queryResult {
                let seconds = String(format: "%.1f", Double(queryResult.elapsedMilliseconds) / 1000)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: profileText("\(queryResult.notes.count)개 · \(seconds)초", "\(queryResult.notes.count) · \(seconds)s", locale: locale))
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                        .accessibilityIdentifier("mementoQuerySummary")
                    if queryResult.filteredSensitiveCount > 0 {
                        Text(verbatim: profileText(
                            "민감 정보로 제외 \(queryResult.filteredSensitiveCount)개",
                            "Excluded as sensitive: \(queryResult.filteredSensitiveCount)"
                        , locale: locale))
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                        .accessibilityIdentifier("mementoQueryFiltered")
                    }
                }
                if queryResult.notes.isEmpty {
                    Text(verbatim: profileText("일치하는 기억이 없습니다.", "No matching memories.", locale: locale))
                        .foregroundStyle(.secondaryText)
                } else {
                    ForEach(Array(queryResult.notes.enumerated()), id: \.offset) { _, item in
                        noteRow(item, allowDelete: item.workspace == activeWorkspace)
                    }
                }
            }
        } header: {
            Text(verbatim: profileText("기존 기억 찾기", "Search existing memories", locale: locale))
        }
    }

    private func noteRow(_ item: MementoNote, allowDelete: Bool) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: item.content)
                    .textSelection(.enabled)
                if allowDelete && item.workspace == activeWorkspace {
                    Button(role: .destructive) {
                        pendingDelete = item
                    } label: {
                        Label {
                            Text(verbatim: deleteTitle("삭제", "Delete"))
                        } icon: {
                            Image(systemName: "trash").foregroundStyle(.dangerText)
                        }
                    }
                    .accessibilityIdentifier("mementoDelete-\(item.id)")
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.topic)
                HStack(spacing: 6) {
                    Text(item.type.label)
                    Text("·")
                    Text(verbatim: workspaceBadge(for: item, activeWorkspace: activeWorkspace))
                }
                .font(.caption)
                .foregroundStyle(.secondaryText)
            }
        }
    }

    private func deleteTitle(_ korean: String, _ english: String) -> String {
        #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
        if MementoSample.isOn { return profileText("견본 기억 삭제", "Delete sample memory", locale: locale) }
        #endif
        return profileText(korean, english, locale: locale)
    }

    private var connectionSection: some View {
        Section {
            connectionField(profileText("비공개 HTTPS MCP 주소", "Private HTTPS MCP address", locale: locale)) {
                TextField("https://...", text: Binding(
                    get: { settings.endpoint },
                    set: { address in
                        guard settings.endpoint != address else { return }
                        settings.endpoint = address
                        settings.token = ""
                        if !address.isEmpty {
                            do { settings.token = try MementoKeychain().read(endpoint: address) }
                            catch { status = MementoError.storage.message(locale: locale) }
                        }
                    }
                ))
                .keyboardType(.URL)
                .accessibilityIdentifier("mementoEndpoint")
            }
            connectionField(profileText("접근 토큰", "Access token", locale: locale)) {
                SecureField("mementoToken", text: $settings.token)
                    .accessibilityIdentifier("mementoToken")
            }
            connectionField(profileText("워크스페이스", "Workspace", locale: locale)) {
                TextField(MementoSettings.defaultWorkspace, text: $settings.workspace)
                    .accessibilityIdentifier("mementoWorkspace")
            }
            connectionField(profileText("에이전트 ID", "Agent ID", locale: locale)) {
                TextField(MementoSettings.defaultAgentId, text: $settings.agentId)
                    .accessibilityIdentifier("mementoAgentId")
            }
            Button("profileSave") {
                do {
                    settings.workspace = MementoSettings.normalizedWorkspace(settings.workspace)
                    settings.agentId = MementoSettings.normalizedAgentId(settings.agentId)
                    try settings.save()
                    memoriesChanged()
                    status = nil
                    success = "\(profileText("연결 설정을 저장했습니다.", "Connection settings saved.", locale: locale))"
                    AppHaptics.shared.replySent()
                    if !settings.endpoint.isEmpty {
                        loadCallStartMemories()
                    } else {
                        callStartGeneration += 1
                        callStartWork?.cancel()
                        callStartWork = nil
                        callStartState = .idle
                    }
                } catch {
                    success = nil
                    status = ((error as? MementoError) ?? .storage).message(locale: locale)
                    AppHaptics.shared.replyFailed()
                }
            }
            .accessibilityIdentifier("mementoSaveSettings")
        } header: {
            Text(verbatim: profileText("연결 설정", "Connection", locale: locale))
        } footer: {
            Text(verbatim: profileText("토큰은 이 기기의 키체인에 저장됩니다.", "The token is stored in this device’s Keychain.", locale: locale))
        }
        .onChange(of: settings) {
            clearQueryResult()
        }
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
    }

    private func connectionField<Field: View>(_ label: String, @ViewBuilder field: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label)
                .font(.caption)
                .foregroundStyle(.secondaryText)
            field()
                .accessibilityLabel(Text(verbatim: label))
        }
        .padding(.vertical, 2)
    }

    private var compose: some View {
        Section {
            Picker("mementoType", selection: $draft.type) {
                ForEach(MementoNote.Kind.allCases, id: \.self) { type in
                    Text(type.label).tag(type)
                }
            }
            TextField("mementoTopic", text: $draft.topic)
                .accessibilityIdentifier("mementoTopic")
            TextField("mementoContent", text: $draft.content, axis: .vertical)
                .lineLimit(4...10)
                .accessibilityLabel("mementoContent")
                .accessibilityIdentifier("mementoContent")
            let count = draft.content.utf16.count
            let tooLong = count > draft.type.limit
            Text(verbatim: "\(count) / \(draft.type.limit)")
                .foregroundStyle(tooLong ? Color.dangerText : Color.secondaryText)
                .accessibilityIdentifier("mementoLimit")
            Button("mementoRemember") { submitCompose(draft) }
                .disabled(settings.endpoint.isEmpty || !draft.isComplete || tooLong)
                .accessibilityIdentifier("mementoRemember")
        } footer: {
            Text("mementoLimit")
        }
        .onChange(of: draft) { success = nil }
    }

    private func workspaceBadge(for note: MementoNote, activeWorkspace: String) -> String {
        if note.workspace == activeWorkspace {
            return profileText("이 앱", "This app", locale: locale)
        }
        if let workspace = note.workspace, !workspace.isEmpty {
            return profileText("\(workspace) · 읽기 전용", "\(workspace) · Read-only", locale: locale)
        }
        return profileText("전역 · 읽기 전용", "Global · Read-only", locale: locale)
    }

    private func loadCallStartMemories(pressed: Bool = false) {
        callStartGeneration += 1
        let generation = callStartGeneration
        callStartWork?.cancel()
        guard !settings.endpoint.isEmpty else {
            callStartWork = nil
            callStartState = .idle
            return
        }
        callStartState = .loading
        let snapshot = settings
        callStartWork = Task {
            defer {
                if callStartGeneration == generation {
                    callStartWork = nil
                }
            }
            do {
                let client = try snapshot.client()
                let notes = try await client.recallForCall()
                guard !Task.isCancelled, callStartGeneration == generation else { return }
                callStartState = .loaded(notes)
                if pressed { AppHaptics.shared.replySent() }
            } catch {
                guard !Task.isCancelled, callStartGeneration == generation else { return }
                callStartState = .failed(((error as? MementoError) ?? .unavailable).message(locale: locale))
                if pressed { AppHaptics.shared.replyFailed() }
            }
        }
    }

    private func submitQuery() {
        guard work == nil, let term = searchTerm else { return }
        clearQueryResult()
        status = nil
        success = nil
        let snapshot = settings
        work = Task {
            defer { work = nil }
            do {
                let client = try snapshot.client()
                let result = try await client.recallForQuery(term)
                try Task.checkCancellation()
                queryResult = result
                AppHaptics.shared.replySent()
            } catch {
                guard !Task.isCancelled else { return }
                status = ((error as? MementoError) ?? .unavailable).message(locale: locale)
                AppHaptics.shared.replyFailed()
            }
        }
    }

    private func submitCompose(_ note: MementoNote) {
        guard work == nil else { return }
        status = nil
        success = nil
        let snapshot = settings
        work = Task {
            defer {
                work = nil
                memoriesChanged()
            }
            do {
                let client = try snapshot.client()
                do { try snapshot.save() }
                catch { status = MementoError.storage.message(locale: locale) }
                try await client.remember(note)
                try Task.checkCancellation()
                success = "mementoSaved"
                AppHaptics.shared.replySent()
                loadCallStartMemories()
            } catch {
                guard !Task.isCancelled else { return }
                status = ((error as? MementoError) ?? .unavailable).message(locale: locale)
                AppHaptics.shared.replyFailed()
            }
        }
    }

    private func delete(_ note: MementoNote) {
        guard work == nil else { return }
        pendingDelete = nil
        status = nil
        success = nil
        let snapshot = settings
        work = Task {
            defer {
                work = nil
                memoriesChanged()
            }
            do {
                let client = try snapshot.client()
                try await client.forget(note)
                try Task.checkCancellation()
                if case .loaded(let notes) = callStartState {
                    callStartState = .loaded(notes.filter { !($0.id == note.id && $0.workspace == note.workspace) })
                }
                if let current = queryResult {
                    let remaining = current.notes.filter { !($0.id == note.id && $0.workspace == note.workspace) }
                    queryResult = MementoQueryResult(
                        notes: remaining,
                        filteredSensitiveCount: current.filteredSensitiveCount,
                        elapsedMilliseconds: current.elapsedMilliseconds
                    )
                }
                success = "\(profileText("기억을 삭제했습니다.", "Memory deleted.", locale: locale))"
                AppHaptics.shared.replySent()
                loadCallStartMemories()
            } catch {
                guard !Task.isCancelled else { return }
                status = ((error as? MementoError) ?? .unavailable).message(locale: locale)
                AppHaptics.shared.replyFailed()
            }
        }
    }

    private func clearQueryResult() {
        queryResult = nil
        status = nil
        success = nil
    }
}

private extension MementoNote.Kind {
    var label: LocalizedStringKey {
        switch self {
        case .fact: "mementoFact"
        case .preference: "mementoPreference"
        case .decision: "mementoDecision"
        case .episode: "mementoEpisode"
        default: "\(rawValue)"
        }
    }
}

private extension MementoError {
    func message(locale: Locale) -> LocalizedStringKey {
        switch self {
        case .storage: "\(profileText("기기에서 연결 설정을 읽거나 저장할 수 없습니다.", "Could not read or save connection settings on this device.", locale: locale))"
        case .invalidEndpoint: "\(profileText("HTTPS MCP 주소를 확인하세요.", "Check the HTTPS MCP address.", locale: locale))"
        case .unauthorized: "\(profileText("토큰과 접근 권한을 확인하세요.", "Check the token and access permissions.", locale: locale))"
        case .unavailable: "\(profileText("서버 주소와 연결을 확인하세요.", "Check the server address and connection.", locale: locale))"
        case .invalidResponse: "mementoInvalidResponse"
        case .unconfirmedWrite: "mementoUnconfirmed"
        case .incompleteNote: "mementoIncomplete"
        case .tooLong: "mementoLimit"
        case .alteredWrite: "mementoAltered"
        case .sensitiveContent: "\(profileText("비밀번호·인증번호·카드 번호·주민등록번호 같은 민감 정보는 저장할 수 없습니다.", "Sensitive information such as passwords, codes, card numbers, or IDs cannot be saved.", locale: locale))"
        case .readOnlyWorkspace: "\(profileText("전역 또는 다른 워크스페이스 기억은 읽기 전용이라 삭제할 수 없습니다.", "Global or other workspace memories are read-only and cannot be deleted.", locale: locale))"
        case .serverRejected(let detail): "\(detail)"
        }
    }
}
