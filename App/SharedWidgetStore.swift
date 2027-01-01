import Foundation

enum SharedAgentState: String, Codable, Sendable, Equatable {
    case waiting
    case failed
    case stalled
    case working
}

struct SharedAgentEntry: Codable, Sendable, Hashable, Identifiable {
    let id: String
    let name: String
    let channelID: String?
}

struct SharedStatusItem: Codable, Sendable, Hashable, Identifiable {
    static let maxTitleLength = 120

    let id: String
    let agentID: String
    let channelID: String?
    let agentName: String
    let title: String
    let state: SharedAgentState

    init(id: String, agentID: String, channelID: String?, agentName: String, title: String, state: SharedAgentState) {
        self.id = id
        self.agentID = agentID
        self.channelID = channelID
        self.agentName = agentName
        self.title = String(title.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(Self.maxTitleLength))
        self.state = state
    }
}

struct SharedAgentStatusSnapshot: Codable, Sendable, Equatable {
    static let topItemLimit = 3
    static let staleInterval: TimeInterval = 3 * 60 * 60

    let grantVersion: String
    let bridgeURL: String?
    let agents: [SharedAgentEntry]
    let unreadCount: Int
    let pendingDecisionCount: Int
    let workingCount: Int
    private(set) var updatedAtKST: String
    let topItems: [SharedStatusItem]

    init(
        grantVersion: String,
        bridgeURL: String? = nil,
        agents: [SharedAgentEntry],
        unreadCount: Int,
        pendingDecisionCount: Int,
        workingCount: Int,
        updatedAt: Date,
        items: [SharedStatusItem]
    ) {
        self.grantVersion = grantVersion
        self.bridgeURL = bridgeURL
        self.agents = agents
        self.unreadCount = unreadCount
        self.pendingDecisionCount = pendingDecisionCount
        self.workingCount = workingCount
        self.updatedAtKST = Self.timestampFormatter().string(from: updatedAt)
        self.topItems = Array(items.prefix(Self.topItemLimit))
    }

    var updatedAt: Date {
        Self.timestampFormatter().date(from: updatedAtKST) ?? .distantPast
    }

    var staleDate: Date {
        updatedAt.addingTimeInterval(Self.staleInterval)
    }

    func isStale(at now: Date) -> Bool {
        now >= staleDate
    }

    func covers(_ next: Self) -> Bool {
        guard next.updatedAt.timeIntervalSince(updatedAt) < Self.staleInterval / 2 else { return false }
        var aligned = next
        aligned.updatedAtKST = updatedAtKST
        return aligned == self
    }

    func updatedLabel(at now: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.seoul
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = Self.seoul
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = calendar.isDate(updatedAt, inSameDayAs: now) ? "HH:mm" : "M/d HH:mm"
        return formatter.string(from: updatedAt)
    }

    private static let seoul = TimeZone(identifier: "Asia/Seoul") ?? TimeZone(secondsFromGMT: 9 * 3600)!

    private static func timestampFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = seoul
        return formatter
    }
}

struct SharedAttachment: Codable, Sendable, Hashable {
    let filename: String
    let storedName: String
    let mimeType: String
}

struct SharedHandoffItem: Codable, Sendable, Equatable, Identifiable {
    enum Delivery: String, Codable, Sendable {
        case sendOnOpen
        case draft
    }

    let id: String
    let grantVersion: String
    let createdAt: Date
    let agentID: String
    var channelID: String?
    let agentName: String
    let text: String?
    let url: String?
    let note: String?
    let attachments: [SharedAttachment]
    let delivery: Delivery

    var messageText: String {
        let link = url.flatMap { text?.contains($0) == true ? nil : $0 }
        return [note, text, link]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    static func mergedDraft(existing: String, adding addition: String) -> String {
        guard !addition.isEmpty else { return existing }
        guard !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return addition }
        guard !"\n\n\(existing)\n\n".contains("\n\n\(addition)\n\n") else { return existing }
        return existing + "\n\n" + addition
    }
}

enum SharedWidgetLink: Equatable, Sendable {
    case catchUp
    case agent(id: String, channelID: String?)

    private static let scheme = "mobiledesk"

    var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        switch self {
        case .catchUp:
            components.host = "catch-up"
        case .agent(let id, let channelID):
            components.host = "agent"
            components.queryItems = [URLQueryItem(name: "id", value: id)]
                + (channelID.map { [URLQueryItem(name: "channel", value: $0)] } ?? [])
        }
        return components.url!
    }

    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == Self.scheme else { return nil }
        switch components.host {
        case "catch-up":
            self = .catchUp
        case "agent":
            let query = components.queryItems ?? []
            guard let id = query.first(where: { $0.name == "id" })?.value, !id.isEmpty else { return nil }
            self = .agent(id: id, channelID: query.first { $0.name == "channel" }?.value)
        default:
            return nil
        }
    }
}

struct SharedWidgetStore: Sendable {
    private static let itemFileName = "item.json"

    let directory: URL
    let isShared: Bool

    init(directory: URL, isShared: Bool) {
        self.directory = directory
        self.isShared = isShared
    }

    static func live() -> SharedWidgetStore {
        #if canImport(Darwin)
        if let group = Bundle.main.object(forInfoDictionaryKey: "MobileDeskAppGroup") as? String,
           let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
            return SharedWidgetStore(
                directory: container.appendingPathComponent("MobileDeskShared", isDirectory: true),
                isShared: true
            )
        }
        #endif
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return SharedWidgetStore(
            directory: support.appendingPathComponent("MobileDeskShared", isDirectory: true),
            isShared: false
        )
    }

    private var snapshotURL: URL { directory.appendingPathComponent("status.json") }
    private var queueURL: URL { directory.appendingPathComponent("handoffs", isDirectory: true) }
    private var stagingRootURL: URL { directory.appendingPathComponent("staging", isDirectory: true) }

    @discardableResult
    func saveSnapshot(_ snapshot: SharedAgentStatusSnapshot) throws -> Bool {
        if loadSnapshot()?.covers(snapshot) == true { return false }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try write(snapshot, to: snapshotURL)
        return true
    }

    func loadSnapshot() -> SharedAgentStatusSnapshot? {
        read(SharedAgentStatusSnapshot.self, from: snapshotURL)
    }

    func syncDate(latest: Date?, grantVersion: String) -> Date? {
        if let latest { return latest }
        guard let stored = loadSnapshot(), stored.grantVersion == grantVersion else { return nil }
        return stored.updatedAt
    }

    func clear() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }

    func clear(matchingGrantVersion grantVersion: String) {
        if let snapshot = loadSnapshot(), snapshot.grantVersion == grantVersion {
            try? FileManager.default.removeItem(at: snapshotURL)
        }
        for item in pendingHandoffs() where item.grantVersion == grantVersion {
            try? removeHandoff(id: item.id)
        }
    }

    func makeStagingDirectory(id: String) throws -> URL {
        let url = stagingRootURL.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func discardStaging(id: String) {
        try? FileManager.default.removeItem(at: stagingRootURL.appendingPathComponent(id, isDirectory: true))
    }

    func discardStaging(olderThan cutoff: Date) {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: stagingRootURL, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for entry in entries {
            guard let modified = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified < cutoff else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    func enqueue(_ item: SharedHandoffItem) throws {
        let staging = try makeStagingDirectory(id: item.id)
        try write(item, to: staging.appendingPathComponent(Self.itemFileName))
        try FileManager.default.createDirectory(at: queueURL, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: staging, to: queueURL.appendingPathComponent(item.id, isDirectory: true))
    }

    func updateHandoff(_ item: SharedHandoffItem) throws {
        let itemDirectory = queueURL.appendingPathComponent(item.id, isDirectory: true)
        try write(item, to: itemDirectory.appendingPathComponent(Self.itemFileName))
    }

    func pendingHandoffs() -> [SharedHandoffItem] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: queueURL, includingPropertiesForKeys: nil)) ?? []
        return entries
            .compactMap { read(SharedHandoffItem.self, from: $0.appendingPathComponent(Self.itemFileName)) }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    func attachmentURL(_ attachment: SharedAttachment, in item: SharedHandoffItem) -> URL {
        queueURL.appendingPathComponent(item.id, isDirectory: true).appendingPathComponent(attachment.storedName)
    }

    func stagingAttachmentURL(_ attachment: SharedAttachment, id: String) -> URL {
        stagingRootURL.appendingPathComponent(id, isDirectory: true).appendingPathComponent(attachment.storedName)
    }

    func removeHandoff(id: String) throws {
        try FileManager.default.removeItem(at: queueURL.appendingPathComponent(id, isDirectory: true))
    }

    private func write(_ value: some Encodable, to url: URL) throws {
        let data = try JSONEncoder().encode(value)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    private func read<Value: Decodable>(_ type: Value.Type, from url: URL) -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
