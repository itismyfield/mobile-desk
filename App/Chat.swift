import AVFAudio
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

private struct StagedPhotoFile: Transferable {
    let fileURL: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { received in
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("MobileDeskAttachments", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let ext = received.file.pathExtension
            let name = ext.isEmpty ? UUID().uuidString : "\(UUID().uuidString).\(ext)"
            let destination = dir.appendingPathComponent(name)
            try FileManager.default.copyItem(at: received.file, to: destination)
            return Self(fileURL: destination)
        }
    }
}

struct Chat: View {
    private static let bottomSentinelID = "chat-bottom-sentinel"
    private static let workingStatusID = "chat-working-status"
    nonisolated private static let scrollSpaceName = "chatScroll"
    private static let nearBottomTolerance: CGFloat = 48

    private struct ConversationTarget: Equatable {
        let agentID: String
        let channelID: String?

        var key: String {
            BridgeClient.conversationKey(agentID: agentID, channelID: channelID)
        }
    }

    private struct PendingTurn: Equatable {
        let agentID: String
        let channelID: String?
        let originID: String
        let turnID: String?
        let userMessage: BridgeMessage
        let priorAssistantIDs: Set<String>
    }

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

    @State private var bridgeAddress = ""
    @State private var grantVersion: String?
    @State private var agents: [BridgeAgent] = []
    @State private var selectedAgentID: String?
    @State private var selectedChannelID: String?
    @State private var cachedSnapshot = BridgeCacheSnapshot()
    @State private var messages: [BridgeMessage] = []
    @State private var cardSessions: [String: AgentCardSession] = [:]
    @State private var nextBefore: String?
    @State private var loadingOlder = false
    @State private var pairing: BridgePairing?
    @State private var draft = ""
    @State private var pendingAttachments: [BridgeAttachmentPayload] = []
    @State private var attachmentsByConversation: [String: [BridgeAttachmentPayload]] = [:]
    @State private var attachmentTargetConversation: ConversationTarget?
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showingPhotoPicker = false
    @State private var showingFileImporter = false
    @State private var imagePreview: ImagePreviewItem?
    @State private var pendingTurns: [PendingTurn] = []
    @State private var inFlightSendsByConversation: Set<String> = []
    @State private var busy = false
    @State private var waitingForReply = false
    @State private var offlineCache = false
    @State private var notice: LocalizedStringKey?
    @State private var showingAgentPicker = false
    @State private var showingSettingsSheet = false
    @State private var showingSearch = false
    @State private var searchQuery = ""
    @State private var conversationSwitchToken = 0
    @State private var sendTasks: [UUID: Task<Void, Never>] = [:]
    @State private var isNearBottom = true
    @State private var hasUnreadBelow = false
    @State private var visibleAnchorMessageID: String?
    @State private var scrollViewportHeight: CGFloat = 0
    @State private var bottomSentinelMaxY: CGFloat?
    @State private var visibleMessageMidY: [String: CGFloat] = [:]
    @State private var scrollSettleTask: Task<Void, Never>?
    @FocusState private var searchFocused: Bool
    @State private var pendingScrollTarget: String?
    @State private var pendingScrollAnchor: UnitPoint = .bottom
    @State private var pendingScrollAnimated = true
    @State private var scrollRequestToken = UUID()
    @State private var voice = Voice()
    @State private var work: Task<Void, Never>?
    @State private var pollTask: Task<Void, Never>?
    @State private var olderWork: Task<Void, Never>?
    @State private var dictation: Task<Void, Never>?
    @State private var draftSaveTask: Task<Void, Never>?
    @State private var initialLoaded = false
    @FocusState private var editing: Bool

    private let client: BridgeClient
    let catchUpStore: CatchUpStore
    let navigationRouter: ChatNavigationRouter

    init(
        client: BridgeClient = .shared,
        catchUpStore: CatchUpStore = CatchUpStore(),
        navigationRouter: ChatNavigationRouter = ChatNavigationRouter()
    ) {
        self.client = client
        self.catchUpStore = catchUpStore
        self.navigationRouter = navigationRouter
    }

    private var crate: CrateDeviceSession? { isDemo ? nil : CrateDeviceSession.configured }

    private var isDemo: Bool {
        #if DEBUG
        ChatDemoMode.isEnabled
        #else
        false
        #endif
    }

    private var selectionState: BridgeSelectionState {
        BridgeClient.resolvedSelection(
            currentAgentID: selectedAgentID,
            currentChannelID: selectedChannelID,
            available: agents
        )
    }

    private var selectedAgent: BridgeAgent? {
        guard case .ready(let agentID, _) = selectionState else { return nil }
        return agents.first { $0.id == agentID }
    }

    private var selectedChannel: BridgeAgentChannel? {
        guard case .ready(_, let channelID) = selectionState,
              let agent = selectedAgent else { return nil }
        return agent.channel(for: channelID)
    }

    private var activeConversationIDs: (agentID: String, channelID: String?)? {
        guard case .ready(let agentID, let channelID) = selectionState else { return nil }
        return (agentID, channelID)
    }

    private var currentConversationTarget: ConversationTarget? {
        guard let ids = activeConversationIDs else { return nil }
        return ConversationTarget(agentID: ids.agentID, channelID: ids.channelID)
    }

    private var currentConversationKey: String? {
        currentConversationTarget?.key
    }

    private var connected: Bool {
        grantVersion != nil && !agents.isEmpty
    }

    private var isSendingCurrentConversation: Bool {
        guard let key = currentConversationKey else { return false }
        return inFlightSendsByConversation.contains(key)
    }

    private var hasMissingSelection: Bool {
        switch selectionState {
        case .missingAgent, .missingChannel:
            return true
        case .none, .ready:
            return false
        }
    }

    private var hasDraftOrAttachments: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingAttachments.isEmpty
    }

    private var canSend: Bool {
        guard connected, !isSendingCurrentConversation, !voice.listening else { return false }
        guard case .ready = selectionState else { return false }
        return hasDraftOrAttachments
    }

    private var canAttach: Bool {
        connected && !isSendingCurrentConversation && !hasMissingSelection
    }

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearchActive: Bool {
        showingSearch && !trimmedSearchQuery.isEmpty
    }

    private var displayedMessages: [BridgeMessage] {
        guard isSearchActive else { return messages }
        return BridgeClient.searchMessages(messages, query: searchQuery) { card(for: $0)?.surface.searchableText }
    }

    private func card(for message: BridgeMessage) -> AgentCardSession? {
        isDemo || crate?.cards == true ? cardSessions[message.id] : nil
    }

    private var showsFloatingScrollButton: Bool {
        connected && !isSearchActive && !messages.isEmpty && !isNearBottom && !(verticalSizeClass == .compact && editing)
    }

    private var activeTurnAgentID: String? {
        waitingForReply ? pendingTurns.last?.agentID : nil
    }

    private var selectedAgentStatus: AgentTaskStatus? {
        if isSelectedAgentWorking { return .inProgress }
        guard let selectedAgent else { return nil }
        return AgentPickerMetrics.taskStatus(for: selectedAgent, activeTurnAgentID: activeTurnAgentID, in: cachedSnapshot)
    }

    private var isSelectedAgentWorking: Bool {
        guard waitingForReply, let selectedAgentID else { return false }
        return pendingTurns.contains { $0.agentID == selectedAgentID }
    }

    var body: some View {
        NavigationStack {
            Group {
                if connected {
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
                    agents: agents,
                    currentAgentID: selectedAgentID,
                    currentChannelID: selectedChannelID,
                    snapshot: cachedSnapshot,
                    activeTurnAgentID: activeTurnAgentID,
                    locale: locale
                ) { chosenAgent, chosenChannel in
                    Task {
                        await switchConversation(toAgentID: chosenAgent.id, channelID: chosenChannel?.id)
                    }
                }
                .task {
                    if isDemo { return }
                    do {
                        let refreshed = try await client.refreshLatestMessages(agentIDs: agents.map(\.id))
                        withAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion)) {
                            cachedSnapshot = refreshed
                        }
                    } catch BridgeError.unauthorized {
                        await clearLocalState(clearStore: true)
                        notice = "deviceDenied"
                        showingAgentPicker = false
                    } catch {
                        cachedSnapshot = await client.cachedSnapshot()
                    }
                }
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
                    await importPhotoItems(batch)
                }
            }
            .onChange(of: draft) { _, newValue in
                scheduleDraftPersist(newValue)
            }
            .onChange(of: navigationRouter.pendingTarget) { _, target in
                guard target != nil, initialLoaded else { return }
                Task {
                    await consumePendingNavigationIfNeeded()
                }
            }
            .task {
                if !isDemo {
                    navigationRouter.appendToDraft = appendToDraft
                }
                await loadInitialCache()
            }
            .onChange(of: crate?.notice) { _, next in
                if next == "deviceRevoked" {
                    pairing = nil
                    showingSettingsSheet = false
                    Task { await clearLocalState(clearStore: false) }
                }
            }
            .onChange(of: phase) { oldPhase, newPhase in
                if newPhase == .active, oldPhase != .active, initialLoaded, connected {
                    refreshAll()
                } else if newPhase != .active {
                    flushCurrentConversationState()
                    if newPhase == .background || !voice.requesting {
                        dictation?.cancel()
                        dictation = nil
                        voice.stop()
                    }
                }
            }
            .onDisappear {
                flushCurrentConversationState()
                dictation?.cancel()
                work?.cancel()
                pollTask?.cancel()
                olderWork?.cancel()
                draftSaveTask?.cancel()
                voice.stop()
            }
        }
    }

    @ToolbarContentBuilder
    private var headerToolbar: some ToolbarContent {
        if connected {
            ToolbarItem(placement: .principal) {
                Button {
                    voice.stop()
                    AppHaptics.shared.deckOpened()
                    showingAgentPicker = true
                } label: {
                    HStack(spacing: 8) {
                        AgentBotAvatarView(agentID: selectedAgent?.id ?? selectedAgentID ?? "agent", status: selectedAgentStatus, size: 28)

                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 5) {
                                Text(verbatim: selectedAgent?.title(locale) ?? selectedAgentID ?? "-")
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                if let agent = selectedAgent,
                                   agent.channels.count > 1,
                                   let channel = selectedChannel {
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

                            if isSelectedAgentWorking {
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
                .disabled(agents.isEmpty)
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
                            deliverSimulatedDemoReply()
                        } label: {
                            Image(systemName: "plus.bubble")
                                .frame(minWidth: 32, minHeight: 44)
                        }
                        .accessibilityIdentifier("demoDeliverReply")
                    }
                    #endif

                    Button {
                        refreshAll()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .frame(minWidth: 32, minHeight: 44)
                    }
                    .disabled(busy)
                    .accessibilityLabel(Text("chatRefreshAction"))
                    .accessibilityIdentifier("refreshChat")

                    Menu {
                        Button {
                            showingSearch = true
                            searchFocused = true
                        } label: {
                            Label("chatSearchAction", systemImage: "magnifyingglass")
                        }
                        .disabled(hasMissingSelection)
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
                            bottomSentinelMaxY = maxY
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
                            bottomSentinelMaxY = maxY
                            updateNearBottomFromGeometry()
                        }
                    }
                }
                .coordinateSpace(name: Self.scrollSpaceName)
                .onGeometryChange(for: CGFloat.self) { geo in
                    geo.size.height
                } action: { height in
                    scrollViewportHeight = height
                    updateNearBottomFromGeometry()
                }
                .defaultScrollAnchor(.bottom)
                .scrollDismissesKeyboard(.interactively)
                .onAppear {
                    performPendingScroll(using: proxy)
                }
                .onChange(of: scrollRequestToken) { _, _ in
                    performPendingScroll(using: proxy)
                }
                .onDisappear {
                    scrollSettleTask?.cancel()
                    scrollSettleTask = nil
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
        .animation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion), value: hasUnreadBelow)
        .safeAreaInset(edge: .top, spacing: 0) {
            if showingSearch && !hasMissingSelection {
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

        if offlineCache {
            offlineBanner
        }

        missingSelectionBanner

        if let notice {
            noticeBanner(notice)
        }

        if nextBefore != nil && !hasMissingSelection && !isSearchActive {
            loadOlderButton(proxy: proxy)
        }

        let visibleMessages = displayedMessages
        if isSearchActive && visibleMessages.isEmpty && !hasMissingSelection {
            emptySearchCard
        } else if visibleMessages.isEmpty && !hasMissingSelection {
            emptyConversationCard
        } else {
            ForEach(Array(visibleMessages.enumerated()), id: \.element.id) { index, message in
                if ChatTimeline.startsNewDay(
                    message.createdAt,
                    after: index == 0 ? nil : visibleMessages[index - 1].createdAt
                ), let day = ChatTimeline.dayLabel(message.createdAt, locale: locale) {
                    dateSeparator(day)
                }
                let viewportHeight = scrollViewportHeight
                MessageRow(
                    message: message,
                    card: card(for: message),
                    agent: selectedAgent,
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
                    if let midY {
                        visibleMessageMidY[message.id] = midY
                    } else {
                        visibleMessageMidY.removeValue(forKey: message.id)
                    }
                    updateVisibleAnchorMessageID()
                }
                .onDisappear {
                    if visibleMessageMidY.removeValue(forKey: message.id) != nil {
                        updateVisibleAnchorMessageID()
                    }
                }
            }
        }

        if isSelectedAgentWorking {
            workingStatusRow
                .id(Self.workingStatusID)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func performPendingScroll(using proxy: ScrollViewProxy) {
        guard let target = pendingScrollTarget else { return }
        let anchor = pendingScrollAnchor
        let animated = pendingScrollAnimated
        let requestToken = scrollRequestToken
        let conversationKey = currentConversationKey
        pendingScrollTarget = nil
        scrollSettleTask?.cancel()
        scrollSettleTask = nil

        if target == Self.bottomSentinelID {
            let resolvedID = isSelectedAgentWorking
                ? Self.workingStatusID
                : messages.last?.id
            guard let resolvedID else { return }
            if animated {
                withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                    proxy.scrollTo(resolvedID, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(resolvedID, anchor: .bottom)
            }
            scrollSettleTask = Task { @MainActor in
                for _ in 0..<3 {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled,
                          scrollRequestToken == requestToken,
                          currentConversationKey == conversationKey else {
                        return
                    }
                    let latestID = isSelectedAgentWorking
                        ? Self.workingStatusID
                        : messages.last?.id
                    guard let latestID else { return }
                    if !isNearBottom || visibleMessageMidY[latestID] == nil {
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

    private func updateVisibleAnchorMessageID() {
        guard scrollViewportHeight > 0 else { return }
        let targetY = scrollViewportHeight * 0.5
        visibleAnchorMessageID = visibleMessageMidY.min { lhs, rhs in
            let dl = abs(lhs.value - targetY)
            let dr = abs(rhs.value - targetY)
            return dl == dr ? lhs.key < rhs.key : dl < dr
        }?.key
    }

    private func updateNearBottomFromGeometry() {
        guard scrollViewportHeight > 0, let maxY = bottomSentinelMaxY else { return }
        let near = maxY <= scrollViewportHeight + Self.nearBottomTolerance
        if near != isNearBottom {
            isNearBottom = near
        }
        if near {
            if hasUnreadBelow {
                withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                    hasUnreadBelow = false
                }
            }
            markLatestAssistantReadIfNeeded()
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

                    TextField("bridgeAddressPlaceholder", text: $bridgeAddress)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                        .disabled(busy || pairing != nil)
                        .accessibilityIdentifier("bridgeAddress")

                    Text("bridgeConnectionFooter")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("bridgeConnectionFooter")

                    if let pairing {
                        LabeledContent("bridgePairingCode", value: pairing.displayCode)
                            .font(.headline.monospacedDigit())
                            .accessibilityIdentifier("pairingCode")
                        Text(pairing.approved ? "approvedPairing" : "bridgePairingHint")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Button(pairing.approved ? "finishPairing" : "checkApproval") {
                                if pairing.approved {
                                    redeem(pairing)
                                } else {
                                    checkStatus(pairing)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .frame(minHeight: 44)
                            .disabled(busy)
                            .accessibilityIdentifier("pairingAction")

                            Spacer()

                            Button("cancelPairing", role: .destructive) {
                                cancel(pairing)
                            }
                            .frame(minHeight: 44)
                            .disabled(busy)
                            .accessibilityIdentifier("cancelPairing")
                        }
                    } else {
                        Button("beginPairing") {
                            beginPairing()
                        }
                        .buttonStyle(.borderedProminent)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .disabled(busy || bridgeAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("beginPairing")
                    }

                    if let notice {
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
                refreshAll()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .frame(minHeight: 44)
            .disabled(busy)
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
        switch selectionState {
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
                notice = nil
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
                loadOlderMessages(proxy: proxy)
            } label: {
                HStack(spacing: 8) {
                    if loadingOlder {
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
            .disabled(loadingOlder || offlineCache)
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
            AgentBotAvatarView(agentID: selectedAgent?.id ?? selectedAgentID ?? "agent", status: selectedAgentStatus, size: 56)
            Text("chatEmptyConversationTitle")
                .font(.headline)
            if let title = selectedAgent?.title(locale) {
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
                cancelWaiting()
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
            requestScroll(to: Self.bottomSentinelID, anchor: .bottom, animated: true)
        } label: {
            if hasUnreadBelow {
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
        .accessibilityLabel(hasUnreadBelow ? Text("chatNewReplyPill") : Text("chatScrollToBottomLabel"))
        .accessibilityIdentifier(hasUnreadBelow ? "newReplyPill" : "scrollToBottom")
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

                if !pendingAttachments.isEmpty {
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
        if connected {
            Menu {
                Button {
                    editing = false
                    attachmentTargetConversation = currentConversationTarget
                    showingPhotoPicker = true
                } label: {
                    Label("chatAttachPhoto", systemImage: "photo.on.rectangle")
                }
                Button {
                    editing = false
                    attachmentTargetConversation = currentConversationTarget
                    showingFileImporter = true
                } label: {
                    Label("chatAttachFile", systemImage: "doc")
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(canAttach ? Color.primary : Color.secondary.opacity(0.5))
                    .frame(width: 44, height: 44)
                    .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                    .clipShape(Circle())
            }
            .disabled(!canAttach)
            .accessibilityLabel(Text("chatAttachMenuLabel"))
            .accessibilityIdentifier("attachMedia")
        }
    }

    private var composerTextField: some View {
        TextField("draft", text: $draft, axis: .vertical)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 1...4 : 1...6)
            .focused($editing)
            .disabled(voice.listening || isSendingCurrentConversation || hasMissingSelection)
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
        .disabled(hasMissingSelection)
        .accessibilityLabel(voice.listening ? Text("stop") : Text("dictate"))
        .accessibilityValue(blocked ? Text("microphoneBlocked") : Text(verbatim: ""))
        .accessibilityIdentifier("dictate")
    }

    private var composerSendButton: some View {
        Button {
            sendDraft()
        } label: {
            Group {
                if isSendingCurrentConversation {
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
                    .fill((canSend || isSendingCurrentConversation) ? Color.accentColor : Color(uiColor: .tertiarySystemFill))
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
                ForEach(pendingAttachments) { item in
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
                            removePendingAttachment(id: item.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.body)
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color(uiColor: .systemGray))
                                .frame(width: 44, height: 44, alignment: .topTrailing)
                        }
                        .buttonStyle(.plain)
                        .disabled(isSendingCurrentConversation)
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
                            offlineCache ? "bridgeOfflineCache" : "bridgeConnected",
                            systemImage: offlineCache ? "wifi.slash" : "checkmark.circle.fill"
                        )
                        .foregroundStyle(offlineCache ? .orange : .green)
                        Spacer()
                    }
                    if !bridgeAddress.isEmpty {
                        Text(verbatim: bridgeAddress)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    if crate == nil || crate?.state == .unpaired {
                        Button("bridgeDisconnect", role: .destructive) {
                            showingSettingsSheet = false
                            disconnectBridge()
                        }
                        .disabled(busy)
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

    private func toggleDictation() {
        editing = false
        if voice.listening {
            voice.finish()
        } else {
            let prefix = draft.isEmpty ? "" : draft + " "
            dictation?.cancel()
            dictation = Task {
                guard !Task.isCancelled, phase == .active else { return }
                let lang = Voice.languages.resolve(
                    speechLocale,
                    preferred: Locale.preferredLanguages,
                    current: Locale.current.identifier
                )
                await voice.listen(lang, autoFinish: finishOnPause) { draft = prefix + $0 }
            }
        }
    }

    private func cancelWaiting() {
        pollTask?.cancel()
        pollTask = nil
        scrollSettleTask?.cancel()
        scrollSettleTask = nil
        visibleMessageMidY = [:]
        bottomSentinelMaxY = nil
        waitingForReply = false
        notice = "bridgeReplyPending"
    }

    private func requestScroll(to targetID: String, anchor: UnitPoint = .bottom, animated: Bool = true) {
        pendingScrollTarget = targetID
        pendingScrollAnchor = anchor
        pendingScrollAnimated = animated
        scrollRequestToken = UUID()
    }

    private func invalidatePendingRetryIfPayloadChanged(
        agentID: String,
        channelID: String?,
        draftText: String,
        attachments: [BridgeAttachmentPayload]
    ) async {
        let key = BridgeClient.conversationKey(agentID: agentID, channelID: channelID)
        guard let existing = cachedSnapshot.pendingRetriesByConversation[key] else { return }
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let digests = attachments.map(\.fingerprint)
        if existing.text != trimmed || existing.attachmentDigests != digests {
            await client.setPendingRetry(nil, agentID: agentID, channelID: channelID)
            cachedSnapshot = await client.cachedSnapshot()
        }
    }

    private func scheduleDraftPersist(_ text: String) {
        guard !isDemo, let ids = activeConversationIDs else { return }
        let key = BridgeClient.conversationKey(agentID: ids.agentID, channelID: ids.channelID)
        let currentAttachments = attachmentsByConversation[key] ?? pendingAttachments
        draftSaveTask?.cancel()
        draftSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await client.setDraft(text, agentID: ids.agentID, channelID: ids.channelID)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = await client.pendingRetry(agentID: ids.agentID, channelID: ids.channelID),
               existing.text != trimmed || (!currentAttachments.isEmpty && existing.attachmentDigests != currentAttachments.map(\.fingerprint)) {
                await client.setPendingRetry(nil, agentID: ids.agentID, channelID: ids.channelID)
            }
            cachedSnapshot = await client.cachedSnapshot()
        }
    }

    private func appendToDraft(_ addition: String, target: ChatNavigationTarget) async -> Bool {
        guard !isDemo else { return false }
        let key = BridgeClient.conversationKey(agentID: target.agentID, channelID: target.channelID)
        if currentConversationKey == key {
            draft = SharedHandoffItem.mergedDraft(existing: draft, adding: addition)
            return await client.setDraft(draft, agentID: target.agentID, channelID: target.channelID)
        }
        let saved = await client.updateDraft(agentID: target.agentID, channelID: target.channelID) {
            SharedHandoffItem.mergedDraft(existing: $0, adding: addition)
        }
        if saved, currentConversationKey == key {
            draft = SharedHandoffItem.mergedDraft(existing: draft, adding: addition)
        }
        return saved
    }

    private func flushCurrentConversationState() {
        guard !isDemo, let ids = activeConversationIDs else { return }
        let currentDraft = draft
        let currentAnchor = isNearBottom ? nil : visibleAnchorMessageID
        let key = BridgeClient.conversationKey(agentID: ids.agentID, channelID: ids.channelID)
        if pendingAttachments.isEmpty {
            attachmentsByConversation.removeValue(forKey: key)
        } else {
            attachmentsByConversation[key] = pendingAttachments
        }
        draftSaveTask?.cancel()
        Task {
            await client.setDraft(currentDraft, agentID: ids.agentID, channelID: ids.channelID)
            await client.setScrollAnchor(currentAnchor, agentID: ids.agentID, channelID: ids.channelID)
        }
    }

    private func markLatestAssistantReadIfNeeded() {
        guard !isDemo,
              let ids = activeConversationIDs,
              let latestAssistant = messages.last(where: { $0.role == "assistant" }) else {
            return
        }
        let key = BridgeClient.conversationKey(agentID: ids.agentID, channelID: ids.channelID)
        guard cachedSnapshot.lastReadMessageIDByConversation[key] != latestAssistant.id else { return }
        Task {
            await client.markConversationRead(
                messageID: latestAssistant.id,
                agentID: ids.agentID,
                channelID: ids.channelID
            )
            cachedSnapshot = await client.cachedSnapshot()
        }
    }

    private func removePendingAttachment(id: String) {
        let removed = pendingAttachments.filter { $0.id == id }
        pendingAttachments.removeAll { $0.id == id }
        for item in removed {
            Self.removeStagedFileIfNeeded(item.fileURL)
        }
        if let ids = activeConversationIDs {
            let key = BridgeClient.conversationKey(agentID: ids.agentID, channelID: ids.channelID)
            if pendingAttachments.isEmpty {
                attachmentsByConversation.removeValue(forKey: key)
            } else {
                attachmentsByConversation[key] = pendingAttachments
            }
            let draftSnapshot = draft
            let remaining = pendingAttachments
            Task {
                await invalidatePendingRetryIfPayloadChanged(
                    agentID: ids.agentID,
                    channelID: ids.channelID,
                    draftText: draftSnapshot,
                    attachments: remaining
                )
            }
        }
    }

    nonisolated private static func makeThumbnailData(for fileURL: URL, isImage: Bool) -> Data? {
        #if canImport(UIKit)
        guard isImage,
              let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 256
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.72)
        #else
        return nil
        #endif
    }

    nonisolated private static func stagedAttachmentsDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MobileDeskAttachments", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated private static func removeStagedFileIfNeeded(_ url: URL?) {
        guard let url else { return }
        let stagedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MobileDeskAttachments", isDirectory: true)
            .standardizedFileURL.path
        if url.standardizedFileURL.path.hasPrefix(stagedRoot) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func importPhotoItems(_ items: [PhotosPickerItem]) async {
        let target = attachmentTargetConversation ?? currentConversationTarget
        attachmentTargetConversation = nil
        guard let target else { return }
        let targetKey = target.key
        var added = 0
        for item in items {
            guard let staged = try? await item.loadTransferable(type: StagedPhotoFile.self) else {
                if currentConversationKey == targetKey {
                    notice = "chatAttachmentReadFailed"
                }
                continue
            }
            let contentType = item.supportedContentTypes.first { $0.conforms(to: .image) } ?? .jpeg
            let ext = staged.fileURL.pathExtension.isEmpty
                ? (contentType.preferredFilenameExtension ?? "jpg")
                : staged.fileURL.pathExtension
            let mime = UTType(filenameExtension: ext)?.preferredMIMEType
                ?? contentType.preferredMIMEType
                ?? "image/jpeg"
            let filename = "photo-\(UUID().uuidString.prefix(8)).\(ext)"
            let stagedURL = staged.fileURL
            let payloadResult = await Task.detached(priority: .userInitiated) {
                let thumb = Self.makeThumbnailData(for: stagedURL, isImage: true)
                return Result {
                    try BridgeAttachmentPayload(
                        filename: filename,
                        mimeType: mime,
                        fileURL: stagedURL,
                        thumbnailData: thumb
                    )
                }
            }.value
            switch payloadResult {
            case .success(let payload):
                var bucket = attachmentsByConversation[targetKey]
                    ?? (currentConversationKey == targetKey ? pendingAttachments : [])
                bucket.append(payload)
                attachmentsByConversation[targetKey] = bucket
                if currentConversationKey == targetKey {
                    pendingAttachments = bucket
                }
                added += 1
            case .failure:
                Self.removeStagedFileIfNeeded(stagedURL)
                if currentConversationKey == targetKey {
                    notice = "chatAttachmentReadFailed"
                }
            }
        }
        if added > 0 {
            let bucket = attachmentsByConversation[targetKey] ?? []
            let targetDraft = currentConversationKey == targetKey
                ? draft
                : (await client.draft(agentID: target.agentID, channelID: target.channelID))
            await invalidatePendingRetryIfPayloadChanged(
                agentID: target.agentID,
                channelID: target.channelID,
                draftText: targetDraft,
                attachments: bucket
            )
        }
    }

    private func handleImportedFiles(_ result: Result<[URL], Error>) {
        let target = attachmentTargetConversation ?? currentConversationTarget
        attachmentTargetConversation = nil
        switch result {
        case .failure:
            notice = "chatAttachmentReadFailed"
        case .success(let urls):
            guard let target else { return }
            let targetKey = target.key
            Task {
                var added = 0
                for url in urls {
                    let rawName = url.lastPathComponent
                    let ext = url.pathExtension
                    let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
                    let payloadResult = await Task.detached(priority: .userInitiated) { () -> Result<BridgeAttachmentPayload, Error> in
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer {
                            if scoped { url.stopAccessingSecurityScopedResource() }
                        }
                        do {
                            let stagedDir = try Self.stagedAttachmentsDirectory()
                            let stagedName = ext.isEmpty ? UUID().uuidString : "\(UUID().uuidString).\(ext)"
                            let stagedURL = stagedDir.appendingPathComponent(stagedName)
                            do {
                                try FileManager.default.copyItem(at: url, to: stagedURL)
                                let thumb = Self.makeThumbnailData(
                                    for: stagedURL,
                                    isImage: mime.lowercased().hasPrefix("image/")
                                )
                                let payload = try BridgeAttachmentPayload(
                                    filename: rawName,
                                    mimeType: mime,
                                    fileURL: stagedURL,
                                    thumbnailData: thumb
                                )
                                return .success(payload)
                            } catch {
                                Self.removeStagedFileIfNeeded(stagedURL)
                                return .failure(error)
                            }
                        } catch {
                            return .failure(error)
                        }
                    }.value
                    switch payloadResult {
                    case .success(let payload):
                        var bucket = attachmentsByConversation[targetKey]
                            ?? (currentConversationKey == targetKey ? pendingAttachments : [])
                        bucket.append(payload)
                        attachmentsByConversation[targetKey] = bucket
                        if currentConversationKey == targetKey {
                            pendingAttachments = bucket
                        }
                        added += 1
                    case .failure:
                        if currentConversationKey == targetKey {
                            notice = "chatAttachmentReadFailed"
                        }
                    }
                }
                if added > 0 {
                    let bucket = attachmentsByConversation[targetKey] ?? []
                    let targetDraft = currentConversationKey == targetKey
                        ? draft
                        : (await client.draft(agentID: target.agentID, channelID: target.channelID))
                    await invalidatePendingRetryIfPayloadChanged(
                        agentID: target.agentID,
                        channelID: target.channelID,
                        draftText: targetDraft,
                        attachments: bucket
                    )
                }
            }
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    private static func isTransportOffline(_ error: Error) -> Bool {
        if let bridgeError = error as? BridgeError {
            return bridgeError.isTransportOffline
        }
        if let urlError = error as? URLError, urlError.code != .cancelled {
            return true
        }
        return false
    }

    private static func noticeForHTTPError(_ error: Error) -> LocalizedStringKey {
        guard let bridgeError = error as? BridgeError else {
            return "chatServerErrorNotice"
        }
        switch bridgeError {
        case .rateLimited:
            return "bridgeRateLimited"
        case .notFound:
            return "bridgeSelectedAgentUnavailable"
        case .conflict:
            return "bridgeSendConflict"
        case .payloadTooLarge:
            return "chatAttachmentPayloadTooLarge"
        case .invalidInput:
            return "bridgeSendInvalid"
        default:
            return "chatServerErrorNotice"
        }
    }

    private func clearLocalState(clearStore: Bool) async {
        catchUpStore.bridgeDisconnected()
        conversationSwitchToken += 1
        for task in sendTasks.values {
            task.cancel()
        }
        sendTasks = [:]
        work?.cancel()
        work = nil
        olderWork?.cancel()
        olderWork = nil
        pollTask?.cancel()
        pollTask = nil
        draftSaveTask?.cancel()
        draftSaveTask = nil
        scrollSettleTask?.cancel()
        scrollSettleTask = nil
        closeSearch()
        grantVersion = nil
        agents = []
        selectedAgentID = nil
        selectedChannelID = nil
        messages = []
        draft = ""
        cardSessions = [:]
        nextBefore = nil
        pendingTurns = []
        inFlightSendsByConversation = []
        for item in pendingAttachments {
            Self.removeStagedFileIfNeeded(item.fileURL)
        }
        for bucket in attachmentsByConversation.values {
            for item in bucket {
                Self.removeStagedFileIfNeeded(item.fileURL)
            }
        }
        pendingAttachments = []
        attachmentsByConversation = [:]
        attachmentTargetConversation = nil
        visibleMessageMidY = [:]
        bottomSentinelMaxY = nil
        waitingForReply = false
        offlineCache = false
        hasUnreadBelow = false
        isNearBottom = true
        if clearStore {
            await client.clearLocalSession()
        }
        cachedSnapshot = await client.cachedSnapshot()
    }

    private func findNewAssistantReply(in fetched: [BridgeMessage], pending: PendingTurn) -> BridgeMessage? {
        if let turnID = pending.turnID, !turnID.isEmpty {
            return fetched.last(where: { $0.role == "assistant" && $0.turnID == turnID })
        }
        return fetched.last(where: { $0.role == "assistant" && !pending.priorAssistantIDs.contains($0.id) })
    }

    private func mergeMessages(
        _ fetched: [BridgeMessage],
        preservingOlderFrom existing: [BridgeMessage] = [],
        agentID: String,
        channelID: String?
    ) -> [BridgeMessage] {
        var combined: [BridgeMessage]
        if existing.isEmpty {
            combined = fetched
        } else {
            let fetchedIDs = Set(fetched.map(\.id))
            let earliestFetchedTimestamp = fetched.first?.createdAt
            let older = existing.filter { old in
                guard !fetchedIDs.contains(old.id) else { return false }
                if let cutoff = earliestFetchedTimestamp {
                    return old.createdAt <= cutoff
                }
                return false
            }
            combined = older + fetched
        }

        var remaining: [PendingTurn] = []
        for pending in pendingTurns {
            guard pending.agentID == agentID, pending.channelID == channelID else {
                remaining.append(pending)
                continue
            }
            if findNewAssistantReply(in: combined, pending: pending) != nil {
                continue
            }
            remaining.append(pending)
            let hasUser = combined.contains { msg in
                msg.role == "user" && (msg.id == pending.userMessage.id
                    || (pending.turnID != nil && msg.turnID == pending.turnID))
            }
            if !hasUser {
                combined.append(pending.userMessage)
            }
        }
        pendingTurns = remaining
        return combined
    }

    private func applyUpdatedMessages(
        _ updated: [BridgeMessage],
        preserveReadingPosition: Bool
    ) {
        let wasEmpty = messages.isEmpty
        let oldLastAssistantID = messages.last(where: { $0.role == "assistant" })?.id
        let newLastAssistantID = updated.last(where: { $0.role == "assistant" })?.id
        let arrivedNewReply = newLastAssistantID != nil && newLastAssistantID != oldLastAssistantID

        messages = updated

        if arrivedNewReply {
            if isNearBottom || !preserveReadingPosition {
                requestScroll(to: Self.bottomSentinelID, anchor: .bottom, animated: !wasEmpty)
            } else {
                hasUnreadBelow = true
            }
        } else if isNearBottom {
            if wasEmpty && !updated.isEmpty {
                requestScroll(to: Self.bottomSentinelID, anchor: .bottom, animated: false)
            }
            if bottomSentinelMaxY != nil {
                markLatestAssistantReadIfNeeded()
            }
        }
    }

    #if DEBUG
    private func deliverSimulatedDemoReply() {
        let nextIndex = messages.count
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let reply = BridgeMessage(
            id: "demo-incoming-\(nextIndex)",
            turnID: "demo-incoming-turn-\(nextIndex)",
            role: "assistant",
            text: "Incoming test reply #\(nextIndex)",
            createdAt: iso.string(from: Date()),
            channelID: selectedChannelID,
            model: nil
        )
        applyUpdatedMessages(messages + [reply], preserveReadingPosition: true)
    }
    #endif

    private func loadInitialCache() async {
        #if DEBUG
        if ChatDemoMode.isEnabled {
            let snapshot = ChatDemoMode.makeSnapshot()
            cachedSnapshot = snapshot
            bridgeAddress = snapshot.bridgeURL ?? ""
            grantVersion = snapshot.grantVersion
            agents = snapshot.agents
            selectedAgentID = snapshot.selectedAgentID
            selectedChannelID = snapshot.selectedChannelID
            if let agentID = snapshot.selectedAgentID {
                let key = BridgeClient.conversationKey(agentID: agentID, channelID: snapshot.selectedChannelID)
                messages = snapshot.messagesByAgent[key] ?? []
                cardSessions = ChatDemoMode.makeCards()
            }
            isNearBottom = true
            requestScroll(to: Self.bottomSentinelID, anchor: .bottom, animated: false)
            initialLoaded = true
            return
        }
        #endif

        let snapshot = await client.cachedSnapshot()
        cachedSnapshot = snapshot
        if let savedURL = snapshot.bridgeURL {
            bridgeAddress = savedURL
        }
        grantVersion = snapshot.grantVersion
        agents = snapshot.agents

        let resolved = BridgeClient.resolvedSelection(
            currentAgentID: snapshot.selectedAgentID,
            currentChannelID: snapshot.selectedChannelID,
            available: snapshot.agents
        )
        switch resolved {
        case .ready(let agentID, let channelID):
            selectedAgentID = agentID
            selectedChannelID = channelID
            let key = BridgeClient.conversationKey(agentID: agentID, channelID: channelID)
            messages = snapshot.messagesByAgent[key] ?? []
            draft = snapshot.draftsByConversation[key] ?? ""
            pendingAttachments = attachmentsByConversation[key] ?? []
            if let savedAnchor = snapshot.scrollAnchorByConversation[key],
               messages.contains(where: { $0.id == savedAnchor }) {
                isNearBottom = false
                requestScroll(to: savedAnchor, anchor: .center, animated: false)
            } else {
                isNearBottom = true
                requestScroll(to: Self.bottomSentinelID, anchor: .bottom, animated: false)
            }
        case .missingAgent(let agentID):
            selectedAgentID = agentID
            selectedChannelID = snapshot.selectedChannelID
            messages = []
            draft = ""
            nextBefore = nil
            closeSearch()
        case .missingChannel(let agentID, let channelID):
            selectedAgentID = agentID
            selectedChannelID = channelID
            messages = []
            draft = ""
            nextBefore = nil
            closeSearch()
        case .none:
            selectedAgentID = nil
            selectedChannelID = nil
            messages = []
            draft = ""
            nextBefore = nil
            closeSearch()
        }

        initialLoaded = true

        if navigationRouter.pendingTarget != nil {
            Task { await catchUpStore.refreshFromBridge() }
            await consumePendingNavigationIfNeeded()
            return
        }

        if connected {
            refreshAll()
        } else {
            Task { await catchUpStore.refreshFromBridge() }
        }
    }

    private func consumePendingNavigationIfNeeded() async {
        guard let target = navigationRouter.consume() else { return }
        if !connected {
            return
        }
        let resolvedChannelID: String?
        if let explicit = target.channelID {
            resolvedChannelID = explicit
        } else if let agent = agents.first(where: { $0.id == target.agentID }) {
            resolvedChannelID = agent.channels.first?.id
        } else {
            resolvedChannelID = nil
        }
        await switchConversation(toAgentID: target.agentID, channelID: resolvedChannelID)
    }

    private func clearInaccessibleConversation(agentID: String?, channelID: String?) {
        conversationSwitchToken += 1
        pollTask?.cancel()
        pollTask = nil
        olderWork?.cancel()
        olderWork = nil
        scrollSettleTask?.cancel()
        scrollSettleTask = nil
        draftSaveTask?.cancel()
        draftSaveTask = nil
        waitingForReply = false
        loadingOlder = false
        messages = []
        nextBefore = nil
        draft = ""
        for item in pendingAttachments {
            Self.removeStagedFileIfNeeded(item.fileURL)
        }
        pendingAttachments = []
        if let agentID {
            let key = BridgeClient.conversationKey(agentID: agentID, channelID: channelID)
            if let bucket = attachmentsByConversation.removeValue(forKey: key) {
                for item in bucket {
                    Self.removeStagedFileIfNeeded(item.fileURL)
                }
            }
            pendingTurns.removeAll { $0.agentID == agentID && (channelID == nil || $0.channelID == channelID) }
        }
        closeSearch()
    }

    private func switchConversation(toAgentID nextAgentID: String, channelID nextChannelID: String?) async {
        let sameConversation = selectedAgentID == nextAgentID && selectedChannelID == nextChannelID
        let switchToken: Int
        if !sameConversation {
            conversationSwitchToken += 1
            switchToken = conversationSwitchToken
            let prev = activeConversationIDs
            let prevDraft = draft
            let prevAnchor = isNearBottom ? nil : visibleAnchorMessageID
            let prevAttachments = pendingAttachments

            if let prev {
                let prevKey = BridgeClient.conversationKey(agentID: prev.agentID, channelID: prev.channelID)
                draftSaveTask?.cancel()
                if prevAttachments.isEmpty {
                    attachmentsByConversation.removeValue(forKey: prevKey)
                } else {
                    attachmentsByConversation[prevKey] = prevAttachments
                }
            }

            work?.cancel()
            pollTask?.cancel()
            pollTask = nil
            olderWork?.cancel()
            scrollSettleTask?.cancel()
            scrollSettleTask = nil
            closeSearch()
            visibleMessageMidY = [:]
            bottomSentinelMaxY = nil
            waitingForReply = false
            loadingOlder = false
            nextBefore = nil
            hasUnreadBelow = false
            notice = nil
            messages = []
            draft = ""
            pendingAttachments = []
            selectedAgentID = nextAgentID
            selectedChannelID = nextChannelID
            voice.stop()

            if !isDemo {
                if let prev {
                    await client.setDraft(prevDraft, agentID: prev.agentID, channelID: prev.channelID)
                    await client.setScrollAnchor(prevAnchor, agentID: prev.agentID, channelID: prev.channelID)
                }
                guard conversationSwitchToken == switchToken else { return }
                await client.setSelectedConversation(agentID: nextAgentID, channelID: nextChannelID)
                let refreshedSnapshot = await client.cachedSnapshot()
                guard conversationSwitchToken == switchToken else { return }
                cachedSnapshot = refreshedSnapshot
            }
            guard conversationSwitchToken == switchToken else { return }
            guard case .ready(let readyAgentID, let readyChannelID) = selectionState,
                  readyAgentID == nextAgentID,
                  readyChannelID == nextChannelID else {
                clearInaccessibleConversation(agentID: nextAgentID, channelID: nextChannelID)
                return
            }
            let snapshot = cachedSnapshot
            let nextKey = BridgeClient.conversationKey(agentID: nextAgentID, channelID: nextChannelID)
            draft = snapshot.draftsByConversation[nextKey] ?? ""
            pendingAttachments = attachmentsByConversation[nextKey] ?? []

            let cachedList = snapshot.messagesByAgent[nextKey]
                ?? (nextChannelID == nil ? snapshot.messagesByAgent[nextAgentID] : nil)
                ?? []
            messages = mergeMessages(cachedList, agentID: nextAgentID, channelID: nextChannelID)

            if let savedAnchor = snapshot.scrollAnchorByConversation[nextKey],
               messages.contains(where: { $0.id == savedAnchor }) {
                isNearBottom = false
                requestScroll(to: savedAnchor, anchor: .center, animated: false)
            } else {
                isNearBottom = true
                requestScroll(to: Self.bottomSentinelID, anchor: .bottom, animated: false)
            }
        } else {
            switchToken = conversationSwitchToken
        }

        guard !isDemo, case .ready(let readyAgentID, let readyChannelID) = selectionState else { return }
        await fetchRemoteMessages(
            agentID: readyAgentID,
            channelID: readyChannelID,
            preserveReadingPosition: true,
            expectedToken: switchToken
        )
    }

    private func refreshAll() {
        guard !isDemo else { return }
        work?.cancel()
        olderWork?.cancel()
        busy = true
        notice = nil
        let token = conversationSwitchToken
        let previousKey = currentConversationKey
        Task { await catchUpStore.refreshFromBridge() }
        work = Task {
            defer { busy = false }
            do {
                let freshAgents = try await client.fetchAgents()
                guard conversationSwitchToken == token else { return }
                agents = freshAgents
                let resolved = BridgeClient.resolvedSelection(
                    currentAgentID: selectedAgentID,
                    currentChannelID: selectedChannelID,
                    available: freshAgents
                )
                switch resolved {
                case .ready(let agentID, let channelID):
                    let nextKey = BridgeClient.conversationKey(agentID: agentID, channelID: channelID)
                    let sameConversation = nextKey == previousKey
                    if !sameConversation {
                        if let prev = activeConversationIDs {
                            let prevKey = BridgeClient.conversationKey(agentID: prev.agentID, channelID: prev.channelID)
                            draftSaveTask?.cancel()
                            if pendingAttachments.isEmpty {
                                attachmentsByConversation.removeValue(forKey: prevKey)
                            } else {
                                attachmentsByConversation[prevKey] = pendingAttachments
                            }
                            await client.setDraft(draft, agentID: prev.agentID, channelID: prev.channelID)
                        }
                        guard conversationSwitchToken == token else { return }
                        let snap = await client.cachedSnapshot()
                        guard conversationSwitchToken == token else { return }
                        selectedAgentID = agentID
                        selectedChannelID = channelID
                        messages = []
                        nextBefore = nil
                        draft = snap.draftsByConversation[nextKey] ?? ""
                        pendingAttachments = attachmentsByConversation[nextKey] ?? []
                        closeSearch()
                    } else {
                        selectedAgentID = agentID
                        selectedChannelID = channelID
                    }
                    let page = try await client.fetchMessages(agentID: agentID, channelID: channelID)
                    guard selectedAgentID == agentID,
                          selectedChannelID == channelID,
                          conversationSwitchToken == token else { return }
                    nextBefore = page.nextBefore
                    let merged = mergeMessages(
                        page.messages,
                        preservingOlderFrom: sameConversation ? messages : [],
                        agentID: agentID,
                        channelID: channelID
                    )
                    applyUpdatedMessages(merged, preserveReadingPosition: true)
                    if !pendingTurns.contains(where: { $0.agentID == agentID && $0.channelID == channelID }) {
                        pollTask?.cancel()
                        pollTask = nil
                        visibleMessageMidY = [:]
                        bottomSentinelMaxY = nil
                        waitingForReply = false
                    }
                case .missingAgent(let agentID):
                    selectedAgentID = agentID
                    clearInaccessibleConversation(agentID: agentID, channelID: nil)
                case .missingChannel(let agentID, let channelID):
                    selectedAgentID = agentID
                    selectedChannelID = channelID
                    clearInaccessibleConversation(agentID: agentID, channelID: channelID)
                case .none:
                    clearInaccessibleConversation(agentID: selectedAgentID, channelID: selectedChannelID)
                }
                offlineCache = false
                cachedSnapshot = await client.cachedSnapshot()
            } catch BridgeError.unauthorized {
                await clearLocalState(clearStore: true)
                notice = "deviceDenied"
            } catch BridgeError.forbidden, BridgeError.notFound {
                guard conversationSwitchToken == token else { return }
                clearInaccessibleConversation(agentID: selectedAgentID, channelID: selectedChannelID)
                offlineCache = false
                notice = "bridgeSelectedAgentUnavailable"
                cachedSnapshot = await client.cachedSnapshot()
            } catch where Self.isCancellation(error) {
            } catch {
                if Self.isTransportOffline(error) {
                    offlineCache = true
                } else {
                    offlineCache = false
                    notice = Self.noticeForHTTPError(error)
                }
                cachedSnapshot = await client.cachedSnapshot()
            }
        }
    }

    private func fetchRemoteMessages(
        agentID: String,
        channelID: String?,
        preserveReadingPosition: Bool,
        expectedToken: Int? = nil
    ) async {
        let token = expectedToken ?? conversationSwitchToken
        busy = true
        notice = nil
        defer { busy = false }
        do {
            let page = try await client.fetchMessages(agentID: agentID, channelID: channelID)
            guard selectedAgentID == agentID,
                  selectedChannelID == channelID,
                  conversationSwitchToken == token else { return }
            nextBefore = page.nextBefore
            let merged = mergeMessages(
                page.messages,
                preservingOlderFrom: messages,
                agentID: agentID,
                channelID: channelID
            )
            applyUpdatedMessages(merged, preserveReadingPosition: preserveReadingPosition)
            offlineCache = false
            cachedSnapshot = await client.cachedSnapshot()
        } catch BridgeError.unauthorized {
            await clearLocalState(clearStore: true)
            notice = "deviceDenied"
        } catch BridgeError.forbidden, BridgeError.notFound {
            guard selectedAgentID == agentID,
                  selectedChannelID == channelID,
                  conversationSwitchToken == token else { return }
            clearInaccessibleConversation(agentID: agentID, channelID: channelID)
            offlineCache = false
            notice = "bridgeSelectedAgentUnavailable"
            cachedSnapshot = await client.cachedSnapshot()
        } catch where Self.isCancellation(error) {
        } catch {
            if Self.isTransportOffline(error) {
                offlineCache = true
            } else {
                offlineCache = false
                notice = Self.noticeForHTTPError(error)
            }
            cachedSnapshot = await client.cachedSnapshot()
        }
    }

    private func loadOlderMessages(proxy: ScrollViewProxy) {
        guard let ids = activeConversationIDs,
              let cursor = nextBefore,
              !cursor.isEmpty,
              !loadingOlder,
              !offlineCache else { return }
        let anchorID = messages.first?.id
        let token = conversationSwitchToken
        loadingOlder = true
        olderWork?.cancel()
        olderWork = Task {
            defer { loadingOlder = false }
            do {
                let page = try await client.fetchMessages(
                    agentID: ids.agentID,
                    before: cursor,
                    channelID: ids.channelID
                )
                guard selectedAgentID == ids.agentID,
                      selectedChannelID == ids.channelID,
                      conversationSwitchToken == token else { return }
                let existingIDs = Set(messages.map(\.id))
                let uniqueOlder = page.messages.filter { !existingIDs.contains($0.id) }
                nextBefore = page.nextBefore
                if !uniqueOlder.isEmpty {
                    messages = uniqueOlder + messages
                    if let anchorID {
                        proxy.scrollTo(anchorID, anchor: .top)
                    }
                }
            } catch BridgeError.unauthorized {
                await clearLocalState(clearStore: true)
                notice = "deviceDenied"
            } catch BridgeError.forbidden, BridgeError.notFound {
                guard selectedAgentID == ids.agentID,
                      selectedChannelID == ids.channelID,
                      conversationSwitchToken == token else { return }
                clearInaccessibleConversation(agentID: ids.agentID, channelID: ids.channelID)
                notice = "bridgeSelectedAgentUnavailable"
                cachedSnapshot = await client.cachedSnapshot()
            } catch where Self.isCancellation(error) {
            } catch {
                if Self.isTransportOffline(error) {
                    offlineCache = true
                } else {
                    notice = Self.noticeForHTTPError(error)
                }
            }
        }
    }

    private func beginPairing() {
        editing = false
        busy = true
        notice = nil
        work?.cancel()
        work = Task {
            defer { busy = false }
            do {
                pairing = try await client.startPairing(bridgeURL: bridgeAddress)
            } catch BridgeError.invalidURL {
                notice = "bridgeInvalidAddress"
            } catch BridgeError.rateLimited {
                notice = "bridgeRateLimited"
            } catch {
                notice = "pairingUnavailable"
            }
        }
    }

    private func checkStatus(_ active: BridgePairing) {
        busy = true
        notice = nil
        work?.cancel()
        work = Task {
            defer { busy = false }
            do {
                let updated = try await client.checkPairingStatus(
                    bridgeURL: bridgeAddress,
                    pairingID: active.pairingID,
                    displayCode: active.displayCode
                )
                pairing = updated
                if !updated.approved {
                    notice = "pairingStillPending"
                }
            } catch BridgeError.notFound {
                pairing = nil
                notice = "pairingEnded"
            } catch {
                notice = "pairingUnavailable"
            }
        }
    }

    private func redeem(_ active: BridgePairing) {
        busy = true
        notice = nil
        work?.cancel()
        work = Task {
            defer { busy = false }
            do {
                let grant = try await client.redeemPairing(bridgeURL: bridgeAddress, pairingID: active.pairingID)
                pairing = nil
                grantVersion = grant.grantVersion
                Task { await catchUpStore.refreshFromBridge() }
                agents = grant.agents
                selectedAgentID = grant.agents.first?.id
                selectedChannelID = grant.agents.first?.channels.first?.id
                let redeemToken = conversationSwitchToken
                if let agentID = selectedAgentID {
                    let initialChannelID = selectedChannelID
                    let restoredKey = BridgeClient.conversationKey(agentID: agentID, channelID: initialChannelID)
                    let snapBeforeFetch = await client.cachedSnapshot()
                    guard selectedAgentID == agentID,
                          selectedChannelID == initialChannelID,
                          conversationSwitchToken == redeemToken else { return }
                    draft = snapBeforeFetch.draftsByConversation[restoredKey] ?? ""
                    let page = try await client.fetchMessages(agentID: agentID, channelID: initialChannelID)
                    guard selectedAgentID == agentID,
                          selectedChannelID == initialChannelID,
                          conversationSwitchToken == redeemToken else { return }
                    messages = page.messages
                    nextBefore = page.nextBefore
                    isNearBottom = true
                    requestScroll(to: Self.bottomSentinelID, anchor: .bottom, animated: false)
                    markLatestAssistantReadIfNeeded()
                }
                offlineCache = false
                cachedSnapshot = await client.cachedSnapshot()
                AppHaptics.shared.replySent()
            } catch BridgeError.pairingPending {
                notice = "pairingStillPending"
            } catch BridgeError.notFound {
                pairing = nil
                notice = "pairingEnded"
            } catch {
                notice = "redemptionUnconfirmed"
            }
        }
    }

    private func cancel(_ active: BridgePairing) {
        busy = true
        notice = nil
        work?.cancel()
        work = Task {
            defer { busy = false }
            do {
                try await client.cancelPairing(bridgeURL: bridgeAddress, pairingID: active.pairingID)
                pairing = nil
                notice = "pairingCancelled"
            } catch {
                pairing = nil
                notice = "cancellationUnconfirmed"
            }
        }
    }

    private func disconnectBridge() {
        guard !isDemo else { return }
        busy = true
        visibleMessageMidY = [:]
        bottomSentinelMaxY = nil
        waitingForReply = false
        notice = nil
        voice.stop()
        work?.cancel()
        pollTask?.cancel()
        pollTask = nil
        scrollSettleTask?.cancel()
        scrollSettleTask = nil
        olderWork?.cancel()
        work = Task {
            defer { busy = false }
            do {
                try await client.revokeGrant()
                await clearLocalState(clearStore: false)
                notice = "deviceRevoked"
            } catch BridgeError.serverRejected(status: 502, message: "partial_revoke") {
                await clearLocalState(clearStore: false)
                notice = "bridgePartialRevoke"
            } catch BridgeError.serviceUnavailable {
                notice = "bridgeRevokeUnavailable"
            } catch where Self.isCancellation(error) {
            } catch {
                await clearLocalState(clearStore: true)
                notice = "revokeFailed"
            }
        }
    }

    private func sendDraft() {
        guard !isDemo, let ids = activeConversationIDs else { return }
        let conversationKey = BridgeClient.conversationKey(agentID: ids.agentID, channelID: ids.channelID)
        guard !inFlightSendsByConversation.contains(conversationKey) else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachmentsToSend = pendingAttachments
        guard !text.isEmpty || !attachmentsToSend.isEmpty else { return }

        editing = false
        voice.stop()
        inFlightSendsByConversation.insert(conversationKey)
        notice = nil

        let priorAssistantIDs = Set(messages.filter { $0.role == "assistant" }.map(\.id))
        let sendTaskID = UUID()
        let sendGrantVersion = grantVersion

        sendTasks[sendTaskID] = Task {
            defer {
                sendTasks.removeValue(forKey: sendTaskID)
                inFlightSendsByConversation.remove(conversationKey)
            }
            let existingRetry = await client.pendingRetry(agentID: ids.agentID, channelID: ids.channelID)
            let retryRecord = BridgeClient.resolveRetryOriginID(
                existing: existingRetry,
                text: text,
                attachments: attachmentsToSend
            )
            await client.setPendingRetry(retryRecord, agentID: ids.agentID, channelID: ids.channelID)
            cachedSnapshot = await client.cachedSnapshot()

            let receipt: BridgeSendReceipt
            do {
                receipt = try await client.sendMessage(
                    agentID: ids.agentID,
                    text: text,
                    originID: retryRecord.originID,
                    channelID: ids.channelID,
                    attachments: attachmentsToSend
                )
            } catch BridgeError.unauthorized {
                AppHaptics.shared.replyFailed()
                await clearLocalState(clearStore: true)
                notice = "deviceDenied"
                return
            } catch BridgeError.forbidden, BridgeError.notFound {
                AppHaptics.shared.replyFailed()
                if currentConversationKey == conversationKey {
                    clearInaccessibleConversation(agentID: ids.agentID, channelID: ids.channelID)
                    notice = "bridgeSelectedAgentUnavailable"
                }
                cachedSnapshot = await client.cachedSnapshot()
                return
            } catch BridgeError.payloadTooLarge {
                AppHaptics.shared.replyFailed()
                if currentConversationKey == conversationKey {
                    notice = "chatAttachmentPayloadTooLarge"
                }
                return
            } catch BridgeError.invalidInput {
                AppHaptics.shared.replyFailed()
                if currentConversationKey == conversationKey {
                    notice = "bridgeSendInvalid"
                }
                return
            } catch BridgeError.conflict {
                AppHaptics.shared.replyFailed()
                if currentConversationKey == conversationKey {
                    notice = "bridgeSendConflict"
                }
                return
            } catch BridgeError.rateLimited {
                AppHaptics.shared.replyFailed()
                if currentConversationKey == conversationKey {
                    notice = "bridgeRateLimited"
                }
                return
            } catch BridgeError.timedOut, BridgeError.deliveryUnknown {
                AppHaptics.shared.replyFailed()
                if currentConversationKey == conversationKey {
                    notice = "bridgeSendUnconfirmed"
                }
                return
            } catch where Self.isCancellation(error) {
                return
            } catch {
                AppHaptics.shared.replyFailed()
                if Self.isTransportOffline(error) {
                    offlineCache = true
                }
                if currentConversationKey == conversationKey {
                    notice = "bridgeSendFailed"
                }
                return
            }

            offlineCache = false
            AppHaptics.shared.replySent()
            let sentIDs = Set(attachmentsToSend.map(\.id))
            let baseAttachments = currentConversationKey == conversationKey
                ? pendingAttachments
                : (attachmentsByConversation[conversationKey] ?? [])
            let remainingAttachments = baseAttachments
                .filter { !sentIDs.contains($0.id) }
            if remainingAttachments.isEmpty {
                attachmentsByConversation.removeValue(forKey: conversationKey)
            } else {
                attachmentsByConversation[conversationKey] = remainingAttachments
            }
            if currentConversationKey == conversationKey {
                draft = BridgeClient.draftAfterSending(text, from: draft)
                pendingAttachments = remainingAttachments
            }
            for item in attachmentsToSend {
                Self.removeStagedFileIfNeeded(item.fileURL)
            }
            await client.updateDraft(agentID: ids.agentID, channelID: ids.channelID) {
                BridgeClient.draftAfterSending(text, from: $0)
            }
            await client.setPendingRetry(nil, agentID: ids.agentID, channelID: ids.channelID)

            let resolvedTurnID = receipt.turnID.flatMap { $0.isEmpty ? nil : $0 }
            let bubbleTurnID = resolvedTurnID ?? receipt.originID
            let displayAttachments = attachmentsToSend.map { item in
                BridgeMessageAttachment(
                    id: item.id,
                    filename: item.filename,
                    mimeType: item.mimeType,
                    sizeBytes: item.sizeBytes,
                    url: nil,
                    thumbnailBase64: item.thumbnailBase64
                )
            }
            let userMessage = BridgeMessage(
                id: "\(bubbleTurnID):user",
                turnID: bubbleTurnID,
                role: "user",
                text: text,
                createdAt: ISO8601DateFormatter().string(from: Date()),
                channelID: ids.channelID,
                model: nil,
                attachments: displayAttachments
            )
            let pending = PendingTurn(
                agentID: ids.agentID,
                channelID: ids.channelID,
                originID: receipt.originID,
                turnID: resolvedTurnID,
                userMessage: userMessage,
                priorAssistantIDs: priorAssistantIDs
            )
            guard !Task.isCancelled, grantVersion != nil, grantVersion == sendGrantVersion else {
                return
            }
            pendingTurns.append(pending)
            cachedSnapshot = await client.cachedSnapshot()
            if currentConversationKey == conversationKey {
                isNearBottom = true
                hasUnreadBelow = false
                messages = mergeMessages(messages, agentID: ids.agentID, channelID: ids.channelID)
                requestScroll(to: Self.bottomSentinelID, anchor: .bottom, animated: true)
                startReplyPolling(agentID: ids.agentID, channelID: ids.channelID, pending: pending)
            }
        }
    }

    private func startReplyPolling(agentID: String, channelID: String?, pending: PendingTurn) {
        pollTask?.cancel()
        waitingForReply = true
        let token = conversationSwitchToken
        pollTask = Task {
            defer {
                if !Task.isCancelled {
                    waitingForReply = false
                }
            }
            for attempt in 0..<30 {
                if attempt > 0 {
                    try? await Task.sleep(for: .seconds(2))
                    if Task.isCancelled { return }
                }
                do {
                    let page = try await client.fetchMessages(agentID: agentID, channelID: channelID)
                    guard selectedAgentID == agentID,
                          selectedChannelID == channelID,
                          conversationSwitchToken == token else {
                        cachedSnapshot = await client.cachedSnapshot()
                        return
                    }
                    offlineCache = false
                    nextBefore = page.nextBefore
                    if let reply = findNewAssistantReply(in: page.messages, pending: pending) {
                        let merged = mergeMessages(
                            page.messages,
                            preservingOlderFrom: messages,
                            agentID: agentID,
                            channelID: channelID
                        )
                        applyUpdatedMessages(merged, preserveReadingPosition: true)
                        notice = nil
                        cachedSnapshot = await client.cachedSnapshot()
                        if autoplay {
                            voice.play(reply.text)
                        }
                        return
                    }
                    let merged = mergeMessages(
                        page.messages,
                        preservingOlderFrom: messages,
                        agentID: agentID,
                        channelID: channelID
                    )
                    applyUpdatedMessages(merged, preserveReadingPosition: true)
                } catch BridgeError.unauthorized {
                    await clearLocalState(clearStore: true)
                    notice = "deviceDenied"
                    return
                } catch BridgeError.forbidden, BridgeError.notFound {
                    guard selectedAgentID == agentID,
                          selectedChannelID == channelID,
                          conversationSwitchToken == token else { return }
                    clearInaccessibleConversation(agentID: agentID, channelID: channelID)
                    notice = "bridgeSelectedAgentUnavailable"
                    cachedSnapshot = await client.cachedSnapshot()
                    return
                } catch where Self.isCancellation(error) {
                    return
                } catch {
                    if Self.isTransportOffline(error) {
                        offlineCache = true
                    }
                    notice = "bridgePostSendRefreshFailed"
                    return
                }
            }
            notice = "bridgeReplyPending"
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

private enum AttachmentFormatting {
    static func byteCount(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(max(0, bytes)), countStyle: .file)
    }

    static func symbolName(filename: String, mimeType: String?) -> String {
        let lowerMime = mimeType?.lowercased() ?? ""
        if lowerMime.hasPrefix("image/") { return "photo" }
        if lowerMime.contains("pdf") { return "doc.richtext" }
        if lowerMime.hasPrefix("audio/") { return "waveform" }
        if lowerMime.hasPrefix("video/") { return "film" }
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "doc.richtext"
        case "md", "txt", "json", "swift", "rs", "py", "ts", "js": return "doc.text"
        case "zip", "tar", "gz": return "doc.zipper"
        default: return "doc"
        }
    }
}

private struct MessageRow: View {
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
                            .frame(minHeight: 44)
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

private struct MessageAttachmentsView: View {
    let attachments: [BridgeMessageAttachment]
    let isUserBubble: Bool
    let onPreviewImage: (String, Data) -> Void

    var body: some View {
        let images = attachments.filter(\.isImage)
        let files = attachments.filter { !$0.isImage }

        VStack(alignment: isUserBubble ? .trailing : .leading, spacing: 6) {
            if !images.isEmpty {
                HStack(spacing: 8) {
                    ForEach(images) { item in
                        imageCard(item)
                    }
                }
            }

            ForEach(files) { item in
                HStack(spacing: 8) {
                    Image(systemName: AttachmentFormatting.symbolName(filename: item.filename, mimeType: item.mimeType))
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: item.filename)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let size = item.sizeBytes {
                            Text(verbatim: AttachmentFormatting.byteCount(size))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5)
                )
            }
        }
    }

    @ViewBuilder
    private func imageCard(_ item: BridgeMessageAttachment) -> some View {
        #if canImport(UIKit)
        if let data = item.thumbnailData, let uiImage = UIImage(data: data) {
            Button {
                onPreviewImage(item.filename, data)
            } label: {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 140, height: 140)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: item.filename))
        } else {
            fallbackImageChip(item)
        }
        #else
        fallbackImageChip(item)
        #endif
    }

    private func fallbackImageChip(_ item: BridgeMessageAttachment) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "photo")
                .foregroundStyle(.tint)
            Text(verbatim: item.filename)
                .font(.footnote)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct MarkdownMessageText: View {
    private enum Block: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case bullet(id: Int, text: String)
        case numbered(id: Int, marker: String, text: String)
        case code(id: Int, code: String)
        case paragraph(id: Int, text: String)

        var id: Int {
            switch self {
            case .heading(let id, _, _),
                 .bullet(let id, _),
                 .numbered(let id, _, _),
                 .code(let id, _),
                 .paragraph(let id, _):
                return id
            }
        }
    }

    let source: String
    var font = Font.body

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Self.parseBlocks(source)) { block in
                switch block {
                case .heading(_, let level, let text):
                    inlineMarkdown(text)
                        .font(level <= 1 ? .title3.weight(.semibold) : (level == 2 ? .headline : .subheadline.weight(.semibold)))
                        .padding(.top, 4)
                case .bullet(_, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: "•")
                            .font(font)
                            .foregroundStyle(.secondary)
                        inlineMarkdown(text)
                            .font(font)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .numbered(_, let marker, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: marker)
                            .font(font.monospacedDigit())
                            .foregroundStyle(.secondary)
                        inlineMarkdown(text)
                            .font(font)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .code(_, let code):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(verbatim: code)
                            .font(.callout.monospaced())
                            .foregroundStyle(.primary)
                            .padding(10)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                case .paragraph(_, let text):
                    inlineMarkdown(text)
                        .font(font)
                }
            }
        }
        .lineSpacing(CardFont.leading)
    }

    private func inlineMarkdown(_ text: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if var parsed = try? AttributedString(markdown: text, options: options) {
            for run in parsed.runs where run.inlinePresentationIntent == .stronglyEmphasized {
                parsed[run.range].inlinePresentationIntent = nil
                parsed[run.range].font = font.weight(.semibold)
            }
            return Text(parsed)
        }
        return Text(verbatim: text)
    }

    private static func parseBlocks(_ raw: String) -> [Block] {
        let lines = raw.components(separatedBy: .newlines)
        var blocks: [Block] = []
        var paragraphBuffer: [String] = []
        var codeBuffer: [String] = []
        var inCodeFence = false
        var nextID = 0

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            let joined = paragraphBuffer.joined(separator: "\n")
            blocks.append(.paragraph(id: nextID, text: joined))
            nextID += 1
            paragraphBuffer.removeAll()
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCodeFence {
                    blocks.append(.code(id: nextID, code: codeBuffer.joined(separator: "\n")))
                    nextID += 1
                    codeBuffer.removeAll()
                    inCodeFence = false
                } else {
                    flushParagraph()
                    inCodeFence = true
                }
                continue
            }
            if inCodeFence {
                codeBuffer.append(line)
                continue
            }
            if trimmed.isEmpty {
                flushParagraph()
                continue
            }
            if trimmed.hasPrefix("### ") {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: 3, text: String(trimmed.dropFirst(4))))
                nextID += 1
            } else if trimmed.hasPrefix("## ") {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: 2, text: String(trimmed.dropFirst(3))))
                nextID += 1
            } else if trimmed.hasPrefix("# ") {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: 1, text: String(trimmed.dropFirst(2))))
                nextID += 1
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushParagraph()
                blocks.append(.bullet(id: nextID, text: String(trimmed.dropFirst(2))))
                nextID += 1
            } else if let dotRange = trimmed.range(of: ". "),
                      dotRange.lowerBound > trimmed.startIndex,
                      trimmed[trimmed.startIndex..<dotRange.lowerBound].allSatisfy(\.isNumber) {
                flushParagraph()
                let marker = String(trimmed[trimmed.startIndex...dotRange.lowerBound])
                let rest = String(trimmed[dotRange.upperBound...])
                blocks.append(.numbered(id: nextID, marker: marker, text: rest))
                nextID += 1
            } else {
                paragraphBuffer.append(line)
            }
        }

        if inCodeFence, !codeBuffer.isEmpty {
            blocks.append(.code(id: nextID, code: codeBuffer.joined(separator: "\n")))
            nextID += 1
        }
        flushParagraph()
        return blocks
    }
}

private struct ImageAttachmentPreviewSheet: View {
    let filename: String
    let data: Data

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                #if canImport(UIKit)
                if let uiImage = UIImage(data: data) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFit()
                        .padding()
                }
                #endif
            }
            .navigationTitle(Text(verbatim: filename))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("chatPreviewClose") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    #if canImport(UIKit)
                    if let uiImage = UIImage(data: data) {
                        ShareLink(
                            item: Image(uiImage: uiImage),
                            preview: SharePreview(filename, image: Image(uiImage: uiImage))
                        ) {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                    #endif
                }
            }
        }
    }
}

#if DEBUG
private enum ChatDemoMode {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-chat-demo")
    }

    static var allowsSimulatedReply: Bool {
        isEnabled && ProcessInfo.processInfo.arguments.contains("-chat-demo-incoming-reply")
    }

    private struct CardTransport: AgentCardTransport {
        func send(_ press: AgentCardPress) async throws {
            try await Task.sleep(for: .milliseconds(600))
        }
    }

    @MainActor static func makeCards() -> [String: AgentCardSession] {
        let source = #"""
        {"version":"1.0","createSurface":{"surfaceId":"demo-card","catalogId":"https://openui.com/catalogs/channels","dataModel":{"next":["photo"]},"components":[
        {"id":"root","component":"Card","accentColor":2457056,"children":["title","status","more","pick","go"]},
        {"id":"title","component":"Header","text":"화면 다듬기 12개 중 9개 완료"},
        {"id":"status","component":"Fields","fields":[{"label":"끝남","value":"**9개**"},{"label":"남음","value":"**3개**"}]},
        {"id":"more","component":"Details","summary":"iPad 가로 화면은 사진 확인이 남았습니다","text":"세로 화면과 iPhone은 확인했습니다."},
        {"id":"pick","component":"ChoicePicker","label":"먼저 할 일","variant":"multipleSelection","submitOnSelect":false,"value":{"@path":"/next"},"options":[{"label":"iPad 사진 확인","value":"photo"},{"label":"큰 글자 확인","value":"type"},{"label":"어두운 화면 확인","value":"dark"}]},
        {"id":"go","component":"Button","variant":"primary","child":"label","action":{"event":{"name":"start"}}},
        {"id":"label","component":"Text","text":"고른 일부터 시작"}]}}
        """#
        guard let envelope = try? JSONDecoder().decode(CardValue.self, from: Data(source.utf8)),
              let surface = try? AgentCardSurface(envelope) else { return [:] }
        return ["demo-chat-13": AgentCardSession(surface, transport: CardTransport())]
    }

    static func makeSnapshot(now: Date = Date()) -> BridgeCacheSnapshot {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let koreanNames = [
            "알파 비서", "베타 비서", "감마 분석가", "델타 기획자", "엡실론 디자이너", "제타 개발자",
            "에타 검토자", "세타 테스터", "이오타 관리자", "카파 정리원", "람다 조사관", "뮤 번역가",
            "뉴 일정 비서", "크시 문서 담당", "오미크론 알림", "파이 빌드 봇", "로 네트워크", "시그마 보안",
            "타우 데이터", "입실론 미디어", "피 번역기", "카이 아카이브", "프시 모니터링", "오메가 보조"
        ]
        let samplePreviews = [
            "오늘 배포 전 체크리스트 다섯 항목을 모두 확인했습니다.",
            "어제 요청한 회의록 요약을 문서 폴더에 정리해 두었습니다.",
            "테스트 73건 모두 통과했고 경고는 0건입니다.",
            "내일 오전 9시 일정 알림을 예약해 두었습니다.",
            "네트워크 응답 지연은 24ms로 안정적입니다.",
            "첨부해 주신 사진 두 장에서 표 항목을 추출했습니다."
        ]

        var agents: [BridgeAgent] = []
        var latestByAgent: [String: BridgeMessage] = [:]
        var messagesByAgent: [String: [BridgeMessage]] = [:]
        var lastReadByConv: [String: String] = [:]

        for idx in 0..<24 {
            let num = String(format: "%02d", idx + 1)
            let id = idx == 0 ? "alpha" : idx == 1 ? "beta" : "alpha-\(num)"
            let channels: [BridgeAgentChannel] = idx < 4
                ? [
                    BridgeAgentChannel(id: "ch-\(num)-cc", name: "claude", provider: "claude"),
                    BridgeAgentChannel(id: "ch-\(num)-ag", name: "antigravity", provider: "antigravity")
                ]
                : [
                    BridgeAgentChannel(id: "ch-\(num)-cc", name: "claude", provider: "claude")
                ]
            let agent = BridgeAgent(
                id: id,
                name: "Alpha \(num)",
                nameKo: koreanNames[idx],
                channels: channels
            )
            agents.append(agent)

            let minutesAgo = Double((idx + 1) * 17)
            let ts = iso.string(from: now.addingTimeInterval(-minutesAgo * 60))
            let preview = BridgeMessage(
                id: "demo-latest-\(num)",
                turnID: "demo-turn-\(num)",
                role: "assistant",
                text: samplePreviews[idx % samplePreviews.count],
                createdAt: ts,
                channelID: channels.first?.id,
                model: nil
            )
            latestByAgent[id] = preview
            let convKey = BridgeClient.conversationKey(agentID: id, channelID: channels.first?.id)
            if idx == 0 {
                var thread: [BridgeMessage] = []
                let yesterdayBase = now.addingTimeInterval(-26 * 3600)
                let todayBase = now.addingTimeInterval(-3 * 3600)
                let pairs: [(Date, String, String)] = [
                    (yesterdayBase, "user", "어제 밤 빌드 로그에 남은 경고 두 건을 정리해 줄래?"),
                    (yesterdayBase.addingTimeInterval(180), "assistant", "두 건 모두 Swift 6 동시성 경고였습니다. Actor 격리를 맞춰 0건으로 정리했습니다."),
                    (yesterdayBase.addingTimeInterval(420), "user", "테스트 결과도 함께 남겨 줘."),
                    (yesterdayBase.addingTimeInterval(600), "assistant", "오프라인 테스트 88건과 비밀값 검사까지 통과했습니다."),
                    (todayBase, "user", "오늘 오전 화면 다듬기 항목 어디까지 진행됐어?"),
                    (todayBase.addingTimeInterval(240), "assistant", "머리 부분 배경 가림, 말풍선 시각, 날짜 구분선, 24명 에이전트 목록을 반영했습니다."),
                    (todayBase.addingTimeInterval(480), "user", "위로 스크롤했을 때 파란 말풍선이 제목 뒤로 비치지 않는지도 봐 줘."),
                    (todayBase.addingTimeInterval(720), "assistant", "상단 바 배경을 불투명하게 맞춰 스크롤해도 제목 영역이 깔끔하게 유지됩니다."),
                    (todayBase.addingTimeInterval(1020), "user", "Mac 연결 화면 경고 문구도 버튼 위로 올렸지?"),
                    (todayBase.addingTimeInterval(1260), "assistant", "네, 연결 버튼 바로 위에 배치했고 큰 글자에서도 줄바꿈으로 잘리지 않습니다."),
                    (todayBase.addingTimeInterval(1560), "user", "고른 에이전트 줄에 파란 점과 체크가 같이 뜨던 것도 고쳤어?"),
                    (todayBase.addingTimeInterval(1800), "assistant", "고른 줄에는 체크만 표시하고, 안 읽은 다른 에이전트에만 파란 점을 남겼습니다."),
                    (todayBase.addingTimeInterval(2100), "user", "남은 일을 정리해서 보여 줘."),
                    (todayBase.addingTimeInterval(2220), "assistant", "먼저 할 일을 골라 주시면 이어서 진행하겠습니다.")
                ]
                for (i, item) in pairs.enumerated() {
                    thread.append(
                        BridgeMessage(
                            id: "demo-chat-\(i)",
                            turnID: "demo-chat-turn-\(i / 2)",
                            role: item.1,
                            text: item.2,
                            createdAt: iso.string(from: item.0),
                            channelID: channels.first?.id,
                            model: nil
                        )
                    )
                }
                messagesByAgent[convKey] = thread
                if let last = thread.last {
                    latestByAgent[id] = last
                }
                lastReadByConv[convKey] = "demo-chat-0"
            } else {
                messagesByAgent[convKey] = [preview]
                if idx % 3 != 1 {
                    lastReadByConv[convKey] = preview.id
                }
            }
        }

        return BridgeCacheSnapshot(
            bridgeURL: "https://demo-mac.example:8446",
            grantVersion: "demo-grant-v1",
            agents: agents,
            selectedAgentID: "alpha",
            selectedChannelID: "ch-01-cc",
            messagesByAgent: messagesByAgent,
            lastReadMessageIDByConversation: lastReadByConv,
            latestMessageByAgent: latestByAgent,
            updatedAt: now
        )
    }
}
#endif

private struct CrateDeviceControls: View {
    let session: CrateDeviceSession
    @State private var name = UIDevice.current.name

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("crateTitle").font(.headline)
            switch session.state {
            case .unpaired:
                TextField("crateDeviceName", text: $name)
                    .textFieldStyle(.roundedBorder)
                Button("beginPairing") { session.begin(name: name) }
                    .buttonStyle(.borderedProminent)
                    .disabled(name.isEmpty || session.setupBlocked)
            case .pending(let pairing, _):
                Text(verbatim: pairing.display_code)
                    .font(.largeTitle.bold().monospacedDigit())
                    .textSelection(.enabled)
                Text("crateApproval")
            case .paired(let device):
                Text(verbatim: device.name)
                Button("bridgeDisconnect", role: .destructive) { session.revoke() }
                    .accessibilityIdentifier("bridgeDisconnect")
            case .checking, .requesting, .revoking, .resetting:
                if !session.needsRetry { ProgressView() }
            }
            if session.canCancelPairing {
                Button("cancelPairing", role: .destructive) { session.cancelPairing() }
                    .accessibilityIdentifier("crateCancelPairing")
            }
            if let notice = session.notice {
                Text(LocalizedStringKey(notice)).font(.footnote)
                if session.needsRetry {
                    Button("retry") { session.retry() }
                }
            }
        }
        .buttonStyle(.borderless)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
