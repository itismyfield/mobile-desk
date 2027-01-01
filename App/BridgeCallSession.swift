import Foundation

struct BridgeCallStartResult: Sendable, Equatable {
    let callID: String
    let agentID: String
    let status: String
}

struct BridgeCallTurnReceipt: Sendable, Equatable {
    let turnID: String?
    let callID: String
    let originID: String
    let steered: Bool
    let stopped: Bool
    let ackText: String?
}

enum BridgeCallEvent: Sendable, Equatable {
    case ack(seq: UInt64?, turnID: String?, originID: String?, text: String)
    case interim(seq: UInt64?, turnID: String?, originID: String?)
    case goal(seq: UInt64?, turnID: String?, originID: String?, text: String)
    case steered(seq: UInt64?, turnID: String?, originID: String?, text: String, ackText: String)
    case answer(seq: UInt64?, turnID: String?, originID: String?, text: String, model: String?, effort: String?)
    case action(seq: UInt64?, turnID: String?, originID: String?, actionID: String, name: String, value: String)
    case stopped(seq: UInt64?, turnID: String?, originID: String?, reason: String?, idle: Bool?)
    case error(seq: UInt64?, turnID: String?, originID: String?, message: String)

    var seq: UInt64? {
        switch self {
        case .ack(let seq, _, _, _),
             .interim(let seq, _, _),
             .goal(let seq, _, _, _),
             .steered(let seq, _, _, _, _),
             .answer(let seq, _, _, _, _, _),
             .action(let seq, _, _, _, _, _),
             .stopped(let seq, _, _, _, _),
             .error(let seq, _, _, _):
            return seq
        }
    }
}

enum BridgeCallStopDetector {
    private static let phrases3: Set<[String]> = [
        ["그만", "해", "줘"],
        ["그만", "해", "줘요"],
        ["그만", "해", "주세요"],
        ["wait", "a", "second"]
    ]

    private static let phrases2: Set<[String]> = [
        ["멈춰", "줘"],
        ["멈춰", "줘요"],
        ["멈춰", "주세요"],
        ["그만", "해"],
        ["그만", "해요"],
        ["그만", "해줘"],
        ["그만", "해주세요"],
        ["그만", "하세요"],
        ["그만해", "줘"],
        ["그만해", "줘요"],
        ["그만해", "주세요"],
        ["그만", "둬"],
        ["그만", "둬요"],
        ["그만", "두세요"],
        ["중지해", "줘"],
        ["중지해", "줘요"],
        ["중지해", "주세요"],
        ["중지", "해"],
        ["중지", "해줘"],
        ["중지", "해주세요"],
        ["중단해", "줘"],
        ["중단해", "줘요"],
        ["중단해", "주세요"],
        ["중단", "해"],
        ["중단", "해줘"],
        ["중단", "해주세요"],
        ["취소해", "줘"],
        ["취소해", "줘요"],
        ["취소해", "주세요"],
        ["취소", "해"],
        ["취소", "해줘"],
        ["취소", "해주세요"],
        ["하지", "마"],
        ["하지", "마요"],
        ["하지", "마세요"],
        ["stop", "it"],
        ["stop", "please"],
        ["please", "stop"],
        ["hold", "on"],
        ["cancel", "it"]
    ]

    private static let phrases1: Set<String> = [
        "멈춰", "멈춰요", "멈춰줘", "멈춰줘요", "멈춰주세요", "멈추세요", "멈춰라",
        "그만", "그만요", "그만해", "그만해요", "그만해줘", "그만해주세요", "그만하세요",
        "그만둬", "그만둬요", "그만두세요",
        "잠깐", "잠깐만", "잠깐만요", "잠깐요", "잠시만", "잠시만요",
        "스톱", "스탑",
        "중지", "중지해", "중지해줘", "중지해주세요", "중지하세요",
        "중단", "중단해", "중단해줘", "중단해주세요", "중단하세요",
        "취소", "취소해", "취소해줘", "취소해주세요", "취소하세요",
        "하지마", "하지마요", "하지마세요",
        "stop", "wait", "cancel", "abort"
    ]

    private static let fillers: Set<String> = [
        "아니", "아니요", "아", "어", "야", "저기", "저기요", "자", "에이", "제발",
        "일단", "지금", "바로", "당장", "그냥", "거기", "거기서", "좀", "됐어", "됐어요",
        "no", "hey", "um", "uh", "please", "just", "now"
    ]

    private static let delimiters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: ".!?,~…\"'()[]"))

    private static func isStopClause(_ clause: String) -> Bool {
        let words = clause
            .components(separatedBy: delimiters)
            .filter { !$0.isEmpty }
            .map { $0.lowercased() }
        guard !words.isEmpty else { return false }
        var index = 0
        var sawStop = false
        while index < words.count {
            if index + 3 <= words.count && phrases3.contains(Array(words[index..<(index + 3)])) {
                sawStop = true
                index += 3
            } else if index + 2 <= words.count && phrases2.contains(Array(words[index..<(index + 2)])) {
                sawStop = true
                index += 2
            } else if phrases1.contains(words[index]) {
                sawStop = true
                index += 1
            } else if fillers.contains(words[index]) {
                index += 1
            } else {
                return false
            }
        }
        return sawStop
    }

    static func isStopUtterance(_ text: String) -> Bool {
        if isStopClause(text) {
            return true
        }
        let segments = text.split(whereSeparator: { ".!?…\n".contains($0) })
        for raw in segments.reversed() {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return isStopClause(trimmed)
            }
        }
        return false
    }
}

enum CallAcknowledgement {
    private static let words: Set<String> = [
        "응", "응응", "어", "음", "네", "네네", "예", "넵", "넹", "그래", "그래그래", "그래요",
        "알겠어", "알겠어요", "알겠습니다", "알았어", "알았어요", "오케이", "오키", "좋아", "좋아요",
        "맞아", "맞아요", "그렇구나", "그렇군요", "아하", "고마워", "고마워요", "계속", "계속해", "계속해요",
        "계속해줘", "계속해주세요",
        "ok", "okay", "yeah", "yes", "yep", "sure", "right", "alright", "cool", "thanks"
    ]
    private static let phrases: Set<String> = [
        "계속 해", "계속 해줘", "계속 해 줘", "계속해 줘", "계속해 주세요",
        "got it", "i see", "go on", "go ahead", "keep going", "thank you"
    ]

    static func matches(_ text: String) -> Bool {
        let tokens = text.lowercased().split { $0.isWhitespace || $0.isPunctuation }.map(String.init)
        guard !tokens.isEmpty else { return false }
        return tokens.allSatisfy(words.contains) || phrases.contains(tokens.joined(separator: " "))
    }
}

struct BridgeSSEByteLineDecoder: Sendable {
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

struct BridgeSSEParser: Sendable {
    private(set) var lastEventID: UInt64?
    private var currentID: String?
    private var currentEvent: String?
    private var dataLines: [String] = []

    mutating func feedLine(_ rawLine: String) -> BridgeCallEvent? {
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

    mutating func finish() -> BridgeCallEvent? {
        dispatch()
    }

    private mutating func dispatch() -> BridgeCallEvent? {
        let idString = currentID
        let eventName = currentEvent
        let payloadLines = dataLines
        currentID = nil
        currentEvent = nil
        dataLines.removeAll(keepingCapacity: true)

        guard !payloadLines.isEmpty else { return nil }
        let seq = idString.flatMap { UInt64($0.trimmingCharacters(in: .whitespaces)) }
        if let seq {
            lastEventID = seq
        }
        let payloadText = payloadLines.joined(separator: "\n")
        guard let data = payloadText.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let kind = eventName ?? (json["type"] as? String) ?? ""
        let turnID = json["turn_id"] as? String
        let originID = json["origin_id"] as? String
        func spoken(_ key: String) -> String? { (json[key] as? String).map(CallMarker.removed) }

        switch kind {
        case "ack":
            guard let text = spoken("text"), !text.isEmpty else { return nil }
            return .ack(seq: seq, turnID: turnID, originID: originID, text: text)
        case "interim":
            return .interim(seq: seq, turnID: turnID, originID: originID)
        case "goal":
            guard let text = spoken("text"), !text.isEmpty else { return nil }
            return .goal(seq: seq, turnID: turnID, originID: originID, text: text)
        case "steered":
            let text = spoken("text") ?? ""
            let ackText = spoken("ack_text") ?? ""
            return .steered(seq: seq, turnID: turnID, originID: originID, text: text, ackText: ackText)
        case "answer":
            guard let text = spoken("text") else { return nil }
            let model = json["model"] as? String
            let effort = json["effort"] as? String
            return .answer(seq: seq, turnID: turnID, originID: originID, text: text, model: model, effort: effort)
        case "action":
            guard let actionID = json["action_id"] as? String, let name = json["name"] as? String else { return nil }
            return .action(seq: seq, turnID: turnID, originID: originID, actionID: actionID, name: name,
                           value: (json["value"] as? String) ?? "")
        case "stopped":
            let reason = json["reason"] as? String
            let idle = json["idle"] as? Bool
            return .stopped(seq: seq, turnID: turnID, originID: originID, reason: reason, idle: idle)
        case "error":
            let message = spoken("error") ?? spoken("message") ?? "unknown_error"
            return .error(seq: seq, turnID: turnID, originID: originID, message: message)
        default:
            return nil
        }
    }
}

protocol BridgeCallSessionProtocol: Sendable {
    func start(
        agentID: String,
        deviceUDID: String?,
        callInstructionPacket: String?,
        model: String?,
        effort: String?
    ) async throws -> BridgeCallStartResult
    func events() async -> AsyncStream<BridgeCallEvent>
    func sendUtterance(_ text: String, originID: String) async throws -> BridgeCallTurnReceipt
    @discardableResult
    func recordCompletedTask(_ event: BridgeTaskFinishedEvent) async -> Bool
    @discardableResult
    func finishAction(_ actionID: String, result: CallActionResult) async -> Bool
    func stopCurrentTurn(spoken: String?) async throws
    @discardableResult
    func close() async -> BridgeError?
    func setStreamStateHandler(_ handler: (@Sendable (Bool) -> Void)?) async
}

extension BridgeCallSessionProtocol {
    func setStreamStateHandler(_ handler: (@Sendable (Bool) -> Void)?) async {}
    @discardableResult
    func recordCompletedTask(_ event: BridgeTaskFinishedEvent) async -> Bool { true }
    @discardableResult
    func finishAction(_ actionID: String, result: CallActionResult) async -> Bool { true }
}

actor BridgeCallSession: BridgeCallSessionProtocol {
    typealias StreamOpener = @Sendable (URLRequest) async throws -> (Int, AsyncThrowingStream<UInt8, Error>)

    static let terminalStopReasons: Set<String> = [
        "call_deleted",
        "server_shutdown",
        "grant_revoked",
        "revocation_check_timeout",
        "idle_timeout",
        "replaced_by_new_call"
    ]

    static func isTerminalStopEvent(_ event: BridgeCallEvent) -> Bool {
        if case .stopped(_, _, _, let reason, _) = event,
           let reason,
           terminalStopReasons.contains(reason) {
            return true
        }
        return false
    }

    private let client: BridgeClient
    private let openStream: StreamOpener
    private let reconnectDelay: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let eventStream: AsyncStream<BridgeCallEvent>
    private let eventContinuation: AsyncStream<BridgeCallEvent>.Continuation
    private var callID: String?
    private var sseTask: Task<Void, Never>?
    private var closed = false
    private var lastEventID: UInt64?
    private var hasActiveTurn = false
    private var streamStateHandler: (@Sendable (Bool) -> Void)?
    private var streamReconnecting = false
    private var pendingContextEvents: [BridgeTaskFinishedEvent] = []

    func setStreamStateHandler(_ handler: (@Sendable (Bool) -> Void)?) {
        streamStateHandler = handler
        if let handler {
            handler(streamReconnecting)
        }
    }

    private func reportStreamReconnecting(_ reconnecting: Bool) {
        guard streamReconnecting != reconnecting else { return }
        streamReconnecting = reconnecting
        streamStateHandler?(reconnecting)
    }

    init(
        client: BridgeClient = .shared,
        reconnectDelay: Duration = .milliseconds(500),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        openStream: @escaping StreamOpener = BridgeCallSession.defaultStreamOpener
    ) {
        self.client = client
        self.reconnectDelay = reconnectDelay
        self.now = now
        self.openStream = openStream
        let (stream, continuation) = AsyncStream<BridgeCallEvent>.makeStream()
        self.eventStream = stream
        self.eventContinuation = continuation
    }

    static func defaultStreamOpener(_ request: URLRequest) async throws -> (Int, AsyncThrowingStream<UInt8, Error>) {
        let (stream, response) = try await BridgeClient.streamSession.byteStream(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw BridgeError.invalidResponse
        }
        return (http.statusCode, stream)
    }

    func start(
        agentID: String,
        deviceUDID: String? = nil,
        callInstructionPacket: String? = nil,
        model: String? = nil,
        effort: String? = nil
    ) async throws -> BridgeCallStartResult {
        guard !closed else { throw BridgeError.conflict }
        let trimmedAgent = agentID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAgent.isEmpty else { throw BridgeError.invalidInput }

        var payload: [String: Any] = ["agent_id": trimmedAgent]
        if let channelID = await client.store.state.snapshot.chosenChannelID(agentID: trimmedAgent) {
            payload["channel_id"] = channelID
        }
        if let deviceUDID, !deviceUDID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["device_udid"] = deviceUDID
        }
        if let callInstructionPacket, !callInstructionPacket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["call_instruction_packet"] = callInstructionPacket
        }
        if let model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["model"] = model
        }
        if let effort, !effort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["effort"] = effort
        }

        if let instructions = CallAction.instructions(for: .agentDesk) {
            payload["actions"] = [
                "instructions": instructions,
                "waits": Dictionary(uniqueKeysWithValues: CallAction.all.map { ($0.name, $0.waits) })
            ] as [String: Any]
        }
        var (data, status) = try await postCall(payload)
        if status == 400, payload.removeValue(forKey: "actions") != nil {
            (data, status) = try await postCall(payload)
        }
        struct RawStart: Decodable {
            let call_id: String
            let agent_id: String
            let status: String
        }
        guard status == 201, let decoded = try? JSONDecoder().decode(RawStart.self, from: data) else {
            throw await client.handleFailure(status: status, data: data)
        }
        callID = decoded.call_id
        startSSELoop(callID: decoded.call_id)
        return BridgeCallStartResult(callID: decoded.call_id, agentID: decoded.agent_id, status: decoded.status)
    }

    private func postCall(_ payload: [String: Any]) async throws -> (Data, Int) {
        try await client.sendAuthorized(
            method: "POST",
            path: "/api/mobile/v1/calls",
            jsonBody: try JSONSerialization.data(withJSONObject: payload)
        )
    }

    func events() async -> AsyncStream<BridgeCallEvent> {
        eventStream
    }

    func sendUtterance(_ text: String, originID: String = UUID().uuidString) async throws -> BridgeCallTurnReceipt {
        guard !closed, let callID else { throw BridgeError.notFound }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { throw BridgeError.invalidInput }

        if hasActiveTurn && BridgeCallStopDetector.isStopUtterance(trimmed) {
            try await stopCurrentTurn(spoken: trimmed)
            return BridgeCallTurnReceipt(
                turnID: nil,
                callID: callID,
                originID: originID,
                steered: false,
                stopped: true,
                ackText: nil
            )
        }

        let payload: [String: Any] = [
            "origin_id": originID,
            "text": trimmed
        ]
        await flushPendingCompletedTasks(callID: callID)
        let body = try JSONSerialization.data(withJSONObject: payload)
        let (data, status) = try await client.sendAuthorized(
            method: "POST",
            path: "/api/mobile/v1/calls/\(callID)/turns",
            jsonBody: body
        )
        struct RawTurn: Decodable {
            let turn_id: String
            let call_id: String
            let origin_id: String
            let steered: Bool
            let stopped: Bool
            let ack_text: String?
        }
        guard (status == 200 || status == 202), let decoded = try? JSONDecoder().decode(RawTurn.self, from: data) else {
            throw await client.handleFailure(status: status, data: data)
        }
        hasActiveTurn = !decoded.stopped
        return BridgeCallTurnReceipt(
            turnID: decoded.turn_id,
            callID: decoded.call_id,
            originID: decoded.origin_id,
            steered: decoded.steered,
            stopped: decoded.stopped,
            ackText: decoded.ack_text
        )
    }

    @discardableResult
    func recordCompletedTask(_ event: BridgeTaskFinishedEvent) async -> Bool {
        guard !closed, let callID else { return false }
        let eventID = event.eventID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !eventID.isEmpty, eventID.utf8.count <= 256 else { return false }
        if await postCompletedTask(event, callID: callID, retries: 2) {
            return true
        }
        if !closed && !pendingContextEvents.contains(where: { $0.eventID == event.eventID }) {
            if pendingContextEvents.count >= 20 {
                pendingContextEvents.removeFirst()
            }
            pendingContextEvents.append(event)
        }
        return false
    }

    private func flushPendingCompletedTasks(callID: String) async {
        let snapshot = pendingContextEvents
        guard !snapshot.isEmpty else { return }
        for event in snapshot {
            if closed { return }
            if await postCompletedTask(event, callID: callID, retries: 1) {
                pendingContextEvents.removeAll { $0.eventID == event.eventID }
            }
        }
    }

    private func postCompletedTask(_ event: BridgeTaskFinishedEvent, callID: String, retries: Int) async -> Bool {
        let eventID = event.eventID.trimmingCharacters(in: .whitespacesAndNewlines)
        let agent = BridgeTaskFinishedEvent.sanitizeField(
            event.agentName.isEmpty ? event.agentID : event.agentName,
            maxUTF8Bytes: 60
        )
        let title = BridgeTaskFinishedEvent.sanitizeField(event.title, maxUTF8Bytes: 100)
        let summary = BridgeTaskFinishedEvent.sanitizeField(event.summary, maxUTF8Bytes: 160)
        let payload: [String: Any] = [
            "event_id": eventID,
            "agent": agent,
            "kind": event.kind,
            "title": title,
            "summary": summary
        ]
        return await postDuringCall(payload, path: "/api/mobile/v1/calls/\(callID)/context", retries: retries)
    }

    @discardableResult
    func finishAction(_ actionID: String, result: CallActionResult) async -> Bool {
        guard !closed, let callID, BridgeClient.validPathSegment(actionID) else { return false }
        return await postDuringCall(
            ["succeeded": result.succeeded, "text": result.text],
            path: "/api/mobile/v1/calls/\(callID)/actions/\(actionID)", retries: 2
        )
    }

    private func postDuringCall(_ payload: [String: Any], path: String, retries: Int) async -> Bool {
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return false }
        for attempt in 0..<max(1, retries) {
            if closed { return false }
            if let (_, status) = try? await client.sendAuthorized(
                method: "POST",
                path: path,
                jsonBody: body,
                retryOnServiceUnavailable: false
            ), status == 200 {
                return true
            }
            if attempt + 1 < retries {
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        return false
    }

    func stopCurrentTurn(spoken: String?) async throws {
        guard !closed, let callID else { throw BridgeError.notFound }
        let body = try spoken.map { try JSONSerialization.data(withJSONObject: ["text": $0]) }
        let (data, status) = try await client.sendAuthorized(
            method: "POST",
            path: "/api/mobile/v1/calls/\(callID)/stop",
            jsonBody: body
        )
        guard status == 200 else {
            throw await client.handleFailure(status: status, data: data)
        }
        hasActiveTurn = false
    }

    @discardableResult
    func close() async -> BridgeError? {
        guard !closed else { return nil }
        closed = true
        hasActiveTurn = false
        pendingContextEvents.removeAll()
        let activeCallID = callID
        callID = nil
        sseTask?.cancel()
        sseTask = nil
        eventContinuation.finish()
        guard let activeCallID else { return nil }
        do {
            let (data, status) = try await client.sendAuthorized(
                method: "DELETE",
                path: "/api/mobile/v1/calls/\(activeCallID)",
                retryOnServiceUnavailable: false
            )
            guard status == 200 || status == 204 || status == 404 else {
                return await client.handleFailure(status: status, data: data)
            }
            return nil
        } catch let error as BridgeError {
            return error
        } catch {
            return .unavailable
        }
    }

    private func startSSELoop(callID: String) {
        sseTask?.cancel()
        let client = self.client
        let openStream = self.openStream
        let reconnectDelay = self.reconnectDelay
        let now = self.now
        sseTask = Task { [weak self] in
            var parser = BridgeSSEParser()
            var revocationDeadline: ContinuousClock.Instant?
            while !Task.isCancelled {
                guard let self, await !self.isClosed() else { break }
                if let deadline = revocationDeadline, now() >= deadline {
                    await self.emitParsed(.stopped(seq: nil, turnID: nil, originID: nil,
                                                   reason: "revocation_check_timeout", idle: nil))
                    await self.finishStreamFromServer()
                    return
                }
                let afterSeq = await self.currentLastEventID()
                do {
                    let request = try await client.makeAuthorizedStreamRequest(
                        path: "/api/mobile/v1/calls/\(callID)/events",
                        lastEventID: afterSeq
                    )
                    let (status, bytes) = try await openStream(request)
                    if status == 503 {
                        if revocationDeadline == nil { revocationDeadline = now() + .seconds(600) }
                    } else {
                        revocationDeadline = nil
                    }
                    guard status == 200 else {
                        if status == 401 || status == 403 || status == 404 {
                            _ = await client.handleFailure(status: status, data: Data())
                            await self.finishStreamFromServer()
                            return
                        }
                        await self.reportStreamReconnecting(true)
                        try? await Task.sleep(for: reconnectDelay)
                        continue
                    }
                    await self.reportStreamReconnecting(false)
                    var lineDecoder = BridgeSSEByteLineDecoder()
                    var terminatedByServer = false
                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        if let line = lineDecoder.append(byte),
                           let event = parser.feedLine(line) {
                            await self.emitParsed(event)
                            if Self.isTerminalStopEvent(event) {
                                terminatedByServer = true
                            }
                        }
                    }
                    if let tail = lineDecoder.flush(),
                       let event = parser.feedLine(tail) {
                        await self.emitParsed(event)
                        if Self.isTerminalStopEvent(event) {
                            terminatedByServer = true
                        }
                    }
                    if let finalEvent = parser.finish() {
                        await self.emitParsed(finalEvent)
                        if Self.isTerminalStopEvent(finalEvent) {
                            terminatedByServer = true
                        }
                    }
                    if terminatedByServer {
                        await self.finishStreamFromServer()
                        return
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if Task.isCancelled {
                        return
                    }
                    revocationDeadline = nil
                }
                if await self.isClosed() {
                    return
                }
                await self.reportStreamReconnecting(true)
                do {
                    try await Task.sleep(for: reconnectDelay)
                } catch {
                    return
                }
            }
        }
    }

    private func isClosed() -> Bool {
        closed
    }

    private func currentLastEventID() -> UInt64? {
        lastEventID
    }

    private func emitParsed(_ event: BridgeCallEvent) {
        if let seq = event.seq {
            if let last = lastEventID, seq <= last {
                return
            }
            lastEventID = seq
        }
        switch event {
        case .ack, .goal, .steered:
            hasActiveTurn = true
        case .answer, .stopped, .error:
            hasActiveTurn = false
        case .interim, .action:
            break
        }
        if Self.isTerminalStopEvent(event) { callID = nil }
        eventContinuation.yield(event)
    }

    private func finishStreamFromServer() {
        eventContinuation.finish()
    }
}
