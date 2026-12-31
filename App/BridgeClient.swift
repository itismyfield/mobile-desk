import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Observation)
import Observation
#endif
#if canImport(Security)
import Security
#endif

struct BridgeFailure: Decodable {
    let error: String
    let message: String?
}

enum BridgeError: Error, Equatable, Sendable {
    case invalidURL
    case notPaired
    case unauthorized
    case forbidden
    case notFound
    case pairingPending
    case conflict
    case payloadTooLarge
    case rateLimited
    case ownerSessionRequired(action: String)
    case invalidInput
    case serverRejected(status: Int, message: String?)
    case invalidResponse
    case storageFailed
    case sendFailed
    case deliveryUnknown
    case timedOut
    case unreachable
    case serviceUnavailable
    case unavailable

    var isTransportOffline: Bool {
        switch self {
        case .unreachable, .timedOut:
            return true
        default:
            return false
        }
    }
}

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

struct ChatNavigationTarget: Equatable, Sendable {
    let agentID: String
    let channelID: String?
}

#if canImport(Observation)
@MainActor
@Observable
final class ChatNavigationRouter {
    var pendingTarget: ChatNavigationTarget?
    @ObservationIgnored var appendToDraft: (@MainActor (String, ChatNavigationTarget) async -> Bool)?

    func open(agentID: String, channelID: String? = nil) {
        let trimmedAgent = agentID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAgent.isEmpty else { return }
        let trimmedChannel = channelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingTarget = ChatNavigationTarget(
            agentID: trimmedAgent,
            channelID: trimmedChannel?.isEmpty == true ? nil : trimmedChannel
        )
    }

    func consume() -> ChatNavigationTarget? {
        defer { pendingTarget = nil }
        return pendingTarget
    }
}
#endif

extension Notification.Name {
    static let bridgeGrantCleared = Notification.Name("MobileDeskBridgeGrantCleared")
}

enum BridgeSelectionState: Equatable, Sendable {
    case none
    case ready(agentID: String, channelID: String?)
    case missingAgent(agentID: String)
    case missingChannel(agentID: String, channelID: String)
}

struct BridgePendingRetry: Codable, Sendable, Equatable {
    let originID: String
    let text: String
    let attachmentDigests: [String]
}

struct BridgeAttachmentPayload: Sendable, Equatable, Identifiable {
    static let maxFilenameUTF8Bytes = 120
    private static let maxPreservedExtensionUTF8Bytes = 24
    private static let hashChunkSize = 64 * 1024

    let id: String
    let filename: String
    let mimeType: String
    let fileURL: URL?
    let inlineData: Data?
    let thumbnailData: Data?
    let sizeBytes: Int
    let sha256Hex: String

    init(
        id: String = UUID().uuidString,
        filename: String,
        mimeType: String,
        fileURL: URL,
        thumbnailData: Data? = nil
    ) throws {
        let safeName = try Self.sanitizedFilename(filename)
        let cleanMime = mimeType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMime.isEmpty, cleanMime.contains("/"), !cleanMime.contains("\0") else {
            throw BridgeError.invalidInput
        }
        let (size, digestHex) = try Self.streamHashAndSize(of: fileURL)
        guard size > 0 else {
            throw BridgeError.invalidInput
        }
        self.id = id
        self.filename = safeName
        self.mimeType = cleanMime
        self.fileURL = fileURL
        self.inlineData = nil
        self.thumbnailData = thumbnailData
        self.sizeBytes = size
        self.sha256Hex = digestHex
    }

    init(id: String = UUID().uuidString, filename: String, mimeType: String, data: Data) throws {
        let safeName = try Self.sanitizedFilename(filename)
        let cleanMime = mimeType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMime.isEmpty, cleanMime.contains("/"), !cleanMime.contains("\0"), !data.isEmpty else {
            throw BridgeError.invalidInput
        }
        self.id = id
        self.filename = safeName
        self.mimeType = cleanMime
        self.fileURL = nil
        self.inlineData = data
        self.thumbnailData = cleanMime.lowercased().hasPrefix("image/") && data.count <= 256 * 1024 ? data : nil
        self.sizeBytes = data.count
        self.sha256Hex = Self.sha256Hex(of: data)
    }

    private static func streamHashAndSize(of fileURL: URL) throws -> (Int, String) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var total = 0
        #if canImport(CryptoKit)
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: hashChunkSize) ?? Data()
            if chunk.isEmpty { break }
            total += chunk.count
            hasher.update(data: chunk)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (total, hex)
        #else
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: hashChunkSize) ?? Data()
            if chunk.isEmpty { break }
            total += chunk.count
        }
        return (total, "\(total)")
        #endif
    }

    private static func sha256Hex(of data: Data) -> String {
        #if canImport(CryptoKit)
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #else
        "\(data.count)"
        #endif
    }

    static func percentEncodedHeaderFilename(_ filename: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return filename.addingPercentEncoding(withAllowedCharacters: allowed) ?? filename
    }

    private static func truncateUTF8(_ value: String, maxBytes: Int) -> String {
        guard value.utf8.count > maxBytes else { return value }
        var out = ""
        var used = 0
        for ch in value {
            let len = ch.utf8.count
            if used + len > maxBytes {
                break
            }
            out.append(ch)
            used += len
        }
        return out
    }

    static func sanitizedFilename(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\0"),
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw BridgeError.invalidInput
        }
        guard trimmed.utf8.count > maxFilenameUTF8Bytes else {
            return trimmed
        }
        if let dotIndex = trimmed.lastIndex(of: "."), dotIndex > trimmed.startIndex {
            let stem = String(trimmed[..<dotIndex])
            let extWithDot = String(trimmed[dotIndex...])
            let extBody = trimmed[trimmed.index(after: dotIndex)...]
            if !stem.isEmpty, !extBody.isEmpty, extWithDot.utf8.count <= maxPreservedExtensionUTF8Bytes {
                let maxStemBytes = maxFilenameUTF8Bytes - extWithDot.utf8.count
                let cut = truncateUTF8(stem, maxBytes: maxStemBytes)
                let cleaned = cut.trimmingCharacters(in: CharacterSet(charactersIn: "._"))
                let finalStem = cleaned.isEmpty ? cut : cleaned
                guard !finalStem.isEmpty else { throw BridgeError.invalidInput }
                return finalStem + extWithDot
            }
        }
        let fallback = truncateUTF8(trimmed, maxBytes: maxFilenameUTF8Bytes)
        guard !fallback.isEmpty, fallback != ".", fallback != ".." else {
            throw BridgeError.invalidInput
        }
        return fallback
    }

    var fingerprint: String {
        "\(filename)|\(mimeType)|\(sizeBytes)|\(sha256Hex)"
    }

    var isImage: Bool {
        mimeType.lowercased().hasPrefix("image/")
    }

    var rawData: Data? {
        thumbnailData ?? inlineData
    }

    var thumbnailBase64: String? {
        guard isImage, let data = thumbnailData ?? (inlineData.flatMap { $0.count <= 256 * 1024 ? $0 : nil }) else {
            return nil
        }
        return data.base64EncodedString()
    }
}

struct BridgeMessageAttachment: Identifiable, Codable, Sendable, Equatable {
    let id: String
    let filename: String
    let mimeType: String?
    let sizeBytes: Int?
    let url: String?
    let thumbnailBase64: String?

    private enum CodingKeys: String, CodingKey {
        case id, filename, url
        case mimeType = "mime_type"
        case sizeBytes = "size_bytes"
        case thumbnailBase64 = "thumbnail_base64"
    }

    init(
        id: String = UUID().uuidString,
        filename: String,
        mimeType: String? = nil,
        sizeBytes: Int? = nil,
        url: String? = nil,
        thumbnailBase64: String? = nil
    ) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.url = url
        self.thumbnailBase64 = thumbnailBase64
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let filename = try container.decodeIfPresent(String.self, forKey: .filename) ?? "file"
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? "\(filename)-\(UUID().uuidString)"
        self.filename = filename
        self.mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType)
        self.sizeBytes = try container.decodeIfPresent(Int.self, forKey: .sizeBytes)
        self.url = try container.decodeIfPresent(String.self, forKey: .url)
        self.thumbnailBase64 = try container.decodeIfPresent(String.self, forKey: .thumbnailBase64)
    }

    var isImage: Bool {
        if let mime = mimeType?.lowercased(), mime.hasPrefix("image/") {
            return true
        }
        let ext = (filename as NSString).pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "heic", "webp", "gif"].contains(ext)
    }

    var thumbnailData: Data? {
        guard let thumbnailBase64, !thumbnailBase64.isEmpty else { return nil }
        return Data(base64Encoded: thumbnailBase64)
    }
}

struct BridgePairing: Codable, Sendable, Equatable {
    let pairingID: String
    let displayCode: String
    let expiresIn: Int
    let approved: Bool
}

struct BridgeGrant: Codable, Sendable, Equatable {
    let bridgeURL: String
    let grantVersion: String
    let agents: [BridgeAgent]
    let expiresIn: Int
}

struct CatchUpOption: Identifiable, Codable, Sendable, Equatable {
    let ordinal: Int
    let label: String
    let recommended: Bool
    let recommendationPercent: Int?

    var id: Int { ordinal }

    private enum CodingKeys: String, CodingKey {
        case ordinal, label, recommended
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

struct BridgeMessage: Identifiable, Codable, Sendable, Equatable {
    let id: String
    let turnID: String
    let role: String
    let text: String
    let createdAt: String
    let channelID: String?
    let model: String?
    let attachments: [BridgeMessageAttachment]

    private enum CodingKeys: String, CodingKey {
        case id, role, text, model, attachments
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
        attachments: [BridgeMessageAttachment] = []
    ) {
        self.id = id
        self.turnID = turnID
        self.role = role
        self.text = text
        self.createdAt = createdAt
        self.channelID = channelID
        self.model = model
        self.attachments = attachments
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
    }
}

struct BridgeMessagesPage: Codable, Sendable, Equatable {
    let agentID: String
    let messages: [BridgeMessage]
    let nextBefore: String?

    private enum CodingKeys: String, CodingKey {
        case messages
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

struct BridgeCacheSnapshot: Codable, Sendable, Equatable {
    var bridgeURL: String?
    var grantVersion: String?
    var agents: [BridgeAgent] = []
    var selectedAgentID: String?
    var selectedChannelID: String?
    var catchUp: CatchUpFeed?
    var messagesByAgent: [String: [BridgeMessage]] = [:]
    var draftsByConversation: [String: String] = [:]
    var pendingRetriesByConversation: [String: BridgePendingRetry] = [:]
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
        self.grantVersion = try container.decodeIfPresent(String.self, forKey: .grantVersion)
        self.agents = try container.decodeIfPresent([BridgeAgent].self, forKey: .agents) ?? []
        self.selectedAgentID = try container.decodeIfPresent(String.self, forKey: .selectedAgentID)
        self.selectedChannelID = try container.decodeIfPresent(String.self, forKey: .selectedChannelID)
        self.catchUp = try container.decodeIfPresent(CatchUpFeed.self, forKey: .catchUp)
        self.messagesByAgent = try container.decodeIfPresent([String: [BridgeMessage]].self, forKey: .messagesByAgent) ?? [:]
        self.draftsByConversation = try container.decodeIfPresent([String: String].self, forKey: .draftsByConversation) ?? [:]
        self.pendingRetriesByConversation = try container.decodeIfPresent([String: BridgePendingRetry].self, forKey: .pendingRetriesByConversation) ?? [:]
        self.scrollAnchorByConversation = try container.decodeIfPresent([String: String].self, forKey: .scrollAnchorByConversation) ?? [:]
        self.lastReadMessageIDByConversation = try container.decodeIfPresent([String: String].self, forKey: .lastReadMessageIDByConversation) ?? [:]
        self.latestMessageByAgent = try container.decodeIfPresent([String: BridgeMessage].self, forKey: .latestMessageByAgent) ?? [:]
        self.automations = try container.decodeIfPresent([BridgeAutomation].self, forKey: .automations) ?? []
        self.fileWatchSupported = try container.decodeIfPresent(Bool.self, forKey: .fileWatchSupported) ?? false
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
    }
}

protocol BridgeSigningKeyStore: Sendable {
    func loadOrCreateKey() throws -> P256.Signing.PrivateKey
    func resetKey() throws
}

final class KeychainBridgeKeyStore: BridgeSigningKeyStore {
    private static let sharedService = "MobileDesk.bridge.dpop"

    private let legacyService: String
    private let account: String
    private let accessGroup: String?
    private let canCreate: Bool

    init(
        service: String = (Bundle.main.bundleIdentifier ?? "MobileDesk") + ".bridge.dpop",
        account: String = "device-p256-v1",
        accessGroup: String? = KeychainBridgeKeyStore.configuredAccessGroup(),
        canCreate: Bool = true
    ) {
        self.legacyService = service
        self.account = account
        self.accessGroup = accessGroup
        self.canCreate = canCreate
    }

    private static func configuredAccessGroup() -> String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "MobileDeskKeychainGroup") as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("$(") else { return nil }
        return trimmed
    }

    private func sharedQuery() -> [String: Any]? {
        guard let accessGroup else { return nil }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.sharedService,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrSynchronizable as String: false
        ]
    }

    private func legacyQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }

    private func readKey(matching base: [String: Any]) -> (key: P256.Signing.PrivateKey?, status: OSStatus) {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data,
           let key = try? P256.Signing.PrivateKey(rawRepresentation: data) {
            return (key, status)
        }
        return (nil, status)
    }

    private func writeKey(_ key: P256.Signing.PrivateKey, matching base: [String: Any]) -> OSStatus {
        let attrs: [String: Any] = [
            kSecValueData as String: key.rawRepresentation,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let addQuery = base.merging(attrs) { _, new in new }
        return SecItemAdd(addQuery as CFDictionary, nil)
    }

    func loadOrCreateKey() throws -> P256.Signing.PrivateKey {
        if let shared = sharedQuery() {
            let found = readKey(matching: shared)
            if let key = found.key {
                return key
            }
            if !canCreate {
                throw BridgeError.storageFailed
            }
            if found.status == errSecItemNotFound {
                let legacy = readKey(matching: legacyQuery())
                if let legacyKey = legacy.key {
                    _ = writeKey(legacyKey, matching: shared)
                    return legacyKey
                }
                guard legacy.status == errSecItemNotFound else {
                    throw BridgeError.storageFailed
                }
                let created = P256.Signing.PrivateKey()
                let addStatus = writeKey(created, matching: shared)
                if addStatus == errSecSuccess {
                    return created
                }
                if addStatus != errSecMissingEntitlement {
                    throw BridgeError.storageFailed
                }
            } else if found.status != errSecMissingEntitlement {
                throw BridgeError.storageFailed
            }
        } else if !canCreate {
            throw BridgeError.storageFailed
        }

        let legacy = readKey(matching: legacyQuery())
        if let key = legacy.key {
            return key
        }
        guard legacy.status == errSecItemNotFound, canCreate else {
            throw BridgeError.storageFailed
        }
        let created = P256.Signing.PrivateKey()
        let addStatus = writeKey(created, matching: legacyQuery())
        guard addStatus == errSecSuccess else { throw BridgeError.storageFailed }
        return created
    }

    func resetKey() throws {
        var failure: OSStatus?
        if let shared = sharedQuery() {
            let status = SecItemDelete(shared as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound && status != errSecMissingEntitlement {
                failure = status
            }
        }
        let legacyStatus = SecItemDelete(legacyQuery() as CFDictionary)
        if legacyStatus != errSecSuccess && legacyStatus != errSecItemNotFound {
            failure = legacyStatus
        }
        if failure != nil {
            throw BridgeError.storageFailed
        }
    }
}

final class InMemoryBridgeKeyStore: BridgeSigningKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: P256.Signing.PrivateKey?

    init(key: P256.Signing.PrivateKey? = nil) {
        self.key = key
    }

    func loadOrCreateKey() throws -> P256.Signing.PrivateKey {
        lock.lock()
        defer { lock.unlock() }
        if let key { return key }
        let created = P256.Signing.PrivateKey()
        key = created
        return created
    }

    func resetKey() throws {
        lock.lock()
        defer { lock.unlock() }
        key = nil
    }
}

actor BridgeLocalStore {
    private let fileURL: URL
    private var snapshot: BridgeCacheSnapshot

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
    }

    func current() -> BridgeCacheSnapshot {
        snapshot
    }

    func update(_ mutate: @Sendable (inout BridgeCacheSnapshot) -> Void) throws {
        mutate(&snapshot)
        snapshot.updatedAt = Date()
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(snapshot)
        #if os(iOS)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: fileURL, options: [.atomic])
        #endif
    }

    func clearGrant() throws {
        defer { NotificationCenter.default.post(name: .bridgeGrantCleared, object: nil) }
        try update { state in
            state.grantVersion = nil
            state.agents = []
            state.selectedAgentID = nil
            state.selectedChannelID = nil
            state.catchUp = nil
            state.messagesByAgent = [:]
            state.scrollAnchorByConversation = [:]
            state.lastReadMessageIDByConversation = [:]
            state.latestMessageByAgent = [:]
            state.automations = []
            state.fileWatchSupported = false
        }
    }
}

enum BridgeDPoP {
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func coordinates(_ key: P256.Signing.PublicKey) -> (x: String, y: String) {
        let raw = key.rawRepresentation
        return (base64URL(raw.prefix(32)), base64URL(raw.suffix(32)))
    }

    static func header(_ key: P256.Signing.PublicKey, type: String) -> String {
        let (x, y) = coordinates(key)
        let header = #"{"typ":"\#(type)","alg":"ES256","jwk":{"kty":"EC","crv":"P-256","x":"\#(x)","y":"\#(y)"}}"#
        return base64URL(Data(header.utf8))
    }

    static func sign(
        key: P256.Signing.PrivateKey,
        method: String,
        url: URL,
        issuedAt: Int64 = Int64(Date().timeIntervalSince1970),
        jti: UUID = UUID()
    ) throws -> String {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw BridgeError.invalidURL
        }
        comps.query = nil
        comps.fragment = nil
        guard let htu = comps.url?.absoluteString else { throw BridgeError.invalidURL }

        let claimsObj: [String: Any] = [
            "htm": method,
            "htu": htu,
            "iat": issuedAt,
            "jti": jti.uuidString.lowercased()
        ]
        let claimsData = try JSONSerialization.data(withJSONObject: claimsObj, options: [.sortedKeys])
        let signingInput = header(key.publicKey, type: "dpop+jwt") + "." + base64URL(claimsData)
        let signature = try key.signature(for: Data(signingInput.utf8)).rawRepresentation
        return signingInput + "." + base64URL(signature)
    }
}

private final class BridgeNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct BridgeProbePeer: Sendable, Hashable {
    let ip: String
    let dnsName: String

    init(ip: String, dnsName: String = "") {
        self.ip = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        self.dnsName = dnsName.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    }
}

final class BridgeClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    typealias FileUploadTransport = @Sendable (URLRequest, URL) async throws -> (Data, URLResponse)
    typealias NowProvider = @Sendable () -> Int64

    static let shared = BridgeClient()

    static let session = makeSession(resourceTimeout: 120)
    static let uploadSession = makeSession(requestTimeout: 120, resourceTimeout: 0)
    static let streamSession = makeSession(requestTimeout: 300, resourceTimeout: 0)

    private static func makeSession(requestTimeout: TimeInterval = 60, resourceTimeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        return URLSession(configuration: config, delegate: BridgeNoRedirect(), delegateQueue: nil)
    }

    let store: BridgeLocalStore
    let keyStore: BridgeSigningKeyStore
    private let transport: Transport
    private let fileUploadTransport: FileUploadTransport?
    private let usesCustomTransport: Bool
    private let now: NowProvider
    private let retryDelay: Duration

    init(
        store: BridgeLocalStore = BridgeLocalStore(),
        keyStore: BridgeSigningKeyStore = KeychainBridgeKeyStore(),
        now: @escaping NowProvider = { Int64(Date().timeIntervalSince1970) },
        retryDelay: Duration = .seconds(2),
        transport: Transport? = nil,
        fileUploadTransport: FileUploadTransport? = nil
    ) {
        self.store = store
        self.keyStore = keyStore
        self.now = now
        self.retryDelay = retryDelay
        self.usesCustomTransport = transport != nil
        self.transport = transport ?? { try await BridgeClient.session.data(for: $0) }
        self.fileUploadTransport = fileUploadTransport
    }

    static func normalizedBaseURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var comps = URLComponents(string: trimmed, encodingInvalidCharacters: false),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased(), !host.isEmpty,
              comps.user == nil, comps.password == nil,
              comps.query == nil, comps.fragment == nil,
              comps.port.map({ (1...65535).contains($0) }) ?? true
        else { throw BridgeError.invalidURL }
        let isLocalLoopback = host == "127.0.0.1" || host == "localhost"
        guard scheme == "https" || (scheme == "http" && isLocalLoopback) else {
            throw BridgeError.invalidURL
        }
        comps.scheme = scheme
        comps.host = host
        comps.path = ""
        guard let url = comps.url else { throw BridgeError.invalidURL }
        return url
    }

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

    static func resolvedSelectedAgentID(current: String?, available: [BridgeAgent]) -> String? {
        if let current, !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return current
        }
        return available.first?.id
    }

    static func isBridgeHealthResponse(statusCode: Int, data: Data, cacheControl: String?) -> Bool {
        guard statusCode == 404 || statusCode == 401 else { return false }
        let hasNoStore = cacheControl?.lowercased().contains("no-store") == true
        guard hasNoStore,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = obj["error"] as? String else {
            return false
        }
        return (statusCode == 404 && code == "not_found")
            || (statusCode == 401 && code == "unauthorized")
    }

    static func probeBridgeResponders(
        ips: [String],
        port: Int = 8446,
        timeout: TimeInterval = 1.5,
        transport: Transport? = nil
    ) async -> Set<String> {
        await probeBridgeResponders(
            peers: ips.map { BridgeProbePeer(ip: $0) },
            port: port,
            timeout: timeout,
            transport: transport
        )
    }

    static func probeBridgeResponders(
        peers: [BridgeProbePeer],
        port: Int = 8446,
        timeout: TimeInterval = 1.5,
        transport: Transport? = nil
    ) async -> Set<String> {
        var uniqueByIP: [String: BridgeProbePeer] = [:]
        for rawPeer in peers {
            let peer = BridgeProbePeer(ip: rawPeer.ip, dnsName: rawPeer.dnsName)
            guard !peer.ip.isEmpty else { continue }
            if let existing = uniqueByIP[peer.ip], !existing.dnsName.isEmpty {
                continue
            }
            uniqueByIP[peer.ip] = peer
        }
        let uniquePeers = Array(uniqueByIP.values)
        guard !uniquePeers.isEmpty, (1...65535).contains(port) else { return [] }
        let boundedTimeout = max(0.1, min(timeout, 5.0))
        let ownedSession: URLSession?
        let probeTransport: Transport
        if let transport {
            ownedSession = nil
            probeTransport = transport
        } else {
            let probeSession = makeSession(requestTimeout: boundedTimeout, resourceTimeout: boundedTimeout)
            ownedSession = probeSession
            probeTransport = { try await probeSession.data(for: $0) }
        }
        defer { ownedSession?.finishTasksAndInvalidate() }
        return await withTaskGroup(of: String?.self, returning: Set<String>.self) { group in
            for peer in uniquePeers {
                group.addTask {
                    let ok = await probeSinglePeer(
                        peer: peer,
                        port: port,
                        timeout: boundedTimeout,
                        transport: probeTransport
                    )
                    return ok ? peer.ip : nil
                }
            }
            var responding = Set<String>()
            for await matched in group {
                if let matched {
                    responding.insert(matched)
                }
            }
            return responding
        }
    }

    private static func probeHealthURL(
        _ url: URL,
        timeout: TimeInterval,
        transport: @escaping Transport
    ) async -> Bool {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.httpShouldHandleCookies = false
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await transport(req)
            guard let http = response as? HTTPURLResponse else { return false }
            let cacheControl = http.value(forHTTPHeaderField: "Cache-Control")
            return isBridgeHealthResponse(
                statusCode: http.statusCode,
                data: data,
                cacheControl: cacheControl
            )
        } catch {
            return false
        }
    }

    private static func probeSinglePeer(
        peer: BridgeProbePeer,
        port: Int,
        timeout: TimeInterval,
        transport: @escaping Transport
    ) async -> Bool {
        var urls: [URL] = []
        if !peer.dnsName.isEmpty {
            var httpsComps = URLComponents()
            httpsComps.scheme = "https"
            httpsComps.host = peer.dnsName
            httpsComps.port = port
            httpsComps.path = "/health"
            if let url = httpsComps.url {
                urls.append(url)
            }
        }
        let hostForIP = (peer.ip.contains(":") && !peer.ip.hasPrefix("[")) ? "[\(peer.ip)]" : peer.ip
        var httpComps = URLComponents()
        httpComps.scheme = "http"
        httpComps.host = hostForIP
        httpComps.port = port
        httpComps.path = "/health"
        if let url = httpComps.url {
            urls.append(url)
        }
        guard !urls.isEmpty else { return false }
        let probeURLs = urls

        return await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            group.addTask {
                for url in probeURLs {
                    if Task.isCancelled { return false }
                    if await probeHealthURL(url, timeout: timeout, transport: transport) {
                        return true
                    }
                }
                return false
            }
            group.addTask {
                let ns = UInt64(timeout * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
                return false
            }

            let matched = await group.next() ?? false
            group.cancelAll()
            return matched
        }
    }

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

    func startPairing(bridgeURL: String) async throws -> BridgePairing {
        let base = try Self.normalizedBaseURL(bridgeURL)
        struct Body: Decodable {
            let pairing_id: String
            let display_code: String
            let expires_in: Int
        }
        let (data, status) = try await send(base: base, method: "POST", path: "/api/mobile/v1/pairings", grantVersion: nil, jsonBody: nil)
        guard status == 201, let decoded = try? JSONDecoder().decode(Body.self, from: data) else {
            throw mapFailure(status: status, data: data)
        }
        try? await store.update { state in
            state.bridgeURL = base.absoluteString
        }
        return BridgePairing(
            pairingID: decoded.pairing_id,
            displayCode: decoded.display_code,
            expiresIn: decoded.expires_in,
            approved: false
        )
    }

    func checkPairingStatus(bridgeURL: String, pairingID: String, displayCode: String) async throws -> BridgePairing {
        let base = try Self.normalizedBaseURL(bridgeURL)
        struct Body: Decodable {
            let pairing_id: String
            let state: String
            let expires_in: Int
        }
        let (data, status) = try await send(
            base: base, method: "GET", path: "/api/mobile/v1/pairings/\(pairingID)",
            grantVersion: nil, jsonBody: nil, retryOnServiceUnavailable: false
        )
        guard (status == 200 || status == 202), let decoded = try? JSONDecoder().decode(Body.self, from: data) else {
            throw mapFailure(status: status, data: data)
        }
        return BridgePairing(
            pairingID: decoded.pairing_id,
            displayCode: displayCode,
            expiresIn: decoded.expires_in,
            approved: decoded.state == "approved" && status == 200
        )
    }

    func cancelPairing(bridgeURL: String, pairingID: String) async throws {
        let base = try Self.normalizedBaseURL(bridgeURL)
        let (data, status) = try await send(
            base: base, method: "DELETE", path: "/api/mobile/v1/pairings/\(pairingID)",
            grantVersion: nil, jsonBody: nil, retryOnServiceUnavailable: false
        )
        guard status == 200 else {
            throw mapFailure(status: status, data: data)
        }
    }

    func redeemPairing(bridgeURL: String, pairingID: String) async throws -> BridgeGrant {
        let base = try Self.normalizedBaseURL(bridgeURL)
        let (data, status) = try await send(base: base, method: "POST", path: "/api/mobile/v1/pairings/\(pairingID)/redeem", grantVersion: nil, jsonBody: nil)
        guard status == 200 else {
            throw mapFailure(status: status, data: data)
        }
        let grant = try decodeGrant(data: data, bridgeURL: base.absoluteString)
        try await store.update { state in
            state.bridgeURL = grant.bridgeURL
            state.grantVersion = grant.grantVersion
            state.agents = grant.agents
            Self.pruneInaccessibleState(&state)
            if state.selectedAgentID == nil || !grant.agents.contains(where: { $0.id == state.selectedAgentID }) {
                state.selectedAgentID = grant.agents.first?.id
                state.selectedChannelID = grant.agents.first?.channels.first?.id
            } else if let selected = grant.agents.first(where: { $0.id == state.selectedAgentID }),
                      state.selectedChannelID == nil {
                state.selectedChannelID = selected.channels.first?.id
            }
        }
        return grant
    }

    func clearLocalSession() async {
        try? await store.clearGrant()
    }

    func revokeGrant() async throws {
        let granted = try? await requireGrant()
        var remoteError: Error?
        if let (base, grantVersion) = granted {
            do {
                let (data, status) = try await send(
                    base: base,
                    method: "DELETE",
                    path: "/api/mobile/v1/grant",
                    grantVersion: grantVersion,
                    jsonBody: nil,
                    retryOnServiceUnavailable: false
                )
                if status != 200 {
                    remoteError = mapFailure(status: status, data: data)
                }
            } catch BridgeError.serviceUnavailable {
                throw BridgeError.serviceUnavailable
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw error
            } catch {
                remoteError = error
            }
        }
        try? await store.clearGrant()
        try? keyStore.resetKey()
        if let remoteError {
            throw remoteError
        }
    }

    func fetchAgents(retryOnServiceUnavailable: Bool = true) async throws -> [BridgeAgent] {
        let (base, expectedGrantVersion) = try await requireGrant()
        let (data, status) = try await send(
            base: base, method: "GET", path: "/api/mobile/v1/agents",
            grantVersion: nil, jsonBody: nil, retryOnServiceUnavailable: retryOnServiceUnavailable
        )
        guard status == 200 else {
            throw await handleFailure(status: status, data: data)
        }
        let grant = try decodeGrant(data: data, bridgeURL: base.absoluteString)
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
        return grant.agents
    }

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

    private static func validPathSegment(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.contains("/") && !trimmed.contains("\\") && !trimmed.contains("..")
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

    func fetchMessages(agentID: String, limit: Int = 20, before: String? = nil, channelID: String? = nil, caching: Bool = true) async throws -> BridgeMessagesPage {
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
            let err = await handleFailure(status: status, data: data)
            if err == .forbidden || err == .notFound {
                let key = Self.conversationKey(agentID: agentID, channelID: channelID)
                try? await store.update { state in
                    state.messagesByAgent.removeValue(forKey: key)
                    state.draftsByConversation.removeValue(forKey: key)
                    state.scrollAnchorByConversation.removeValue(forKey: key)
                    state.pendingRetriesByConversation.removeValue(forKey: key)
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
        if caching, before == nil {
            let key = Self.conversationKey(agentID: agentID, channelID: channelID)
            try? await store.update { state in
                guard state.grantVersion == grantVersion else { return }
                let allowed = Self.allowedConversationKeys(for: state.agents)
                guard allowed.contains(key) else { return }
                state.messagesByAgent[key] = page.messages
            }
        }
        return page
    }

    private struct UploadedAttachmentReceipt: Decodable {
        let attachmentID: String
        let filename: String
        let mimeType: String
        let sha256: String

        private enum CodingKeys: String, CodingKey {
            case attachmentID = "attachment_id"
            case filename
            case mimeType = "mime_type"
            case sha256
        }
    }

    private func uploadAttachment(
        base: URL,
        grantVersion: String,
        agentID: String,
        originID: String,
        index: Int,
        item: BridgeAttachmentPayload,
        verifyStoreGrant: Bool = true
    ) async throws -> UploadedAttachmentReceipt {
        let safeFilename = try BridgeAttachmentPayload.sanitizedFilename(item.filename)
        let encodedName = BridgeAttachmentPayload.percentEncodedHeaderFilename(safeFilename)
        let path = "/api/mobile/v1/agents/\(agentID)/attachments"
        let retries = 3
        for attempt in 0...retries {
            try Task.checkCancellation()
            var request = try buildRequest(
                base: base,
                method: "POST",
                path: path,
                grantVersion: grantVersion,
                jsonBody: nil,
                timeoutInterval: 120
            )
            request.setValue(item.mimeType, forHTTPHeaderField: "Content-Type")
            request.setValue(originID, forHTTPHeaderField: "mobile-origin-id")
            request.setValue(String(index), forHTTPHeaderField: "mobile-attachment-index")
            request.setValue(encodedName, forHTTPHeaderField: "mobile-attachment-name")
            request.setValue(String(item.sizeBytes), forHTTPHeaderField: "Content-Length")

            let (data, response): (Data, URLResponse)
            do {
                if let fileURL = item.fileURL {
                    if let fileUploadTransport {
                        (data, response) = try await fileUploadTransport(request, fileURL)
                    } else if usesCustomTransport {
                        request.httpBodyStream = InputStream(url: fileURL)
                        (data, response) = try await transport(request)
                    } else {
                        #if os(Linux)
                        request.httpBodyStream = InputStream(url: fileURL)
                        (data, response) = try await BridgeClient.uploadSession.data(for: request)
                        #else
                        (data, response) = try await BridgeClient.uploadSession.upload(for: request, fromFile: fileURL)
                        #endif
                    }
                } else if let inlineData = item.inlineData {
                    request.httpBody = inlineData
                    (data, response) = try await transport(request)
                } else {
                    throw BridgeError.invalidInput
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw urlError
            } catch let urlError as URLError where urlError.code == .timedOut || urlError.code == .networkConnectionLost {
                throw BridgeError.timedOut
            } catch {
                throw BridgeError.unreachable
            }
            guard let http = response as? HTTPURLResponse else {
                throw BridgeError.invalidResponse
            }
            if http.statusCode == 503 {
                guard attempt < retries else { throw BridgeError.serviceUnavailable }
                try await Task.sleep(for: retryDelay)
                if verifyStoreGrant, await store.current().grantVersion != grantVersion {
                    throw BridgeError.notPaired
                }
                continue
            }
            guard http.statusCode == 200 || http.statusCode == 201 else {
                throw await handleFailure(status: http.statusCode, data: data)
            }
            guard let receipt = try? JSONDecoder().decode(UploadedAttachmentReceipt.self, from: data) else {
                throw BridgeError.invalidResponse
            }
            return receipt
        }
        throw BridgeError.serviceUnavailable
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
        attachments: [BridgeAttachmentPayload] = []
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
            persistOptimistic: true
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
        persistOptimistic: Bool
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
            let turnKey = receipt.turnID.flatMap { $0.isEmpty ? nil : $0 } ?? receipt.originID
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
                var existing = state.messagesByAgent[key] ?? []
                if !existing.contains(where: { $0.id == optimistic.id }) {
                    existing.append(optimistic)
                    state.messagesByAgent[key] = existing
                }
            }
        }
        return receipt
    }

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

    func makeAuthorizedStreamRequest(path: String, lastEventID: UInt64?) async throws -> URLRequest {
        let (base, grantVersion) = try await requireGrant()
        var request = try buildRequest(
            base: base,
            method: "GET",
            path: path,
            grantVersion: grantVersion,
            accept: "text/event-stream",
            jsonBody: nil,
            timeoutInterval: 300
        )
        if let lastEventID {
            request.setValue(String(lastEventID), forHTTPHeaderField: "Last-Event-ID")
        }
        return request
    }

    func sendAuthorized(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        jsonBody: Data? = nil,
        retryOnServiceUnavailable: Bool = true
    ) async throws -> (Data, Int) {
        let (base, grantVersion) = try await requireGrant()
        return try await send(
            base: base,
            method: method,
            path: path,
            queryItems: queryItems,
            grantVersion: grantVersion,
            jsonBody: jsonBody,
            retryOnServiceUnavailable: retryOnServiceUnavailable
        )
    }

    private func requireGrant() async throws -> (URL, String) {
        let snapshot = await store.current()
        guard let rawURL = snapshot.bridgeURL, let version = snapshot.grantVersion, !version.isEmpty else {
            throw BridgeError.notPaired
        }
        return (try Self.normalizedBaseURL(rawURL), version)
    }

    private func decodeGrant(data: Data, bridgeURL: String) throws -> BridgeGrant {
        struct RawGrant: Decodable {
            let agents: [String]
            let agent_details: [BridgeAgent]?
            let grant_version: String
            let expires_in: Int
        }
        guard let decoded = try? JSONDecoder().decode(RawGrant.self, from: data) else {
            throw BridgeError.invalidResponse
        }
        let resolvedAgents: [BridgeAgent]
        if let details = decoded.agent_details, !details.isEmpty {
            resolvedAgents = details
        } else {
            resolvedAgents = decoded.agents.map { BridgeAgent(id: $0, name: $0) }
        }
        return BridgeGrant(
            bridgeURL: bridgeURL,
            grantVersion: decoded.grant_version,
            agents: resolvedAgents,
            expiresIn: decoded.expires_in
        )
    }

    private func buildRequest(
        base: URL,
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        grantVersion: String?,
        accept: String = "application/json",
        jsonBody: Data?,
        timeoutInterval: TimeInterval
    ) throws -> URLRequest {
        try Task.checkCancellation()
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw BridgeError.invalidURL
        }
        comps.path = path
        if !queryItems.isEmpty {
            comps.queryItems = queryItems
        }
        guard let url = comps.url else { throw BridgeError.invalidURL }
        let key = try keyStore.loadOrCreateKey()
        let proof = try BridgeDPoP.sign(key: key, method: method, url: url, issuedAt: now())

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutInterval)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue(proof, forHTTPHeaderField: "DPoP")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let grantVersion {
            request.setValue(grantVersion, forHTTPHeaderField: "mobile-grant-version")
        }
        if let jsonBody {
            request.httpBody = jsonBody
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func send(
        base: URL,
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        grantVersion: String?,
        jsonBody: Data?,
        timeoutInterval: TimeInterval = 20,
        retryOnServiceUnavailable: Bool = true,
        verifyStoreGrant: Bool = true
    ) async throws -> (Data, Int) {
        let retries = retryOnServiceUnavailable ? 3 : 0
        for attempt in 0...retries {
            let request = try buildRequest(
                base: base,
                method: method,
                path: path,
                queryItems: queryItems,
                grantVersion: grantVersion,
                jsonBody: jsonBody,
                timeoutInterval: timeoutInterval
            )

            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await transport(request)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw urlError
            } catch let urlError as URLError where urlError.code == .timedOut || urlError.code == .networkConnectionLost {
                throw BridgeError.timedOut
            } catch {
                throw BridgeError.unreachable
            }
            guard let http = response as? HTTPURLResponse else {
                throw BridgeError.invalidResponse
            }
            guard http.statusCode == 503 else { return (data, http.statusCode) }
            guard attempt < retries else { break }
            try await Task.sleep(for: retryDelay)
            if verifyStoreGrant, let grantVersion, await store.current().grantVersion != grantVersion {
                throw BridgeError.notPaired
            }
        }
        throw BridgeError.serviceUnavailable
    }

    func handleFailure(status: Int, data: Data) async -> BridgeError {
        let err = mapFailure(status: status, data: data)
        if err == .unauthorized {
            try? await store.clearGrant()
        }
        return err
    }

    private static let genericErrorCodes: Set<String> = [
        "invalid_request",
        "unauthorized",
        "not_found",
        "rate_limited",
        "upstream_unavailable",
        "internal",
        "pairing_pending",
        "already_approved",
        "origin_conflict",
        "code_mismatch"
    ]

    private func extractServerMessage(from data: Data) -> String? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        for key in ["message", "detail", "reason"] {
            if let text = payload[key] as? String {
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { return clean }
            }
        }
        if let errObj = payload["error"] as? [String: Any],
           let nested = errObj["message"] as? String {
            let clean = nested.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { return clean }
        }
        if let errStr = payload["error"] as? String {
            let clean = errStr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !Self.genericErrorCodes.contains(clean) {
                return clean
            }
        }
        if let raw = payload["raw"] as? String {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                return String(clean.prefix(280))
            }
        }
        return nil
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

    private func mapFailure(status: Int, data: Data) -> BridgeError {
        if status == 502, let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (body["context"] as? [String: Any])?["reason"] as? String == "partial_revoke" {
            return .serverRejected(status: status, message: "partial_revoke")
        }
        let code = try? JSONDecoder().decode(BridgeFailure.self, from: data).error
        switch (status, code) {
        case (403, "owner_session_required"): return .ownerSessionRequired(action: "pair_owner_session")
        case (403, "upstream_denied"): return .unavailable
        case (409, "pairing_pending"): return .pairingPending
        case (502, "upstream_denied"): return .unavailable
        case (502, "delivery_unknown"): return .deliveryUnknown
        case (502, "send_failed"): return .sendFailed
        default: break
        }
        switch status {
        case 400: return .invalidInput
        case 401: return .unauthorized
        case 403: return .forbidden
        case 404: return .notFound
        case 409: return .conflict
        case 413: return .payloadTooLarge
        case 429: return .rateLimited
        case 503: return .serviceUnavailable
        case 502, 504: return .timedOut
        case 200...299: return .invalidResponse
        default: return .unavailable
        }
    }
}
