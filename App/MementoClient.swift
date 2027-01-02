import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Security)
import Security
#endif
#if canImport(CryptoKit)
import CryptoKit
#elseif os(Linux)
import Glibc
#endif

private final class MementoNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

protocol MementoTokenStore {
    func read(endpoint: String) throws -> String
    func save(_ token: String, endpoint: String) throws
}

struct MementoKeychain: MementoTokenStore {
    #if canImport(Security)
    private func query(_ endpoint: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MobileDesk") + ".memento",
            kSecAttrAccount as String: endpoint,
            kSecAttrSynchronizable as String: false
        ]
    }

    func read(endpoint: String) throws -> String {
        var request = query(endpoint)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = item as? Data,
              let token = String(data: data, encoding: .utf8) else { throw MementoError.storage }
        return token
    }

    func save(_ token: String, endpoint: String) throws {
        let key = query(endpoint)
        if token.isEmpty {
            let status = SecItemDelete(key as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw MementoError.storage }
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = key.merging(attributes) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw MementoError.storage }
    }
    #else
    func read(endpoint: String) throws -> String { throw MementoError.storage }
    func save(_ token: String, endpoint: String) throws { throw MementoError.storage }
    #endif
}

struct MementoSettings: Sendable, Equatable {
    static let defaultWorkspace = "mobile-desk-call"
    static let defaultAgentId = "mobile-desk-call"
    private static let legacyWorkspace = "mobile-dive"
    private static let migrationKey = "mementoWorkspaceMigratedV2"
    var endpoint = ""
    var workspace = defaultWorkspace
    var agentId = defaultAgentId
    var token = ""

    static func normalizedWorkspace(_ value: String?) -> String {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? defaultWorkspace : trimmed
    }

    static func normalizedAgentId(_ value: String?) -> String {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? defaultAgentId : trimmed
    }

    static func load(defaults: UserDefaults = .standard, tokens: any MementoTokenStore = MementoKeychain()) throws -> Self {
        #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
        if MementoSample.isOn { return MementoSample.settings }
        #endif
        var settings = Self()
        settings.endpoint = defaults.string(forKey: "mementoEndpoint") ?? ""
        var workspace = normalizedWorkspace(defaults.string(forKey: "mementoWorkspace"))
        var agentId = normalizedAgentId(defaults.string(forKey: "mementoAgentId"))
        if !defaults.bool(forKey: migrationKey) {
            var migrated = false
            if workspace == legacyWorkspace {
                workspace = defaultWorkspace
                defaults.set(workspace, forKey: "mementoWorkspace")
                migrated = true
            }
            if agentId == legacyWorkspace {
                agentId = defaultAgentId
                defaults.set(agentId, forKey: "mementoAgentId")
                migrated = true
            }
            if migrated || defaults.object(forKey: "mementoWorkspace") != nil || defaults.object(forKey: "mementoAgentId") != nil {
                defaults.set(true, forKey: migrationKey)
            }
        }
        settings.workspace = workspace
        settings.agentId = agentId
        if !settings.endpoint.isEmpty {
            settings.token = try tokens.read(endpoint: settings.endpoint)
        }
        return settings
    }

    func save(defaults: UserDefaults = .standard, tokens: any MementoTokenStore = MementoKeychain()) throws {
        #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
        if MementoSample.isOn { return }
        #endif
        let normalizedWorkspace = Self.normalizedWorkspace(workspace)
        let normalizedAgentId = Self.normalizedAgentId(agentId)
        if !endpoint.isEmpty {
            _ = try MementoClient(
                endpoint: endpoint, token: token, workspace: normalizedWorkspace, agentId: normalizedAgentId,
                transport: MementoClient.sendRequest
            )
            try tokens.save(token, endpoint: endpoint)
        } else if let previous = defaults.string(forKey: "mementoEndpoint"), !previous.isEmpty {
            try tokens.save("", endpoint: previous)
        }
        defaults.set(endpoint, forKey: "mementoEndpoint")
        defaults.set(normalizedWorkspace, forKey: "mementoWorkspace")
        defaults.set(normalizedAgentId, forKey: "mementoAgentId")
        defaults.set(true, forKey: Self.migrationKey)
    }

    func client(transport: @escaping MementoClient.Transport = MementoClient.sendRequest) throws -> MementoClient {
        try MementoClient(
            endpoint: endpoint, token: token,
            workspace: Self.normalizedWorkspace(workspace),
            agentId: Self.normalizedAgentId(agentId),
            transport: transport
        )
    }
}

struct MementoNote: Identifiable, Equatable, Sendable {
    struct Kind: RawRepresentable, Hashable, CaseIterable, Sendable {
        let rawValue: String
        static let fact = Self(rawValue: "fact")
        static let preference = Self(rawValue: "preference")
        static let decision = Self(rawValue: "decision")
        static let episode = Self(rawValue: "episode")
        static let allCases = [fact, preference, decision, episode]

        var limit: Int { self == .episode ? 1000 : 300 }
    }

    var id = UUID().uuidString
    var type: Kind
    var topic: String
    var content: String
    var workspace: String?

    var isComplete: Bool {
        !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var tooLong: Bool { content.utf16.count > type.limit }
}

struct MementoRecallResult: Equatable, Sendable {
    let notes: [MementoNote]
    let hasMore: Bool
    var nextCursor: String? = nil
}

struct MementoQueryResult: Equatable, Sendable {
    let notes: [MementoNote]
    let filteredSensitiveCount: Int
    let elapsedMilliseconds: Int
}

enum MementoError: Error, Equatable {
    case storage, invalidEndpoint, unauthorized, unavailable, invalidResponse, unconfirmedWrite, incompleteNote, tooLong, alteredWrite, sensitiveContent, readOnlyWorkspace
    case serverRejected(String)
}

struct MementoClient: Sendable {
    private static let recallLimit = 50
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let endpoint: URL
    private let token: String
    private let workspace: String
    private let agentId: String
    private let transport: Transport

    init(endpoint: String, token: String, workspace: String = MementoSettings.defaultWorkspace,
         agentId: String = MementoSettings.defaultAgentId,
         transport: @escaping Transport) throws {
        guard var parts = URLComponents(string: endpoint, encodingInvalidCharacters: false),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              let host = parts.host, !host.isEmpty,
              parts.port.map({ (1...65535).contains($0) }) ?? true else { throw MementoError.invalidEndpoint }
        parts.scheme = "https"
        parts.host = host.lowercased()
        if parts.path.isEmpty { parts.path = "/" }
        guard let url = parts.url else { throw MementoError.invalidEndpoint }
        guard token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw MementoError.unauthorized }
        self.endpoint = url
        self.token = token
        self.workspace = MementoSettings.normalizedWorkspace(workspace)
        self.agentId = MementoSettings.normalizedAgentId(agentId)
        self.transport = transport
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config, delegate: MementoNoRedirect(), delegateQueue: nil)
    }()

    static func sendRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
        if MementoSample.isOn { return try await MementoSample.shared.answer(request) }
        #endif
        #if os(iOS)
        let (bytes, response) = try await Self.session.bytes(for: request)
        defer { bytes.task.cancel() }
        return (try await read(bytes, response: response, request: request), response)
        #else
        return try await URLSession.shared.data(for: request)
        #endif
    }

    func recall(_ query: String, cursor: String? = nil) async throws -> MementoRecallResult {
        var args: [String: Any] = [
            "pageSize": Self.recallLimit,
            "tokenBudget": 50_000,
            "excludeSeen": false,
            "fields": ["id", "topic", "type", "content", "workspace"]
        ]
        if query.isEmpty {
            args["minImportance"] = 0
        } else {
            args["query"] = query
        }
        if let cursor, !cursor.isEmpty {
            args["cursor"] = cursor
        }
        let result = try await call("recall", args)
        let rawCursor = result["nextCursor"] as? String
        let nextCursor = rawCursor.flatMap { $0.isEmpty ? nil : $0 }
        let hasMore = Self.flag(result["hasMore"])
        guard result["hasMore"] == nil || hasMore != nil else { throw MementoError.invalidResponse }
        let notes = try Self.parseNotes(from: result)
        return MementoRecallResult(notes: notes, hasMore: hasMore ?? (nextCursor != nil), nextCursor: nextCursor)
    }

    func recallForCall() async throws -> [MementoNote] {
        var notes = [MementoNote]()
        var cursor: String?
        var seenCursors = Set<String>()
        while true {
            let page = try await recall("", cursor: cursor)
            if page.notes.isEmpty { break }
            notes += page.notes.filter { $0.workspace == workspace }
            guard page.hasMore, let next = page.nextCursor, seenCursors.insert(next).inserted else { break }
            cursor = next
        }
        return notes
    }

    func recallForQuery(_ text: String, pageSize: Int = 8, timeout: TimeInterval = 15) async throws -> MementoQueryResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return MementoQueryResult(notes: [], filteredSensitiveCount: 0, elapsedMilliseconds: 0)
        }
        let startedAt = ContinuousClock.now
        let args: [String: Any] = [
            "text": trimmed,
            "allWorkspaces": true,
            "excludeSeen": false,
            "pageSize": pageSize,
            "tokenBudget": 50_000,
            "fields": ["id", "topic", "type", "content", "workspace"]
        ]
        let result = try await call("recall", args, timeout: timeout)
        let allNotes = try Self.parseNotes(from: result)
        let safeNotes = allNotes.filter { !Self.containsSensitiveData($0.topic + "\n" + $0.content) }
        let elapsedMs = max(0, Int(startedAt.duration(to: .now) / .milliseconds(1)))
        return MementoQueryResult(
            notes: safeNotes,
            filteredSensitiveCount: allNotes.count - safeNotes.count,
            elapsedMilliseconds: elapsedMs
        )
    }

    private static func parseNotes(from result: [String: Any]) throws -> [MementoNote] {
        guard let fragments = result["fragments"] as? [[String: Any]] else { throw MementoError.invalidResponse }
        return try fragments.map { fragment -> MementoNote in
            guard let id = fragment["id"] as? String, let content = fragment["content"] as? String else {
                throw MementoError.invalidResponse
            }
            let type = MementoNote.Kind(rawValue: fragment["type"] as? String ?? "note")
            return MementoNote(id: id, type: type, topic: fragment["topic"] as? String ?? type.rawValue,
                               content: content, workspace: fragment["workspace"] as? String)
        }
    }

    static func containsSensitiveData(_ text: String) -> Bool {
        CallInstructionAssembler.containsSensitiveData(text)
    }

    func remember(
        _ note: MementoNote, origin: String = "user_stated",
        allowIdempotentReplay: Bool = false, timeout: TimeInterval = 15
    ) async throws {
        guard note.isComplete else { throw MementoError.incompleteNote }
        guard !note.tooLong else { throw MementoError.tooLong }
        guard !Self.containsSensitiveData(note.topic + "\n" + note.content) else { throw MementoError.sensitiveContent }
        let content = try JSONEncoder().encode([note.id, note.type.rawValue, note.topic, note.content, origin])
        let key = try Self.writeDigest(content).map { String(format: "%02x", $0) }.joined()
        let result = try await call("remember", [
            "type": note.type.rawValue, "topic": note.topic, "content": note.content,
            "origin": origin, "idempotencyKey": key
        ], timeout: timeout)
        if !allowIdempotentReplay && origin != "agent_inferred",
           Self.flag(result["idempotent"]) == true {
            throw MementoError.unconfirmedWrite
        }
        let warnings = result["validation_warnings"] as? [String] ?? []
        if result["content_truncated"] is [String: Any] || Self.flag(result["content_truncated"]) == true ||
            warnings.contains(where: { $0 == "contentTruncated" || $0.hasPrefix("sensitive.") }) {
            throw MementoError.alteredWrite
        }
    }

    func forget(_ note: MementoNote) async throws {
        guard note.workspace == workspace else { throw MementoError.readOnlyWorkspace }
        guard !note.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MementoError.incompleteNote }
        _ = try await call("forget", ["id": note.id, "force": true])
    }

    private static func writeDigest(_ content: Data) throws -> [UInt8] {
        #if canImport(CryptoKit)
        return Array(SHA256.hash(data: content))
        #elseif os(Linux)
        guard let library = dlopen("libcrypto.so.3", RTLD_NOW) else { throw MementoError.unavailable }
        defer { dlclose(library) }
        typealias Digest = @convention(c) (UnsafeRawPointer?, Int, UnsafeMutablePointer<UInt8>) -> UnsafeMutablePointer<UInt8>?
        guard let symbol = dlsym(library, "SHA256") else { throw MementoError.unavailable }
        let digest = unsafeBitCast(symbol, to: Digest.self)
        var bytes = [UInt8](repeating: 0, count: 32)
        guard content.withUnsafeBytes({ digest($0.baseAddress, $0.count, &bytes) != nil }) else {
            throw MementoError.unavailable
        }
        return bytes
        #endif
    }

    private func request(_ method: String, body: [String: Any]? = nil,
                         version: String? = nil, session: String? = nil,
                         timeout: TimeInterval = 15) throws -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue(session, forHTTPHeaderField: "MCP-Session-Id")
        if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await transport(request) }
        catch { throw MementoError.unavailable }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.url == endpoint else { throw MementoError.invalidResponse }
        if http.statusCode == 401 || http.statusCode == 403 { throw MementoError.unauthorized }
        return (data, http)
    }

    private func call(_ name: String, _ arguments: [String: Any], timeout: TimeInterval = 15) async throws -> [String: Any] {
        let latest = "2025-11-25"
        let (data, response) = try await send(request("POST", body: [
            "jsonrpc": "2.0", "id": "initialize", "method": "initialize",
            "params": ["protocolVersion": latest, "capabilities": [:], "clientInfo": ["name": "mobile-desk", "version": "1"]]
        ], timeout: timeout))
        let initialized = try rpcResult(data, response, id: "initialize")
        guard let version = initialized["protocolVersion"] as? String,
              [latest, "2025-06-18", "2025-03-26"].contains(version) else { throw MementoError.invalidResponse }
        let session = response.value(forHTTPHeaderField: "MCP-Session-Id")
        if let session, session.isEmpty || !session.utf8.allSatisfy({ (33...126).contains($0) }) {
            throw MementoError.invalidResponse
        }
        guard let capabilities = initialized["capabilities"] as? [String: Any],
              capabilities["tools"] is [String: Any] else { throw MementoError.invalidResponse }
        let result: Result<[String: Any], Error>
        do { result = .success(try await invoke(name, arguments, version: version, session: session, timeout: timeout)) }
        catch { result = .failure(error) }
        if !Task.isCancelled, let session, var deletion = try? request("DELETE", version: version, session: session) {
            deletion.timeoutInterval = 2
            _ = try? await transport(deletion)
        }
        try Task.checkCancellation()
        return try result.get()
    }

    private func invoke(_ name: String, _ arguments: [String: Any],
                        version: String, session: String?, timeout: TimeInterval = 15) async throws -> [String: Any] {
        let (_, notified) = try await send(request("POST", body: [
            "jsonrpc": "2.0", "method": "notifications/initialized"
        ], version: version, session: session, timeout: timeout))
        guard notified.statusCode == 202 else { throw MementoError.unavailable }

        var args = arguments
        args["workspace"] = workspace
        args["agentId"] = agentId
        let toolRequest = try request("POST", body: [
            "jsonrpc": "2.0", "id": "tool", "method": "tools/call", "params": ["name": name, "arguments": args]
        ], version: version, session: session, timeout: timeout)
        let result: [String: Any]
        do {
            let (data, response) = try await send(toolRequest)
            result = try rpcResult(data, response, id: "tool")
        } catch {
            if name == "remember", (error as? MementoError) != .unauthorized { throw MementoError.unconfirmedWrite }
            throw error
        }
        if let isError = result["isError"] {
            guard let flag = Self.flag(isError) else { throw name == "remember" ? MementoError.unconfirmedWrite : .invalidResponse }
            if flag {
                let reason = (result["content"] as? [[String: Any]])?.first?["text"] as? String
                let detail = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw detail.isEmpty ? MementoError.unavailable : MementoError.serverRejected(detail)
            }
        }
        let payload: [String: Any]?
        if let structured = result["structuredContent"] {
            payload = structured as? [String: Any]
        } else if let content = result["content"] as? [[String: Any]], let text = content.first?["text"] as? String {
            payload = Self.object(Data(text.utf8))
        } else {
            payload = nil
        }
        guard let payload, let success = Self.flag(payload["success"]) else {
            throw name == "remember" ? MementoError.unconfirmedWrite : .invalidResponse
        }
        guard success else {
            let detail = (payload["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw detail.isEmpty ? MementoError.unavailable : MementoError.serverRejected(detail)
        }
        return payload
    }

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func flag(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, String(cString: number.objCType) == "c",
              number === NSNumber(value: number.boolValue) else { return nil }
        return number.boolValue
    }

    static func read<Bytes: AsyncSequence>(_ bytes: Bytes, response: URLResponse,
                                           request: URLRequest) async throws -> Data where Bytes.Element == UInt8 {
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return Data() }
        let isStream = response.mimeType?.lowercased() == "text/event-stream"
        let id = isStream ? request.httpBody.flatMap { object($0)?["id"] as? String } : nil
        var packet = Data()
        for try await byte in bytes {
            packet.append(byte)
            guard let id, byte == 10 || byte == 13,
                  packet.suffix(2).elementsEqual([10, 10]) || packet.suffix(2).elementsEqual([13, 13])
                    || packet.suffix(4).elementsEqual([13, 10, 13, 10]) else { continue }
            if streamMessage(packet, id: id) != nil { break }
            packet.removeAll(keepingCapacity: true)
        }
        return packet
    }

    private static func streamMessage(_ data: Data, id: String) -> [String: Any]? {
        guard let stream = String(data: data, encoding: .utf8) else { return nil }
        let normalized = stream.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return normalized.components(separatedBy: "\n\n").dropLast().lazy.compactMap { frame in
            let lines = frame.components(separatedBy: "\n").filter { $0.hasPrefix("data:") }.map { line in
                let value = line.dropFirst(5)
                return value.first == " " ? value.dropFirst() : value
            }
            return Self.object(Data(lines.joined(separator: "\n").utf8))
        }.first { $0["id"] as? String == id }
    }

    private func rpcResult(_ data: Data, _ response: HTTPURLResponse, id: String) throws -> [String: Any] {
        guard response.statusCode == 200 else { throw MementoError.unavailable }
        let message: [String: Any]?
        switch response.mimeType?.lowercased() {
        case "application/json": message = Self.object(data)
        case "text/event-stream": message = Self.streamMessage(data, id: id)
        default: message = nil
        }
        guard let message, message["jsonrpc"] as? String == "2.0", message["id"] as? String == id else {
            throw MementoError.invalidResponse
        }
        if let error = message["error"] {
            guard message["result"] == nil, let error = error as? [String: Any],
                  let code = error["code"], Self.flag(code) == nil, code is Int,
                  let text = error["message"] as? String else { throw MementoError.invalidResponse }
            let detail = text.trimmingCharacters(in: .whitespacesAndNewlines)
            throw detail.isEmpty ? MementoError.unavailable : MementoError.serverRejected(detail)
        }
        guard let result = message["result"] as? [String: Any] else { throw MementoError.invalidResponse }
        return result
    }
}

#if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
actor MementoSample {
    static let isOn: Bool = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-memory-demo") else { return false }
        return arguments.dropFirst(index + 1).first == "sample"
    }()
    static let settings = MementoSettings(endpoint: "https://memory.example/mcp")
    static let shared = MementoSample()

    private struct Note {
        let id: String
        let type: String
        let topic: String
        let content: String
        let workspace: String

        var fields: [String: Any] {
            ["id": id, "type": type, "topic": topic, "content": content, "workspace": workspace]
        }
    }

    private var notes = [Note(id: "sample", type: "fact", topic: "Bike rack", content: "My bike rack number is 731",
                              workspace: MementoSettings.defaultWorkspace)]

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        guard let url = request.url, let body = request.httpBody,
              let message = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw MementoError.invalidResponse }
        func reply(_ status: Int, _ result: [String: Any]? = nil) throws -> (Data, URLResponse) {
            let data = try result.map {
                try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": message["id"] ?? "", "result": $0])
            }
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                 headerFields: ["Content-Type": "application/json"]) else { throw MementoError.invalidResponse }
            return (data ?? Data(), response)
        }
        let params = message["params"] as? [String: Any] ?? [:]
        switch message["method"] as? String {
        case "initialize":
            return try reply(200, ["protocolVersion": params["protocolVersion"] ?? "", "capabilities": ["tools": [String: Any]()]])
        case "tools/call":
            return try reply(200, ["structuredContent": use(params["name"] as? String, params["arguments"] as? [String: Any] ?? [:])])
        default:
            return try reply(202)
        }
    }

    private func use(_ tool: String?, _ arguments: [String: Any]) -> [String: Any] {
        func text(_ key: String) -> String { arguments[key] as? String ?? "" }
        switch tool {
        case "recall":
            let words = text("text").split(separator: " ")
            let found = notes.filter { note in
                words.isEmpty || words.contains { (note.topic + " " + note.content).localizedCaseInsensitiveContains($0) }
            }
            return ["success": true, "fragments": found.map(\.fields), "hasMore": false]
        case "remember":
            notes.append(Note(id: UUID().uuidString, type: text("type"), topic: text("topic"), content: text("content"),
                              workspace: text("workspace")))
        case "forget":
            notes.removeAll { $0.id == text("id") }
        default:
            return ["success": false]
        }
        return ["success": true]
    }
}
#endif
