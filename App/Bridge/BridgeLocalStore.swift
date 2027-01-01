import Foundation

extension Notification.Name {
    static let bridgeGrantCleared = Notification.Name("MobileDeskBridgeGrantCleared")
}

struct BridgeUnsentWork: Codable, Sendable, Equatable {
    var drafts: [String: String]
    var retries: [String: BridgePendingRetry]
    var threads: [String: BridgeThread]?
}

struct BridgeCacheSnapshot: Codable, Sendable, Equatable {
    var bridgeURL: String?
    var conversationsBridgeURL: String?
    var unsentWorkByBridge: [String: BridgeUnsentWork] = [:]
    var grantVersion: String?
    var agents: [BridgeAgent] = []
    var threads: [String: BridgeThread] = [:]
    var selectedAgentID: String?
    var selectedChannelID: String?
    var catchUp: CatchUpFeed?
    var messagesByAgent: [String: [BridgeMessage]] = [:]
    var draftsByConversation: [String: String] = [:]
    var pendingRetriesByConversation: [String: BridgePendingRetry] = [:]
    var pendingTurns: [BridgePendingTurn] = []
    var scrollAnchorByConversation: [String: String] = [:]
    var lastReadMessageIDByConversation: [String: String] = [:]
    var latestMessageByAgent: [String: BridgeMessage] = [:]
    var automations: [BridgeAutomation] = []
    var fileWatchSupported: Bool = false
    var updatedAt: Date?

    init(
        bridgeURL: String? = nil,
        grantVersion: String? = nil,
        agents: [BridgeAgent] = [],
        selectedAgentID: String? = nil,
        selectedChannelID: String? = nil,
        catchUp: CatchUpFeed? = nil,
        messagesByAgent: [String: [BridgeMessage]] = [:],
        draftsByConversation: [String: String] = [:],
        pendingRetriesByConversation: [String: BridgePendingRetry] = [:],
        scrollAnchorByConversation: [String: String] = [:],
        lastReadMessageIDByConversation: [String: String] = [:],
        latestMessageByAgent: [String: BridgeMessage] = [:],
        automations: [BridgeAutomation] = [],
        fileWatchSupported: Bool = false,
        updatedAt: Date? = nil
    ) {
        self.bridgeURL = bridgeURL
        self.grantVersion = grantVersion
        self.agents = agents
        self.selectedAgentID = selectedAgentID
        self.selectedChannelID = selectedChannelID
        self.catchUp = catchUp
        self.messagesByAgent = messagesByAgent
        self.draftsByConversation = draftsByConversation
        self.pendingRetriesByConversation = pendingRetriesByConversation
        self.scrollAnchorByConversation = scrollAnchorByConversation
        self.lastReadMessageIDByConversation = lastReadMessageIDByConversation
        self.latestMessageByAgent = latestMessageByAgent
        self.automations = automations
        self.fileWatchSupported = fileWatchSupported
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.bridgeURL = try container.decodeIfPresent(String.self, forKey: .bridgeURL)
        self.conversationsBridgeURL = try container.decodeIfPresent(String.self, forKey: .conversationsBridgeURL)
        self.unsentWorkByBridge = try container.decodeIfPresent([String: BridgeUnsentWork].self, forKey: .unsentWorkByBridge) ?? [:]
        for (bridge, work) in unsentWorkByBridge {
            unsentWorkByBridge[bridge]?.drafts = Self.keyedByConversationID(work.drafts)
            unsentWorkByBridge[bridge]?.retries = Self.keyedByConversationID(work.retries)
        }
        self.grantVersion = try container.decodeIfPresent(String.self, forKey: .grantVersion)
        self.agents = try container.decodeIfPresent([BridgeAgent].self, forKey: .agents) ?? []
        self.threads = try container.decodeIfPresent([String: BridgeThread].self, forKey: .threads) ?? [:]
        self.selectedAgentID = try container.decodeIfPresent(String.self, forKey: .selectedAgentID)
        self.selectedChannelID = try container.decodeIfPresent(String.self, forKey: .selectedChannelID)
        self.catchUp = try container.decodeIfPresent(CatchUpFeed.self, forKey: .catchUp)
        self.messagesByAgent = Self.keyedByConversationID(try container.decodeIfPresent([String: [BridgeMessage]].self, forKey: .messagesByAgent) ?? [:])
        self.draftsByConversation = Self.keyedByConversationID(try container.decodeIfPresent([String: String].self, forKey: .draftsByConversation) ?? [:])
        self.pendingRetriesByConversation = Self.keyedByConversationID(try container.decodeIfPresent([String: BridgePendingRetry].self, forKey: .pendingRetriesByConversation) ?? [:])
        self.pendingTurns = try container.decodeIfPresent([BridgePendingTurn].self, forKey: .pendingTurns) ?? []
        self.scrollAnchorByConversation = Self.keyedByConversationID(try container.decodeIfPresent([String: String].self, forKey: .scrollAnchorByConversation) ?? [:])
        self.lastReadMessageIDByConversation = Self.keyedByConversationID(try container.decodeIfPresent([String: String].self, forKey: .lastReadMessageIDByConversation) ?? [:])
        self.latestMessageByAgent = try container.decodeIfPresent([String: BridgeMessage].self, forKey: .latestMessageByAgent) ?? [:]
        self.automations = try container.decodeIfPresent([BridgeAutomation].self, forKey: .automations) ?? []
        self.fileWatchSupported = try container.decodeIfPresent(Bool.self, forKey: .fileWatchSupported) ?? false
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
    }

    private static func keyedByConversationID<Value>(_ saved: [String: Value]) -> [String: Value] {
        Dictionary(saved.map { key, value in
            (key.lastIndex(of: "#").map { String(key[key.index(after: $0)...]) } ?? key, value)
        }, uniquingKeysWith: { first, _ in first })
    }

    mutating func clearLoadedContent() {
        agents = []
        selectedAgentID = nil
        selectedChannelID = nil
        catchUp = nil
        messagesByAgent = [:]
        pendingTurns = []
        scrollAnchorByConversation = [:]
        lastReadMessageIDByConversation = [:]
        latestMessageByAgent = [:]
        automations = []
        fileWatchSupported = false
        threads = threads.filter { hasSavedWork(in: $0.key) }
    }

    mutating func openConversations(of bridge: String) {
        let owner = conversationsBridgeURL ?? bridgeURL
        conversationsBridgeURL = bridge
        guard let owner, owner != bridge else { return }
        if !draftsByConversation.isEmpty || !pendingRetriesByConversation.isEmpty {
            unsentWorkByBridge[owner] = BridgeUnsentWork(
                drafts: draftsByConversation, retries: pendingRetriesByConversation, threads: threads
            )
        }
        let restored = unsentWorkByBridge.removeValue(forKey: bridge)
        draftsByConversation = restored?.drafts ?? [:]
        pendingRetriesByConversation = restored?.retries ?? [:]
        threads = restored?.threads ?? [:]
        clearLoadedContent()
    }

    func chosenChannelID(agentID: String) -> String? {
        guard selectedAgentID == agentID, let selectedChannelID,
              let agent = agents.first(where: { $0.id == agentID }),
              agent.channels.dropFirst().contains(where: { $0.id == selectedChannelID }) else { return nil }
        return selectedChannelID
    }
}

actor BridgeLocalStore {
    nonisolated let state: BridgeState
    private let fileURL: URL
    private var snapshot: BridgeCacheSnapshot
    private var revision = 0
    private var hasUnsavedChanges = false

    init(directory: URL? = nil, fileName: String = "bridge-cache.json") {
        let dir: URL
        if let directory {
            dir = directory
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            dir = support.appendingPathComponent("MobileDesk", isDirectory: true)
        }
        self.fileURL = dir.appendingPathComponent(fileName)
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(BridgeCacheSnapshot.self, from: data) {
            self.snapshot = decoded
        } else {
            self.snapshot = BridgeCacheSnapshot()
        }
        self.state = BridgeState(snapshot)
    }

    func current() -> BridgeCacheSnapshot {
        snapshot
    }

    func update(_ mutate: @Sendable (inout BridgeCacheSnapshot) -> Void) async throws {
        var next = snapshot
        mutate(&next)
        guard next != snapshot || hasUnsavedChanges else { return }
        next.updatedAt = Date()
        snapshot = next
        revision += 1
        let result = Result { try save() }
        hasUnsavedChanges = (try? result.get()) == nil
        await state.receive(next, revision: revision)
        try result.get()
    }

    private func save() throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(snapshot)
        #if os(iOS)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: fileURL, options: [.atomic])
        #endif
    }

    func clearGrant() async throws {
        defer { NotificationCenter.default.post(name: .bridgeGrantCleared, object: nil) }
        try await update { state in
            state.grantVersion = nil
            state.clearLoadedContent()
        }
    }
}
