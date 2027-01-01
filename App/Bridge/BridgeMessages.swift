import Foundation

enum BridgeTimestamp {
    static func date(_ raw: String) -> Date? {
        (try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(raw, strategy: Date.ISO8601FormatStyle()))
    }

    static func normalized(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard date(trimmed) == nil else { return trimmed }
        let utc = trimmed.replacingOccurrences(of: " ", with: "T") + "Z"
        return date(utc) == nil ? raw : utc
    }
}

enum BridgeMessageOrigin: Codable, Sendable, Equatable {
    case routine(name: String?)
    case agent
    case decision

    private enum CodingKeys: String, CodingKey {
        case kind, name
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "routine": self = .routine(name: try container.decodeIfPresent(String.self, forKey: .name))
        case "agent": self = .agent
        case "decision": self = .decision
        case let kind:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: kind)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .routine(let name):
            try container.encode("routine", forKey: .kind)
            try container.encodeIfPresent(name, forKey: .name)
        case .agent: try container.encode("agent", forKey: .kind)
        case .decision: try container.encode("decision", forKey: .kind)
        }
    }
}

struct BridgeMessage: Identifiable, Codable, Sendable, Equatable {
    let id: String
    let turnID: String
    let role: String
    let text: String
    let createdAt: String
    let channelID: String?
    let model: String?
    let attachments: [BridgeMessageAttachment]
    let origin: BridgeMessageOrigin?

    private enum CodingKeys: String, CodingKey {
        case id, role, text, model, attachments, origin
        case turnID = "turn_id"
        case createdAt = "created_at"
        case channelID = "channel_id"
    }

    init(
        id: String,
        turnID: String,
        role: String,
        text: String,
        createdAt: String,
        channelID: String?,
        model: String?,
        attachments: [BridgeMessageAttachment] = [],
        origin: BridgeMessageOrigin? = nil
    ) {
        self.id = id
        self.turnID = turnID
        self.role = role
        self.text = text
        self.createdAt = createdAt
        self.channelID = channelID
        self.model = model
        self.attachments = attachments
        self.origin = origin
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.turnID = try container.decode(String.self, forKey: .turnID)
        self.role = try container.decode(String.self, forKey: .role)
        self.text = try container.decode(String.self, forKey: .text)
        self.createdAt = BridgeTimestamp.normalized(try container.decode(String.self, forKey: .createdAt))
        self.channelID = try container.decodeIfPresent(String.self, forKey: .channelID)
        self.model = try container.decodeIfPresent(String.self, forKey: .model)
        self.attachments = try container.decodeIfPresent([BridgeMessageAttachment].self, forKey: .attachments) ?? []
        self.origin = try? container.decodeIfPresent(BridgeMessageOrigin.self, forKey: .origin)
    }
}

struct BridgeMessagesPage: Codable, Sendable, Equatable {
    struct Channel: Codable, Sendable, Equatable {
        let id: String
        let parentID: String?

        private enum CodingKeys: String, CodingKey {
            case id = "channel_id"
            case parentID = "parent_channel_id"
        }
    }

    let agentID: String
    let messages: [BridgeMessage]
    let nextBefore: String?
    let channels: [Channel]?

    private enum CodingKeys: String, CodingKey {
        case messages, channels
        case agentID = "agent_id"
        case nextBefore = "next_before"
    }
}

struct BridgeSendReceipt: Codable, Sendable, Equatable {
    let ok: Bool
    let agentID: String
    let originID: String
    let turnID: String?
    let delivery: String?
    let reason: String?
    let mirrored: Bool

    private enum CodingKeys: String, CodingKey {
        case ok, delivery, reason, mirrored
        case agentID = "agent_id"
        case originID = "origin_id"
        case turnID = "turn_id"
    }
}

struct BridgeDecisionResult: Codable, Sendable, Equatable {
    let recorded: Bool
    let lifecycle: String?
    let eventID: String?

    private enum CodingKeys: String, CodingKey {
        case recorded, lifecycle
        case eventID = "event_id"
    }
}

struct BridgeStopReplyResult: Codable, Sendable, Equatable {
    let ok: Bool
    let stopped: Bool
    let alreadyIdle: Bool
    let channelID: String?
    let turnID: String?

    private enum CodingKeys: String, CodingKey {
        case ok, stopped
        case alreadyIdle = "already_idle"
        case channelID = "channel_id"
        case turnID = "turn_id"
    }
}

struct BridgeNewConversationResult: Codable, Sendable, Equatable {
    let ok: Bool
    let cleared: Bool
    let channelID: String?
    let turnStopped: Bool
    let notice: String

    private enum CodingKeys: String, CodingKey {
        case ok, cleared, notice
        case channelID = "channel_id"
        case turnStopped = "turn_stopped"
    }
}

struct BridgeConversationSettings: Codable, Sendable, Equatable {
    let agentID: String
    let channelID: String?
    let provider: String
    let model: String?
    let availableModels: [String]
    let activeTurn: Bool

    private enum CodingKeys: String, CodingKey {
        case provider, model
        case agentID = "agent_id"
        case channelID = "channel_id"
        case availableModels = "available_models"
        case activeTurn = "active_turn"
    }

    var withoutActiveTurn: BridgeConversationSettings {
        replacing(model: model, activeTurn: false)
    }

    func replacing(model: String?, activeTurn: Bool) -> BridgeConversationSettings {
        BridgeConversationSettings(
            agentID: agentID,
            channelID: channelID,
            provider: provider,
            model: model,
            availableModels: availableModels,
            activeTurn: activeTurn
        )
    }
}

struct BridgeModelChangeResult: Codable, Sendable, Equatable {
    let ok: Bool
    let agentID: String
    let channelID: String?
    let provider: String
    let model: String?
    let outcome: String
    let notice: String

    private enum CodingKeys: String, CodingKey {
        case ok, provider, model, outcome, notice
        case agentID = "agent_id"
        case channelID = "channel_id"
    }
}

extension BridgeClient {
    func fetchMessages(agentID: String, limit: Int = 20, before: String? = nil, channelID: String? = nil) async throws -> BridgeMessagesPage {
        guard Self.validPathSegment(agentID) else { throw BridgeError.invalidInput }
        let (base, grantVersion) = try await requireGrant()
        var queryItems = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 50)))]
        if let before, !before.isEmpty {
            queryItems.append(URLQueryItem(name: "before", value: before))
        }
        if let channelID, !channelID.isEmpty {
            queryItems.append(URLQueryItem(name: "channel_id", value: channelID))
        }
        let (data, status) = try await send(
            base: base,
            method: "GET",
            path: "/api/mobile/v1/agents/\(agentID)/messages",
            queryItems: queryItems,
            grantVersion: grantVersion,
            jsonBody: nil
        )
        guard status == 200, let page = try? JSONDecoder().decode(BridgeMessagesPage.self, from: data) else {
            let err = await handleFailure(status: status, data: data, expectedGrantVersion: grantVersion)
            if err == .forbidden || err == .notFound {
                let key = Self.conversationKey(agentID: agentID, channelID: channelID)
                try? await store.update { state in
                    state.threads.removeValue(forKey: key)
                    state.messagesByAgent.removeValue(forKey: key)
                    state.draftsByConversation.removeValue(forKey: key)
                    state.scrollAnchorByConversation.removeValue(forKey: key)
                    state.pendingRetriesByConversation.removeValue(forKey: key)
                    state.pendingTurns.removeAll { $0.conversationKey == key }
                    state.lastReadMessageIDByConversation.removeValue(forKey: key)
                    if channelID == nil {
                        state.messagesByAgent.removeValue(forKey: agentID)
                        state.latestMessageByAgent.removeValue(forKey: agentID)
                    } else if state.latestMessageByAgent[agentID]?.channelID == channelID {
                        state.latestMessageByAgent.removeValue(forKey: agentID)
                    }
                }
            }
            throw err
        }
        if before == nil {
            let key = Self.conversationKey(agentID: agentID, channelID: channelID)
            try? await store.update { state in
                guard state.grantVersion == grantVersion else { return }
                state.replaceThreads(of: agentID, with: page.channels ?? [])
                guard state.conversationIDs(of: agentID).contains(key) else { return }
                state.messagesByAgent[key] = page.messages
                Self.settlePendingTurns(&state, with: page, key: key)
            }
        }
        return page
    }

    func sendSharedMessage(
        bridgeURL: String,
        grantVersion: String,
        agentID: String,
        text: String,
        originID: String,
        channelID: String? = nil,
        attachments: [BridgeAttachmentPayload] = []
    ) async throws -> BridgeSendReceipt {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validPathSegment(agentID),
              !grantVersion.isEmpty,
              !text.contains("\0"),
              (!trimmed.isEmpty || !attachments.isEmpty) else {
            throw BridgeError.invalidInput
        }
        let base = try Self.normalizedBaseURL(bridgeURL)
        return try await deliverMessage(
            base: base,
            grantVersion: grantVersion,
            agentID: agentID,
            text: text,
            originID: originID,
            channelID: channelID,
            attachments: attachments,
            persistOptimistic: false
        )
    }

    func sendMessage(
        agentID: String,
        text: String,
        originID: String = UUID().uuidString,
        channelID: String? = nil,
        attachments: [BridgeAttachmentPayload] = [],
        awaitingReplyAfter priorAssistantIDs: Set<String>? = nil
    ) async throws -> BridgeSendReceipt {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validPathSegment(agentID),
              !text.contains("\0"),
              (!trimmed.isEmpty || !attachments.isEmpty) else {
            throw BridgeError.invalidInput
        }
        let (base, grantVersion) = try await requireGrant()
        return try await deliverMessage(
            base: base,
            grantVersion: grantVersion,
            agentID: agentID,
            text: text,
            originID: originID,
            channelID: channelID,
            attachments: attachments,
            persistOptimistic: true,
            awaitingReplyAfter: priorAssistantIDs
        )
    }

    private func deliverMessage(
        base: URL,
        grantVersion: String,
        agentID: String,
        text: String,
        originID: String,
        channelID: String?,
        attachments: [BridgeAttachmentPayload],
        persistOptimistic: Bool,
        awaitingReplyAfter priorAssistantIDs: Set<String>? = nil
    ) async throws -> BridgeSendReceipt {
        var payload: [String: Any] = ["text": text, "origin_id": originID]
        if let channelID, !channelID.isEmpty {
            payload["channel_id"] = channelID
        }
        if !attachments.isEmpty {
            var uploadedRefs: [[String: String]] = []
            uploadedRefs.reserveCapacity(attachments.count)
            for (index, item) in attachments.enumerated() {
                let uploaded = try await uploadAttachment(
                    base: base,
                    grantVersion: grantVersion,
                    agentID: agentID,
                    originID: originID,
                    index: index,
                    item: item,
                    verifyStoreGrant: persistOptimistic
                )
                uploadedRefs.append([
                    "attachment_id": uploaded.attachmentID,
                    "filename": uploaded.filename,
                    "mime_type": uploaded.mimeType,
                    "sha256": uploaded.sha256
                ])
            }
            payload["uploaded_attachments"] = uploadedRefs
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let (data, status) = try await send(
            base: base,
            method: "POST",
            path: "/api/mobile/v1/agents/\(agentID)/messages",
            grantVersion: grantVersion,
            jsonBody: body,
            timeoutInterval: attachments.isEmpty ? 20 : 120,
            verifyStoreGrant: persistOptimistic
        )
        guard status == 200 || status == 202 else {
            throw await handleFailure(status: status, data: data)
        }
        guard let receipt = try? JSONDecoder().decode(BridgeSendReceipt.self, from: data),
              receipt.ok, receipt.delivery != "unconfirmed", receipt.originID == originID,
              receipt.agentID == agentID else { throw BridgeError.deliveryUnknown }
        if persistOptimistic {
            let turnID = receipt.turnID.flatMap { $0.isEmpty ? nil : $0 }
            let turnKey = turnID ?? receipt.originID
            let createdAt = ISO8601DateFormatter().string(from: Date())
            let displayAttachments = attachments.map { item in
                BridgeMessageAttachment(
                    id: item.id,
                    filename: item.filename,
                    mimeType: item.mimeType,
                    sizeBytes: item.sizeBytes,
                    url: nil,
                    thumbnailBase64: item.thumbnailBase64
                )
            }
            let optimistic = BridgeMessage(
                id: "\(turnKey):user",
                turnID: turnKey,
                role: "user",
                text: text,
                createdAt: createdAt,
                channelID: channelID,
                model: nil,
                attachments: displayAttachments
            )
            let key = Self.conversationKey(agentID: agentID, channelID: channelID)
            try? await store.update { state in
                if key != agentID, state.conversation(key)?.agentID != agentID {
                    state.threads[key] = BridgeThread(agentID: agentID, parentID: nil)
                }
                var existing = state.messagesByAgent[key] ?? []
                if !existing.contains(where: { $0.id == optimistic.id }) {
                    existing.append(optimistic)
                    state.messagesByAgent[key] = existing
                }
                if let priorAssistantIDs, state.grantVersion == grantVersion {
                    state.pendingTurns.removeAll { $0.originID == originID }
                    state.pendingTurns.append(BridgePendingTurn(
                        agentID: agentID,
                        channelID: channelID,
                        originID: originID,
                        turnID: turnID,
                        userMessage: optimistic,
                        priorAssistantIDs: priorAssistantIDs
                    ))
                }
            }
        }
        return receipt
    }

    func stopAgentReply(agentID: String, channelID: String? = nil) async throws -> BridgeStopReplyResult {
        guard Self.validPathSegment(agentID) else { throw BridgeError.invalidInput }
        let (base, grantVersion) = try await requireGrant()
        var payload: [String: Any] = [:]
        if let channelID, !channelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["channel_id"] = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let (data, status) = try await send(
            base: base,
            method: "POST",
            path: "/api/mobile/v1/agents/\(agentID)/stop",
            grantVersion: grantVersion,
            jsonBody: body
        )
        guard status == 200, let result = try? JSONDecoder().decode(BridgeStopReplyResult.self, from: data) else {
            throw await handleFailure(status: status, data: data, expectedGrantVersion: grantVersion)
        }
        return result
    }

    func startNewConversation(agentID: String, channelID: String? = nil) async throws -> BridgeNewConversationResult {
        guard Self.validPathSegment(agentID) else { throw BridgeError.invalidInput }
        let (base, grantVersion) = try await requireGrant()
        var payload: [String: Any] = [:]
        if let channelID, !channelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["channel_id"] = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let (data, status) = try await send(
            base: base,
            method: "POST",
            path: "/api/mobile/v1/agents/\(agentID)/new-conversation",
            grantVersion: grantVersion,
            jsonBody: body
        )
        guard status == 200, let result = try? JSONDecoder().decode(BridgeNewConversationResult.self, from: data) else {
            throw await handleFailure(status: status, data: data, expectedGrantVersion: grantVersion)
        }
        return result
    }

    func fetchConversationSettings(agentID: String, channelID: String? = nil) async throws -> BridgeConversationSettings {
        guard Self.validPathSegment(agentID) else { throw BridgeError.invalidInput }
        let (base, grantVersion) = try await requireGrant()
        var queryItems: [URLQueryItem] = []
        if let channelID, !channelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            queryItems.append(URLQueryItem(name: "channel_id", value: channelID.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        let (data, status) = try await send(
            base: base,
            method: "GET",
            path: "/api/mobile/v1/agents/\(agentID)/conversation-settings",
            queryItems: queryItems,
            grantVersion: grantVersion,
            jsonBody: nil
        )
        guard status == 200, let result = try? JSONDecoder().decode(BridgeConversationSettings.self, from: data) else {
            throw await handleFailure(status: status, data: data, expectedGrantVersion: grantVersion)
        }
        return result
    }

    func changeConversationModel(agentID: String, channelID: String? = nil, model: String) async throws -> BridgeModelChangeResult {
        guard Self.validPathSegment(agentID) else { throw BridgeError.invalidInput }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty, trimmedModel.utf8.count <= 64 else { throw BridgeError.invalidInput }
        let (base, grantVersion) = try await requireGrant()
        var payload: [String: Any] = ["model": trimmedModel]
        if let channelID, !channelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["channel_id"] = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let (data, status) = try await send(
            base: base,
            method: "POST",
            path: "/api/mobile/v1/agents/\(agentID)/model",
            grantVersion: grantVersion,
            jsonBody: body
        )
        guard status == 200, let result = try? JSONDecoder().decode(BridgeModelChangeResult.self, from: data) else {
            throw await handleFailure(status: status, data: data, expectedGrantVersion: grantVersion)
        }
        return result
    }
}
