import Foundation

struct BridgeTaskFinishedEvent: Codable, Sendable, Equatable {
    let seq: UInt64?
    let eventID: String
    let source: String
    let kind: String
    let agentID: String
    let agentName: String
    let channelID: String?
    let turnID: String?
    let title: String
    let summary: String

    private enum CodingKeys: String, CodingKey {
        case seq
        case eventID = "event_id"
        case source
        case kind
        case agentID = "agent_id"
        case agentName = "agent_name"
        case channelID = "channel_id"
        case turnID = "turn_id"
        case title
        case summary
    }

    init(
        seq: UInt64? = nil,
        eventID: String,
        source: String,
        kind: String,
        agentID: String,
        agentName: String,
        channelID: String? = nil,
        turnID: String? = nil,
        title: String = "",
        summary: String = ""
    ) {
        self.seq = seq
        self.eventID = eventID
        self.source = source
        self.kind = kind
        self.agentID = agentID
        self.agentName = agentName
        self.channelID = channelID
        self.turnID = turnID
        self.title = title
        self.summary = summary
    }

    static func sanitizeField(_ raw: String, maxUTF8Bytes: Int = 180) -> String {
        var cleaned = raw.replacingOccurrences(
            of: #"\[\[mobiledesk:[^\]]*\]\]"#,
            with: "",
            options: .regularExpression
        )
        cleaned = cleaned.unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t" }
            .map(String.init)
            .joined()
        let flattened = cleaned
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard flattened.utf8.count > maxUTF8Bytes else { return flattened }
        var bytes = 0
        var out = ""
        for ch in flattened {
            let len = String(ch).utf8.count
            if bytes + len > maxUTF8Bytes { break }
            out.append(ch)
            bytes += len
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct BridgeTaskEventLineDecoder: Sendable {
    private var buffer: [UInt8] = []

    mutating func append(_ byte: UInt8) -> String? {
        if byte == 0x0A {
            if buffer.last == 0x0D {
                buffer.removeLast()
            }
            let line = String(decoding: buffer, as: UTF8.self)
            buffer.removeAll(keepingCapacity: true)
            return line
        }
        buffer.append(byte)
        return nil
    }

    mutating func flush() -> String? {
        guard !buffer.isEmpty else { return nil }
        if buffer.last == 0x0D {
            buffer.removeLast()
        }
        let line = String(decoding: buffer, as: UTF8.self)
        buffer.removeAll(keepingCapacity: false)
        return line
    }
}

struct BridgeTaskEventSSEParser: Sendable {
    private(set) var lastEventID: UInt64?
    private var currentID: String?
    private var currentEvent: String?
    private var dataLines: [String] = []

    mutating func feedLine(_ rawLine: String) -> BridgeTaskFinishedEvent? {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        if line.isEmpty {
            return dispatch()
        }
        if line.hasPrefix(":") {
            return nil
        }
        let field: String
        let value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            var rest = line[line.index(after: colon)...]
            if rest.first == " " {
                rest = rest.dropFirst()
            }
            value = String(rest)
        } else {
            field = line
            value = ""
        }
        switch field {
        case "id":
            currentID = value
        case "event":
            currentEvent = value
        case "data":
            dataLines.append(value)
        default:
            break
        }
        return nil
    }

    mutating func finish() -> BridgeTaskFinishedEvent? {
        dispatch()
    }

    private mutating func dispatch() -> BridgeTaskFinishedEvent? {
        let idString = currentID
        let eventName = currentEvent
        let payloadLines = dataLines
        currentID = nil
        currentEvent = nil
        dataLines.removeAll(keepingCapacity: true)

        if let idString, let parsed = UInt64(idString) {
            lastEventID = parsed
        }
        guard !payloadLines.isEmpty else { return nil }
        if let eventName, eventName != "task_finished" {
            return nil
        }
        let raw = payloadLines.joined(separator: "\n")
        guard let data = raw.data(using: .utf8),
              let event = try? JSONDecoder().decode(BridgeTaskFinishedEvent.self, from: data) else {
            return nil
        }
        if let seq = event.seq {
            lastEventID = seq
        }
        return event
    }
}

extension BridgeClient {
    func makeAuthorizedTaskEventsRequest(
        inCall: Bool = false,
        watchAgentID: String? = nil,
        watchChannelID: String? = nil,
        watchTurnID: String? = nil,
        lastEventID: UInt64? = nil
    ) async throws -> URLRequest {
        let (base, grantVersion) = try await requireGrant()
        var queryItems: [URLQueryItem] = []
        if inCall {
            queryItems.append(URLQueryItem(name: "in_call", value: "1"))
        }
        if let watchAgentID, !watchAgentID.isEmpty, Self.validPathSegment(watchAgentID) {
            queryItems.append(URLQueryItem(name: "watch_agent", value: watchAgentID))
        }
        if let watchChannelID, !watchChannelID.isEmpty {
            queryItems.append(URLQueryItem(name: "watch_channel", value: watchChannelID))
        }
        if let watchTurnID, !watchTurnID.isEmpty {
            queryItems.append(URLQueryItem(name: "watch_turn", value: watchTurnID))
        }
        var request = try buildRequest(
            base: base,
            method: "GET",
            path: "/api/mobile/v1/events",
            queryItems: queryItems,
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

    func openTaskEventStream(
        inCall: Bool = false,
        watchAgentID: String? = nil,
        watchChannelID: String? = nil,
        watchTurnID: String? = nil,
        lastEventID: UInt64? = nil
    ) async throws -> (Int, AsyncThrowingStream<UInt8, Error>) {
        let request = try await makeAuthorizedTaskEventsRequest(
            inCall: inCall,
            watchAgentID: watchAgentID,
            watchChannelID: watchChannelID,
            watchTurnID: watchTurnID,
            lastEventID: lastEventID
        )
        if usesCustomTransport {
            let (data, response) = try await transport(request)
            guard let http = response as? HTTPURLResponse else {
                throw BridgeError.invalidResponse
            }
            let stream = AsyncThrowingStream<UInt8, Error> { continuation in
                for byte in data {
                    continuation.yield(byte)
                }
                continuation.finish()
            }
            return (http.statusCode, stream)
        }
        let (bytes, response) = try await BridgeClient.streamSession.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw BridgeError.invalidResponse
        }
        let stream = AsyncThrowingStream<UInt8, Error> { continuation in
            let task = Task {
                do {
                    for try await byte in bytes {
                        continuation.yield(byte)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
        return (http.statusCode, stream)
    }

    func ackTaskEvent(id: String) async {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 256 else { return }
        guard let body = try? JSONSerialization.data(withJSONObject: ["id": trimmed]) else { return }
        _ = try? await sendAuthorized(
            method: "POST",
            path: "/api/mobile/v1/events/ack",
            jsonBody: body,
            retryOnServiceUnavailable: false
        )
    }
}
