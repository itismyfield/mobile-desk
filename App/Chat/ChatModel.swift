import SwiftUI

@MainActor
@Observable
final class ChatModel {
    enum Event {
        case closeSearch
        case stopVoice
        case endEditing
        case sent
        case sendFailed
        case replyArrived(String)
        case refreshUpdates
        case disconnected
    }

    let conversations: Conversations
    let navigationRouter: ChatNavigationRouter
    let scroll = ChatScroll()
    @ObservationIgnored var onEvent: (Event) -> Void = { _ in }

    var bridgeAddress = ""
    var selectedAgentID: String?
    var selectedChannelID: String?
    private(set) var conversation: Conversation
    var pairing: BridgePairing?
    var pairingError = false
    var working = false
    @ObservationIgnored private(set) var isOpen = false
    @ObservationIgnored var initialLoaded = false
    @ObservationIgnored var cardsFollowed: String?
    @ObservationIgnored var attachmentTargetConversation: Conversation?
    @ObservationIgnored var work: Task<Void, Never>?
    @ObservationIgnored private var olderWork: Task<Void, Never>?
    #if DEBUG
    @ObservationIgnored private var demoFailsSendOffline = false
    #endif

    init(conversations: Conversations, navigationRouter: ChatNavigationRouter) {
        self.conversations = conversations
        self.navigationRouter = navigationRouter
        conversation = conversations.blank()
    }

    isolated deinit {
        conversation.pauseIfUnseen()
    }

    var client: BridgeClient { conversations.client }
    var isDemo: Bool { conversations.isDemo }
    var inbox: CardInbox { conversations.inbox }
    var cachedSnapshot: BridgeCacheSnapshot { conversations.cachedSnapshot }
    var grantVersion: String? { conversations.grantVersion }
    var agents: [BridgeAgent] { conversations.agents }
    var offlineCache: Bool { conversations.offlineCache }

    var messages: [BridgeMessage] { conversation.messages }
    var nextBefore: String? { conversation.nextBefore }
    var loadingOlder: Bool { conversation.loadingOlder }
    var waitingForReply: Bool { conversation.waitingForReply }
    var stoppingReply: Bool { conversation.stoppingReply }
    var startingNewConversation: Bool { conversation.startingNewConversation }
    var changingModel: Bool { conversation.changingModel }
    var isSendingCurrentConversation: Bool { conversation.sending }
    var isSelectedAgentWorking: Bool { conversation.isWorking }
    var currentConversationModel: String? { conversation.currentModel }
    var chosenConversationModel: ModelChoice? { conversation.modelChoice }
    var availableConversationModels: [String] { conversation.availableModels }
    var busy: Bool { working || conversation.loading }

    var draft: String {
        get { conversation.draft }
        set { conversation.draft = newValue }
    }

    var pendingAttachments: [BridgeAttachmentPayload] {
        get { conversation.attachments }
        set { conversation.attachments = newValue }
    }

    var conversationSettings: BridgeConversationSettings? {
        get { conversation.settings }
        set { conversation.settings = newValue }
    }

    var notice: LocalizedStringKey? {
        get { conversations.notice ?? conversation.notice }
        set { conversation.notice = newValue }
    }

    var selectionState: BridgeSelectionState {
        BridgeClient.resolvedSelection(
            currentAgentID: selectedAgentID,
            currentChannelID: selectedChannelID,
            available: agents
        )
    }

    var selectedAgent: BridgeAgent? {
        guard case .ready(let agentID, _) = selectionState else { return nil }
        return agents.first { $0.id == agentID }
    }

    var selectedChannel: BridgeAgentChannel? {
        guard case .ready(_, let channelID) = selectionState,
              let agent = selectedAgent else { return nil }
        return agent.channel(for: channelID)
    }

    var currentConversationTarget: Conversation? {
        guard !conversation.isBlank, case .ready = selectionState else { return nil }
        return conversation
    }

    var activeConversationIDs: (agentID: String, channelID: String?)? {
        currentConversationTarget.map { ($0.agentID, $0.channelID) }
    }

    var currentConversationKey: String? {
        currentConversationTarget?.key
    }

    var connected: Bool {
        grantVersion != nil && !agents.isEmpty
    }

    var hasMissingSelection: Bool {
        switch selectionState {
        case .missingAgent, .missingChannel:
            return true
        case .none, .ready:
            return false
        }
    }

    var hasDraftOrAttachments: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingAttachments.isEmpty
    }

    var canAttach: Bool {
        connected && !isSendingCurrentConversation && !hasMissingSelection
    }

    var activeTurnAgentID: String? {
        isSelectedAgentWorking ? selectedAgentID : nil
    }

    func load() async {
        conversations.add(self)
        await closeIfAccessLost()
        guard !Task.isCancelled else { return }
        let snapshot = cachedSnapshot
        if let savedURL = snapshot.bridgeURL {
            bridgeAddress = savedURL
        }

        let usesSavedSelection = selectedAgentID == nil
        select(
            agentID: usesSavedSelection ? snapshot.selectedAgentID : selectedAgentID,
            channelID: usesSavedSelection ? snapshot.selectedChannelID : selectedChannelID
        )
        if conversation.isBlank {
            onEvent(.closeSearch)
        } else {
            restoreReadingPosition()
        }
        isOpen = true
        initialLoaded = true

        if navigationRouter.pendingTarget != nil {
            onEvent(.refreshUpdates)
            await consumePendingNavigationIfNeeded()
            return
        }

        if connected {
            refreshAll(force: false)
        } else {
            onEvent(.refreshUpdates)
        }
    }

    func select(agentID: String?, channelID: String?) {
        switch BridgeClient.resolvedSelection(currentAgentID: agentID, currentChannelID: channelID, available: agents) {
        case .ready(let readyAgentID, let readyChannelID):
            selectedAgentID = readyAgentID
            selectedChannelID = readyChannelID
            conversation = conversations.open(agentID: readyAgentID, channelID: readyChannelID)
        case .missingAgent, .missingChannel, .none:
            if selectedAgentID != nil || agentID != nil { conversation = conversations.blank() }
            selectedAgentID = agentID
            selectedChannelID = channelID
        }
    }

    private func restoreReadingPosition() {
        if let saved = cachedSnapshot.scrollAnchorByConversation[conversation.key],
           messages.contains(where: { $0.id == saved }) {
            scroll.isNearBottom = false
            scroll.request(to: saved, anchor: .center, animated: false)
        } else {
            scroll.isNearBottom = true
            scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: false)
        }
    }

    func consumePendingNavigationIfNeeded() async {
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

    func switchConversation(toAgentID nextAgentID: String, channelID nextChannelID: String?) async {
        if conversation.isBlank || selectedAgentID != nextAgentID || selectedChannelID != nextChannelID {
            let previous = conversation
            let previousAnchor = scroll.isNearBottom ? nil : scroll.visibleAnchorMessageID
            cancelWork()
            onEvent(.closeSearch)
            scroll.resetGeometry()
            scroll.hasUnreadBelow = false
            select(agentID: nextAgentID, channelID: nextChannelID)
            notice = nil
            previous.pauseIfUnseen()
            if !previous.isShown { previous.settings = nil }
            let next = conversation
            if !next.isBlank { restoreReadingPosition() }
            onEvent(.stopVoice)

            if !isDemo {
                if !previous.isBlank {
                    await previous.saveDraft()
                    await client.setScrollAnchor(previousAnchor, agentID: previous.agentID, channelID: previous.channelID)
                }
                guard conversation === next else { return }
                await client.setSelectedConversation(agentID: selectedAgentID, channelID: selectedChannelID)
            }
            guard conversation === next else { return }
        }

        guard !isDemo, let current = currentConversationTarget else { return }
        current.waitForReply()
        await current.refresh(for: self)
    }

    func refreshAll(force: Bool = true) {
        guard !isDemo else { return }
        work?.cancel()
        olderWork?.cancel()
        working = true
        notice = nil
        onEvent(.refreshUpdates)
        let grant = grantVersion
        work = Task {
            defer { working = false }
            do {
                _ = try await client.loadSharedAgents(force: force)
                guard !Task.isCancelled else { return }
                conversations.dropInaccessible()
                try await openSelection()
                guard !Task.isCancelled else { return }
                conversations.offlineCache = false
                if force { onEvent(hasMissingSelection ? .sendFailed : .sent) }
            } catch BridgeError.unauthorized {
                if force { onEvent(.sendFailed) }
                await conversations.deny(since: grant)
            } catch BridgeError.forbidden, BridgeError.notFound {
                guard !Task.isCancelled else { return }
                if force { onEvent(.sendFailed) }
                conversation.lose()
                conversations.offlineCache = false
            } catch where Conversation.isCancellation(error) {
            } catch {
                if force { onEvent(.sendFailed) }
                conversations.offlineCache = Conversation.isTransportOffline(error)
                if !offlineCache {
                    notice = Conversation.noticeForHTTPError(error)
                }
                if !Task.isCancelled { currentConversationTarget?.waitForReply() }
            }
        }
    }

    private func openSelection() async throws {
        let previous = conversation
        guard case .ready(let agentID, let channelID) = selectionState else {
            showNothing()
            return
        }
        if previous.isBlank || previous.key != BridgeClient.conversationKey(agentID: agentID, channelID: channelID) {
            select(agentID: agentID, channelID: channelID)
            onEvent(.closeSearch)
            previous.pauseIfUnseen()
            if !previous.isBlank { await previous.saveDraft() }
        }
        let current = conversation
        try await current.loadNewest(for: self)
        guard !Task.isCancelled else { return }
        if current.pendingTurns.isEmpty {
            scroll.resetGeometry()
        }
        current.waitForReply()
    }

    func loadOlderMessages() {
        olderWork = currentConversationTarget?.loadOlder(for: self) ?? olderWork
    }

    func messagesChanged(hasNewReply: Bool, wasEmpty: Bool, keepsPosition: Bool) {
        if hasNewReply {
            if scroll.isNearBottom || !keepsPosition {
                scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: !wasEmpty)
            } else {
                scroll.hasUnreadBelow = true
            }
        } else if scroll.isNearBottom {
            if wasEmpty && !messages.isEmpty {
                scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: false)
            }
            if scroll.contentMaxY != nil {
                markLatestAssistantReadIfNeeded()
            }
        }
    }

    func messageSent(fromHere: Bool) {
        if fromHere {
            scroll.isNearBottom = true
            scroll.hasUnreadBelow = false
        }
        if scroll.isNearBottom {
            scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: true)
        }
    }

    func olderMessagesAdded(above first: String?) {
        if let first {
            scroll.request(to: first, anchor: .top, animated: false)
        } else if scroll.isNearBottom {
            scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: false)
        } else if let reading = scroll.visibleAnchorMessageID {
            scroll.request(to: reading, anchor: .center, animated: false)
        }
    }

    func conversationEmptied() {
        scroll.stopSettling()
        onEvent(.closeSearch)
    }

    func showNothing() {
        olderWork?.cancel()
        conversation = conversations.blank()
        conversationEmptied()
    }

    func cancelWork() {
        work?.cancel()
        olderWork?.cancel()
        scroll.stopSettling()
    }

    func reset() {
        selectedAgentID = nil
        selectedChannelID = nil
        showNothing()
        cardsFollowed = nil
        attachmentTargetConversation = nil
        scroll.resetGeometry()
        scroll.hasUnreadBelow = false
        scroll.isNearBottom = true
    }

    func clearLocalState(clearStore: Bool) async {
        await conversations.clear(clearStore: clearStore)
    }

    func closeIfAccessLost() async {
        guard initialLoaded, !isDemo else { return }
        if !connected {
            guard !conversations.isEmpty else { return }
            await conversations.clear(clearStore: false)
        } else if hasMissingSelection {
            conversations.dropInaccessible()
        } else if isOpen, selectedAgentID != nil, conversation.isBlank {
            refreshAll(force: false)
        }
    }

    func flushCurrentConversationState() {
        guard !isDemo, let current = currentConversationTarget else { return }
        let anchor = scroll.isNearBottom ? nil : scroll.visibleAnchorMessageID
        Task {
            await current.saveDraft()
            await client.setScrollAnchor(anchor, agentID: current.agentID, channelID: current.channelID)
        }
    }

    func markLatestAssistantReadIfNeeded() {
        currentConversationTarget?.markLatestReplyRead()
    }

    func scheduleDraftPersist() {
        guard !isDemo else { return }
        currentConversationTarget?.saveDraftSoon()
    }

    func sendDraft() {
        #if DEBUG
        if isDemo {
            guard demoFailsSendOffline, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            onEvent(.endEditing)
            onEvent(.stopVoice)
            conversations.offlineCache = true
            conversation.notice = "bridgeSendFailed"
            onEvent(.sendFailed)
            return
        }
        #else
        guard !isDemo else { return }
        #endif
        currentConversationTarget?.send(from: self)
    }

    @discardableResult
    func stopActiveReply() async -> Bool {
        await currentConversationTarget?.stopReply(from: self) ?? false
    }

    @discardableResult
    func startNewConversation() async -> Bool {
        await currentConversationTarget?.startOver(from: self) ?? false
    }

    @discardableResult
    func changeConversationModel(to selector: String) async -> Bool {
        await currentConversationTarget?.changeModel(to: selector, from: self) ?? false
    }

    func refreshConversationSettings(agentID: String, channelID: String?) {
        conversations.existing(agentID: agentID, channelID: channelID)?.refreshSettings()
    }

    func removePendingAttachment(id: String) {
        conversation.removeAttachment(id: id)
    }

    func takeAttachmentTarget() -> Conversation? {
        defer { attachmentTargetConversation = nil }
        return attachmentTargetConversation ?? currentConversationTarget
    }

    func addAttachment(_ payload: BridgeAttachmentPayload, to target: Conversation) {
        target.add(payload)
    }

    func finishAttaching(to target: Conversation, added: Bool, failed: Bool) async {
        if failed {
            target.notice = "chatAttachmentReadFailed"
            onEvent(.sendFailed)
        } else if added {
            onEvent(.sent)
        }
        if added { await target.dropRetryIfChanged() }
    }

    func stop() {
        flushCurrentConversationState()
        isOpen = false
        work?.cancel()
        olderWork?.cancel()
        conversation.pauseIfUnseen()
    }

    #if DEBUG
    func showDemo(
        _ snapshot: BridgeCacheSnapshot,
        card: AgentCard?,
        showsWorkingStatus: Bool = false,
        failsSendOffline: Bool = false
    ) {
        demoFailsSendOffline = failsSendOffline
        conversations.demoSnapshot = snapshot
        conversations.add(self)
        bridgeAddress = snapshot.bridgeURL ?? ""
        if let agentID = snapshot.selectedAgentID {
            select(agentID: agentID, channelID: snapshot.selectedChannelID)
            if let card { inbox.showSample(card) }
            conversation.settings = BridgeConversationSettings(
                agentID: agentID,
                channelID: snapshot.selectedChannelID,
                provider: "claude",
                model: "opus",
                availableModels: ["default", "opus", "sonnet", "haiku"],
                activeTurn: showsWorkingStatus
            )
            if showsWorkingStatus {
                conversation.waitingForReply = true
            }
        }
        scroll.isNearBottom = true
        scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: false)
        isOpen = true
        initialLoaded = true
    }

    func deliverSimulatedDemoReply() {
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
        conversation.apply(messages + [reply])
    }
    #endif
}
