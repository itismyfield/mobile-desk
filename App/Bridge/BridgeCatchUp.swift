import Foundation

struct CatchUpOption: Identifiable, Codable, Sendable, Equatable {
    let ordinal: Int
    let label: String
    let detail: String?
    let recommended: Bool
    let recommendationPercent: Int?

    var id: Int { ordinal }

    private enum CodingKeys: String, CodingKey {
        case ordinal, label, detail, recommended
        case recommendationPercent = "recommendation_percent"
    }
}

struct CatchUpItem: Identifiable, Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable {
        case needsReply = "needs_reply"
        case completed
        case failed
        case stalled
        case skipped
    }

    let id: String
    let kind: Kind
    let agentID: String
    let title: String
    let summary: String
    let createdAt: String
    let evidence: [String]
    let options: [CatchUpOption]
    let multiple: Bool
    let decisionRequestID: String?
    let latestAgentReply: String?
    let threadID: String?

    private enum CodingKeys: String, CodingKey {
        case id, kind, title, summary, evidence, options, multiple
        case agentID = "agent_id"
        case createdAt = "created_at"
        case decisionRequestID = "decision_request_id"
        case latestAgentReply = "latest_agent_reply"
        case threadID = "thread_id"
    }
}

struct CatchUpSourceError: Codable, Sendable, Equatable {
    let source: String
    let reason: String
}

struct CatchUpFeed: Codable, Sendable, Equatable {
    let items: [CatchUpItem]
    let ownerSessionReady: Bool
    let partialErrors: [CatchUpSourceError]

    private enum CodingKeys: String, CodingKey {
        case items
        case ownerSessionReady = "owner_session_ready"
        case partialErrors = "partial_errors"
    }

    init(
        items: [CatchUpItem],
        ownerSessionReady: Bool,
        partialErrors: [CatchUpSourceError] = []
    ) {
        self.items = items
        self.ownerSessionReady = ownerSessionReady
        self.partialErrors = partialErrors
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.items = try container.decode([CatchUpItem].self, forKey: .items)
        self.ownerSessionReady = try container.decode(Bool.self, forKey: .ownerSessionReady)
        self.partialErrors = try container.decodeIfPresent([CatchUpSourceError].self, forKey: .partialErrors) ?? []
    }
}

extension BridgeClient {
    func fetchCatchUp() async throws -> CatchUpFeed {
        let (base, grantVersion) = try await requireGrant()
        let (data, status) = try await send(base: base, method: "GET", path: "/api/mobile/v1/catchup", grantVersion: grantVersion, jsonBody: nil)
        try Task.checkCancellation()
        guard status == 200, let feed = try? JSONDecoder().decode(CatchUpFeed.self, from: data) else {
            throw await handleFailure(status: status, data: data)
        }
        let prior = await store.current().catchUp
        let merged = Self.mergeCatchUp(fresh: feed, prior: prior)
        try? await store.update { state in
            guard state.grantVersion == grantVersion else { return }
            state.catchUp = merged
        }
        return merged
    }

    private static func mergeCatchUp(fresh: CatchUpFeed, prior: CatchUpFeed?) -> CatchUpFeed {
        guard !fresh.partialErrors.isEmpty, let prior else {
            return fresh
        }
        let failedSources = Set(fresh.partialErrors.map(\.source))
        let decisionsFailedAll = failedSources.contains("decisions")
            || failedSources.contains("decisions_open")
            || failedSources.contains("decisions_selecting")
            || failedSources.contains("owner_session")
        let decisionsClosedFailed = failedSources.contains("decisions_closed")
        let routinesFailed = failedSources.contains("routines")
            || failedSources.contains("routines_yesterday")
            || failedSources.contains("routines_today")
        let transcriptsAllFailed = failedSources.contains("transcripts")

        var mergedItems = fresh.items
        var seenIDs = Set(mergedItems.map(\.id))

        if decisionsFailedAll || decisionsClosedFailed {
            for old in prior.items where old.id.hasPrefix("decision:") && !seenIDs.contains(old.id) {
                if decisionsFailedAll || old.kind == .completed {
                    mergedItems.append(old)
                    seenIDs.insert(old.id)
                }
            }
        }

        if routinesFailed {
            for old in prior.items where old.id.hasPrefix("routine:") && !seenIDs.contains(old.id) {
                mergedItems.append(old)
                seenIDs.insert(old.id)
            }
        }

        let priorByID = Dictionary(uniqueKeysWithValues: prior.items.map { ($0.id, $0) })
        for idx in mergedItems.indices {
            let item = mergedItems[idx]
            guard item.id.hasPrefix("decision:"), item.latestAgentReply == nil else { continue }
            let agentTranscriptFailed = transcriptsAllFailed
                || failedSources.contains("transcripts:\(item.agentID)")
            if agentTranscriptFailed, let cachedReply = priorByID[item.id]?.latestAgentReply {
                mergedItems[idx] = CatchUpItem(
                    id: item.id,
                    kind: item.kind,
                    agentID: item.agentID,
                    title: item.title,
                    summary: item.summary,
                    createdAt: item.createdAt,
                    evidence: item.evidence,
                    options: item.options,
                    multiple: item.multiple,
                    decisionRequestID: item.decisionRequestID,
                    latestAgentReply: cachedReply,
                    threadID: item.threadID
                )
            }
        }

        mergedItems.sort { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id < rhs.id
        }

        return CatchUpFeed(
            items: mergedItems,
            ownerSessionReady: fresh.ownerSessionReady,
            partialErrors: fresh.partialErrors
        )
    }

    func submitCatchUpSelection(id: String, optionOrdinal: Int) async throws -> BridgeDecisionResult {
        guard Self.validPathSegment(id), optionOrdinal >= 1 else {
            throw BridgeError.invalidInput
        }
        let (base, grantVersion) = try await requireGrant()
        let body = try JSONSerialization.data(withJSONObject: ["option_ordinal": optionOrdinal])
        let (data, status) = try await send(base: base, method: "POST", path: "/api/mobile/v1/catchup/\(id)/selection", grantVersion: grantVersion, jsonBody: body)
        guard (status == 200 || status == 201),
              let result = try? JSONDecoder().decode(BridgeDecisionResult.self, from: data) else {
            throw await handleFailure(status: status, data: data)
        }
        return result
    }

    func submitCatchUpSelection(id: String, optionOrdinals: [Int]) async throws -> BridgeDecisionResult {
        guard Self.validPathSegment(id) else {
            throw BridgeError.invalidInput
        }
        let (base, grantVersion) = try await requireGrant()
        let body = try JSONSerialization.data(withJSONObject: ["option_ordinals": optionOrdinals])
        let (data, status) = try await send(base: base, method: "POST", path: "/api/mobile/v1/catchup/\(id)/selection", grantVersion: grantVersion, jsonBody: body)
        guard (status == 200 || status == 201),
              let result = try? JSONDecoder().decode(BridgeDecisionResult.self, from: data) else {
            throw await handleFailure(status: status, data: data)
        }
        return result
    }

    func submitCatchUpOpinion(id: String, text: String, originID: String = UUID().uuidString) async throws -> BridgeDecisionResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validPathSegment(id),
              !trimmed.isEmpty, text.utf16.count <= 1800 else {
            throw BridgeError.invalidInput
        }
        let (base, grantVersion) = try await requireGrant()
        let body = try JSONSerialization.data(withJSONObject: [
            "origin_id": originID,
            "text": text
        ])
        let (data, status) = try await send(base: base, method: "POST", path: "/api/mobile/v1/catchup/\(id)/opinion", grantVersion: grantVersion, jsonBody: body)
        guard (status == 200 || status == 201),
              let result = try? JSONDecoder().decode(BridgeDecisionResult.self, from: data) else {
            throw await handleFailure(status: status, data: data)
        }
        return result
    }
}
