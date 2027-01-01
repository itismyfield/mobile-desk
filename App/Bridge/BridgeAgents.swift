import Foundation

struct BridgeAgentChannel: Identifiable, Codable, Sendable, Hashable {
    let id: String
    let name: String
    let provider: String

    var shortBadge: String {
        switch provider.lowercased() {
        case "claude": return "cc"
        case "codex": return "cdx"
        case "antigravity": return "ag"
        default:
            let trimmed = provider.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? id : trimmed
        }
    }
}

struct BridgeAgent: Identifiable, Codable, Sendable, Hashable {
    let id: String
    let name: String
    let nameKo: String?
    let displayName: String?
    let avatarEmoji: String?
    let channels: [BridgeAgentChannel]

    private enum CodingKeys: String, CodingKey {
        case id, name, channels
        case nameKo = "name_ko"
        case displayName = "display_name"
        case avatarEmoji = "avatar_emoji"
    }

    init(
        id: String,
        name: String,
        nameKo: String? = nil,
        displayName: String? = nil,
        avatarEmoji: String? = nil,
        channels: [BridgeAgentChannel] = []
    ) {
        self.id = id
        self.name = name
        self.nameKo = nameKo
        self.displayName = displayName
        self.avatarEmoji = avatarEmoji
        self.channels = channels
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.nameKo = try container.decodeIfPresent(String.self, forKey: .nameKo)
        self.displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
        self.avatarEmoji = try container.decodeIfPresent(String.self, forKey: .avatarEmoji)
        self.channels = try container.decodeIfPresent([BridgeAgentChannel].self, forKey: .channels) ?? []
    }

    func title(_ locale: Locale) -> String {
        if locale.language.languageCode?.identifier == "ko" {
            if let ko = nameKo?.trimmingCharacters(in: .whitespacesAndNewlines), !ko.isEmpty {
                return ko
            }
            if let disp = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !disp.isEmpty {
                return disp
            }
        }
        return name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? id : name
    }

    func matches(_ query: String) -> Bool {
        id.localizedCaseInsensitiveContains(query)
            || name.localizedCaseInsensitiveContains(query)
            || nameKo?.localizedCaseInsensitiveContains(query) == true
            || displayName?.localizedCaseInsensitiveContains(query) == true
            || channels.contains {
                $0.name.localizedCaseInsensitiveContains(query)
                    || $0.provider.localizedCaseInsensitiveContains(query)
                    || $0.shortBadge.localizedCaseInsensitiveContains(query)
            }
    }

    func channel(for id: String?) -> BridgeAgentChannel? {
        guard let id, !id.isEmpty else {
            return channels.count == 1 ? channels.first : nil
        }
        return channels.first { $0.id == id }
    }
}

enum BridgeSelectionState: Equatable, Sendable {
    case none
    case ready(agentID: String, channelID: String?)
    case missingAgent(agentID: String)
    case missingChannel(agentID: String, channelID: String)
}

actor BridgeAgentsFreshness {
    private var stamp: (base: URL, grantVersion: String, fetchedAt: Int64)?

    func isFresh(base: URL, grantVersion: String, now: Int64, maxAge: Int64) -> Bool {
        guard maxAge > 0, let stamp,
              stamp.base == base, stamp.grantVersion == grantVersion,
              now >= stamp.fetchedAt, (now - stamp.fetchedAt) <= maxAge else {
            return false
        }
        return true
    }

    func record(base: URL, grantVersion: String, at timestamp: Int64) {
        stamp = (base, grantVersion, timestamp)
    }

    func clear(base: URL, grantVersion: String) {
        if stamp?.base == base && stamp?.grantVersion == grantVersion {
            stamp = nil
        }
    }
}

extension BridgeClient {
    static let defaultAgentsFreshnessSeconds: Int64 = 15

    static func resolvedSelection(
        currentAgentID: String?,
        currentChannelID: String?,
        available: [BridgeAgent]
    ) -> BridgeSelectionState {
        let cleanAgent = currentAgentID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanChannel = currentChannelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if cleanAgent.isEmpty {
            guard let first = available.first else { return .none }
            return .ready(agentID: first.id, channelID: first.channels.first?.id)
        }
        guard let matched = available.first(where: { $0.id == cleanAgent }) else {
            return .missingAgent(agentID: cleanAgent)
        }
        if cleanChannel.isEmpty {
            return .ready(agentID: matched.id, channelID: matched.channels.first?.id)
        }
        if !matched.channels.isEmpty && !matched.channels.contains(where: { $0.id == cleanChannel }) {
            return .missingChannel(agentID: matched.id, channelID: cleanChannel)
        }
        return .ready(agentID: matched.id, channelID: cleanChannel)
    }

    static func resolvedSelectedAgentID(current: String?, available: [BridgeAgent]) -> String? {
        if let current, !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return current
        }
        return available.first?.id
    }

    func loadSharedAgents(
        force: Bool = false,
        retryOnServiceUnavailable: Bool = true
    ) async throws -> [BridgeAgent] {
        let (base, expectedGrantVersion) = try await requireGrant()
        if !force,
           await agentsFreshness.isFresh(
               base: base,
               grantVersion: expectedGrantVersion,
               now: now(),
               maxAge: Self.defaultAgentsFreshnessSeconds
           ) {
            let snapshot = await store.current()
            if snapshot.bridgeURL == base.absoluteString, snapshot.grantVersion == expectedGrantVersion {
                return snapshot.agents
            }
        }
        return try await fetchAgents(retryOnServiceUnavailable: retryOnServiceUnavailable)
    }

    func fetchAgents(retryOnServiceUnavailable: Bool = true) async throws -> [BridgeAgent] {
        let (base, expectedGrantVersion) = try await requireGrant()
        let data: Data
        let status: Int
        do {
            (data, status) = try await send(
                base: base, method: "GET", path: "/api/mobile/v1/agents",
                grantVersion: nil, jsonBody: nil, retryOnServiceUnavailable: retryOnServiceUnavailable
            )
        } catch {
            let isCancel = (error is CancellationError) || ((error as? URLError)?.code == .cancelled)
            if !isCancel {
                await agentsFreshness.clear(base: base, grantVersion: expectedGrantVersion)
            }
            throw error
        }
        guard status == 200 else {
            await agentsFreshness.clear(base: base, grantVersion: expectedGrantVersion)
            throw await handleFailure(status: status, data: data, expectedGrantVersion: expectedGrantVersion)
        }
        let grant: BridgeGrant
        do {
            grant = try decodeGrant(data: data, bridgeURL: base.absoluteString)
        } catch {
            await agentsFreshness.clear(base: base, grantVersion: expectedGrantVersion)
            throw error
        }
        try? await store.update { state in
            guard state.grantVersion == expectedGrantVersion else { return }
            state.grantVersion = grant.grantVersion
            state.agents = grant.agents
            Self.pruneInaccessibleState(&state)
            let selection = Self.resolvedSelection(
                currentAgentID: state.selectedAgentID,
                currentChannelID: state.selectedChannelID,
                available: grant.agents
            )
            switch selection {
            case .ready(let agentID, let channelID):
                state.selectedAgentID = agentID
                state.selectedChannelID = channelID
            case .missingAgent(let agentID):
                state.selectedAgentID = agentID
            case .missingChannel(let agentID, let channelID):
                state.selectedAgentID = agentID
                state.selectedChannelID = channelID
            case .none:
                break
            }
        }
        let current = await store.current()
        guard current.bridgeURL == base.absoluteString,
              current.grantVersion == grant.grantVersion else {
            throw BridgeError.notPaired
        }
        await agentsFreshness.record(base: base, grantVersion: grant.grantVersion, at: now())
        return grant.agents
    }
}
