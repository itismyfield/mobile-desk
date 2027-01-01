import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct Chat: View {
    private struct ImagePreviewItem: Identifiable {
        let id = UUID()
        let filename: String
        let data: Data
    }

    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("speechLocale") private var speechLocale = ""
    @AppStorage("finishOnPause") private var finishOnPause = false
    @AppStorage("chatAutoplay") private var autoplay = false

    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showingPhotoPicker = false
    @State private var showingFileImporter = false
    @State private var imagePreview: ImagePreviewItem?
    @State private var showingAgentPicker = false
    @State private var showingSettingsSheet = false
    @State private var showingModelPicker = false
    @State private var showingNewConversationConfirm = false
    @State private var search = ChatSearchState()
    @FocusState private var searchFocused: Bool
    @State private var voice = Voice()
    @State private var model: ChatModel
    @State private var dictation: Task<Void, Never>?
    @FocusState private var editing: Bool

    let catchUpStore: CatchUpStore

    init(
        client: BridgeClient = .shared,
        catchUpStore: CatchUpStore = CatchUpStore(),
        navigationRouter: ChatNavigationRouter = ChatNavigationRouter()
    ) {
        self.catchUpStore = catchUpStore
        let inbox = CardInbox { await CrateDeviceSession.configured?.send($0) ?? .unsent }
        _model = State(initialValue: ChatModel(
            client: client, navigationRouter: navigationRouter, isDemo: Self.isDemo, inbox: inbox
        ))
    }

    private var crate: CrateDeviceSession? { Self.isDemo ? nil : CrateDeviceSession.configured }

    private var showsCards: Bool { Self.isDemo || crate?.cards == true }

    private var cardWatch: ChatCardWatch? {
        phase == .active && crate?.cards == true && model.connected ? model.cardWatch : nil
    }

    private static var isDemo: Bool {
        #if DEBUG
        ChatDemoMode.isEnabled
        #else
        false
        #endif
    }

    var body: some View {
        NavigationStack {
            Group {
                if model.connected {
                    ChatMessageList(
                        model: model,
                        voice: voice,
                        catchUpStore: catchUpStore,
                        showsCards: showsCards,
                        composerFocused: editing,
                        search: $search,
                        showingAgentPicker: $showingAgentPicker,
                        searchFocused: $searchFocused
                    ) { filename, data in
                        imagePreview = ImagePreviewItem(filename: filename, data: data)
                    }
                } else {
                    ChatConnectionView(model: model, voice: voice, catchUpStore: catchUpStore, crate: crate)
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .modifier(OpaqueTopBar())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ChatComposer(
                    model: model,
                    voice: voice,
                    showingPhotoPicker: $showingPhotoPicker,
                    showingFileImporter: $showingFileImporter,
                    editing: $editing,
                    onToggleDictation: toggleDictation
                )
            }
            .opacity(phase == .active ? 1 : 0)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(colorScheme, for: .navigationBar)
            .toolbar {
                ChatToolbar(
                    model: model,
                    voice: voice,
                    locale: locale,
                    search: $search,
                    showingAgentPicker: $showingAgentPicker,
                    showingSettingsSheet: $showingSettingsSheet,
                    showingModelPicker: $showingModelPicker,
                    showingNewConversationConfirm: $showingNewConversationConfirm,
                    editing: $editing,
                    searchFocused: $searchFocused
                )
            }
            .sheet(isPresented: $showingAgentPicker) {
                AgentPickerSheet(
                    agents: model.agents,
                    currentAgentID: model.selectedAgentID,
                    currentChannelID: model.selectedChannelID,
                    snapshot: model.cachedSnapshot,
                    activeTurnAgentID: model.activeTurnAgentID,
                    locale: locale
                ) { chosenAgent, chosenChannel in
                    Task {
                        await model.switchConversation(toAgentID: chosenAgent.id, channelID: chosenChannel?.id)
                    }
                }
                .task {
                    if Self.isDemo { return }
                    do {
                        try await model.client.refreshLatestMessages()
                    } catch BridgeError.unauthorized {
                        await model.clearLocalState(clearStore: true)
                        model.notice = "deviceDenied"
                        showingAgentPicker = false
                    } catch {}
                }
                .animation(
                    AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion),
                    value: model.cachedSnapshot.latestMessageByAgent
                )
            }
            .sheet(isPresented: $showingSettingsSheet) {
                ChatSettingsSheet(model: model, voice: voice, crate: crate)
            }
            .sheet(isPresented: $showingModelPicker) {
                ChatModelPickerSheet(model: model)
            }
            .alert("chatNewConversationConfirmTitle", isPresented: $showingNewConversationConfirm) {
                Button("chatNewConversationConfirmAction") {
                    Task { _ = await model.startNewConversation() }
                }
                Button("cancel", role: .cancel) {}
            } message: {
                Text("chatNewConversationConfirmMessage")
            }
            .sheet(item: $imagePreview) { item in
                ImageAttachmentPreviewSheet(filename: item.filename, data: item.data)
            }
            .photosPicker(
                isPresented: $showingPhotoPicker,
                selection: $selectedPhotoItems,
                maxSelectionCount: nil,
                matching: .images
            )
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                handleImportedFiles(result)
            }
            .onChange(of: selectedPhotoItems) { _, newItems in
                guard !newItems.isEmpty else { return }
                let batch = newItems
                selectedPhotoItems = []
                Task {
                    await attach(batch, to: model.takeAttachmentTarget(), read: ChatAttachmentImport.photo)
                }
            }
            .onChange(of: model.navigationRouter.pendingTarget) { _, target in
                guard target != nil, model.initialLoaded else { return }
                Task {
                    await model.consumePendingNavigationIfNeeded()
                }
            }
            .task {
                model.onEvent = handle
                #if DEBUG
                if Self.isDemo {
                    model.showDemo(
                        ChatDemoMode.makeSnapshot(),
                        card: ChatDemoMode.makeCard(),
                        showsWorkingStatus: ChatDemoMode.showsWorkingStatus
                    )
                    if ChatDemoMode.showsModelPicker {
                        showingModelPicker = true
                    } else if ChatDemoMode.showsNewConversationConfirm {
                        try? await Task.sleep(for: .seconds(1))
                        showingNewConversationConfirm = true
                    }
                    return
                }
                #endif
                model.navigationRouter.appendToDraft = model.appendToDraft
                await model.load()
            }
            .task(id: cardWatch) {
                guard cardWatch != nil else { return }
                await model.followCards()
            }
            .onChange(of: model.connected) { _, connected in
                guard !connected else { return }
                Task { await model.closeIfAccessLost() }
            }
            .onChange(of: model.hasMissingSelection) { _, missing in
                guard missing else { return }
                Task { await model.closeIfAccessLost() }
            }
            .onChange(of: crate?.notice) { _, next in
                if next == "deviceRevoked" {
                    model.pairing = nil
                    model.notice = nil
                    showingSettingsSheet = false
                    Task { await model.clearLocalState(clearStore: false) }
                }
            }
            .onChange(of: phase) { oldPhase, newPhase in
                if newPhase == .active, oldPhase != .active, model.initialLoaded, model.connected {
                    model.refreshAll(force: false)
                } else if newPhase != .active {
                    model.flushCurrentConversationState()
                    if newPhase == .background || !voice.requesting {
                        dictation?.cancel()
                        dictation = nil
                        voice.stop()
                    }
                }
            }
            .onDisappear {
                model.stop()
                dictation?.cancel()
                voice.stop()
            }
        }
    }

    private func handle(_ event: ChatModel.Event) {
        switch event {
        case .closeSearch:
            search = ChatSearchState()
            searchFocused = false
        case .stopVoice:
            voice.stop()
        case .endEditing:
            editing = false
        case .sent:
            AppHaptics.shared.replySent()
        case .sendFailed:
            AppHaptics.shared.replyFailed()
        case .replyArrived(let text):
            if autoplay {
                voice.play(text)
            }
        case .refreshUpdates:
            Task { await catchUpStore.refreshFromBridge() }
        case .disconnected:
            catchUpStore.bridgeDisconnected()
        }
    }

    private func handleImportedFiles(_ result: Result<[URL], Error>) {
        let target = model.takeAttachmentTarget()
        switch result {
        case .failure:
            model.notice = "chatAttachmentReadFailed"
            handle(.sendFailed)
        case .success(let urls):
            Task { await attach(urls, to: target, read: ChatAttachmentImport.file) }
        }
    }

    private func attach<Item: Sendable>(
        _ items: [Item],
        to target: ChatModel.ConversationTarget?,
        read: (Item) async -> BridgeAttachmentPayload?
    ) async {
        guard let target else { return }
        var added = false
        var failed = false
        for item in items {
            if let payload = await read(item) {
                model.addAttachment(payload, to: target)
                added = true
            } else {
                failed = true
            }
        }
        await model.finishAttaching(to: target, added: added, failed: failed)
    }

    private func toggleDictation() {
        editing = false
        AppHaptics.shared.tapFeedback()
        if voice.listening {
            voice.finish()
        } else {
            let prefix = model.draft.isEmpty ? "" : model.draft + " "
            dictation?.cancel()
            dictation = Task {
                guard !Task.isCancelled, phase == .active else { return }
                let lang = Voice.dictationLanguage(speechLocale)
                await voice.listen(lang, autoFinish: finishOnPause) { model.draft = prefix + $0 }
            }
        }
    }

}
