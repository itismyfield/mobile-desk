import Foundation

enum BridgeAutomationTriggerKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case time
    case mail
    case web
    case build
    case file

    var id: String { rawValue }
}

struct BridgeAutomation: Identifiable, Codable, Sendable, Equatable {
    let id: String
    let name: String
    let agentID: String
    let triggerKind: BridgeAutomationTriggerKind
    let scheduleLabel: String
    let paused: Bool
    let pauseReason: String?
    let nextDueAt: String?
    let lastRunStatus: String?
    let lastRunAt: String?
    let oneShot: Bool
    let schedule: String?
    let description: String?
    let inFlight: Bool

    private enum CodingKeys: String, CodingKey {
        case id, name, paused, schedule, description
        case agentID = "agent_id"
        case triggerKind = "trigger_kind"
        case scheduleLabel = "schedule_label"
        case pauseReason = "pause_reason"
        case nextDueAt = "next_due_at"
        case lastRunStatus = "last_run_status"
        case lastRunAt = "last_run_at"
        case oneShot = "one_shot"
        case inFlight = "in_flight"
    }

    init(
        id: String,
        name: String,
        agentID: String,
        triggerKind: BridgeAutomationTriggerKind,
        scheduleLabel: String,
        paused: Bool,
        pauseReason: String? = nil,
        nextDueAt: String? = nil,
        lastRunStatus: String? = nil,
        lastRunAt: String? = nil,
        oneShot: Bool = false,
        schedule: String? = nil,
        description: String? = nil,
        inFlight: Bool = false
    ) {
        self.id = id
        self.name = name
        self.agentID = agentID
        self.triggerKind = triggerKind
        self.scheduleLabel = scheduleLabel
        self.paused = paused
        self.pauseReason = pauseReason
        self.nextDueAt = nextDueAt
        self.lastRunStatus = lastRunStatus
        self.lastRunAt = lastRunAt
        self.oneShot = oneShot
        self.schedule = schedule
        self.description = description
        self.inFlight = inFlight
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.agentID = try container.decode(String.self, forKey: .agentID)
        let rawKind = try container.decodeIfPresent(String.self, forKey: .triggerKind) ?? "time"
        self.triggerKind = BridgeAutomationTriggerKind(rawValue: rawKind) ?? .time
        self.scheduleLabel = try container.decode(String.self, forKey: .scheduleLabel)
        self.paused = try container.decode(Bool.self, forKey: .paused)
        self.pauseReason = try container.decodeIfPresent(String.self, forKey: .pauseReason)
        self.nextDueAt = try container.decodeIfPresent(String.self, forKey: .nextDueAt)
        self.lastRunStatus = try container.decodeIfPresent(String.self, forKey: .lastRunStatus)
        self.lastRunAt = try container.decodeIfPresent(String.self, forKey: .lastRunAt)
        self.oneShot = try container.decodeIfPresent(Bool.self, forKey: .oneShot) ?? false
        self.schedule = try container.decodeIfPresent(String.self, forKey: .schedule)
        self.description = try container.decodeIfPresent(String.self, forKey: .description)
        self.inFlight = try container.decodeIfPresent(Bool.self, forKey: .inFlight) ?? false
    }
}

struct BridgeAutomationDraft: Sendable, Equatable {
    var agentID: String
    var triggerKind: BridgeAutomationTriggerKind
    var originID: String?
    var name: String?
    var prompt: String
    var schedule: String?
    var nextDueAt: String?
    var oneShot: Bool?
    var fromContains: String?
    var subjectContains: String?
    var url: String?
    var webContains: String?
    var webStatus: Int?
    var repo: String?
    var runID: Int?
    var path: String?
    var fileContains: String?
    var checkInterval: String?
    var expiresAt: String?

    init(
        agentID: String,
        triggerKind: BridgeAutomationTriggerKind,
        originID: String? = nil,
        name: String? = nil,
        prompt: String,
        schedule: String? = nil,
        nextDueAt: String? = nil,
        oneShot: Bool? = nil,
        fromContains: String? = nil,
        subjectContains: String? = nil,
        url: String? = nil,
        webContains: String? = nil,
        webStatus: Int? = nil,
        repo: String? = nil,
        runID: Int? = nil,
        path: String? = nil,
        fileContains: String? = nil,
        checkInterval: String? = nil,
        expiresAt: String? = nil
    ) {
        self.agentID = agentID
        self.triggerKind = triggerKind
        self.originID = originID
        self.name = name
        self.prompt = prompt
        self.schedule = schedule
        self.nextDueAt = nextDueAt
        self.oneShot = oneShot
        self.fromContains = fromContains
        self.subjectContains = subjectContains
        self.url = url
        self.webContains = webContains
        self.webStatus = webStatus
        self.repo = repo
        self.runID = runID
        self.path = path
        self.fileContains = fileContains
        self.checkInterval = checkInterval
        self.expiresAt = expiresAt
    }

    private static func trimmed(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    static func escapeRegexLiteral(_ raw: String) -> String {
        let specials = Set<Character>([".", "+", "*", "?", "(", ")", "|", "[", "]", "{", "}", "^", "$", "\\"])
        var out = String()
        out.reserveCapacity(raw.count)
        for ch in raw {
            if specials.contains(ch) {
                out.append("\\")
            }
            out.append(ch)
        }
        return out
    }

    static func estimatedFileWatchInputBytes(path: String, prompt: String, contains: String?) -> Int {
        var check: [String: String] = [
            "path": path,
            "todo": prompt
        ]
        if let cleanContains = Self.trimmed(contains) {
            check["contains"] = escapeRegexLiteral(cleanContains)
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject: check, options: []) else {
            return Int.max
        }
        return encoded.count
    }

    func jsonObject(includeOriginID: Bool = true) throws -> [String: Any] {
        guard let cleanAgent = Self.trimmed(agentID),
              let cleanPrompt = Self.trimmed(prompt),
              !cleanPrompt.contains("\0"),
              cleanPrompt.utf8.count <= 8192 else {
            throw BridgeError.invalidInput
        }
        var payload: [String: Any] = [
            "agent_id": cleanAgent,
            "trigger_kind": triggerKind.rawValue,
            "prompt": cleanPrompt
        ]
        if includeOriginID, let cleanOrigin = Self.trimmed(originID) {
            payload["origin_id"] = cleanOrigin
        }
        if let cleanName = Self.trimmed(name) {
            payload["name"] = cleanName
        }
        if let cleanExpires = Self.trimmed(expiresAt) {
            payload["expires_at"] = cleanExpires
        }
        switch triggerKind {
        case .time:
            let cleanSchedule = Self.trimmed(schedule)
            let cleanDue = Self.trimmed(nextDueAt)
            guard cleanSchedule != nil || cleanDue != nil else {
                throw BridgeError.invalidInput
            }
            if let cleanSchedule { payload["schedule"] = cleanSchedule }
            if let cleanDue { payload["next_due_at"] = cleanDue }
            if let oneShot { payload["one_shot"] = oneShot }
        case .mail:
            guard let from = Self.trimmed(fromContains),
                  let subject = Self.trimmed(subjectContains) else {
                throw BridgeError.invalidInput
            }
            payload["from_contains"] = from
            payload["subject_contains"] = subject
            if let interval = Self.trimmed(checkInterval) { payload["check_interval"] = interval }
        case .web:
            guard let cleanURL = Self.trimmed(url),
                  let comps = URLComponents(string: cleanURL),
                  let scheme = comps.scheme?.lowercased(),
                  scheme == "https",
                  let host = comps.host, !host.isEmpty else {
                throw BridgeError.invalidInput
            }
            payload["url"] = cleanURL
            let hasContainsOrStatus: Bool
            if let contains = Self.trimmed(webContains) {
                payload["web_contains"] = contains
                hasContainsOrStatus = true
            } else if let status = webStatus {
                guard (100...599).contains(status) else { throw BridgeError.invalidInput }
                payload["web_status"] = status
                hasContainsOrStatus = true
            } else {
                hasContainsOrStatus = false
            }
            if let oneShot {
                if !hasContainsOrStatus && !oneShot {
                    throw BridgeError.invalidInput
                }
                payload["one_shot"] = oneShot
            }
            if let interval = Self.trimmed(checkInterval) { payload["check_interval"] = interval }
        case .build:
            guard let cleanRepo = Self.trimmed(repo),
                  let runID, runID >= 1 else {
                throw BridgeError.invalidInput
            }
            let parts = cleanRepo.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
                  !cleanRepo.contains(where: \.isWhitespace) else {
                throw BridgeError.invalidInput
            }
            payload["repo"] = cleanRepo
            payload["run_id"] = runID
            if let interval = Self.trimmed(checkInterval) { payload["check_interval"] = interval }
        case .file:
            guard let cleanPath = Self.trimmed(path), !cleanPath.contains("\0") else {
                throw BridgeError.invalidInput
            }
            let cleanContains = Self.trimmed(fileContains)
            guard Self.estimatedFileWatchInputBytes(
                path: cleanPath,
                prompt: cleanPrompt,
                contains: cleanContains
            ) <= 2048 else {
                throw BridgeError.invalidInput
            }
            payload["path"] = cleanPath
            if let cleanContains {
                payload["file_contains"] = cleanContains
            }
            if let oneShot { payload["one_shot"] = oneShot }
            if let interval = Self.trimmed(checkInterval) { payload["check_interval"] = interval }
        }
        return payload
    }
}

extension BridgeClient {
    func fetchAutomations() async throws -> [BridgeAutomation] {
        struct Capabilities: Decodable {
            let file_watch: Bool
        }
        struct ListBody: Decodable {
            let automations: [BridgeAutomation]
            let capabilities: Capabilities?
        }
        let (base, grantVersion) = try await requireGrant()
        let (data, status) = try await send(
            base: base,
            method: "GET",
            path: "/api/mobile/v1/automations",
            grantVersion: grantVersion,
            jsonBody: nil
        )
        guard status == 200, let decoded = try? JSONDecoder().decode(ListBody.self, from: data) else {
            throw await automationFailure(status: status, data: data)
        }
        let fileWatch = decoded.capabilities?.file_watch ?? false
        try? await store.update { state in
            state.automations = decoded.automations
            state.fileWatchSupported = fileWatch
        }
        return decoded.automations
    }

    func createAutomation(_ draft: BridgeAutomationDraft) async throws -> BridgeAutomation {
        struct SingleBody: Decodable {
            let automation: BridgeAutomation
        }
        var prepared = draft
        if prepared.originID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            prepared.originID = UUID().uuidString.lowercased()
        }
        let payload = try prepared.jsonObject()
        let body = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let (base, grantVersion) = try await requireGrant()
        let (data, status) = try await send(
            base: base,
            method: "POST",
            path: "/api/mobile/v1/automations",
            grantVersion: grantVersion,
            jsonBody: body
        )
        guard (status == 200 || status == 201),
              let decoded = try? JSONDecoder().decode(SingleBody.self, from: data) else {
            throw await automationFailure(status: status, data: data)
        }
        let created = decoded.automation
        try? await store.update { state in
            state.automations.removeAll { $0.id == created.id }
            state.automations.insert(created, at: 0)
        }
        return created
    }

    func pauseAutomation(id: String) async throws -> BridgeAutomation {
        struct SingleBody: Decodable {
            let automation: BridgeAutomation
        }
        guard Self.validPathSegment(id) else { throw BridgeError.invalidInput }
        let (base, grantVersion) = try await requireGrant()
        let (data, status) = try await send(
            base: base,
            method: "POST",
            path: "/api/mobile/v1/automations/\(id)/pause",
            grantVersion: grantVersion,
            jsonBody: nil
        )
        guard status == 200, let decoded = try? JSONDecoder().decode(SingleBody.self, from: data) else {
            throw await automationFailure(status: status, data: data)
        }
        let updated = decoded.automation
        try? await store.update { state in
            if let idx = state.automations.firstIndex(where: { $0.id == updated.id }) {
                state.automations[idx] = updated
            } else {
                state.automations.append(updated)
            }
        }
        return updated
    }

    func resumeAutomation(id: String) async throws -> BridgeAutomation {
        struct SingleBody: Decodable {
            let automation: BridgeAutomation
        }
        guard Self.validPathSegment(id) else { throw BridgeError.invalidInput }
        let (base, grantVersion) = try await requireGrant()
        let (data, status) = try await send(
            base: base,
            method: "POST",
            path: "/api/mobile/v1/automations/\(id)/resume",
            grantVersion: grantVersion,
            jsonBody: nil
        )
        guard status == 200, let decoded = try? JSONDecoder().decode(SingleBody.self, from: data) else {
            throw await automationFailure(status: status, data: data)
        }
        let updated = decoded.automation
        try? await store.update { state in
            if let idx = state.automations.firstIndex(where: { $0.id == updated.id }) {
                state.automations[idx] = updated
            } else {
                state.automations.append(updated)
            }
        }
        return updated
    }

    func deleteAutomation(id: String) async throws {
        guard Self.validPathSegment(id) else { throw BridgeError.invalidInput }
        let (base, grantVersion) = try await requireGrant()
        let (data, status) = try await send(
            base: base,
            method: "DELETE",
            path: "/api/mobile/v1/automations/\(id)",
            grantVersion: grantVersion,
            jsonBody: nil
        )
        guard status == 200 else {
            throw await automationFailure(status: status, data: data)
        }
        try? await store.update { state in
            state.automations.removeAll { $0.id == id }
        }
    }

    private func automationFailure(status: Int, data: Data) async -> BridgeError {
        let failure = await handleFailure(status: status, data: data)
        switch failure {
        case .invalidInput, .unavailable, .timedOut:
            let message = extractServerMessage(from: data)
            if failure == .invalidInput && message == nil { return failure }
            return .serverRejected(status: status, message: message)
        default:
            return failure
        }
    }
}
