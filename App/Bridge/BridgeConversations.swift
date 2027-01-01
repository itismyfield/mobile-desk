import Foundation

struct BridgePendingRetry: Codable, Sendable, Equatable {
    let originID: String
    let text: String
    let attachmentDigests: [String]
}

struct BridgePendingTurn: Codable, Sendable, Equatable {
    let agentID: String
    let channelID: String?
    let originID: String
    let turnID: String?
    let userMessage: BridgeMessage
    let priorAssistantIDs: Set<String>

    var conversationKey: String {
        BridgeClient.conversationKey(agentID: agentID, channelID: channelID)
    }

    func reply(in messages: [BridgeMessage]) -> BridgeMessage? {
        if let turnID {
            return messages.last { $0.role == "assistant" && $0.turnID == turnID }
        }
        return messages.last { $0.role == "assistant" && !priorAssistantIDs.contains($0.id) }
    }
}

extension BridgeClient {
    static func conversationKey(agentID: String, channelID: String?) -> String {
        let trimmedChannel = channelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmedChannel.isEmpty ? agentID : "\(agentID)#\(trimmedChannel)"
    }

    static func allowedConversationKeys(for agents: [BridgeAgent]) -> Set<String> {
        var keys: Set<String> = []
        for agent in agents {
            keys.insert(conversationKey(agentID: agent.id, channelID: nil))
            for channel in agent.channels {
                keys.insert(conversationKey(agentID: agent.id, channelID: channel.id))
            }
        }
        return keys
    }

    static func pruneInaccessibleState(_ state: inout BridgeCacheSnapshot) {
        let allowed = allowedConversationKeys(for: state.agents)
        let agentsByID = Dictionary(uniqueKeysWithValues: state.agents.map { ($0.id, $0) })
        state.messagesByAgent = state.messagesByAgent.filter { allowed.contains($0.key) }
        state.draftsByConversation = state.draftsByConversation.filter { allowed.contains($0.key) }
        state.scrollAnchorByConversation = state.scrollAnchorByConversation.filter { allowed.contains($0.key) }
        state.pendingRetriesByConversation = state.pendingRetriesByConversation.filter { allowed.contains($0.key) }
        state.pendingTurns = state.pendingTurns.filter { allowed.contains($0.conversationKey) }
        state.lastReadMessageIDByConversation = state.lastReadMessageIDByConversation.filter { allowed.contains($0.key) }
        state.latestMessageByAgent = state.latestMessageByAgent.filter { agentID, message in
            guard let agent = agentsByID[agentID] else { return false }
            if let channelID = message.channelID, !channelID.isEmpty, !agent.channels.isEmpty {
                return agent.channels.contains { $0.id == channelID }
            }
            return true
        }
    }

    static func text(_ text: String, contains query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || text.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    static func message(_ message: BridgeMessage, contains query: String) -> Bool {
        ([message.text, message.model ?? ""] + message.attachments.map(\.filename)).contains { text($0, contains: query) }
    }

    func cachedSnapshot() async -> BridgeCacheSnapshot {
        await store.current()
    }

    func setSelectedAgent(_ agentID: String?) async {
        await setSelectedConversation(agentID: agentID, channelID: nil)
    }

    func setSelectedConversation(agentID: String?, channelID: String?) async {
        try? await store.update { state in
            state.selectedAgentID = agentID
            let trimmed = channelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            state.selectedChannelID = trimmed.isEmpty ? nil : trimmed
        }
    }

    @discardableResult
    func setDraft(_ text: String, agentID: String, channelID: String?) async -> Bool {
        await updateDraft(agentID: agentID, channelID: channelID) { _ in text }
    }

    @discardableResult
    func updateDraft(
        agentID: String,
        channelID: String?,
        _ transform: @escaping @Sendable (String) -> String
    ) async -> Bool {
        let key = Self.conversationKey(agentID: agentID, channelID: channelID)
        do {
            try await store.update { state in
                let text = transform(state.draftsByConversation[key] ?? "")
                state.draftsByConversation[key] = text.isEmpty ? nil : text
            }
            return true
        } catch {
            return false
        }
    }

    static func draftAfterSending(_ sent: String, from draft: String) -> String {
        let current = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard current.hasPrefix(sent) else { return draft }
        return current.dropFirst(sent.count).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func draft(agentID: String, channelID: String?) async -> String {
        let key = Self.conversationKey(agentID: agentID, channelID: channelID)
        return await store.current().draftsByConversation[key] ?? ""
    }

    static func resolveRetryOriginID(
        existing: BridgePendingRetry?,
        text: String,
        attachments: [BridgeAttachmentPayload],
        makeOriginID: () -> String = { UUID().uuidString }
    ) -> BridgePendingRetry {
        let digests = attachments.map(\.fingerprint)
        if let existing, existing.text == text, existing.attachmentDigests == digests {
            return existing
        }
        return BridgePendingRetry(originID: makeOriginID(), text: text, attachmentDigests: digests)
    }

    func setPendingRetry(_ retry: BridgePendingRetry?, agentID: String, channelID: String?) async {
        let key = Self.conversationKey(agentID: agentID, channelID: channelID)
        try? await store.update { state in
            if let retry {
                state.pendingRetriesByConversation[key] = retry
            } else {
                state.pendingRetriesByConversation.removeValue(forKey: key)
            }
        }
    }

    func pendingRetry(agentID: String, channelID: String?) async -> BridgePendingRetry? {
        let key = Self.conversationKey(agentID: agentID, channelID: channelID)
        return await store.current().pendingRetriesByConversation[key]
    }

    static func settlePendingTurns(_ state: inout BridgeCacheSnapshot, with page: BridgeMessagesPage, key: String) {
        let waiting = state.pendingTurns.filter { $0.conversationKey == key }
        let answered = waiting.lastIndex { $0.reply(in: page.messages) != nil }
        var settled = Set(waiting.prefix(answered.map { $0 + 1 } ?? 0).map(\.originID))
        if page.nextBefore != nil, let oldest = page.messages.first.flatMap({ BridgeTimestamp.date($0.createdAt) }) {
            for turn in waiting where BridgeTimestamp.date(turn.userMessage.createdAt).map({ $0 < oldest }) == true {
                settled.insert(turn.originID)
            }
        }
        state.pendingTurns.removeAll { settled.contains($0.originID) }
    }

    func removePendingTurns(originIDs: Set<String>) async {
        try? await store.update { state in
            state.pendingTurns.removeAll { originIDs.contains($0.originID) }
        }
    }

    func setScrollAnchor(_ messageID: String?, agentID: String, channelID: String?) async {
        let key = Self.conversationKey(agentID: agentID, channelID: channelID)
        try? await store.update { state in
            if let messageID, !messageID.isEmpty {
                state.scrollAnchorByConversation[key] = messageID
            } else {
                state.scrollAnchorByConversation.removeValue(forKey: key)
            }
        }
    }

    func scrollAnchor(agentID: String, channelID: String?) async -> String? {
        let key = Self.conversationKey(agentID: agentID, channelID: channelID)
        return await store.current().scrollAnchorByConversation[key]
    }

    func markConversationRead(messageID: String, agentID: String, channelID: String?) async {
        guard !messageID.isEmpty else { return }
        let key = Self.conversationKey(agentID: agentID, channelID: channelID)
        try? await store.update { state in
            state.lastReadMessageIDByConversation[key] = messageID
        }
    }
}
