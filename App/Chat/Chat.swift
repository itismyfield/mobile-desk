import AVFAudio
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

struct Chat: View {
    private static let workingStatusID = "chat-working-status"
    nonisolated private static let scrollSpaceName = "chatScroll"

    private struct ImagePreviewItem: Identifiable {
        let id = UUID()
        let filename: String
        let data: Data
    }

    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("speechLocale") private var speechLocale = ""
    @AppStorage("finishOnPause") private var finishOnPause = false
    @AppStorage("chatAutoplay") private var autoplay = false

    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showingPhotoPicker = false
    @State private var showingFileImporter = false
    @State private var imagePreview: ImagePreviewItem?
    @State private var showingAgentPicker = false
    @State private var showingSettingsSheet = false
    @State private var showingSearch = false
    @State private var searchQuery = ""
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
        _model = State(initialValue: ChatModel(client: client, navigationRouter: navigationRouter, isDemo: Self.isDemo))
    }

    private var crate: CrateDeviceSession? { Self.isDemo ? nil : CrateDeviceSession.configured }

    private static var isDemo: Bool {
        #if DEBUG
        ChatDemoMode.isEnabled
        #else
        false
        #endif
    }

    private var canSend: Bool {
        guard model.connected, !model.isSendingCurrentConversation, !voice.listening else { return false }
        guard case .ready = model.selectionState else { return false }
        return model.hasDraftOrAttachments
    }

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearchActive: Bool {
        showingSearch && !trimmedSearchQuery.isEmpty
    }

    private var displayedMessages: [BridgeMessage] {
        guard isSearchActive else { return model.messages }
        return BridgeClient.searchMessages(model.messages, query: searchQuery) { card(for: $0)?.surface.searchableText }
    }

    private func card(for message: BridgeMessage) -> AgentCardSession? {
        Self.isDemo || crate?.cards == true ? model.cardSessions[message.id] : nil
    }

    private var showsFloatingScrollButton: Bool {
        model.connected && !isSearchActive && !model.messages.isEmpty && !model.scroll.isNearBottom && !(verticalSizeClass == .compact && editing)
    }

    private var selectedAgentStatus: AgentTaskStatus? {
        if model.isSelectedAgentWorking { return .inProgress }
        guard let agent = model.selectedAgent else { return nil }
        return AgentPickerMetrics.taskStatus(for: agent, activeTurnAgentID: model.activeTurnAgentID, in: model.cachedSnapshot)
    }

    var body: some View {
        NavigationStack {
            Group {
                if model.connected {
                    connectedConversationBody
                } else {
                    unpairedOnboardingBody
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .modifier(OpaqueTopBar())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                composerBar
            }
            .opacity(phase == .active ? 1 : 0)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(colorScheme, for: .navigationBar)
            .toolbar {
                headerToolbar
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
                        try await model.client.refreshLatestMessages(agentIDs: model.agents.map(\.id))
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
                chatSettingsSheet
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
            .onChange(of: model.draft) { _, newValue in
                model.scheduleDraftPersist(newValue)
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
                    model.showDemo(ChatDemoMode.makeSnapshot(), cards: ChatDemoMode.makeCards())
                    return
                }
                #endif
                model.navigationRouter.appendToDraft = model.appendToDraft
                await model.load()
            }
            .onChange(of: crate?.notice) { _, next in
                if next == "deviceRevoked" {
                    model.pairing = nil
                    showingSettingsSheet = false
                    Task { await model.clearLocalState(clearStore: false) }
                }
            }
            .onChange(of: phase) { oldPhase, newPhase in
                if newPhase == .active, oldPhase != .active, model.initialLoaded, model.connected {
                    model.refreshAll()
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

    @ToolbarContentBuilder
    private var headerToolbar: some ToolbarContent {
        if model.connected {
            ToolbarItem(placement: .principal) {
                Button {
                    voice.stop()
                    AppHaptics.shared.deckOpened()
                    showingAgentPicker = true
                } label: {
                    HStack(spacing: 8) {
                        AgentBotAvatarView(agentID: model.selectedAgent?.id ?? model.selectedAgentID ?? "agent", status: selectedAgentStatus, size: 28)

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
                                        .foregroundStyle(Color(uiColor: .systemBlue))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color(uiColor: .systemBlue).opacity(0.14), in: Capsule())
                                }

                                Image(systemName: "chevron.down")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }

                            if model.isSelectedAgentWorking {
                                Text("chatAgentStatusWorking")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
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
                    Button("done") { editing = false }
                } else {
                    #if DEBUG
                    if ChatDemoMode.allowsSimulatedReply {
                        Button {
                            model.deliverSimulatedDemoReply()
                        } label: {
                            Image(systemName: "plus.bubble")
                                .frame(minWidth: 32, minHeight: 44)
                        }
                        .accessibilityIdentifier("demoDeliverReply")
                    }
                    #endif

                    Button {
                        model.refreshAll()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .frame(minWidth: 32, minHeight: 44)
                    }
                    .disabled(model.busy)
                    .accessibilityLabel(Text("chatRefreshAction"))
                    .accessibilityIdentifier("refreshChat")

                    Menu {
                        Button {
                            showingSearch = true
                            searchFocused = true
                        } label: {
                            Label("chatSearchAction", systemImage: "magnifyingglass")
                        }
                        .disabled(model.hasMissingSelection)
                        .accessibilityIdentifier("chatSearchButton")
                        Button {
                            showingSettingsSheet = true
                        } label: {
                            Label("chatSettingsTitle", systemImage: "slider.horizontal.3")
                        }
                        .accessibilityIdentifier("chatSettings")
                    } label: {
                        Image(systemName: "ellipsis")
                            .frame(minWidth: 32, minHeight: 44)
                    }
                    .accessibilityLabel(Text("chatMoreAction"))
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
                    Button("done") { editing = false }
                }
            }
        }
    }

    private var connectedConversationBody: some View {
        ZStack(alignment: .bottomTrailing) {
            ScrollViewReader { proxy in
                ScrollView {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 14) {
                            conversationRows(proxy: proxy)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .frame(maxWidth: ReadableColumn.maxWidth)
                        .frame(maxWidth: .infinity)
                        .onGeometryChange(for: CGFloat.self) { geo in
                            geo.frame(in: .named(Self.scrollSpaceName)).maxY
                        } action: { maxY in
                            model.scroll.contentMaxY = maxY
                            updateNearBottomFromGeometry()
                        }
                    } else {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            conversationRows(proxy: proxy)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .frame(maxWidth: ReadableColumn.maxWidth)
                        .frame(maxWidth: .infinity)
                        .onGeometryChange(for: CGFloat.self) { geo in
                            geo.frame(in: .named(Self.scrollSpaceName)).maxY
                        } action: { maxY in
                            model.scroll.contentMaxY = maxY
                            updateNearBottomFromGeometry()
                        }
                    }
                }
                .coordinateSpace(name: Self.scrollSpaceName)
                .onGeometryChange(for: CGFloat.self) { geo in
                    geo.size.height
                } action: { height in
                    model.scroll.viewportHeight = height
                    updateNearBottomFromGeometry()
                }
                .defaultScrollAnchor(.bottom)
                .scrollDismissesKeyboard(.interactively)
                .onAppear {
                    performPendingScroll(using: proxy)
                }
                .onChange(of: model.scroll.requestToken) { _, _ in
                    performPendingScroll(using: proxy)
                }
                .onDisappear {
                    model.scroll.stopSettling()
                }
            }

            if showsFloatingScrollButton {
                floatingScrollPill
                    .padding(.trailing, 16)
                    .padding(.bottom, 12)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .animation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion), value: showsFloatingScrollButton)
        .animation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion), value: model.scroll.hasUnreadBelow)
        .safeAreaInset(edge: .top, spacing: 0) {
            if showingSearch && !model.hasMissingSelection {
                conversationSearchBar
            }
        }
    }

    private var conversationSearchBar: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    conversationSearchInput
                    HStack(spacing: 8) {
                        if isSearchActive {
                            Text(verbatim: AppStrings.format("chatSearchMatchCountFormat", defaultValue: "%lld found", displayedMessages.count))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .accessibilityIdentifier("chatSearchCount")
                        }
                        Spacer(minLength: 0)
                        Button("done") {
                            closeSearch()
                        }
                        .font(.subheadline.weight(.medium))
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityIdentifier("chatSearchDoneButton")
                    }
                }
            } else {
                HStack(spacing: 8) {
                    conversationSearchInput
                    if isSearchActive {
                        Text(verbatim: AppStrings.format("chatSearchMatchCountFormat", defaultValue: "%lld found", displayedMessages.count))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .accessibilityIdentifier("chatSearchCount")
                    }
                    Button("done") {
                        closeSearch()
                    }
                    .font(.subheadline.weight(.medium))
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("chatSearchDoneButton")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Divider()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chatSearchBar")
    }

    private var conversationSearchInput: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("chatSearchPlaceholder", text: $searchQuery)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .submitLabel(.search)
                .focused($searchFocused)
                .accessibilityIdentifier("chatSearchField")
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("chatSearchClear"))
                .accessibilityIdentifier("chatSearchClearButton")
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, searchQuery.isEmpty ? 10 : 0)
        .frame(minHeight: 44)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
    }

    private func closeSearch() {
        searchQuery = ""
        showingSearch = false
        searchFocused = false
    }

    @ViewBuilder
    private func conversationRows(proxy: ScrollViewProxy) -> some View {
        if catchUpStore.showsBundleBanner {
            CatchUpBundleBanner(store: catchUpStore)
                .padding(.top, 4)
        }

        if model.offlineCache {
            offlineBanner
        }

        missingSelectionBanner

        if let notice = model.notice {
            noticeBanner(notice)
        }

        if model.nextBefore != nil && !model.hasMissingSelection && !isSearchActive {
            loadOlderButton(proxy: proxy)
        }

        let visibleMessages = displayedMessages
        if isSearchActive && visibleMessages.isEmpty && !model.hasMissingSelection {
            emptySearchCard
        } else if visibleMessages.isEmpty && !model.hasMissingSelection {
            emptyConversationCard
        } else {
            ForEach(Array(visibleMessages.enumerated()), id: \.element.id) { index, message in
                if ChatTimeline.startsNewDay(
                    message.createdAt,
                    after: index == 0 ? nil : visibleMessages[index - 1].createdAt
                ), let day = ChatTimeline.dayLabel(message.createdAt, locale: locale) {
                    dateSeparator(day)
                }
                let viewportHeight = model.scroll.viewportHeight
                MessageRow(
                    message: message,
                    card: card(for: message),
                    agent: model.selectedAgent,
                    locale: locale,
                    isSpeaking: voice.playing,
                    onReadAloud: {
                        if voice.playing {
                            voice.stop()
                        } else {
                            voice.play(message.text)
                        }
                    },
                    onPreviewImage: { filename, data in
                        imagePreview = ImagePreviewItem(filename: filename, data: data)
                    }
                )
                .id(message.id)
                .onGeometryChange(for: CGFloat?.self) { geo in
                    let frame = geo.frame(in: .named(Self.scrollSpaceName))
                    guard viewportHeight > 0,
                          frame.maxY > 0,
                          frame.minY < viewportHeight else {
                        return nil
                    }
                    return frame.midY
                } action: { midY in
                    model.scroll.setVisible(message.id, midY: midY)
                }
                .onDisappear {
                    model.scroll.setVisible(message.id, midY: nil)
                }
            }
        }

        if model.isSelectedAgentWorking {
            workingStatusRow
                .id(Self.workingStatusID)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func performPendingScroll(using proxy: ScrollViewProxy) {
        guard let target = model.scroll.takePendingTarget() else { return }
        let anchor = model.scroll.pendingAnchor
        let animated = model.scroll.pendingAnimated
        let requestToken = model.scroll.requestToken
        let conversationKey = model.currentConversationKey
        model.scroll.stopSettling()

        if target == ChatScroll.bottomID {
            guard let resolvedID = lastRowID else { return }
            if animated {
                withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                    proxy.scrollTo(resolvedID, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(resolvedID, anchor: .bottom)
            }
            model.scroll.settle {
                for _ in 0..<3 {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled,
                          model.scroll.requestToken == requestToken,
                          model.currentConversationKey == conversationKey,
                          let latestID = lastRowID else {
                        return
                    }
                    if !model.scroll.isNearBottom || model.scroll.visibleMessageMidY[latestID] == nil {
                        proxy.scrollTo(latestID, anchor: .bottom)
                    } else {
                        return
                    }
                }
            }
        } else if animated {
            withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                proxy.scrollTo(target, anchor: anchor)
            }
        } else {
            proxy.scrollTo(target, anchor: anchor)
        }
    }

    private var lastRowID: String? {
        model.isSelectedAgentWorking ? Self.workingStatusID : model.messages.last?.id
    }

    private func updateNearBottomFromGeometry() {
        guard let near = model.scroll.isAtBottomOfContent else { return }
        if near != model.scroll.isNearBottom {
            model.scroll.isNearBottom = near
        }
        if near {
            if model.scroll.hasUnreadBelow {
                withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                    model.scroll.hasUnreadBelow = false
                }
            }
            model.markLatestAssistantReadIfNeeded()
        }
    }

    private func handle(_ event: ChatModel.Event) {
        switch event {
        case .closeSearch:
            closeSearch()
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

    private var unpairedOnboardingBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if catchUpStore.showsBundleBanner {
                    CatchUpBundleBanner(store: catchUpStore)
                }

                VStack(alignment: .leading, spacing: 14) {
                    Label("bridgeConnectionTitle", systemImage: "laptopcomputer.and.iphone")
                        .font(.headline)

                    Text("bridgePairToChat")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    TextField("bridgeAddressPlaceholder", text: $model.bridgeAddress)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                        .disabled(model.busy || model.pairing != nil)
                        .accessibilityIdentifier("bridgeAddress")

                    Text("bridgeConnectionFooter")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("bridgeConnectionFooter")

                    if let pairing = model.pairing {
                        LabeledContent("bridgePairingCode", value: pairing.displayCode)
                            .font(.headline.monospacedDigit())
                            .accessibilityIdentifier("pairingCode")
                        Text(pairing.approved ? "approvedPairing" : "bridgePairingHint")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Button(pairing.approved ? "finishPairing" : "checkApproval") {
                                if pairing.approved {
                                    model.redeem(pairing)
                                } else {
                                    model.checkStatus(pairing)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .frame(minHeight: 44)
                            .disabled(model.busy)
                            .accessibilityIdentifier("pairingAction")

                            Spacer()

                            Button("cancelPairing", role: .destructive) {
                                model.cancel(pairing)
                            }
                            .frame(minHeight: 44)
                            .disabled(model.busy)
                            .accessibilityIdentifier("cancelPairing")
                        }
                    } else {
                        Button("beginPairing") {
                            model.beginPairing()
                        }
                        .buttonStyle(.borderedProminent)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .disabled(model.busy || model.bridgeAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("beginPairing")
                    }

                    if let notice = model.notice {
                        Text(notice)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("status")
                    }
                }
                .padding(16)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))

                if let crate {
                    CrateDeviceControls(session: crate)
                        .padding(16)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
                }
                voiceSettingsCard
            }
            .padding(16)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var voiceSettingsCard: some View {
        let selectedLang = Voice.languages.resolve(
            speechLocale,
            preferred: Locale.preferredLanguages,
            current: Locale.current.identifier
        )
        return VStack(alignment: .leading, spacing: 12) {
            Text("voice")
                .font(.headline)

            Toggle("autoplay", isOn: $autoplay)

            MenuPickerField(
                title: "spoken",
                selection: Binding(get: { selectedLang }, set: { speechLocale = $0 }),
                value: Text(verbatim: locale.localizedString(forIdentifier: selectedLang) ?? selectedLang)
            ) {
                ForEach(Voice.languages.supported, id: \.self) { id in
                    Text(verbatim: locale.localizedString(forIdentifier: id) ?? id).tag(id)
                }
            }
            .disabled(voice.listening)
            .accessibilityIdentifier("dictationLanguage")

            Toggle("finishOnPause", isOn: $finishOnPause)
                .disabled(voice.listening)
                .accessibilityIdentifier("finishOnPause")

            Text("finishOnPauseHelp")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    private var offlineBanner: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "wifi.slash")
                .font(.body.weight(.semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("chatOfflineReadOnlyTitle")
                    .font(.subheadline.weight(.semibold))
                Text("chatOfflineReadOnlyBody")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button("chatReconnectBridge") {
                model.refreshAll()
            }
            .buttonStyle(.bordered)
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

    @ViewBuilder
    private var missingSelectionBanner: some View {
        switch model.selectionState {
        case .missingAgent(let agentID):
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("bridgeSelectedAgentUnavailable")
                        .font(.subheadline.weight(.semibold))
                }
                Text(verbatim: agentID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Button("chatChooseAnotherAgent") {
                    showingAgentPicker = true
                }
                .buttonStyle(.borderedProminent)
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
                        .foregroundStyle(.orange)
                    Text("chatSelectedChannelUnavailable")
                        .font(.subheadline.weight(.semibold))
                }
                Text(verbatim: channelID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Button("chatChooseAnotherChannel") {
                    showingAgentPicker = true
                }
                .buttonStyle(.borderedProminent)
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

    private func noticeBanner(_ key: LocalizedStringKey) -> some View {
        HStack(spacing: 10) {
            Text(key)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                model.notice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("chatDismissNotice"))
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityIdentifier("status")
    }

    private func loadOlderButton(proxy: ScrollViewProxy) -> some View {
        HStack {
            Spacer()
            Button {
                model.loadOlderMessages { proxy.scrollTo($0, anchor: .top) }
            } label: {
                HStack(spacing: 8) {
                    if model.loadingOlder {
                        ProgressView()
                            .controlSize(.small)
                        Text("chatLoadingOlderMessages")
                    } else {
                        Image(systemName: "clock.arrow.circlepath")
                        Text("chatLoadOlderMessages")
                    }
                }
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(model.loadingOlder || model.offlineCache)
            .accessibilityIdentifier("loadOlderMessages")
            Spacer()
        }
    }

    private var emptySearchCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.title2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("chatSearchNoMatchesTitle")
                .font(.headline)
            Text("chatSearchNoMatchesBody")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .padding(.horizontal, 20)
        .accessibilityIdentifier("chatSearchEmptyState")
    }

    private var emptyConversationCard: some View {
        VStack(spacing: 12) {
            AgentBotAvatarView(agentID: model.selectedAgent?.id ?? model.selectedAgentID ?? "agent", status: selectedAgentStatus, size: 56)
            Text("chatEmptyConversationTitle")
                .font(.headline)
            if let title = model.selectedAgent?.title(locale) {
                Text(String(format: String(localized: "chatEmptyConversationPrompt %@", locale: locale), title))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else {
                Text("bridgeNoMessages")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .padding(.horizontal, 20)
    }

    private var workingStatusRow: some View {
        HStack(spacing: 10) {
            if reduceMotion {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.tint)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
            Text("waiting")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
            Button("cancelWait") {
                model.cancelWaiting()
            }
            .font(.footnote.weight(.medium))
            .frame(minHeight: 44)
            .accessibilityIdentifier("cancelWait")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private var floatingScrollPill: some View {
        Button {
            model.scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: true)
        } label: {
            if model.scroll.hasUnreadBelow {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down")
                        .font(.footnote.weight(.bold))
                    Text("chatNewReplyPill")
                        .font(.footnote.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(Color.accentColor, in: Capsule())
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
            } else {
                Image(systemName: "arrow.down")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
                    .overlay(Circle().stroke(Color(uiColor: .separator).opacity(0.5), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.scroll.hasUnreadBelow ? Text("chatNewReplyPill") : Text("chatScrollToBottomLabel"))
        .accessibilityIdentifier(model.scroll.hasUnreadBelow ? "newReplyPill" : "scrollToBottom")
    }

    private var composerBar: some View {
        let blocked = AVAudioApplication.shared.recordPermission == .denied

        return VStack(spacing: 0) {
            Divider()

            VStack(alignment: .leading, spacing: 8) {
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
                        .frame(minWidth: 44, minHeight: 36)
                        .accessibilityIdentifier("stop")
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                }

                if let warning = voice.warning {
                    Text(warning)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.top, 4)
                }

                if !model.pendingAttachments.isEmpty {
                    pendingAttachmentsStrip
                }

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        composerTextField
                        HStack(spacing: 10) {
                            composerAttachButton
                            Spacer(minLength: 0)
                            composerMicButton(blocked: blocked)
                            composerSendButton
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                } else {
                    HStack(alignment: .bottom, spacing: 6) {
                        composerAttachButton
                        composerTextField
                        composerMicButton(blocked: blocked)
                        composerSendButton
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
            .frame(maxWidth: ReadableColumn.maxWidth)
            .frame(maxWidth: .infinity)
        }
        .background(.bar)
    }

    @ViewBuilder
    private var composerAttachButton: some View {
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

    private var composerTextField: some View {
        TextField("draft", text: $model.draft, axis: .vertical)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 1...4 : 1...6)
            .focused($editing)
            .disabled(voice.listening || model.isSendingCurrentConversation || model.hasMissingSelection)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5)
            )
            .accessibilityIdentifier("draft")
    }

    private func composerMicButton(blocked: Bool) -> some View {
        Button {
            toggleDictation()
        } label: {
            Image(systemName: voice.listening ? "stop.fill" : (blocked ? "mic.slash" : "mic"))
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(voice.listening ? Color.white : Color.primary)
                .frame(width: 44, height: 44)
                .background(
                    Circle()
                        .fill(voice.listening ? Color.red : Color(uiColor: .tertiarySystemFill))
                )
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(model.hasMissingSelection)
        .accessibilityLabel(voice.listening ? Text("stop") : Text("dictate"))
        .accessibilityValue(blocked ? Text("microphoneBlocked") : Text(verbatim: ""))
        .accessibilityIdentifier("dictate")
    }

    private var composerSendButton: some View {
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
                        .foregroundStyle(canSend ? Color.white : Color.secondary)
                }
            }
            .frame(width: 44, height: 44)
            .background(
                Circle()
                    .fill((canSend || model.isSendingCurrentConversation) ? Color.accentColor : Color(uiColor: .tertiarySystemFill))
            )
            .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .accessibilityLabel(Text("send"))
        .accessibilityIdentifier("send")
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
                                        .foregroundStyle(.secondary)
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

    private var chatSettingsSheet: some View {
        let selectedLang = Voice.languages.resolve(
            speechLocale,
            preferred: Locale.preferredLanguages,
            current: Locale.current.identifier
        )
        return NavigationStack {
            Form {
                Section {
                    Toggle("autoplay", isOn: $autoplay)
                    Picker("spoken", selection: Binding(get: { selectedLang }, set: { speechLocale = $0 })) {
                        ForEach(Voice.languages.supported, id: \.self) { id in
                            Text(verbatim: locale.localizedString(forIdentifier: id) ?? id).tag(id)
                        }
                    }
                    .disabled(voice.listening)
                    .accessibilityIdentifier("dictationLanguage")
                    Toggle("finishOnPause", isOn: $finishOnPause)
                        .disabled(voice.listening)
                        .accessibilityIdentifier("finishOnPause")
                } header: {
                    Text("voice")
                } footer: {
                    Text("finishOnPauseHelp")
                }

                Section {
                    HStack {
                        Label(
                            model.offlineCache ? "bridgeOfflineCache" : "bridgeConnected",
                            systemImage: model.offlineCache ? "wifi.slash" : "checkmark.circle.fill"
                        )
                        .foregroundStyle(model.offlineCache ? .orange : .green)
                        Spacer()
                    }
                    if !model.bridgeAddress.isEmpty {
                        Text(verbatim: model.bridgeAddress)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    if crate == nil || crate?.state == .unpaired {
                        Button("bridgeDisconnect", role: .destructive) {
                            showingSettingsSheet = false
                            model.disconnectBridge()
                        }
                        .disabled(model.busy)
                        .accessibilityIdentifier("bridgeDisconnect")
                    }
                } header: {
                    Text("bridgeConnectionTitle")
                }
                if let crate {
                    Section {
                        CrateDeviceControls(session: crate)
                    }
                }
            }
            .navigationTitle("chatSettingsTitle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { showingSettingsSheet = false }
                }
            }
        }
    }

    private func dateSeparator(_ label: String) -> some View {
        HStack(spacing: 12) {
            VStack { Divider() }
            Text(verbatim: label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize()
            VStack { Divider() }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("chatDateSeparator")
    }

    private func handleImportedFiles(_ result: Result<[URL], Error>) {
        let target = model.takeAttachmentTarget()
        switch result {
        case .failure:
            model.notice = "chatAttachmentReadFailed"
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
        for item in items {
            if let payload = await read(item) {
                model.addAttachment(payload, to: target)
                added = true
            } else {
                model.attachmentReadFailed(for: target)
            }
        }
        if added {
            await model.finishAttaching(to: target)
        }
    }

    private func toggleDictation() {
        editing = false
        if voice.listening {
            voice.finish()
        } else {
            let prefix = model.draft.isEmpty ? "" : model.draft + " "
            dictation?.cancel()
            dictation = Task {
                guard !Task.isCancelled, phase == .active else { return }
                let lang = Voice.languages.resolve(
                    speechLocale,
                    preferred: Locale.preferredLanguages,
                    current: Locale.current.identifier
                )
                await voice.listen(lang, autoFinish: finishOnPause) { model.draft = prefix + $0 }
            }
        }
    }

    private func platformImage(from data: Data?) -> Image? {
        #if canImport(UIKit)
        guard let data, let uiImage = UIImage(data: data) else { return nil }
        return Image(uiImage: uiImage)
        #else
        return nil
        #endif
    }
}
