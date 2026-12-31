import Foundation

struct BridgePendingRetry: Codable, Sendable, Equatable {
    let originID: String
    let text: String
    let attachmentDigests: [String]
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
        state.lastReadMessageIDByConversation = state.lastReadMessageIDByConversation.filter { allowed.contains($0.key) }
        state.latestMessageByAgent = state.latestMessageByAgent.filter { agentID, message in
            guard let agent = agentsByID[agentID] else { return false }
            if let channelID = message.channelID, !channelID.isEmpty, !agent.channels.isEmpty {
                return agent.channels.contains { $0.id == channelID }
            }
            return true
        }
    }

    static func searchMessages(
        _ messages: [BridgeMessage], query: String, cardText: (BridgeMessage) -> String? = { _ in nil }
    ) -> [BridgeMessage] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return messages }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return messages.filter { message in
            if message.text.range(of: trimmed, options: options) != nil {
                return true
            }
            if cardText(message)?.range(of: trimmed, options: options) != nil {
                return true
            }
            if let model = message.model, model.range(of: trimmed, options: options) != nil {
                return true
            }
            return message.attachments.contains {
                $0.filename.range(of: trimmed, options: options) != nil
            }
        }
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
