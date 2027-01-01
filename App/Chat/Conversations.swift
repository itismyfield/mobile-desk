import SwiftUI

@MainActor
@Observable
final class Conversations {
    struct CardFollower {
        let id: UUID
        let screen: ChatModel
        let pause: Duration
    }

    private struct Screen {
        weak var model: ChatModel?
    }

    let client: BridgeClient
    let isDemo: Bool
    let inbox: CardInbox
    @ObservationIgnored let replyPollInterval: Duration
    var demoSnapshot: BridgeCacheSnapshot?
    var offlineCache = false
    var notice: LocalizedStringKey?
    @ObservationIgnored private var known: [String: Conversation] = [:]
    @ObservationIgnored private var screens: [Screen] = []
    @ObservationIgnored private var clearing = false
    @ObservationIgnored var cardFollowers: [ObjectIdentifier: CardFollower] = [:]
    @ObservationIgnored var cardChecks: Task<Void, Never>?

    init(
        client: BridgeClient,
        isDemo: Bool = false,
        inbox: CardInbox = CardInbox(),
        replyPollInterval: Duration = .seconds(2)
    ) {
        self.client = client
        self.isDemo = isDemo
        self.inbox = inbox
        self.replyPollInterval = replyPollInterval
        inbox.onRevoked = { [weak self] in self?.notice = "deviceRevoked" }
    }

    var cachedSnapshot: BridgeCacheSnapshot { demoSnapshot ?? client.store.state.snapshot }
    private var access: BridgeAccess { demoSnapshot.map(BridgeAccess.init) ?? client.store.state.access }
    var grantVersion: String? { access.grantVersion }
    var agents: [BridgeAgent] { access.agents }

    var isEmpty: Bool {
        known.isEmpty && liveScreens.allSatisfy { $0.selectedAgentID == nil }
    }

    private var liveScreens: [ChatModel] { screens.compactMap(\.model) }

    func add(_ screen: ChatModel) {
        screens.removeAll { $0.model == nil || $0.model === screen }
        screens.append(Screen(model: screen))
    }

    func screens(showing conversation: Conversation) -> [ChatModel] {
        liveScreens.filter { $0.isOpen && $0.conversation === conversation }
    }

    func blank() -> Conversation {
        Conversation(agentID: "", channelID: nil, conversations: self)
    }

    func existing(agentID: String, channelID: String?) -> Conversation? {
        known[BridgeClient.conversationKey(agentID: agentID, channelID: channelID)]
    }

    func open(agentID: String, channelID: String?) -> Conversation {
        let conversation = existing(agentID: agentID, channelID: channelID)
            ?? Conversation(agentID: agentID, channelID: channelID, conversations: self)
        if known.updateValue(conversation, forKey: conversation.key) == nil {
            conversation.draft = cachedSnapshot.draftsByConversation[conversation.key] ?? ""
        } else {
            conversation.notice = nil
        }
        conversation.joinSavedMessages()
        return conversation
    }

    func appendToDraft(_ addition: String, target: ChatNavigationTarget) async -> Bool {
        guard !isDemo else { return false }
        let conversation = existing(agentID: target.agentID, channelID: target.channelID)
            ?? open(agentID: target.agentID, channelID: target.channelID)
        conversation.draft = SharedHandoffItem.mergedDraft(existing: conversation.draft, adding: addition)
        return await conversation.saveDraft()
    }

    func stopWaiting() {
        known.values.forEach { $0.stopWaiting() }
    }

    func dropInaccessible() {
        let lost = known.values.filter {
            guard case .ready = BridgeClient.resolvedSelection(
                currentAgentID: $0.agentID, currentChannelID: $0.channelID, available: agents
            ) else { return true }
            return false
        }
        for conversation in lost {
            known[conversation.key] = nil
            conversation.close()
            for screen in liveScreens where screen.conversation === conversation {
                screen.showNothing()
            }
        }
    }

    func deny(since grant: String?) async {
        guard grantVersion == nil || grantVersion == grant else { return }
        if !isEmpty { await clear(clearStore: true) }
        notice = "deviceDenied"
    }

    func clear(clearStore: Bool) async {
        guard !clearing else { return }
        clearing = true
        defer { clearing = false }
        let closing = Array(known.values), screens = liveScreens
        known = [:]
        for conversation in closing {
            conversation.close()
            conversation.sendTask?.cancel()
        }
        for screen in screens {
            screen.onEvent(.disconnected)
            screen.cancelWork()
        }
        if clearStore {
            await client.clearLocalSession()
        }
        inbox.clear()
        offlineCache = false
        screens.forEach { $0.reset() }
    }
}
