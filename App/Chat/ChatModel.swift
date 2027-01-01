import SwiftUI

@MainActor
@Observable
final class ChatModel {
    struct ConversationTarget: Equatable {
        let agentID: String
        let channelID: String?

        var key: String {
            BridgeClient.conversationKey(agentID: agentID, channelID: channelID)
        }
    }

    struct PendingTurn: Equatable {
        let agentID: String
        let channelID: String?
        let originID: String
        let turnID: String?
        let userMessage: BridgeMessage
        let priorAssistantIDs: Set<String>
    }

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

    let client: BridgeClient
    let navigationRouter: ChatNavigationRouter
    let isDemo: Bool
    let inbox: CardInbox
    let scroll = ChatScroll()
    @ObservationIgnored var onEvent: (Event) -> Void = { _ in }
    @ObservationIgnored let replyPollInterval: Duration

    var bridgeAddress = ""
    var selectedAgentID: String?
    var selectedChannelID: String?
    var messages: [BridgeMessage] = []
    var nextBefore: String?
    var loadingOlder = false
    var pairing: BridgePairing?
    var draft = ""
    var pendingAttachments: [BridgeAttachmentPayload] = []
    var pendingTurns: [PendingTurn] = []
    var inFlightSendsByConversation: Set<String> = []
    var busy = false
    var waitingForReply = false
    var stoppingReply = false
    var startingNewConversation = false
    var changingModel = false
    var conversationSettings: BridgeConversationSettings?
    var offlineCache = false
    var notice: LocalizedStringKey?
    var demoSnapshot: BridgeCacheSnapshot?
    @ObservationIgnored var initialLoaded = false
    @ObservationIgnored var cardsFollowed: String?
    @ObservationIgnored var attachmentsByConversation: [String: [BridgeAttachmentPayload]] = [:]
    @ObservationIgnored var attachmentTargetConversation: ConversationTarget?
    @ObservationIgnored var conversationSwitchToken = 0
    @ObservationIgnored var conversationControlTokens: [String: Int] = [:]
    @ObservationIgnored var modelSettingsRevision = 0
    var modelChoices: [String: ModelChoice] = [:]
    @ObservationIgnored var activeStopRequestID: UUID?
    @ObservationIgnored var activeNewConversationRequestID: UUID?
    @ObservationIgnored var activeModelChangeRequestID: UUID?
    @ObservationIgnored var sendTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var work: Task<Void, Never>?
    @ObservationIgnored var pollTask: Task<Void, Never>?
    @ObservationIgnored var olderWork: Task<Void, Never>?
    @ObservationIgnored var draftSaveTask: Task<Void, Never>?
    @ObservationIgnored var settingsWork: Task<Void, Never>?

    init(
        client: BridgeClient,
        navigationRouter: ChatNavigationRouter,
        isDemo: Bool = false,
        inbox: CardInbox = CardInbox(),
        replyPollInterval: Duration = .seconds(2)
    ) {
        self.client = client
        self.navigationRouter = navigationRouter
        self.isDemo = isDemo
        self.inbox = inbox
        self.replyPollInterval = replyPollInterval
    }

    var cachedSnapshot: BridgeCacheSnapshot { demoSnapshot ?? client.store.state.snapshot }

    private var access: BridgeAccess { demoSnapshot.map(BridgeAccess.init) ?? client.store.state.access }
    var grantVersion: String? { access.grantVersion }
    var agents: [BridgeAgent] { access.agents }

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

    var activeConversationIDs: (agentID: String, channelID: String?)? {
        guard case .ready(let agentID, let channelID) = selectionState else { return nil }
        return (agentID, channelID)
    }

    var currentConversationTarget: ConversationTarget? {
        guard let ids = activeConversationIDs else { return nil }
        return ConversationTarget(agentID: ids.agentID, channelID: ids.channelID)
    }

    var currentConversationKey: String? {
        currentConversationTarget?.key
    }

    var connected: Bool {
        grantVersion != nil && !agents.isEmpty
    }

    var isSendingCurrentConversation: Bool {
        guard let key = currentConversationKey else { return false }
        return inFlightSendsByConversation.contains(key)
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
        if waitingForReply, let pendingAgent = pendingTurns.last?.agentID {
            return pendingAgent
        }
        if serverTurnActive {
            return selectedAgentID
        }
        return nil
    }

    var serverTurnActive: Bool {
        guard let settings = conversationSettings,
              settings.activeTurn,
              settings.agentID == selectedAgentID else {
            return false
        }
        if let selectedChannelID, let settingsChannel = settings.channelID {
            return selectedChannelID == settingsChannel
        }
        return true
    }

    var isSelectedAgentWorking: Bool {
        if serverTurnActive { return true }
        guard waitingForReply, let selectedAgentID else { return false }
        return pendingTurns.contains { $0.agentID == selectedAgentID }
    }

    var currentConversationModel: String? {
        if let settings = conversationSettings,
           settings.agentID == selectedAgentID,
           (selectedChannelID == nil || settings.channelID == nil || settings.channelID == selectedChannelID) {
            return settings.model
        }
        return messages.last(where: { $0.role == "assistant" && !($0.model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) })?.model
    }

    var chosenConversationModel: ModelChoice? {
        guard let ids = activeConversationIDs else { return nil }
        return modelChoices[BridgeClient.conversationKey(agentID: ids.agentID, channelID: ids.channelID)]
    }

    var availableConversationModels: [String] {
        if let settings = conversationSettings,
           settings.agentID == selectedAgentID,
           !settings.availableModels.isEmpty {
            return settings.availableModels
        }
        guard let current = currentConversationModel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !current.isEmpty,
              current.caseInsensitiveCompare("default") != .orderedSame else {
            return ["default"]
        }
        return ["default", current]
    }

    func load() async {
        let snapshot = cachedSnapshot
        if let savedURL = snapshot.bridgeURL {
            bridgeAddress = savedURL
        }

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
                scroll.isNearBottom = false
                scroll.request(to: savedAnchor, anchor: .center, animated: false)
            } else {
                scroll.isNearBottom = true
                scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: false)
            }
        case .missingAgent(let agentID):
            selectedAgentID = agentID
            selectedChannelID = snapshot.selectedChannelID
            messages = []
            draft = ""
            nextBefore = nil
            onEvent(.closeSearch)
        case .missingChannel(let agentID, let channelID):
            selectedAgentID = agentID
            selectedChannelID = channelID
            messages = []
            draft = ""
            nextBefore = nil
            onEvent(.closeSearch)
        case .none:
            selectedAgentID = nil
            selectedChannelID = nil
            messages = []
            draft = ""
            nextBefore = nil
            onEvent(.closeSearch)
        }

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
        let sameConversation = selectedAgentID == nextAgentID && selectedChannelID == nextChannelID
        let switchToken: Int
        if !sameConversation {
            conversationSwitchToken += 1
            switchToken = conversationSwitchToken
            let prev = activeConversationIDs
            let prevDraft = draft
            let prevAnchor = scroll.isNearBottom ? nil : scroll.visibleAnchorMessageID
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
            settingsWork?.cancel()
            settingsWork = nil
            scroll.stopSettling()
            onEvent(.closeSearch)
            scroll.resetGeometry()
            waitingForReply = false
            stoppingReply = false
            startingNewConversation = false
            changingModel = false
            activeStopRequestID = nil
            activeNewConversationRequestID = nil
            activeModelChangeRequestID = nil
            conversationSettings = nil
            loadingOlder = false
            nextBefore = nil
            scroll.hasUnreadBelow = false
            notice = nil
            messages = []
            draft = ""
            pendingAttachments = []
            selectedAgentID = nextAgentID
            selectedChannelID = nextChannelID
            onEvent(.stopVoice)

            if !isDemo {
                if let prev {
                    await client.setDraft(prevDraft, agentID: prev.agentID, channelID: prev.channelID)
                    await client.setScrollAnchor(prevAnchor, agentID: prev.agentID, channelID: prev.channelID)
                }
                guard conversationSwitchToken == switchToken else { return }
                await client.setSelectedConversation(agentID: nextAgentID, channelID: nextChannelID)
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
                scroll.isNearBottom = false
                scroll.request(to: savedAnchor, anchor: .center, animated: false)
            } else {
                scroll.isNearBottom = true
                scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: false)
            }
            if !isDemo,
               let activePending = pendingTurns.last(where: { $0.agentID == nextAgentID && $0.channelID == nextChannelID }) {
                startReplyPolling(agentID: nextAgentID, channelID: nextChannelID, pending: activePending)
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

    func refreshAll(force: Bool = true) {
        guard !isDemo else { return }
        work?.cancel()
        olderWork?.cancel()
        busy = true
        notice = nil
        let token = conversationSwitchToken
        let previousKey = currentConversationKey
        onEvent(.refreshUpdates)
        work = Task {
            defer { busy = false }
            do {
                let freshAgents = try await client.loadSharedAgents(force: force)
                guard conversationSwitchToken == token else { return }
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
                        let snap = cachedSnapshot
                        guard conversationSwitchToken == token else { return }
                        selectedAgentID = agentID
                        selectedChannelID = channelID
                        messages = []
                        nextBefore = nil
                        draft = snap.draftsByConversation[nextKey] ?? ""
                        pendingAttachments = attachmentsByConversation[nextKey] ?? []
                        onEvent(.closeSearch)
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
                        scroll.resetGeometry()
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
            } catch BridgeError.unauthorized {
                await clearLocalState(clearStore: true)
                notice = "deviceDenied"
            } catch BridgeError.forbidden, BridgeError.notFound {
                guard conversationSwitchToken == token else { return }
                clearInaccessibleConversation(agentID: selectedAgentID, channelID: selectedChannelID)
                offlineCache = false
                notice = "bridgeSelectedAgentUnavailable"
            } catch where Self.isCancellation(error) {
            } catch {
                if Self.isTransportOffline(error) {
                    offlineCache = true
                } else {
                    offlineCache = false
                    notice = Self.noticeForHTTPError(error)
                }
            }
        }
    }

    func fetchRemoteMessages(
        agentID: String,
        channelID: String?,
        preserveReadingPosition: Bool,
        expectedToken: Int? = nil
    ) async {
        let token = expectedToken ?? conversationSwitchToken
        let startGrant = grantVersion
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
        } catch BridgeError.unauthorized {
            guard grantVersion == startGrant else { return }
            await clearLocalState(clearStore: true)
            notice = "deviceDenied"
        } catch BridgeError.forbidden, BridgeError.notFound {
            guard selectedAgentID == agentID,
                  selectedChannelID == channelID,
                  conversationSwitchToken == token else { return }
            clearInaccessibleConversation(agentID: agentID, channelID: channelID)
            offlineCache = false
            notice = "bridgeSelectedAgentUnavailable"
        } catch where Self.isCancellation(error) {
        } catch {
            if Self.isTransportOffline(error) {
                offlineCache = true
            } else {
                offlineCache = false
                notice = Self.noticeForHTTPError(error)
            }
        }
    }

    func loadOlderMessages(restorePosition: @escaping (String) -> Void) {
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
                        restorePosition(anchorID)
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

    func clearInaccessibleConversation(agentID: String?, channelID: String?) {
        conversationSwitchToken += 1
        pollTask?.cancel()
        pollTask = nil
        olderWork?.cancel()
        olderWork = nil
        scroll.stopSettling()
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
        onEvent(.closeSearch)
    }

    func clearLocalState(clearStore: Bool) async {
        onEvent(.disconnected)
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
        scroll.stopSettling()
        onEvent(.closeSearch)
        if clearStore {
            await client.clearLocalSession()
        }
        selectedAgentID = nil
        selectedChannelID = nil
        messages = []
        draft = ""
        inbox.clear()
        cardsFollowed = nil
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
        scroll.resetGeometry()
        waitingForReply = false
        stoppingReply = false
        startingNewConversation = false
        changingModel = false
        activeStopRequestID = nil
        activeNewConversationRequestID = nil
        activeModelChangeRequestID = nil
        modelChoices = [:]
        conversationSettings = nil
        settingsWork?.cancel()
        settingsWork = nil
        offlineCache = false
        scroll.hasUnreadBelow = false
        scroll.isNearBottom = true
    }

    func closeIfAccessLost() async {
        guard initialLoaded, !isDemo else { return }
        if !connected {
            guard selectedAgentID != nil else { return }
            await clearLocalState(clearStore: false)
        } else if hasMissingSelection {
            clearInaccessibleConversation(agentID: selectedAgentID, channelID: selectedChannelID)
        }
    }

    func flushCurrentConversationState() {
        guard !isDemo, let ids = activeConversationIDs else { return }
        let currentDraft = draft
        let currentAnchor = scroll.isNearBottom ? nil : scroll.visibleAnchorMessageID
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

    func markLatestAssistantReadIfNeeded() {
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
        }
    }

    func findNewAssistantReply(in fetched: [BridgeMessage], pending: PendingTurn) -> BridgeMessage? {
        if let turnID = pending.turnID, !turnID.isEmpty {
            return fetched.last(where: { $0.role == "assistant" && $0.turnID == turnID })
        }
        return fetched.last(where: { $0.role == "assistant" && !pending.priorAssistantIDs.contains($0.id) })
    }

    func mergeMessages(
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

    func applyUpdatedMessages(
        _ updated: [BridgeMessage],
        preserveReadingPosition: Bool
    ) {
        let wasEmpty = messages.isEmpty
        let oldLastAssistantID = messages.last(where: { $0.role == "assistant" })?.id
        let newLastAssistantID = updated.last(where: { $0.role == "assistant" })?.id
        let arrivedNewReply = newLastAssistantID != nil && newLastAssistantID != oldLastAssistantID

        messages = updated

        if arrivedNewReply {
            if let existing = conversationSettings,
               existing.activeTurn,
               existing.agentID == selectedAgentID {
                conversationSettings = existing.withoutActiveTurn
            }
            if scroll.isNearBottom || !preserveReadingPosition {
                scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: !wasEmpty)
            } else {
                scroll.hasUnreadBelow = true
            }
        } else if scroll.isNearBottom {
            if wasEmpty && !updated.isEmpty {
                scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: false)
            }
            if scroll.contentMaxY != nil {
                markLatestAssistantReadIfNeeded()
            }
        }
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    static func isTransportOffline(_ error: Error) -> Bool {
        if let bridgeError = error as? BridgeError {
            return bridgeError.isTransportOffline
        }
        if let urlError = error as? URLError, urlError.code != .cancelled {
            return true
        }
        return false
    }

    static func noticeForHTTPError(_ error: Error) -> LocalizedStringKey {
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

    func stop() {
        flushCurrentConversationState()
        work?.cancel()
        pollTask?.cancel()
        olderWork?.cancel()
        draftSaveTask?.cancel()
        settingsWork?.cancel()
    }

    #if DEBUG
    func showDemo(
        _ snapshot: BridgeCacheSnapshot,
        card: AgentCard?,
        showsWorkingStatus: Bool = false
    ) {
        demoSnapshot = snapshot
        bridgeAddress = snapshot.bridgeURL ?? ""
        selectedAgentID = snapshot.selectedAgentID
        selectedChannelID = snapshot.selectedChannelID
        if let agentID = snapshot.selectedAgentID {
            let key = BridgeClient.conversationKey(agentID: agentID, channelID: snapshot.selectedChannelID)
            messages = snapshot.messagesByAgent[key] ?? []
            if let card { inbox.showSample(card) }
            conversationSettings = BridgeConversationSettings(
                agentID: agentID,
                channelID: snapshot.selectedChannelID,
                provider: "claude",
                model: "opus",
                availableModels: ["default", "opus", "sonnet", "haiku"],
                activeTurn: showsWorkingStatus
            )
            if showsWorkingStatus {
                waitingForReply = true
            }
        }
        scroll.isNearBottom = true
        scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: false)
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
        applyUpdatedMessages(messages + [reply], preserveReadingPosition: true)
    }
    #endif
}
