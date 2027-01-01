import CryptoKit
import Foundation
import Synchronization

private let checks = Mutex(0)

private struct CheckFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) throws {
    checks.withLock { $0 += 1 }
    guard condition() else {
        throw CheckFailure(message: "line \(line): \(message)")
    }
}

private func decodeBase64URL(_ text: String) throws -> Data {
    var padded = text
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let rem = padded.count % 4
    if rem != 0 {
        padded += String(repeating: "=", count: 4 - rem)
    }
    guard let data = Data(base64Encoded: padded) else {
        throw CheckFailure(message: "invalid base64url")
    }
    return data
}

private func verifyDPoP(
    token: String,
    expectedMethod: String,
    expectedHTU: String,
    expectedIssuedAt: Int64
) throws {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    try expect(parts.count == 3, "DPoP JWT must have 3 parts")
    let headerData = try decodeBase64URL(String(parts[0]))
    let claimsData = try decodeBase64URL(String(parts[1]))
    let sigData = try decodeBase64URL(String(parts[2]))

    let header = try JSONSerialization.jsonObject(with: headerData) as? [String: Any]
    let claims = try JSONSerialization.jsonObject(with: claimsData) as? [String: Any]
    try expect(header?["typ"] as? String == "dpop+jwt", "typ must be dpop+jwt")
    try expect(header?["alg"] as? String == "ES256", "alg must be ES256")
    let jwk = header?["jwk"] as? [String: Any]
    try expect(jwk?["kty"] as? String == "EC", "jwk kty must be EC")
    try expect(jwk?["crv"] as? String == "P-256", "jwk crv must be P-256")
    let xData = try decodeBase64URL(try (jwk?["x"] as? String) ?? { throw CheckFailure(message: "missing x") }())
    let yData = try decodeBase64URL(try (jwk?["y"] as? String) ?? { throw CheckFailure(message: "missing y") }())
    try expect(xData.count == 32 && yData.count == 32, "P-256 coordinates must be 32 bytes each")

    try expect(claims?["htm"] as? String == expectedMethod, "htm mismatch")
    try expect(claims?["htu"] as? String == expectedHTU, "htu mismatch (must strip query)")
    try expect((claims?["iat"] as? NSNumber)?.int64Value == expectedIssuedAt, "iat mismatch")
    let jti = claims?["jti"] as? String ?? ""
    try expect(UUID(uuidString: jti) != nil, "jti must be valid UUID")

    let pubKey = try P256.Signing.PublicKey(rawRepresentation: xData + yData)
    let sig = try P256.Signing.ECDSASignature(rawRepresentation: sigData)
    let signingInput = Data((String(parts[0]) + "." + String(parts[1])).utf8)
    try expect(pubKey.isValidSignature(sig, for: signingInput), "ECDSA P-256 signature must verify")
}

private actor MockBridgeTransport {
    var unavailableProof: String?
    var ownerPaired = false
    var forceOffline = false
    var forceUnauthorized = false
    var forceTimeout = false
    var forceURLErrorCancelled = false
    var forcedHTTPStatus: (Int, String)?
    var persistent503 = false
    var partialCatchUpMode = false
    var recordedRequests: [(String, String, String?, String?)] = []
    var lastPostBody: [String: Any]?
    var lastTimeoutInterval: TimeInterval?
    var createdAutomationBodies: [Data] = []
    var automationSeq = 0

    func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
        if forceURLErrorCancelled {
            throw URLError(.cancelled)
        }
        if forceTimeout {
            throw URLError(.timedOut)
        }
        if forceOffline {
            throw URLError(.cannotConnectToHost)
        }
        guard let url = request.url, let method = request.httpMethod else {
            throw CheckFailure(message: "missing url/method")
        }
        try expect(request.value(forHTTPHeaderField: "Authorization") == nil, "must never send Authorization with DPoP")
        let dpop = request.value(forHTTPHeaderField: "DPoP") ?? ""
        var clean = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        clean.query = nil
        try verifyDPoP(
            token: dpop,
            expectedMethod: method,
            expectedHTU: clean.url!.absoluteString,
            expectedIssuedAt: 1_798_691_200
        )
        let grantHeader = request.value(forHTTPHeaderField: "mobile-grant-version")
        lastTimeoutInterval = request.timeoutInterval
        recordedRequests.append((method, url.path, url.query, grantHeader))
        if method == "POST", let body = request.httpBody,
           let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            lastPostBody = json
        }

        func respond(_ status: Int, _ json: String) -> (Data, URLResponse) {
            let resp = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
            )!
            return (Data(json.utf8), resp)
        }

        if persistent503 {
            return respond(503, #"{"error":"unauthorized","context":{"reason":"device_revoked"}}"#)
        }
        if let forced = forcedHTTPStatus, forced.0 == 503 {
            unavailableProof = dpop
            forcedHTTPStatus = nil
            return respond(forced.0, forced.1)
        }
        if let previous = unavailableProof {
            try expect(previous.split(separator: ".")[1] != dpop.split(separator: ".")[1], "fresh jti after 503")
            unavailableProof = nil
        }
        if let forced = forcedHTTPStatus {
            return respond(forced.0, forced.1)
        }

        if forceUnauthorized {
            return respond(401, #"{"error":"unauthorized"}"#)
        }

        switch (method, url.path) {
        case ("POST", "/api/mobile/v1/pairings"):
            return respond(201, #"{"pairing_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","display_code":"123456","expires_in":300}"#)
        case ("GET", "/api/mobile/v1/pairings/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"):
            return respond(200, #"{"pairing_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","state":"approved","expires_in":250}"#)
        case ("POST", "/api/mobile/v1/pairings/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/redeem"):
            return respond(200, #"""
            {"agents":["alpha","beta"],"agent_details":[
              {"id":"alpha","name":"Alpha","name_ko":"알파 비서","display_name":"알파 비서","avatar_emoji":"A","channels":[
                {"id":"ch-alpha-cc","name":"alpha-cc","provider":"claude"},
                {"id":"ch-alpha-cdx","name":"alpha-cdx","provider":"codex"},
                {"id":"ch-alpha-ag","name":"alpha-ag","provider":"antigravity"}
              ]},
              {"id":"beta","name":"Beta","name_ko":"베타 홈","display_name":"베타 홈","avatar_emoji":"B","channels":[
                {"id":"ch-beta-cc","name":"beta-cc","provider":"claude"}
              ]}
            ],"grant_version":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","expires_in":2592000}
            """#)
        case ("GET", "/api/mobile/v1/agents"):
            return respond(200, #"""
            {"agents":["alpha"],"agent_details":[
              {"id":"alpha","name":"Alpha","name_ko":"알파 비서","display_name":"알파 비서","avatar_emoji":"A","channels":[
                {"id":"ch-alpha-cc","name":"alpha-cc","provider":"claude"},
                {"id":"ch-alpha-ag","name":"alpha-ag","provider":"antigravity"}
              ]}
            ],"grant_version":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","expires_in":2592000}
            """#)
        case ("GET", "/api/mobile/v1/catchup"):
            try expect(grantHeader == "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "grant header required for catchup")
            if partialCatchUpMode {
                return respond(200, #"""
                {
                  "owner_session_ready": false,
                  "partial_errors": [
                    {"source": "routines_yesterday", "reason": "HTTP 503"},
                    {"source": "transcripts:alpha", "reason": "HTTP 500"}
                  ],
                  "items": [
                    {
                      "id": "decision:req-1",
                      "kind": "needs_reply",
                      "agent_id": "alpha",
                      "title": "배포 채널 선택",
                      "summary": "내부 테스트 먼저 할까요?",
                      "created_at": "2026-12-31T04:10:00Z",
                      "evidence": ["posted"],
                      "options": [
                        {"ordinal": 1, "label": "내부 테스트", "recommended": true, "recommendation_percent": 85}
                      ],
                      "multiple": false,
                      "decision_request_id": "req-1",
                      "latest_agent_reply": null,
                      "thread_id": "thr-1"
                    }
                  ]
                }
                """#)
            }
            return respond(200, #"""
            {
              "owner_session_ready": false,
              "partial_errors": [],
              "items": [
                {
                  "id": "decision:req-1",
                  "kind": "needs_reply",
                  "agent_id": "alpha",
                  "title": "배포 채널 선택",
                  "summary": "내부 테스트 먼저 할까요?",
                  "created_at": "2026-12-31T04:10:00Z",
                  "evidence": ["posted"],
                  "options": [
                    {"ordinal": 1, "label": "내부 테스트", "recommended": true, "recommendation_percent": 85},
                    {"ordinal": 2, "label": "전체 배포", "recommended": false, "recommendation_percent": 15}
                  ],
                  "multiple": false,
                  "decision_request_id": "req-1",
                  "latest_agent_reply": "내부 테스트 준비 완료",
                  "thread_id": "thr-1"
                },
                {
                  "id": "routine:run-1",
                  "kind": "completed",
                  "agent_id": "alpha",
                  "title": "아침 브리핑",
                  "summary": "오늘 일정은 2건입니다.",
                  "created_at": "2026-12-31T03:00:00Z",
                  "evidence": [],
                  "options": [],
                  "multiple": false,
                  "decision_request_id": null,
                  "latest_agent_reply": null,
                  "thread_id": null
                },
                {
                  "id": "routine:run-2",
                  "kind": "failed",
                  "agent_id": "beta",
                  "title": "센서 점검",
                  "summary": "timeout",
                  "created_at": "2026-12-31T02:00:00Z",
                  "evidence": ["timeout"],
                  "options": [],
                  "multiple": false,
                  "decision_request_id": null,
                  "latest_agent_reply": null,
                  "thread_id": null
                },
                {
                  "id": "routine:run-3",
                  "kind": "skipped",
                  "agent_id": "alpha",
                  "title": "야간 동기화",
                  "summary": "paused",
                  "created_at": "2026-12-31T01:00:00Z",
                  "evidence": [],
                  "options": [],
                  "multiple": false,
                  "decision_request_id": null,
                  "latest_agent_reply": null,
                  "thread_id": null
                }
              ]
            }
            """#)
        case ("POST", "/api/mobile/v1/catchup/decision:req-1/selection"):
            if !ownerPaired {
                return respond(403, #"{"error":"owner_session_required"}"#)
            }
            return respond(201, #"{"recorded":true,"lifecycle":"closed"}"#)
        case ("POST", "/api/mobile/v1/catchup/decision:req-1/opinion"):
            if !ownerPaired {
                return respond(403, #"{"error":"owner_session_required"}"#)
            }
            return respond(201, #"{"recorded":true,"event_id":"ev-99"}"#)
        case ("GET", "/api/mobile/v1/latest-messages"):
            return respond(200, #"""
            {"messages": {
              "delta": {"id": "latest:1", "turn_id": "latest:1", "role": "assistant", "text": "빌드가 끝났습니다.", "created_at": "2026-12-31T08:23:30Z", "channel_id": "cc", "model": null, "attachments": []},
              "epsilon": {"id": "latest:2", "turn_id": "latest:2", "role": "user", "text": "내일 다시 볼게", "created_at": "2026-12-31T07:00:00Z", "channel_id": null, "model": null, "attachments": []}
            }}
            """#)
        case ("GET", "/api/mobile/v1/agents/alpha/messages"):
            if url.query?.contains("channel_id=ch-alpha-ag") == true {
                return respond(200, #"""
                {
                  "agent_id": "alpha",
                  "next_before": null,
                  "messages": [
                    {"id": "ag1:assistant", "turn_id": "ag1", "role": "assistant", "text": "AG 채널 응답", "created_at": "2026-12-31T04:05:00Z", "channel_id": "ch-alpha-ag", "model": "antigravity", "attachments": []}
                  ]
                }
                """#)
            }
            return respond(200, #"""
            {
              "agent_id": "alpha",
              "next_before": "cur-1",
              "messages": [
                {"id": "t1:user", "turn_id": "t1", "role": "user", "text": "안녕", "created_at": "2026-12-31T04:00:00Z", "channel_id": "ch-1", "model": null},
                {"id": "t1:assistant", "turn_id": "t1", "role": "assistant", "text": "안녕하세요!", "created_at": "2026-12-31T04:00:05Z", "channel_id": "ch-1", "model": "claude-sonnet-5-6"}
              ]
            }
            """#)
        case ("POST", "/api/mobile/v1/agents/alpha/attachments"):
            guard let originID = request.value(forHTTPHeaderField: "mobile-origin-id"),
                  let indexStr = request.value(forHTTPHeaderField: "mobile-attachment-index"),
                  let encodedName = request.value(forHTTPHeaderField: "mobile-attachment-name"),
                  let name = encodedName.removingPercentEncoding,
                  let mime = request.value(forHTTPHeaderField: "Content-Type") else {
                return respond(400, #"{"error":"invalid_request"}"#)
            }
            var bodySize = request.httpBody?.count ?? 0
            if bodySize == 0, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = [UInt8](repeating: 0, count: 64 * 1024)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buf, maxLength: buf.count)
                    if read <= 0 { break }
                    bodySize += read
                }
            }
            let sha = String(repeating: "a", count: 64)
            let attID = "det-\(originID)-\(indexStr)-\(name)"
            let payload: [String: Any] = [
                "attachment_id": attID,
                "filename": name,
                "mime_type": mime,
                "size_bytes": bodySize,
                "sha256": sha
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return respond(201, String(decoding: data, as: UTF8.self))
        case ("POST", "/api/mobile/v1/agents/alpha/messages"):
            guard let originID = lastPostBody?["origin_id"] as? String else {
                throw CheckFailure(message: "missing origin_id")
            }
            return respond(202, #"{"ok":true,"agent_id":"alpha","origin_id":"\#(originID)","turn_id":"turn-new-42","delivery":"started","reason":"accepted","mirrored":false}"#)
        case ("GET", "/api/mobile/v1/automations"):
            try expect(grantHeader == "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "grant header required for automations")
            return respond(200, #"""
            {
              "capabilities": { "file_watch": true },
              "automations": [
                {
                  "id": "rtn-1",
                  "name": "아침 브리핑",
                  "agent_id": "alpha",
                  "trigger_kind": "time",
                  "schedule_label": "매일 09:00",
                  "paused": false,
                  "pause_reason": null,
                  "next_due_at": "2027-01-01T00:00:00Z",
                  "last_run_status": "succeeded",
                  "last_run_at": "2026-12-31T00:00:02Z",
                  "one_shot": false,
                  "schedule": "0 9 * * *",
                  "description": "오늘 일정 요약",
                  "in_flight": false
                },
                {
                  "id": "rtn-2",
                  "name": "공지 페이지 감시",
                  "agent_id": "alpha",
                  "trigger_kind": "web",
                  "schedule_label": "5분마다 확인",
                  "paused": true,
                  "pause_reason": "expired",
                  "next_due_at": null,
                  "last_run_status": "check_not_met",
                  "last_run_at": "2026-12-31T01:00:00Z",
                  "one_shot": true,
                  "schedule": "@every 5m",
                  "description": null,
                  "in_flight": false
                }
              ]
            }
            """#)
        case ("POST", "/api/mobile/v1/automations"):
            try expect(grantHeader == "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "grant header required for create automation")
            guard let body = request.httpBody,
                  let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let agentID = obj["agent_id"] as? String,
                  let triggerKind = obj["trigger_kind"] as? String,
                  let prompt = obj["prompt"] as? String else {
                return respond(400, #"{"error":"invalid_request"}"#)
            }
            createdAutomationBodies.append(body)
            automationSeq += 1
            let name = (obj["name"] as? String) ?? prompt
            let label = triggerKind == "time" ? "매일 09:00" : "5분마다 확인"
            let created: [String: Any] = [
                "automation": [
                    "id": "rtn-new-\(automationSeq)",
                    "name": name,
                    "agent_id": agentID,
                    "trigger_kind": triggerKind,
                    "schedule_label": label,
                    "paused": false,
                    "one_shot": triggerKind != "time",
                    "in_flight": false
                ]
            ]
            let encoded = try JSONSerialization.data(withJSONObject: created)
            return respond(201, String(decoding: encoded, as: UTF8.self))
        case ("POST", "/api/mobile/v1/automations/rtn-1/pause"):
            return respond(200, #"""
            {"paused":true,"automation":{"id":"rtn-1","name":"아침 브리핑","agent_id":"alpha","trigger_kind":"time","schedule_label":"매일 09:00","paused":true,"one_shot":false,"in_flight":false}}
            """#)
        case ("POST", "/api/mobile/v1/automations/rtn-1/resume"):
            return respond(200, #"""
            {"paused":false,"automation":{"id":"rtn-1","name":"아침 브리핑","agent_id":"alpha","trigger_kind":"time","schedule_label":"매일 09:00","paused":false,"one_shot":false,"in_flight":false}}
            """#)
        case ("DELETE", "/api/mobile/v1/automations/rtn-2"):
            return respond(200, #"{"deleted":true,"id":"rtn-2"}"#)
        case ("DELETE", "/api/mobile/v1/grant"):
            return respond(200, #"{"revoked":true}"#)
        default:
            return respond(404, #"{"error":"not_found"}"#)
        }
    }

    func setOwnerPaired(_ value: Bool) {
        ownerPaired = value
    }

    func setPartialCatchUpMode(_ value: Bool) {
        partialCatchUpMode = value
    }

    func setForceOffline(_ value: Bool) {
        forceOffline = value
    }

    func setForceUnauthorized(_ value: Bool) {
        forceUnauthorized = value
    }

    func setForceTimeout(_ value: Bool) {
        forceTimeout = value
    }

    func setForceURLErrorCancelled(_ value: Bool) {
        forceURLErrorCancelled = value
    }

    func setForcedHTTPStatus(_ value: (Int, String)?) {
        forcedHTTPStatus = value
    }

    func setPersistent503(_ enabled: Bool) {
        persistent503 = enabled
    }

    func latestTimeoutInterval() -> TimeInterval? {
        lastTimeoutInterval
    }

    func latestPostAttachments() -> [[String: String]] {
        (lastPostBody?["uploaded_attachments"] as? [[String: String]])
            ?? (lastPostBody?["attachments"] as? [[String: String]])
            ?? []
    }

    func latestPostChannelID() -> String? {
        lastPostBody?["channel_id"] as? String
    }

    func automationBodies() -> [Data] {
        createdAutomationBodies
    }
}

private func message(_ id: String, _ role: String, _ text: String, _ createdAt: String) -> BridgeMessage {
    BridgeMessage(id: id, turnID: id, role: role, text: text, createdAt: createdAt, channelID: nil, model: nil)
}

private actor HeldServer {
    private(set) var started = 0
    private(set) var cancelled = 0
    private var open = false

    func release() { open = true }

    func respond(to request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            throw CheckFailure(message: "missing url")
        }
        started += 1
        let number = started
        while !open, request.httpMethod == "GET" {
            do {
                try await Task.sleep(for: .milliseconds(2))
            } catch {
                cancelled += 1
                throw error
            }
        }
        return (Data("\(number)".utf8), response)
    }
}

private func checkSharedReads(in directory: URL) async throws {
    func fixture() -> (HeldServer, @Sendable (String, String) -> Task<String, Error>) {
        let server = HeldServer()
        let client = BridgeClient(
            store: BridgeLocalStore(directory: directory.appendingPathComponent("shared-reads")),
            keyStore: InMemoryBridgeKeyStore(), now: { 1_798_691_200 },
            transport: { try await server.respond(to: $0) }
        )
        let base = URL(string: "https://bridge.example")!
        return (server, { method, path in
            Task {
                let (data, _) = try await client.send(base: base, method: method, path: path, grantVersion: "grant-1", jsonBody: nil)
                return String(decoding: data, as: UTF8.self)
            }
        })
    }
    func wait(_ message: String, _ done: () async -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(5)
        while await !done() {
            guard ContinuousClock.now < limit else { throw CheckFailure(message: "timed out: \(message)") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
    let settle = Duration.milliseconds(40)

    let (server, send) = fixture()
    let first = send("GET", "/agents"), second = send("GET", "/agents"), other = send("GET", "/catchup")
    try await wait("both addresses are requested") { await server.started == 2 }
    try await Task.sleep(for: settle)
    let shared = await server.started
    try expect(shared == 2, "the same value asked twice at once takes one request")
    _ = try await send("POST", "/messages").value
    let fresh = send("GET", "/agents")
    try await wait("a read after a write is requested again") { await server.started == 4 }
    await server.release()
    let answers = try await (first.value, second.value, fresh.value)
    try expect(answers.0 == answers.1 && answers.2 != answers.0, "a read after a write never gets the older answer")
    _ = try await other.value
    _ = try await send("GET", "/agents").value
    let later = await server.started
    try expect(later == 5, "a finished answer is not reused")

    let (busy, ask) = fixture()
    let leaving = ask("GET", "/agents")
    try await wait("the first read starts") { await busy.started == 1 }
    let staying = ask("GET", "/agents")
    try await Task.sleep(for: settle)
    leaving.cancel()
    try await Task.sleep(for: settle)
    let interrupted = await busy.cancelled
    try expect(interrupted == 0, "a request goes on while another screen waits for it")
    staying.cancel()
    try await wait("the request stops when nobody waits") { await busy.cancelled == 1 }
    for task in [leaving, staying] {
        if case .success = await task.result { throw CheckFailure(message: "a cancelled read must not return an answer") }
    }
    await busy.release()
    let again = try await ask("GET", "/agents").value
    try expect(again == "2", "a new read starts after a cancelled one")
}

private func checkSharedState(in directory: URL) async throws {
    let folder = directory.appendingPathComponent("shared-state")
    let file = folder.appendingPathComponent("bridge-cache.json")
    let store = BridgeLocalStore(directory: folder)
    try await store.update { $0.agents = [BridgeAgent(id: "alpha", name: "Alpha")] }
    let shared = await store.state.snapshot
    let stored = await store.current()
    try expect(shared == stored && shared.agents.map(\.id) == ["alpha"], "a change reaches the shared state before update returns")

    try FileManager.default.removeItem(at: file)
    try await store.update { $0.agents = [BridgeAgent(id: "alpha", name: "Alpha")] }
    try expect(!FileManager.default.fileExists(atPath: file.path), "an unchanged value is not written again")
    try await store.update { $0.draftsByConversation["alpha"] = "draft" }
    try expect(FileManager.default.fileExists(atPath: file.path), "a changed value is written")
    let reopened = await BridgeLocalStore(directory: folder).state.snapshot
    try expect(reopened.draftsByConversation["alpha"] == "draft", "a reopened store starts with the saved state")

    let blocked = directory.appendingPathComponent("blocked-state")
    try Data().write(to: blocked)
    let blockedStore = BridgeLocalStore(directory: blocked)
    do {
        try await blockedStore.update { $0.selectedAgentID = "alpha" }
        throw CheckFailure(message: "a failed save must be reported")
    } catch is CheckFailure {
        throw CheckFailure(message: "a failed save must be reported")
    } catch {}
    try FileManager.default.removeItem(at: blocked)
    try await blockedStore.update { $0.selectedAgentID = "alpha" }
    let recovered = await BridgeLocalStore(directory: blocked).current()
    try expect(recovered.selectedAgentID == "alpha", "a failed save is tried again with the next update")

    for index in 0..<40 {
        async let first: Void = store.update { $0.draftsByConversation["a"] = "\(index)" }
        async let second: Void = store.update { $0.draftsByConversation["b"] = "\(index)" }
        _ = try await (first, second)
    }
    let latest = await store.state.snapshot
    let final = await store.current()
    try expect(latest == final, "overlapping updates leave the newest state")
}

private let savedByOldVersion = #"""
{
  "bridgeURL": "https://home.example",
  "conversationsBridgeURL": "https://home.example",
  "grantVersion": "grant-1",
  "agents": [{"id": "alpha", "name": "Alpha", "channels": [
    {"id": "101", "name": "alpha-cc", "provider": "claude"},
    {"id": "102", "name": "alpha-cdx", "provider": "codex"}
  ]}],
  "selectedAgentID": "alpha",
  "selectedChannelID": "101",
  "messagesByAgent": {
    "alpha#101": [{"id": "t1:assistant", "turn_id": "t1", "role": "assistant", "text": "첫 채널 답", "created_at": "2026-12-31T01:00:00Z", "channel_id": "101", "attachments": []}],
    "alpha#102": [{"id": "t2:assistant", "turn_id": "t2", "role": "assistant", "text": "둘째 채널 답", "created_at": "2026-12-31T02:00:00Z", "channel_id": "102", "attachments": []}]
  },
  "draftsByConversation": {"alpha#101": "첫 채널 글", "alpha#102": "둘째 채널 글", "alpha": "채널 없는 글"},
  "pendingRetriesByConversation": {"alpha#102": {"originID": "origin-102", "text": "다시 보낼 글", "attachmentDigests": []}},
  "pendingTurns": [{
    "agentID": "alpha", "channelID": "102", "originID": "origin-wait", "turnID": "t3", "priorAssistantIDs": [],
    "userMessage": {"id": "t3:user", "turn_id": "t3", "role": "user", "text": "기다리는 글", "created_at": "2026-12-31T03:00:00Z", "channel_id": "102", "attachments": []}
  }],
  "scrollAnchorByConversation": {"alpha#101": "t1:assistant"},
  "lastReadMessageIDByConversation": {"alpha#102": "t2:assistant"},
  "unsentWorkByBridge": {"https://office.example": {
    "drafts": {"alpha#201": "사무실 글"},
    "retries": {"alpha#201": {"originID": "origin-201", "text": "사무실에서 보낼 글", "attachmentDigests": []}}
  }}
}
"""#

private func conversationClient(
    _ store: BridgeLocalStore,
    messages: @escaping @Sendable () -> String = { #"{"agent_id":"alpha","messages":[],"next_before":null}"# },
    agents: @escaping @Sendable () -> String
) -> BridgeClient {
    BridgeClient(store: store, keyStore: InMemoryBridgeKeyStore(), transport: { request in
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            throw URLError(.badURL)
        }
        return (Data((url.path.hasSuffix("/messages") ? messages() : agents()).utf8), response)
    })
}

private func checkSavedConversations(in tempDir: URL) async throws {
    let dir = tempDir.appendingPathComponent("old-version", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data(savedByOldVersion.utf8).write(to: dir.appendingPathComponent("bridge-cache.json"))

    func verify(_ state: BridgeCacheSnapshot, _ when: String) throws {
        try expect(state.draftsByConversation == ["101": "첫 채널 글", "102": "둘째 채널 글", "alpha": "채널 없는 글"], "drafts move to the channel ID \(when)")
        try expect(state.messagesByAgent.mapValues { $0.map(\.text) } == ["101": ["첫 채널 답"], "102": ["둘째 채널 답"]], "messages move to the channel ID \(when)")
        try expect((state.messagesByAgent.values.joined() + state.pendingTurns.map(\.userMessage)).allSatisfy { $0.origin == nil },
                   "a message saved without an origin has none \(when)")
        try expect(state.pendingRetriesByConversation.mapValues(\.originID) == ["102": "origin-102"], "text to send again moves to the channel ID \(when)")
        try expect(state.scrollAnchorByConversation == ["101": "t1:assistant"], "the reading position moves to the channel ID \(when)")
        try expect(state.lastReadMessageIDByConversation == ["102": "t2:assistant"], "the read mark moves to the channel ID \(when)")
        try expect(state.pendingTurns.map(\.conversationKey) == ["102"], "a wait for a reply stays with its channel \(when)")
        let office = state.unsentWorkByBridge["https://office.example"]
        try expect(office?.drafts == ["201": "사무실 글"] && office?.retries.mapValues(\.originID) == ["201": "origin-201"],
                   "unsent text of another Mac moves to the channel ID \(when)")
    }

    let store = BridgeLocalStore(directory: dir)
    try verify(await store.current(), "when the old file is opened")
    let client = conversationClient(store) {
        #"{"agents":["alpha"],"agent_details":[{"id":"alpha","name":"Alpha","channels":[{"id":"101","name":"alpha-cc","provider":"claude"},{"id":"102","name":"alpha-cdx","provider":"codex"}]}],"grant_version":"grant-2","expires_in":3600}"#
    }
    _ = try await client.fetchAgents()
    try verify(await store.current(), "after the agent list is loaded")
    try verify(await BridgeLocalStore(directory: dir).current(), "after the new file is opened")
    let draft = await client.draft(agentID: "alpha", channelID: "102")
    try expect(draft == "둘째 채널 글", "the chat finds the draft of its channel")
}

private func checkThreads(in tempDir: URL) async throws {
    let home = "https://home.example"
    let listed = Mutex(#"{"channel_id":"101","name":"alpha-cc","parent_channel_id":null,"last_at":"2026-12-31T02:00:00Z"},{"channel_id":"900","name":"정리","parent_channel_id":"102","last_at":"2026-12-31T01:00:00Z"},{"channel_id":"901","name":null,"parent_channel_id":"777","last_at":"2026-12-31T00:00:00Z"}"#)
    let details = Mutex(#"{"id":"alpha","name":"Alpha","channels":[{"id":"101","name":"alpha-cc","provider":"claude"},{"id":"102","name":"alpha-cdx","provider":"codex"}]},{"id":"beta","name":"Beta"}"#)
    let dir = tempDir.appendingPathComponent("threads", isDirectory: true)
    let store = BridgeLocalStore(directory: dir)
    let client = conversationClient(store, messages: {
        #"{"agent_id":"alpha","messages":[{"id":"t9:assistant","turn_id":"t9","role":"assistant","text":"스레드 답","created_at":"2026-12-31T01:00:00Z","channel_id":"900","attachments":[]}],"next_before":null,"channels":[\#(listed.withLock { $0 })]}"#
    }, agents: {
        #"{"agents":["alpha","beta"],"agent_details":[\#(details.withLock { $0 })],"grant_version":"grant-1","expires_in":3600}"#
    })
    try await store.update {
        $0.bridgeURL = home
        $0.grantVersion = "grant-1"
    }
    _ = try await client.fetchAgents()
    _ = try await client.fetchMessages(agentID: "alpha", channelID: "900")

    var state = await store.current()
    try expect(state.conversation("900") == BridgeConversation(id: "900", agentID: "alpha", parentID: "102", provider: "codex", computer: home),
               "a thread is known by its ID, with its agent, parent channel, provider and computer")
    try expect(state.conversation("101") == BridgeConversation(id: "101", agentID: "alpha", parentID: nil, provider: "claude", computer: home),
               "a main channel has the same properties")
    try expect(state.conversation("901") == nil, "a thread under a channel the agent does not own is left out")
    try expect(state.messagesByAgent["900"]?.map(\.text) == ["스레드 답"], "messages of a thread are saved under its ID")

    await client.setDraft("스레드 글", agentID: "alpha", channelID: "900")
    await client.setDraft("채널 글", agentID: "alpha", channelID: "102")
    listed.withLock { $0 = "" }
    _ = try await client.fetchMessages(agentID: "alpha", channelID: "101")
    state = await store.current()
    try expect(state.conversation("900") != nil, "a page without a list keeps the known threads")
    listed.withLock { $0 = #"{"channel_id":"902","name":null,"parent_channel_id":"101","last_at":"2026-12-31T04:00:00Z"}"# }
    _ = try await client.fetchMessages(agentID: "alpha", channelID: "101")
    listed.withLock { $0 = #"{"channel_id":"903","name":null,"parent_channel_id":"101","last_at":"2026-12-31T05:00:00Z"}"# }
    _ = try await client.fetchMessages(agentID: "alpha", channelID: "101")
    _ = try await client.fetchAgents()
    state = await BridgeLocalStore(directory: dir).current()
    try expect(state.conversation("903")?.parentID == "101" && state.conversation("902") == nil, "a new list replaces threads that hold nothing")
    try expect(state.conversation("900")?.parentID == "102" && state.draftsByConversation["900"] == "스레드 글" && state.messagesByAgent["900"]?.count == 1,
               "a thread with a draft or messages stays after the lists are loaded again")
    try expect(state.draftsByConversation["102"] == "채널 글", "the draft of the parent channel stays separate")

    let agents = state.agents
    try await store.update { $0.openConversations(of: "https://office.example") }
    state = await store.current()
    try expect(state.threads.isEmpty, "threads of one Mac are not shown for another")
    try await store.update {
        $0.openConversations(of: home)
        $0.agents = agents
    }
    _ = try await client.fetchAgents()
    state = await store.current()
    try expect(state.draftsByConversation == ["900": "스레드 글", "102": "채널 글"], "drafts of threads return with their own Mac")
    try expect(state.conversation("903") == nil, "only threads with unsent text return")

    details.withLock { $0 = #"{"id":"alpha","name":"Alpha","channels":[{"id":"101","name":"alpha-cc","provider":"claude"}]},{"id":"beta","name":"Beta"}"# }
    _ = try await client.fetchAgents()
    state = await store.current()
    try expect(state.conversation("900") == nil && state.draftsByConversation.isEmpty, "a thread goes when the agent loses its parent channel")
}

private func checkOrigins(in tempDir: URL) async throws {
    func row(_ id: String, _ origin: String) -> String {
        #"{"id":"\#(id)","turn_id":"\#(id)","role":"user","text":"글 \#(id)","created_at":"2027-01-01T01:00:00Z","attachments":[]\#(origin)}"#
    }
    let samples: [(id: String, json: String, origin: BridgeMessageOrigin?)] = [
        ("named", #","origin":{"kind":"routine","name":"아침 점검"}"#, .routine(name: "아침 점검")),
        ("unnamed", #","origin":{"kind":"routine","name":null}"#, .routine(name: nil)),
        ("no-name", #","origin":{"kind":"routine"}"#, .routine(name: nil)),
        ("agent", #","origin":{"kind":"agent","name":null}"#, .agent),
        ("decision", #","origin":{"kind":"decision","name":null}"#, .decision),
        ("human", #","origin":{"kind":"human","name":null}"#, nil),
        ("later", #","origin":{"kind":"later","name":null}"#, nil),
        ("text", #","origin":"routine""#, nil),
        ("null", #","origin":null"#, nil),
        ("missing", "", nil)
    ]
    let rows = samples.map { row($0.id, $0.json) }.joined(separator: ",")
    let directory = tempDir.appendingPathComponent("origins", isDirectory: true)
    let store = BridgeLocalStore(directory: directory)
    try await store.update { $0.bridgeURL = "https://home.example"; $0.grantVersion = "grant-1" }
    let client = conversationClient(store, messages: {
        #"{"agent_id":"alpha","messages":[\#(rows)],"next_before":null}"#
    }, agents: { #"{"agents":["alpha"],"agent_details":[{"id":"alpha","name":"Alpha","channels":[]}],"grant_version":"grant-1","expires_in":3600}"# })
    _ = try await client.fetchAgents()
    let fetched = try await client.fetchMessages(agentID: "alpha").messages
    let reopened = await BridgeLocalStore(directory: directory).current().messagesByAgent["alpha"]
    try expect(reopened == fetched, "a saved conversation keeps what started each turn")
    for (sample, message) in zip(samples, fetched) {
        try expect(message.id == sample.id && message.origin == sample.origin, "origin of \(sample.id)")
        let isDecision = sample.id == "decision"
        try expect(message.isDecisionReceipt == isDecision, "only a decision is a receipt: \(sample.id)")
        try expect([message].latestConversationMessage() == (isDecision ? nil : message),
                   "the last message of an agent is chosen as before: \(sample.id)")
    }
    try expect(fetched.count == samples.count, "an unknown origin never drops a message")
    try expect(fetched.filter { BridgeClient.message($0, contains: "아침") }.map(\.id) == ["named"], "search finds the routine name on the line")
}

private func checkLatestMessage() throws {
    let closedDecision = CatchUpItem(
        id: "decision:r1", kind: .completed, agentID: "theta", title: "닫힌 결정 제목", summary: "",
        createdAt: "2026-12-31T09:00:00Z", evidence: [], options: [], multiple: false,
        decisionRequestID: "r1", latestAgentReply: nil, threadID: nil
    )
    var snapshot = BridgeCacheSnapshot(
        agents: [
            BridgeAgent(id: "theta", name: "Theta", channels: [
                BridgeAgentChannel(id: "cc", name: "claude", provider: "claude"),
                BridgeAgentChannel(id: "cdx", name: "codex", provider: "codex")
            ]),
            BridgeAgent(id: "theta-two", name: "Theta Two")
        ],
        catchUp: CatchUpFeed(items: [closedDecision], ownerSessionReady: true, partialErrors: [])
    )
    try expect(snapshot.latestMessage(for: "theta") == nil, "a closed decision never stands in for a message")

    snapshot.messagesByAgent = [
        "cc": [
            message("t1:user", "user", "질문", "2026-12-30T10:00:00Z"),
            message("t1:assistant", "assistant", "어제 답", "2026-12-30T10:00:00Z")
        ],
        "cdx": [message("t2:assistant", "assistant", "오늘 답", "2026-12-31T16:30:00+09:00")],
        "theta-two": [message("t3:assistant", "assistant", "다른 에이전트", "2026-12-31T08:59:00Z")]
    ]
    let across = snapshot.latestMessage(for: "theta")
    try expect(across?.text == "오늘 답" && across?.createdAt == "2026-12-31T16:30:00+09:00",
               "preview and time come from one message, newest across channels and UTC offsets")

    snapshot.latestMessageByAgent["theta"] = message("t4:assistant", "assistant", "방금 답", "2026-12-31T08:00:00Z")
    let refreshed = snapshot.latestMessage(for: "theta")
    try expect(refreshed?.text == "방금 답" && refreshed?.createdAt == "2026-12-31T08:00:00Z",
               "a fetched message newer than the cache supplies both preview and time")

    snapshot.messagesByAgent["cc"]?.append(
        message("t5:user", "user", "[사용자 결정 ref=r1] 닫힌 결정 제목 → 선택: A", "2026-12-31T08:50:00Z")
    )
    try expect(snapshot.latestMessage(for: "theta") == refreshed, "a decision receipt is not a conversation message")

    let sameTurn = [
        message("t6:assistant", "assistant", "답", "2026-12-31T08:00:00Z"),
        message("t6:user", "user", "질문", "2026-12-31T08:00:00Z")
    ]
    try expect(sameTurn.latestConversationMessage()?.text == "답", "the reply wins when a turn shares one timestamp")
}

private func checkUnread() throws {
    func reply(_ id: String, _ createdAt: String, channel: String?, role: String = "assistant") -> BridgeMessage {
        BridgeMessage(id: id, turnID: id, role: role, text: "답", createdAt: createdAt, channelID: channel, model: nil)
    }
    let agent = BridgeAgent(id: "theta", name: "Theta", channels: [
        BridgeAgentChannel(id: "cc", name: "claude", provider: "claude"),
        BridgeAgentChannel(id: "ag", name: "antigravity", provider: "antigravity")
    ])
    var snapshot = BridgeCacheSnapshot(
        messagesByAgent: ["cc": [reply("old", "2026-12-31T08:00:00Z", channel: "cc")]],
        lastReadMessageIDByConversation: ["cc": "old"]
    )
    try expect(!snapshot.hasAnyUnread(for: agent), "a read conversation has no dot")

    snapshot.latestMessageByAgent["theta"] = reply("new", "2026-12-31T08:10:00Z", channel: "cc")
    try expect(snapshot.hasAnyUnread(for: agent), "a fetched reply on a read agent shows the dot")
    try expect(snapshot.hasUnread(for: agent, channelID: "cc") && !snapshot.hasUnread(for: agent, channelID: "ag"),
               "only the channel that received the reply is unread")

    snapshot.messagesByAgent["cc"]?.append(reply("t2:assistant", "2026-12-31T08:10:00Z", channel: "cc"))
    try expect(snapshot.hasAnyUnread(for: agent), "a loaded reply stays unread until it is read")
    snapshot.lastReadMessageIDByConversation["cc"] = "t2:assistant"
    try expect(!snapshot.hasAnyUnread(for: agent), "reading the reply clears the dot, though the preview has no message number")

    snapshot.messagesByAgent["cc"]?.append(reply("newest", "2026-12-31T08:20:00Z", channel: "cc"))
    snapshot.lastReadMessageIDByConversation["cc"] = "newest"
    try expect(!snapshot.hasAnyUnread(for: agent), "an older fetched reply never revives the dot")

    snapshot.latestMessageByAgent["theta"] = reply("mine", "2026-12-31T08:30:00Z", channel: "cc", role: "user")
    try expect(!snapshot.hasAnyUnread(for: agent), "a fetched user message is not an unread reply")

    let single = BridgeAgent(id: "solo", name: "Solo", channels: [
        BridgeAgentChannel(id: "cc", name: "claude", provider: "claude")
    ])
    snapshot.latestMessageByAgent["solo"] = reply("solo-new", "2026-12-31T08:30:00Z", channel: nil)
    try expect(snapshot.hasUnread(for: single, channelID: "cc") && !snapshot.hasUnread(for: single, channelID: nil),
               "a reply without a channel belongs to the only channel")
}

private func checkTimeline() throws {
    let ko = Locale(identifier: "ko_KR")
    try expect(BridgeTimestamp.normalized("2026-12-31 08:22:04") == "2026-12-31T08:22:04Z", "server UTC timestamps gain a zone")
    try expect(BridgeTimestamp.normalized("2026-12-31T17:22:04+09:00") == "2026-12-31T17:22:04+09:00", "zoned timestamps are kept")
    try expect(BridgeTimestamp.normalized("soon") == "soon", "unknown timestamps are kept")
    try expect(ChatTimeline.timeLabel("2026-12-31T08:22:04Z", locale: ko) == "오후 5:22", "sent time is KST")
    try expect(!ChatTimeline.startsNewDay("2026-12-31T14:59:59Z", after: "2026-12-30T15:00:00Z"), "same KST day")
    try expect(ChatTimeline.startsNewDay("2026-12-31T15:00:00Z", after: "2026-12-31T14:59:59Z"), "KST midnight starts a day")
    try expect(ChatTimeline.startsNewDay("2026-12-31T15:00:00Z", after: nil), "first message starts a day")

    guard let now = BridgeTimestamp.date("2026-12-31T08:00:00Z") else { throw CheckFailure(message: "now") }
    func day(_ raw: String) -> String? { ChatTimeline.dayLabel(raw, now: now, locale: ko) }
    try expect(day("2026-12-30T15:00:00Z") == "오늘", "today")
    try expect(day("2026-12-30T14:59:59Z") == "어제", "yesterday")
    try expect(day("2026-12-29T03:00:00Z") == "12월 29일 화요일", "earlier this year")
    try expect(day("2025-12-31T03:00:00Z") == "2025년 12월 31일 수요일", "another year")
}

@main
struct BridgeClientCheck {
    private static func checkContract(directory: URL, origin: String) async throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Bridge/tests/fixtures/mobile_v1_contract.json")
        guard let samples = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: [String: Any]] else {
            throw CheckFailure(message: "invalid mobile v1 fixture")
        }
        let store = BridgeLocalStore(directory: directory)
        try await store.update {
            $0.bridgeURL = origin
            $0.grantVersion = "test-grant"
            $0.draftsByConversation = ["alpha": "Unsent"]
        }
        let keyStore = InMemoryBridgeKeyStore()
        func client(_ sample: String, statusOverride: Int? = nil) throws -> BridgeClient {
            guard let entry = samples[sample], let status = entry["status"] as? Int,
                  let body = entry["body"] as? [String: Any] else {
                throw CheckFailure(message: "missing sample \(sample)")
            }
            let response = try JSONSerialization.data(withJSONObject: body)
            let expected = try entry["request"].map { try JSONSerialization.data(withJSONObject: $0, options: .sortedKeys) }
            return BridgeClient(store: store, keyStore: keyStore, transport: { request in
                if let expected {
                    let actual = try JSONSerialization.jsonObject(with: request.httpBody ?? Data())
                    let encoded = try JSONSerialization.data(withJSONObject: actual, options: .sortedKeys)
                    try expect(encoded == expected, "unexpected request \(sample)")
                }
                return (response, HTTPURLResponse(url: request.url!, statusCode: statusOverride ?? status,
                                                  httpVersion: nil, headerFields: nil)!)
            })
        }
        let agents = try await client("agents").fetchAgents()
        try expect(agents.first?.id == "alpha" && agents.first?.avatarEmoji == "A", "agent details")
        try expect(agents.first?.channels.map(\.id) == ["1001", "1002", "1003"], "agent channels")
        let page = try await client("messages").fetchMessages(agentID: "alpha")
        try expect(page.nextBefore == "cursor-2" && page.messages.first?.turnID == "turn-101", "messages")
        try expect(page.messages.map(\.origin) == [nil, nil, .decision, nil], "the bridge says which turn a decision started")
        let feed = try await client("catchup").fetchCatchUp()
        try expect(feed.items.first?.options.first?.recommendationPercent == 85, "catchup options")
        try expect(feed.items.first?.options.map(\.detail) == ["팀 기기에만 설치하고 언제든 내릴 수 있습니다.", nil], "option details")
        try expect(feed.items.first?.decisionRequestID == "req-alpha-1", "decision ID")
        let decision = "decision:req-alpha-1"
        let selection = try await client("selection").submitCatchUpSelection(id: decision, optionOrdinal: 1)
        try expect(selection.recorded && selection.lifecycle == "closed", "selection")
        let opinion = try await client("opinion").submitCatchUpOpinion(id: decision, text: "Check again", originID: "op-1")
        try expect(opinion.recorded && opinion.eventID == "op-ev-1", "opinion")
        let prior = await store.current()
        for (key, status, expected) in [
            ("owner", nil, BridgeError.ownerSessionRequired(action: "pair_owner_session")),
            ("upstream_denied", 403, .unavailable),
            ("upstream_denied", nil, .unavailable),
            ("send_failed", nil, .sendFailed),
            ("delivery_unknown", nil, .deliveryUnknown)
        ] {
            do {
                _ = try await client(key, statusOverride: status).sendMessage(agentID: "alpha", text: "Check again", originID: "retry-1")
                throw CheckFailure(message: "unexpected success for \(key)")
            } catch let error as BridgeError {
                try expect(error == expected, "wrong failure for \(key)")
            }
            let after = await store.current()
            try expect(after == prior, "failure changed cached messages, grant or drafts")
        }
        let receipt = try await client("send").sendMessage(agentID: "alpha", text: "Check again", originID: "retry-1")
        try expect(receipt.ok && receipt.mirrored && receipt.turnID == "turn-retry-1", "retry receipt")
        do {
            _ = try await client("unauthorized").fetchAgents()
            throw CheckFailure(message: "expected grant rejection")
        } catch BridgeError.unauthorized {}
        let saved = await BridgeLocalStore(directory: directory).current()
        try expect(saved.grantVersion == nil && saved.draftsByConversation == ["alpha": "Unsent"], "401 must preserve drafts")
    }

    static func main() async throws {
        let https = "https:" + String(repeating: "/", count: 2)
        let http = "http:" + String(repeating: "/", count: 2)
        let bridgeOrigin = https + "mac.example.ts.net:8446"

        for bad in [http + "example.com:8446", https + "user@mac.ts.net", bridgeOrigin + "?a=1", "not-a-url"] {
            do {
                _ = try BridgeClient.normalizedBaseURL(bad)
                throw CheckFailure(message: "accepted invalid url: \(bad)")
            } catch BridgeError.invalidURL {}
        }
        _ = try BridgeClient.normalizedBaseURL(http + "127.0.0.1:8447")
        _ = try BridgeClient.normalizedBaseURL(bridgeOrigin)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-client-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try await checkContract(directory: tempDir.appendingPathComponent("contract"), origin: bridgeOrigin)
        let mock = MockBridgeTransport()
        let keyStore = InMemoryBridgeKeyStore()
        let store = BridgeLocalStore(directory: tempDir)
        let client = BridgeClient(
            store: store,
            keyStore: keyStore,
            now: { 1_798_691_200 },
            retryDelay: .zero,
            transport: { try await mock.handle($0) }
        )

        await mock.setForcedHTTPStatus((503, #"{"error":"unauthorized"}"#))
        let pairing = try await client.startPairing(bridgeURL: bridgeOrigin)
        try expect(pairing.displayCode == "123456" && !pairing.approved, "startPairing mismatch")
        let checked = try await client.checkPairingStatus(
            bridgeURL: bridgeOrigin,
            pairingID: pairing.pairingID,
            displayCode: pairing.displayCode
        )
        try expect(checked.approved, "checkPairingStatus should be approved")

        await mock.setForcedHTTPStatus((503, "{}"))
        let grant = try await client.redeemPairing(bridgeURL: bridgeOrigin, pairingID: pairing.pairingID)
        let before503 = try keyStore.loadOrCreateKey().publicKey.rawRepresentation
        await mock.setForcedHTTPStatus((503, #"{"error":"unauthorized","context":{"reason":"device_revoked"}}"#))
        _ = try await client.fetchAgents()
        await mock.setPersistent503(true)
        let start = await mock.recordedRequests.count
        do {
            _ = try await client.fetchAgents()
            throw CheckFailure(message: "persistent 503 must fail")
        } catch BridgeError.serviceUnavailable {}
        let attempts = await mock.recordedRequests.count - start
        try expect(attempts == 4, "at most three retries after 503")
        do {
            _ = try await client.fetchAgents(retryOnServiceUnavailable: false)
            throw CheckFailure(message: "status probe must fail on 503")
        } catch BridgeError.serviceUnavailable {}
        do {
            _ = try await client.checkPairingStatus(bridgeURL: bridgeOrigin, pairingID: pairing.pairingID,
                                                    displayCode: pairing.displayCode)
            throw CheckFailure(message: "pairing status must fail on 503")
        } catch BridgeError.serviceUnavailable {}
        do {
            try await client.revokeGrant()
            throw CheckFailure(message: "disconnect must fail on 503")
        } catch BridgeError.serviceUnavailable {}
        let probes = await mock.recordedRequests.count - start - attempts
        try expect(probes == 3, "status probes and disconnect use one attempt each")
        await mock.setPersistent503(false)
        let after503 = try keyStore.loadOrCreateKey().publicKey.rawRepresentation
        let savedGrant = await store.current().grantVersion
        try expect(before503 == after503 && savedGrant == grant.grantVersion, "503 keeps the key and grant")
        try expect(grant.grantVersion == "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "grant version mismatch")
        try expect(grant.agents.count == 2, "expected 2 agents")
        try expect(grant.agents[0].title(Locale(identifier: "ko_KR")) == "알파 비서", "Korean title mismatch")
        try expect(grant.agents[0].channels.count == 3, "expected 3 channels for alpha")
        try expect(grant.agents[0].channels.map(\.shortBadge) == ["cc", "cdx", "ag"], "channel badges mismatch")
        try expect(grant.agents[0].matches("cdx") && grant.agents[0].matches("alpha-ag"), "channel search match failed")

        await client.setSelectedConversation(agentID: "beta", channelID: "ch-beta-cc")
        let refreshedAgents = try await client.fetchAgents()
        try expect(refreshedAgents.map(\.id) == ["alpha"], "fetchAgents should return refreshed list")
        let snapAfterMissing = await client.cachedSnapshot()
        try expect(snapAfterMissing.selectedAgentID == "beta", "fetchAgents must not silently switch away from missing selectedAgentID")
        try expect(
            BridgeClient.resolvedSelection(currentAgentID: "beta", currentChannelID: "ch-beta-cc", available: refreshedAgents)
                == .missingAgent(agentID: "beta"),
            "missing agent must stay missingAgent without silent switch"
        )
        try expect(
            BridgeClient.resolvedSelection(currentAgentID: "alpha", currentChannelID: "ch-alpha-cdx", available: refreshedAgents)
                == .missingChannel(agentID: "alpha", channelID: "ch-alpha-cdx"),
            "missing channel must stay missingChannel without silent switch"
        )
        try expect(
            BridgeClient.resolvedSelection(currentAgentID: nil, currentChannelID: nil, available: refreshedAgents)
                == .ready(agentID: "alpha", channelID: "ch-alpha-cc"),
            "empty selection should default to first available agent and first channel"
        )
        try expect(
            BridgeClient.resolvedSelectedAgentID(current: nil, available: refreshedAgents) == "alpha",
            "empty selectedAgentID should default to first available agent"
        )
        try expect(
            BridgeClient.resolvedSelectedAgentID(current: "", available: refreshedAgents) == "alpha",
            "blank selectedAgentID should default to first available agent"
        )
        try expect(
            BridgeClient.resolvedSelectedAgentID(current: "beta", available: refreshedAgents) == "beta",
            "non-empty missing selectedAgentID must be preserved"
        )
        await client.setSelectedConversation(agentID: "alpha", channelID: "ch-alpha-ag")

        let feed = try await client.fetchCatchUp()
        try expect(!feed.ownerSessionReady, "owner_session_ready should be false")
        try expect(feed.items.count == 4, "expected 4 catchup items")
        let first = feed.items[0]
        try expect(first.kind == .needsReply, "kind mismatch")
        try expect(first.options.count == 2 && first.options[0].recommended && first.options[0].recommendationPercent == 85, "options mismatch")
        try expect(first.latestAgentReply == "내부 테스트 준비 완료", "latest_agent_reply mismatch")
        try expect(first.threadID == "thr-1", "thread_id mismatch")
        try expect(feed.items[1].kind == .completed, "completed kind mismatch")
        try expect(feed.items[2].kind == .failed, "failed kind mismatch")
        try expect(feed.items[3].kind == .skipped, "skipped kind mismatch")

        do {
            _ = try await client.submitCatchUpSelection(id: "decision:req-1", optionOrdinal: 1)
            throw CheckFailure(message: "selection should fail with owner_session_required")
        } catch BridgeError.ownerSessionRequired(let action) {
            try expect(action == "pair_owner_session", "action mismatch")
        }

        do {
            _ = try await client.submitCatchUpOpinion(id: "decision:req-1", text: "보류하자")
            throw CheckFailure(message: "opinion should fail with owner_session_required")
        } catch BridgeError.ownerSessionRequired(let action) {
            try expect(action == "pair_owner_session", "action mismatch")
        }

        await mock.setOwnerPaired(true)
        let selResult = try await client.submitCatchUpSelection(id: "decision:req-1", optionOrdinal: 1)
        try expect(selResult.recorded && selResult.lifecycle == "closed", "selection result mismatch")
        let opResult = try await client.submitCatchUpOpinion(id: "decision:req-1", text: "내일 진행")
        try expect(opResult.recorded && opResult.eventID == "ev-99", "opinion result mismatch")

        let page = try await client.fetchMessages(agentID: "alpha", limit: 20)
        try expect(page.messages.count == 2 && page.nextBefore == "cur-1", "messages page mismatch")
        let agPage = try await client.fetchMessages(agentID: "alpha", limit: 20, channelID: "ch-alpha-ag")
        try expect(agPage.messages.count == 1 && agPage.messages[0].text == "AG 채널 응답", "channel-scoped messages mismatch")

        await client.setDraft("cc 초안", agentID: "alpha", channelID: "ch-alpha-cc")
        await client.setDraft("ag 초안", agentID: "alpha", channelID: "ch-alpha-ag")
        await client.setScrollAnchor("t1:user", agentID: "alpha", channelID: "ch-alpha-cc")
        await client.setScrollAnchor("ag1:assistant", agentID: "alpha", channelID: "ch-alpha-ag")
        let ccDraft = await client.draft(agentID: "alpha", channelID: "ch-alpha-cc")
        let agDraft = await client.draft(agentID: "alpha", channelID: "ch-alpha-ag")
        let ccAnchor = await client.scrollAnchor(agentID: "alpha", channelID: "ch-alpha-cc")
        let agAnchor = await client.scrollAnchor(agentID: "alpha", channelID: "ch-alpha-ag")
        try expect(ccDraft == "cc 초안", "cc draft mismatch")
        try expect(agDraft == "ag 초안", "ag draft mismatch")
        try expect(ccAnchor == "t1:user", "cc scroll anchor mismatch")
        try expect(agAnchor == "ag1:assistant", "ag scroll anchor mismatch")

        for badFilename in ["../secret.png", "sub/a.png", "a\\b.png", "", "bad\0.png"] {
            do {
                _ = try BridgeAttachmentPayload(filename: badFilename, mimeType: "image/png", data: Data("x".utf8))
                throw CheckFailure(message: "must reject bad attachment filename: \(badFilename)")
            } catch BridgeError.invalidInput {}
        }
        let photoPayload = try BridgeAttachmentPayload(
            filename: "capture.png",
            mimeType: "image/png",
            data: Data("png-bytes".utf8)
        )
        let attachReceipt = try await client.sendMessage(
            agentID: "alpha",
            text: "",
            originID: "orig-att",
            channelID: "ch-alpha-ag",
            attachments: [photoPayload]
        )
        try expect(attachReceipt.ok, "attachment-only send must succeed")
        let attachTimeout = await mock.latestTimeoutInterval()
        try expect(attachTimeout == 120, "attachment upload timeout must be 120s")
        let postedAttachments = await mock.latestPostAttachments()
        try expect(postedAttachments.count == 1, "expected 1 uploaded attachment ref")
        try expect(postedAttachments[0]["filename"] == "capture.png", "attachment filename mismatch")
        try expect(postedAttachments[0]["mime_type"] == "image/png", "attachment mime mismatch")
        try expect(postedAttachments[0]["attachment_id"] == "det-orig-att-0-capture.png", "uploaded attachment_id mismatch")
        let postedChannelID = await mock.latestPostChannelID()
        try expect(postedChannelID == "ch-alpha-ag", "post channel_id mismatch")

        let bigFileURL = tempDir.appendingPathComponent("big-11mb.bin")
        let bigChunk = Data(repeating: 0x42, count: 1024 * 1024)
        FileManager.default.createFile(atPath: bigFileURL.path, contents: nil)
        let bigHandle = try FileHandle(forWritingTo: bigFileURL)
        for _ in 0..<11 {
            try bigHandle.write(contentsOf: bigChunk)
        }
        try bigHandle.close()
        var batchPayloads = [
            try BridgeAttachmentPayload(filename: "big-11mb.bin", mimeType: "application/octet-stream", fileURL: bigFileURL)
        ]
        for idx in 1..<7 {
            let smallURL = tempDir.appendingPathComponent("extra-\(idx).txt")
            try Data("item-\(idx)".utf8).write(to: smallURL)
            batchPayloads.append(
                try BridgeAttachmentPayload(filename: "extra-\(idx).txt", mimeType: "text/plain", fileURL: smallURL)
            )
        }
        try expect(batchPayloads[0].sizeBytes == 11 * 1024 * 1024, "file-backed payload supports > 10 MB")
        try expect(batchPayloads[0].inlineData == nil, "file-backed payload does not buffer file in memory")
        let batchReceipt = try await client.sendMessage(
            agentID: "alpha",
            text: "7 attachments with >10MB file",
            originID: "orig-batch-7",
            channelID: "ch-alpha-ag",
            attachments: batchPayloads
        )
        try expect(batchReceipt.ok, "7-attachment streaming batch must succeed")
        let batchRefs = await mock.latestPostAttachments()
        try expect(batchRefs.count == 7, "all 7 streamed attachments referenced in message")

        let longNFC = String(repeating: "한", count: 60) + ".png"
        let trimmedNFC = try BridgeAttachmentPayload.sanitizedFilename(longNFC)
        try expect(trimmedNFC.utf8.count <= 120 && trimmedNFC.hasSuffix(".png"), "long NFC filename must preserve .png within 120 UTF-8 bytes")

        let nfdSyllable = "\u{1112}\u{1161}\u{11AB}"
        let longNFD = String(repeating: nfdSyllable, count: 30) + ".pdf"
        let trimmedNFD = try BridgeAttachmentPayload.sanitizedFilename(longNFD)
        try expect(trimmedNFD.utf8.count <= 120 && trimmedNFD.hasSuffix(".pdf"), "long NFD filename must preserve .pdf within 120 UTF-8 bytes")

        let photoPayloadSame = try BridgeAttachmentPayload(
            filename: "capture.png",
            mimeType: "image/png",
            data: Data("png-bytes".utf8)
        )
        let photoPayloadDifferent = try BridgeAttachmentPayload(
            filename: "capture.png",
            mimeType: "image/png",
            data: Data("different-png-bytes".utf8)
        )
        let retry1 = BridgeClient.resolveRetryOriginID(
            existing: nil,
            text: "재전송",
            attachments: [photoPayload],
            makeOriginID: { "retry-origin-1" }
        )
        await client.setPendingRetry(retry1, agentID: "alpha", channelID: "ch-alpha-ag")
        let storedRetry = await client.pendingRetry(agentID: "alpha", channelID: "ch-alpha-ag")
        try expect(storedRetry == retry1, "pending retry must persist per conversation")
        let retryReused = BridgeClient.resolveRetryOriginID(
            existing: storedRetry,
            text: "재전송",
            attachments: [photoPayloadSame],
            makeOriginID: { "retry-origin-new" }
        )
        try expect(retryReused.originID == "retry-origin-1", "identical text and attachment fingerprint must reuse originID")
        let retryChangedAttachment = BridgeClient.resolveRetryOriginID(
            existing: storedRetry,
            text: "재전송",
            attachments: [photoPayloadDifferent],
            makeOriginID: { "retry-origin-2" }
        )
        try expect(retryChangedAttachment.originID == "retry-origin-2", "changed attachment bytes must mint a new originID")
        let retryChangedText = BridgeClient.resolveRetryOriginID(
            existing: storedRetry,
            text: "수정된 텍스트",
            attachments: [photoPayloadSame],
            makeOriginID: { "retry-origin-3" }
        )
        try expect(retryChangedText.originID == "retry-origin-3", "changed text must mint a new originID")

        let longText = String(repeating: "가", count: 2500)
        try expect(longText.utf8.count > 4096, "test text must exceed 4096 UTF-8 bytes")
        let receipt = try await client.sendMessage(agentID: "alpha", text: longText, originID: "orig-1")
        let textTimeout = await mock.latestTimeoutInterval()
        try expect(textTimeout == 20, "text-only send timeout must remain 20s")
        try expect(receipt.ok && receipt.turnID == "turn-new-42" && receipt.delivery == "started" && !receipt.mirrored, "send receipt mismatch")

        await mock.setForcedHTTPStatus((413, #"{"error":"payload_too_large"}"#))
        do {
            _ = try await client.sendMessage(agentID: "alpha", text: "크기 초과", originID: "orig-413", attachments: [photoPayload])
            throw CheckFailure(message: "413 must throw payloadTooLarge")
        } catch BridgeError.payloadTooLarge {
            try expect(!BridgeError.payloadTooLarge.isTransportOffline, "413 must not be treated as transport offline")
        }

        await mock.setForcedHTTPStatus((502, #"{"error":"upstream_denied"}"#))
        do {
            _ = try await client.sendMessage(agentID: "alpha", text: "상위 403", originID: "orig-502")
            throw CheckFailure(message: "upstream_denied must throw unavailable")
        } catch BridgeError.unavailable {
            try expect(!BridgeError.unavailable.isTransportOffline, "upstream_denied must not be treated as transport offline")
            let stillPaired = await client.cachedSnapshot()
            try expect(stillPaired.grantVersion == grant.grantVersion, "502 upstream auth error must not clear device grant")
        }

        await mock.setForcedHTTPStatus((409, #"{"error":"origin_conflict"}"#))
        do {
            _ = try await client.sendMessage(agentID: "alpha", text: "충돌", originID: "orig-409")
            throw CheckFailure(message: "409 must throw conflict")
        } catch BridgeError.conflict {
            try expect(!BridgeError.conflict.isTransportOffline, "409 must not be treated as transport offline")
        }
        await mock.setForcedHTTPStatus(nil)

        let waiting = await client.cachedSnapshot().catchUp?.items.filter { $0.kind == .needsReply }.map(\.id) ?? []
        try expect(!waiting.isEmpty, "a cached decision must be waiting")
        await mock.setForcedHTTPStatus((200, #"{"owner_session_ready":false,"partial_errors":[{"source":"owner_session","reason":"upstream_unavailable"}],"items":[]}"#))
        let uncheckedFeed = try await client.fetchCatchUp()
        try expect(Set(waiting).isSubset(of: uncheckedFeed.items.map(\.id)), "a session that could not be checked must keep cached decisions")
        await mock.setForcedHTTPStatus(nil)
        _ = try await client.fetchCatchUp()

        await mock.setPartialCatchUpMode(true)
        let partialFeed = try await client.fetchCatchUp()
        try expect(partialFeed.partialErrors.count == 2, "expected 2 partial_errors")
        try expect(partialFeed.items.count == 4, "partial failure must preserve prior cached routine items")
        let preservedDecision = partialFeed.items.first { $0.id == "decision:req-1" }
        try expect(preservedDecision?.latestAgentReply == "내부 테스트 준비 완료", "transcript partial failure must preserve cached latestAgentReply")
        await mock.setPartialCatchUpMode(false)

        await mock.setForceURLErrorCancelled(true)
        do {
            _ = try await client.fetchMessages(agentID: "alpha")
            throw CheckFailure(message: "URLError.cancelled must throw")
        } catch let urlError as URLError where urlError.code == .cancelled {}
        await mock.setForceURLErrorCancelled(false)

        await mock.setForceTimeout(true)
        do {
            _ = try await client.sendMessage(agentID: "alpha", text: "타임아웃 테스트", originID: "orig-timeout")
            throw CheckFailure(message: "URLError.timedOut must throw timedOut")
        } catch BridgeError.timedOut {}
        await mock.setForceTimeout(false)

        for gatewayStatus in [502, 504] {
            await mock.setForcedHTTPStatus((gatewayStatus, #"{"error":"upstream_error"}"#))
            do {
                _ = try await client.submitCatchUpOpinion(id: "decision:req-1", text: "게이트웨이 테스트")
                throw CheckFailure(message: "HTTP \(gatewayStatus) must throw timedOut")
            } catch BridgeError.timedOut {}
        }
        await mock.setForcedHTTPStatus(nil)

        let reloadedStore = BridgeLocalStore(directory: tempDir)
        let offlineSnap = await reloadedStore.current()
        try expect(offlineSnap.bridgeURL == bridgeOrigin, "persisted bridgeURL mismatch")
        try expect(offlineSnap.grantVersion == grant.grantVersion, "persisted grant mismatch")
        try expect(offlineSnap.selectedAgentID == "alpha" && offlineSnap.selectedChannelID == "ch-alpha-ag", "persisted conversation selection mismatch")
        try expect(offlineSnap.catchUp?.items.count == 4, "persisted catchup mismatch")
        try expect(offlineSnap.messagesByAgent["alpha"]?.count == 3, "persisted optimistic + fetched messages mismatch")
        try expect(offlineSnap.messagesByAgent["ch-alpha-ag"]?.count == 2, "persisted channel-isolated messages mismatch")
        try expect(offlineSnap.draftsByConversation["ch-alpha-cc"] == "cc 초안", "persisted cc draft mismatch")
        try expect(offlineSnap.draftsByConversation["ch-alpha-ag"] == "ag 초안", "persisted ag draft mismatch")
        try expect(offlineSnap.pendingRetriesByConversation["ch-alpha-ag"]?.originID == "retry-origin-1", "persisted pending retry mismatch")
        try expect(offlineSnap.scrollAnchorByConversation["ch-alpha-cc"] == "t1:user", "persisted cc scroll anchor mismatch")
        try expect(offlineSnap.scrollAnchorByConversation["ch-alpha-ag"] == "ag1:assistant", "persisted ag scroll anchor mismatch")

        try await checkSavedConversations(in: tempDir)
        try await checkOrigins(in: tempDir)
        try await checkThreads(in: tempDir)
        try checkLatestMessage()
        try checkUnread()
        try checkTimeline()
        try await checkSharedState(in: tempDir)
        try await checkSharedReads(in: tempDir)
        let requestsBefore = await mock.recordedRequests.count
        try await client.refreshLatestMessages()
        let requestsAfter = await mock.recordedRequests.count
        try expect(requestsAfter == requestsBefore + 1, "one request loads the last message of every agent")
        let refreshedSnapshot = await client.cachedSnapshot()
        let latest = refreshedSnapshot.latestMessage(for: "delta")
        try expect(latest?.text == "빌드가 끝났습니다." && latest?.createdAt == "2026-12-31T08:23:30Z",
                   "the picker shows the last message with its own time")
        try expect(refreshedSnapshot.latestMessage(for: "epsilon")?.role == "user", "the last message can be yours")
        try expect(refreshedSnapshot.latestMessage(for: "unknown-agent") == nil, "an agent without a conversation has no message")
        try expect(refreshedSnapshot.messagesByAgent == offlineSnap.messagesByAgent, "refresh leaves cached conversations alone")

        let deniedStore = BridgeLocalStore(directory: tempDir.appendingPathComponent("denied"))
        try await deniedStore.update {
            $0.bridgeURL = bridgeOrigin
            $0.grantVersion = "revoked-grant"
            $0.agents = [BridgeAgent(id: "delta", name: "Delta")]
            $0.messagesByAgent = ["delta": [message("t0:assistant", "assistant", "이전 답", "2026-12-31T08:00:00Z")]]
        }
        let deniedClient = BridgeClient(
            store: deniedStore,
            keyStore: keyStore,
            now: { 1_798_691_200 },
            transport: { try await mock.handle($0) }
        )
        await mock.setForceUnauthorized(true)
        do {
            try await deniedClient.refreshLatestMessages()
            throw CheckFailure(message: "a 401 during refresh must throw unauthorized")
        } catch BridgeError.unauthorized {}
        await mock.setForceUnauthorized(false)
        let deniedSnapshot = await deniedClient.cachedSnapshot()
        try expect(deniedSnapshot.grantVersion == nil && deniedSnapshot.agents.isEmpty && deniedSnapshot.messagesByAgent.isEmpty,
                   "a 401 during refresh clears the stored connection")

        #if canImport(Observation)
        await MainActor.run {
            let router = ChatNavigationRouter()
            router.open(agentID: "alpha", channelID: "ch-alpha-ag")
            let target = router.consume()
            assert(target == ChatNavigationTarget(agentID: "alpha", channelID: "ch-alpha-ag"))
            assert(router.consume() == nil)
        }
        #endif

        let legacy = try JSONDecoder().decode(BridgeCacheSnapshot.self, from: Data("{}".utf8))
        try expect(legacy.automations.isEmpty && !legacy.fileWatchSupported, "legacy cache defaults")
        let fetchedAutomations = try await client.fetchAutomations()
        try expect(fetchedAutomations.count == 2, "expected 2 automations")
        try expect(fetchedAutomations[0].triggerKind == .time && !fetchedAutomations[0].paused, "first automation mismatch")
        try expect(fetchedAutomations[1].triggerKind == .web && fetchedAutomations[1].paused && fetchedAutomations[1].pauseReason == "expired", "second automation pause_reason mismatch")
        let snapWithCaps = await client.cachedSnapshot()
        try expect(snapWithCaps.fileWatchSupported, "capabilities.file_watch must persist")

        let timeCreated = try await client.createAutomation(BridgeAutomationDraft(
            agentID: "alpha",
            triggerKind: .time,
            originID: "fixed-origin-1",
            name: "아침 요약",
            prompt: "일정 알려 줘",
            schedule: "0 9 * * *"
        ))
        try expect(timeCreated.triggerKind == .time, "time trigger mismatch")

        let mailCreated = try await client.createAutomation(BridgeAutomationDraft(
            agentID: "alpha",
            triggerKind: .mail,
            prompt: "청구서 메일 요약",
            fromContains: "billing@example.com",
            subjectContains: "명세서"
        ))
        try expect(mailCreated.triggerKind == .mail, "mail trigger mismatch")

        let webCreated = try await client.createAutomation(BridgeAutomationDraft(
            agentID: "alpha",
            triggerKind: .web,
            prompt: "공지 확인",
            oneShot: false,
            url: https + "example.org/notice",
            webContains: "v2"
        ))
        try expect(webCreated.triggerKind == .web, "web trigger mismatch")

        let buildCreated = try await client.createAutomation(BridgeAutomationDraft(
            agentID: "alpha",
            triggerKind: .build,
            prompt: "빌드 결과 정리",
            repo: "example/project",
            runID: 12345
        ))
        try expect(buildCreated.triggerKind == .build, "build trigger mismatch")

        let fileCreated = try await client.createAutomation(BridgeAutomationDraft(
            agentID: "alpha",
            triggerKind: .file,
            name: "파일 감지",
            prompt: "CSV 확인",
            oneShot: false,
            path: "/tmp/out.csv",
            fileContains: "OK"
        ))
        try expect(fileCreated.triggerKind == .file, "file trigger mismatch")

        let createdBodies = await mock.automationBodies()
        try expect(createdBodies.count == 5, "all 5 trigger payloads must be sent")
        let p0 = try JSONSerialization.jsonObject(with: createdBodies[0]) as? [String: Any] ?? [:]
        try expect(p0["trigger_kind"] as? String == "time" && p0["schedule"] as? String == "0 9 * * *" && p0["origin_id"] as? String == "fixed-origin-1", "time payload mismatch")
        let p1 = try JSONSerialization.jsonObject(with: createdBodies[1]) as? [String: Any] ?? [:]
        try expect(p1["trigger_kind"] as? String == "mail" && p1["from_contains"] as? String == "billing@example.com" && (p1["origin_id"] as? String)?.isEmpty == false, "mail payload mismatch")
        let p2 = try JSONSerialization.jsonObject(with: createdBodies[2]) as? [String: Any] ?? [:]
        try expect(p2["trigger_kind"] as? String == "web" && p2["url"] as? String == https + "example.org/notice" && (p2["one_shot"] as? Bool) == false, "web payload mismatch")
        let p3 = try JSONSerialization.jsonObject(with: createdBodies[3]) as? [String: Any] ?? [:]
        try expect(p3["trigger_kind"] as? String == "build" && p3["repo"] as? String == "example/project" && (p3["run_id"] as? Int) == 12345, "build payload mismatch")
        let p4 = try JSONSerialization.jsonObject(with: createdBodies[4]) as? [String: Any] ?? [:]
        try expect(p4["trigger_kind"] as? String == "file" && p4["path"] as? String == "/tmp/out.csv" && p4["file_contains"] as? String == "OK" && (p4["one_shot"] as? Bool) == false, "file payload mismatch")

        for badDraft in [
            BridgeAutomationDraft(agentID: "alpha", triggerKind: .web, prompt: "잘못된 주소", url: "ftp:bad"),
            BridgeAutomationDraft(agentID: "alpha", triggerKind: .web, prompt: "HTTP 거부", url: http + "example.org"),
            BridgeAutomationDraft(agentID: "alpha", triggerKind: .mail, prompt: "제목 없음", fromContains: "a@b.com"),
            BridgeAutomationDraft(agentID: "alpha", triggerKind: .mail, prompt: "보낸이 없음", subjectContains: "청구서"),
            BridgeAutomationDraft(agentID: "alpha", triggerKind: .file, prompt: String(repeating: "x", count: 2100), path: "/tmp/a.txt")
        ] {
            do {
                _ = try await client.createAutomation(badDraft)
                throw CheckFailure(message: "invalid automation draft must fail client validation")
            } catch BridgeError.invalidInput {}
        }

        await mock.setForcedHTTPStatus((400, #"{"error":"mail_unconfigured","message":"메일 계정이 설정되지 않았습니다."}"#))
        do {
            _ = try await client.createAutomation(BridgeAutomationDraft(
                agentID: "alpha",
                triggerKind: .time,
                prompt: "서버 거절 확인",
                schedule: "0 9 * * *"
            ))
            throw CheckFailure(message: "upstream rejection must throw serverRejected")
        } catch BridgeError.serverRejected(let status, let msg) {
            try expect(status == 400 && msg == "메일 계정이 설정되지 않았습니다.", "serverRejected message mismatch")
        }
        await mock.setForcedHTTPStatus((502, #"{"error":"upstream_auth_failed","message":"ADK auth error"}"#))
        do {
            _ = try await client.fetchAutomations()
            throw CheckFailure(message: "502 must throw serverRejected, not unavailable")
        } catch BridgeError.serverRejected(let status, let msg) {
            try expect(status == 502 && msg == "ADK auth error", "502 serverRejected mismatch")
        }
        await mock.setForcedHTTPStatus(nil)

        let pausedItem = try await client.pauseAutomation(id: "rtn-1")
        try expect(pausedItem.paused, "pauseAutomation mismatch")
        let resumedItem = try await client.resumeAutomation(id: "rtn-1")
        try expect(!resumedItem.paused, "resumeAutomation mismatch")
        try await client.deleteAutomation(id: "rtn-2")

        let persistedWithAutomations = await BridgeLocalStore(directory: tempDir).current()
        try expect(!persistedWithAutomations.automations.contains(where: { $0.id == "rtn-2" }), "deleted automation must be removed from cache")
        try expect(persistedWithAutomations.automations.contains(where: { $0.id == "rtn-1" && !$0.paused }), "resumed automation must persist in cache")
        try expect(persistedWithAutomations.automations.count == 6, "cached automations count mismatch")

        await mock.setForceUnauthorized(true)
        do {
            _ = try await client.fetchMessages(agentID: "alpha")
            throw CheckFailure(message: "401 must throw unauthorized")
        } catch BridgeError.unauthorized {}
        await mock.setForceUnauthorized(false)
        let afterUnauthorized = await BridgeLocalStore(directory: tempDir).current()
        try expect(afterUnauthorized.automations.isEmpty && !afterUnauthorized.fileWatchSupported, "401 must clear automations and file watch capability")
        try expect(afterUnauthorized.grantVersion == nil && afterUnauthorized.messagesByAgent.isEmpty, "unauthorized must clear grant and messages")
        try expect(afterUnauthorized.draftsByConversation["ch-alpha-cc"] == "cc 초안", "unauthorized clearGrant must preserve user drafts")
        try expect(afterUnauthorized.draftsByConversation["ch-alpha-ag"] == "ag 초안", "unauthorized clearGrant must preserve channel drafts")
        try expect(afterUnauthorized.pendingRetriesByConversation["ch-alpha-ag"]?.originID == "retry-origin-1", "unauthorized clearGrant must preserve pending retry records")

        _ = try await client.redeemPairing(bridgeURL: bridgeOrigin, pairingID: pairing.pairingID)
        _ = try await client.fetchMessages(agentID: "alpha")
        await mock.setForcedHTTPStatus((502, #"{"error":"changed","context":{"reason":"partial_revoke"}}"#))
        do {
            try await client.revokeGrant()
            throw CheckFailure(message: "partial revoke reported as success")
        } catch let failure as BridgeError {
            try expect(failure == .serverRejected(status: 502, message: "partial_revoke"), "partial revoke warning")
        }
        await mock.setForcedHTTPStatus(nil)
        _ = try await client.redeemPairing(bridgeURL: bridgeOrigin, pairingID: pairing.pairingID)
        _ = try await client.fetchMessages(agentID: "alpha")
        let keyBeforeOfflineRevoke = try keyStore.loadOrCreateKey().rawRepresentation
        await mock.setForceOffline(true)
        do {
            try await client.revokeGrant()
            throw CheckFailure(message: "offline revoke should still report remote error")
        } catch BridgeError.unreachable {
            try expect(BridgeError.unreachable.isTransportOffline, "unreachable must be transport offline")
        }
        await mock.setForceOffline(false)
        let clearedOffline = await BridgeLocalStore(directory: tempDir).current()
        try expect(clearedOffline.grantVersion == nil && clearedOffline.agents.isEmpty && clearedOffline.messagesByAgent.isEmpty && clearedOffline.catchUp == nil, "offline revoke must clear local cache")
        try expect(clearedOffline.draftsByConversation["ch-alpha-cc"] == "cc 초안", "clearGrant must keep drafts for re-pairing")
        let keyAfterOfflineRevoke = try keyStore.loadOrCreateKey().rawRepresentation
        try expect(keyBeforeOfflineRevoke != keyAfterOfflineRevoke, "revoke must reset local signing key")

        try expect(
            !BridgeClient.isBridgeHealthResponse(statusCode: 200, data: Data("{}".utf8), cacheControl: nil),
            "arbitrary 200 /health must NOT count as responding bridge"
        )
        try expect(
            !BridgeClient.isBridgeHealthResponse(statusCode: 200, data: Data(#"{"ok":true}"#.utf8), cacheControl: "no-store"),
            "arbitrary 200 /health even with no-store must NOT count as responding bridge"
        )
        try expect(
            BridgeClient.isBridgeHealthResponse(
                statusCode: 404,
                data: Data(#"{"error":"not_found"}"#.utf8),
                cacheControl: "no-store"
            ),
            "Bridge JSON 404 not_found with no-store counts as responding bridge"
        )
        try expect(
            BridgeClient.isBridgeHealthResponse(
                statusCode: 401,
                data: Data(#"{"error":"unauthorized"}"#.utf8),
                cacheControl: "no-store"
            ),
            "Bridge JSON 401 unauthorized with no-store counts as responding bridge"
        )
        try expect(
            !BridgeClient.isBridgeHealthResponse(
                statusCode: 404,
                data: Data("<html>404</html>".utf8),
                cacheControl: nil
            ),
            "Plain HTML 404 must not count as Mobile Desk bridge"
        )
        try expect(
            !BridgeClient.isBridgeHealthResponse(
                statusCode: 502,
                data: Data(#"{"error":"upstream_unavailable"}"#.utf8),
                cacheControl: "no-store"
            ),
            "502 must not count as responding bridge"
        )

        actor ProbeURLRecorder {
            var urls: [String] = []
            func record(_ url: String) { urls.append(url) }
            func all() -> [String] { urls }
        }
        let probeRecorder = ProbeURLRecorder()
        let probeTargets = [
            BridgeProbePeer(ip: "100.64.0.10", dnsName: "macbook-a.example.ts.net."),
            BridgeProbePeer(ip: "100.64.0.20", dnsName: "mac-mini.example.ts.net"),
            BridgeProbePeer(ip: "100.64.0.11", dnsName: "lab-macbook.example.ts.net"),
            BridgeProbePeer(ip: "100.64.0.30", dnsName: "homeassistant.example.ts.net"),
            BridgeProbePeer(ip: "100.64.0.31", dnsName: "web200.example.ts.net")
        ]
        let probedResponders = await BridgeClient.probeBridgeResponders(
            peers: probeTargets,
            port: 8446,
            timeout: 0.4,
            transport: { req in
                guard let url = req.url, let host = url.host else {
                    throw URLError(.badURL)
                }
                await probeRecorder.record(url.absoluteString)
                if host == "mac-mini.example.ts.net" && url.scheme == "https" && url.path == "/health" {
                    let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: ["Cache-Control": "no-store"])!
                    return (Data(#"{"error":"not_found"}"#.utf8), resp)
                }
                if host == "100.64.0.10" && url.scheme == "http" && url.path == "/health" {
                    let resp = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: ["Cache-Control": "no-store"])!
                    return (Data(#"{"error":"unauthorized"}"#.utf8), resp)
                }
                if host == "homeassistant.example.ts.net" || host == "100.64.0.30" {
                    let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                    return (Data("<html>Not Found</html>".utf8), resp)
                }
                if host == "web200.example.ts.net" || host == "100.64.0.31" {
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Cache-Control": "no-store"])!
                    return (Data(#"{"ok":true}"#.utf8), resp)
                }
                throw URLError(.cannotConnectToHost)
            }
        )
        try expect(probedResponders == Set(["100.64.0.10", "100.64.0.20"]), "probeBridgeResponders must match DNS HTTPS primary and HTTP IP fallback while rejecting HTTP 200 and HTML 404")
        let recordedProbeURLs = await probeRecorder.all()
        try expect(
            recordedProbeURLs.contains(https + "mac-mini.example.ts.net:8446/health"),
            "probeBridgeResponders must probe https://<dnsName>:8446/health with SNI"
        )
        try expect(
            !recordedProbeURLs.contains(http + "100.64.0.20:8446/health"),
            "when https://<dnsName>:8446/health succeeds, do not fall back to plaintext HTTP"
        )
        try expect(
            !recordedProbeURLs.contains(where: { $0.hasPrefix(https + "100.64.") }),
            "probeBridgeResponders must NEVER probe raw-IP HTTPS without SNI"
        )

        let peers = [
            TailscalePeer(id: "p1", name: "iPhone", ip: "100.64.0.2", os: "iOS", online: true),
            TailscalePeer(id: "p2", name: "MacBook-A", ip: "100.64.0.10", os: "macOS", online: true),
            TailscalePeer(id: "p3", name: "lab-macbook", ip: "100.64.0.11", os: "macOS", online: true),
            TailscalePeer(id: "p4", name: "Mac-mini", ip: "100.64.0.20", os: "macOS", online: true),
            TailscalePeer(id: "p5", name: "homeassistant", ip: "100.64.0.30", os: "linux", online: true),
            TailscalePeer(id: "p6", name: "service-host", ip: "100.64.0.31", os: "linux", online: true)
        ]
        let partition = TailscalePeer.partitionMacPeers(peers, respondingIPs: probedResponders, keepingIPs: ["100.64.0.11"])
        try expect(
            partition.primary.map(\.name) == ["lab-macbook", "MacBook-A", "Mac-mini"],
            "primary list shows kept/authorized Macs plus Bridge responders"
        )
        try expect(
            partition.others.map(\.name) == ["homeassistant", "service-host"],
            "other computers tucked cleanly under collapsible list"
        )

        let alphaMsg1 = BridgeMessage(
            id: "s1",
            turnID: "t1",
            role: "user",
            text: "Deploy the café release checklist",
            createdAt: "2027-01-01T01:00:00Z",
            channelID: "ch-1",
            model: nil,
            attachments: []
        )
        let alphaMsg2 = BridgeMessage(
            id: "s2",
            turnID: "t1",
            role: "assistant",
            text: "Attached the report.",
            createdAt: "2027-01-01T01:01:00Z",
            channelID: "ch-1",
            model: "claude-opus-5-6",
            attachments: [
                BridgeMessageAttachment(
                    id: "att-1",
                    filename: "quarterly-summary.pdf",
                    mimeType: "application/pdf",
                    sizeBytes: 1024,
                    url: nil,
                    thumbnailBase64: nil
                )
            ]
        )
        let betaMsg = BridgeMessage(
            id: "b1",
            turnID: "t2",
            role: "assistant",
            text: "Secret beta note",
            createdAt: "2027-01-01T01:02:00Z",
            channelID: nil,
            model: nil,
            attachments: []
        )
        func search(_ query: String) -> [BridgeMessage] {
            [alphaMsg1, alphaMsg2].filter { BridgeClient.message($0, contains: query) }
        }
        try expect(
            search("   ").map(\.id) == ["s1", "s2"],
            "blank search query returns all messages"
        )
        try expect(
            search("CAFE").map(\.id) == ["s1"],
            "offline search is case-insensitive and diacritic-insensitive"
        )
        try expect(
            search("quarterly-summary").map(\.id) == ["s2"],
            "offline search matches attachment filenames"
        )
        try expect(
            search("opus-5").map(\.id) == ["s2"],
            "offline search matches model names"
        )
        try expect(
            search("Secret beta").isEmpty,
            "offline search stays scoped to the selected conversation's messages"
        )

        var isoSnapshot = BridgeCacheSnapshot(
            bridgeURL: "https://bridge.example",
            grantVersion: "gv-iso",
            agents: [
                BridgeAgent(
                    id: "alpha",
                    name: "Alpha",
                    channels: [BridgeAgentChannel(id: "ch-1", name: "alpha-cc", provider: "claude")]
                )
            ],
            selectedAgentID: "alpha",
            selectedChannelID: "ch-1",
            messagesByAgent: [
                "ch-1": [alphaMsg1, alphaMsg2],
                "ch-revoked": [alphaMsg1],
                "beta": [betaMsg]
            ],
            draftsByConversation: ["ch-1": "keep", "beta": "drop"],
            pendingRetriesByConversation: [
                "ch-1": BridgePendingRetry(originID: "o1", text: "keep", attachmentDigests: []),
                "beta": BridgePendingRetry(originID: "o2", text: "drop", attachmentDigests: [])
            ],
            scrollAnchorByConversation: ["ch-1": "s1", "beta": "b1"],
            lastReadMessageIDByConversation: ["ch-1": "s2", "beta": "b1"],
            latestMessageByAgent: [
                "alpha": BridgeMessage(
                    id: "revoked-ch-msg",
                    turnID: "t3",
                    role: "assistant",
                    text: "From revoked channel",
                    createdAt: "2027-01-01T01:03:00Z",
                    channelID: "ch-revoked",
                    model: nil,
                    attachments: []
                ),
                "beta": betaMsg
            ]
        )
        isoSnapshot.pendingTurns = [("alpha", "ch-1"), ("alpha", "ch-revoked"), ("beta", nil)].map { agentID, channelID in
            BridgePendingTurn(
                agentID: agentID, channelID: channelID, originID: "\(agentID)-\(channelID ?? "")", turnID: nil,
                userMessage: alphaMsg1, priorAssistantIDs: []
            )
        }
        BridgeClient.pruneInaccessibleState(&isoSnapshot)
        try expect(isoSnapshot.pendingTurns.map(\.conversationKey) == ["ch-1"], "pruneInaccessibleState removes waits of revoked agents and channels")
        try expect(
            Array(isoSnapshot.messagesByAgent.keys) == ["ch-1"],
            "pruneInaccessibleState removes revoked agent and channel cached messages"
        )
        try expect(
            Array(isoSnapshot.draftsByConversation.keys) == ["ch-1"]
                && Array(isoSnapshot.scrollAnchorByConversation.keys) == ["ch-1"]
                && Array(isoSnapshot.pendingRetriesByConversation.keys) == ["ch-1"]
                && Array(isoSnapshot.lastReadMessageIDByConversation.keys) == ["ch-1"]
                && isoSnapshot.latestMessageByAgent.isEmpty,
            "pruneInaccessibleState clears all per-conversation metadata and revoked-channel previews"
        )

        let isoStoreDir = FileManager.default.temporaryDirectory.appendingPathComponent("iso-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: isoStoreDir) }
        let isoStore = BridgeLocalStore(directory: isoStoreDir)
        let isoKeyStore = InMemoryBridgeKeyStore()
        let baseSnapshot = isoSnapshot
        try await isoStore.update { state in
            state = baseSnapshot
            state.agents = [
                BridgeAgent(id: "alpha", name: "Alpha", channels: [BridgeAgentChannel(id: "ch-1", name: "alpha-cc", provider: "claude")]),
                BridgeAgent(id: "beta", name: "Beta", channels: []),
                BridgeAgent(id: "gamma", name: "Gamma", channels: [])
            ]
            state.messagesByAgent["beta"] = [betaMsg]
            state.latestMessageByAgent["beta"] = betaMsg
            state.messagesByAgent["gamma"] = [betaMsg]
            state.latestMessageByAgent["gamma"] = betaMsg
        }
        let isoClient = BridgeClient(
            store: isoStore,
            keyStore: isoKeyStore,
            transport: { request in
                guard let url = request.url else { throw URLError(.badURL) }
                if url.path == "/api/mobile/v1/agents/beta/messages" {
                    let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!
                    return (Data(#"{"error":"agent_not_allowed"}"#.utf8), resp)
                }
                if url.path == "/api/mobile/v1/agents/gamma/messages" {
                    let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                    return (Data(#"{"error":"not_found"}"#.utf8), resp)
                }
                if url.path == "/api/mobile/v1/agents" {
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    let body = #"{"agents":["alpha"],"agent_details":[{"id":"alpha","name":"Alpha","channels":[{"id":"ch-1","name":"alpha-cc","provider":"claude"}]}],"grant_version":"gv-iso","expires_in":3600}"#
                    return (Data(body.utf8), resp)
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"messages":[],"next_before":null}"#.utf8), resp)
            }
        )
        do {
            _ = try await isoClient.fetchMessages(agentID: "beta")
            throw CheckFailure(message: "403 agent_not_allowed must throw forbidden")
        } catch BridgeError.forbidden {}
        let afterForbidden = await isoStore.current()
        try expect(
            afterForbidden.messagesByAgent["beta"] == nil
                && afterForbidden.latestMessageByAgent["beta"] == nil
                && afterForbidden.messagesByAgent["ch-1"]?.count == 2
                && afterForbidden.grantVersion == "gv-iso",
            "403 forbidden clears only revoked conversation cache and keeps device grant and allowed agents"
        )
        do {
            _ = try await isoClient.fetchMessages(agentID: "gamma")
            throw CheckFailure(message: "404 disallowed agent must throw notFound")
        } catch BridgeError.notFound {}
        let afterNotFound = await isoStore.current()
        try expect(
            afterNotFound.messagesByAgent["gamma"] == nil
                && afterNotFound.latestMessageByAgent["gamma"] == nil
                && afterNotFound.messagesByAgent["ch-1"]?.count == 2
                && afterNotFound.grantVersion == "gv-iso",
            "404 notFound clears only disallowed conversation cache and keeps allowed agents"
        )
        _ = try await isoClient.fetchAgents()
        let afterAgentsPrune = await isoStore.current()
        try expect(
            afterAgentsPrune.agents.map { $0.id } == ["alpha"]
                && Array(afterAgentsPrune.messagesByAgent.keys) == ["ch-1"],
            "fetchAgents prunes inaccessible conversation caches automatically"
        )
        await isoClient.clearLocalSession()
        let afterClear = await isoStore.current()
        try expect(
            afterClear.grantVersion == nil && afterClear.messagesByAgent.isEmpty,
            "clearLocalSession wipes grant and all cached conversation messages"
        )

        try await verifySharedAgentsLoading()

        print("BridgeClientCheck passed (\(checks.withLock { $0 }) checks)")
    }

    private static func verifySharedAgentsLoading() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-shared-agents-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        actor SharedAgentsMock {
            var requestCount = 0
            var grantVersion = "gv-shared-1"
            var agentID = "alpha"
            var failNext = false
            var failCount = 0
            var malformedNext = false
            private var holdNext = false
            private var entered: CheckedContinuation<Void, Never>?
            private var release: CheckedContinuation<Void, Never>?
            private var requestEntered = false

            func armGate() {
                holdNext = true
                requestEntered = false
            }

            func waitUntilEntered() async {
                if requestEntered { return }
                await withCheckedContinuation { entered = $0 }
            }

            func releaseGate() {
                holdNext = false
                let cont = release
                release = nil
                cont?.resume()
            }

            func setFailNext(_ value: Bool) { failNext = value }
            func setFailCount(_ value: Int) { failCount = value }
            func setMalformedNext(_ value: Bool) { malformedNext = value }
            func setGrant(_ version: String, agentID: String) {
                self.grantVersion = version
                self.agentID = agentID
            }

            func handle(_ request: URLRequest) async throws -> (Data, URLResponse) {
                guard let url = request.url else { throw URLError(.badURL) }
                requestCount += 1
                let shouldHold = holdNext
                if holdNext { holdNext = false }
                let shouldFail = failNext || failCount > 0
                if failNext { failNext = false }
                if failCount > 0 { failCount -= 1 }
                let shouldMalform = malformedNext
                if malformedNext { malformedNext = false }
                let gv = grantVersion
                let id = agentID
                if shouldHold {
                    requestEntered = true
                    let notify = entered
                    entered = nil
                    notify?.resume()
                    await withCheckedContinuation { release = $0 }
                }
                if shouldFail {
                    let resp = HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!
                    return (Data(#"{"error":"unavailable"}"#.utf8), resp)
                }
                if shouldMalform {
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data("not-json".utf8), resp)
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                let body = """
                {"agents":["\(id)"],"agent_details":[{"id":"\(id)","name":"\(id.capitalized)","channels":[{"id":"ch-1","name":"\(id)-cc","provider":"claude"}]}],"grant_version":"\(gv)","expires_in":3600}
                """
                return (Data(body.utf8), resp)
            }
        }

        let mock = SharedAgentsMock()
        let clockBox = Mutex<Int64>(1_700_000_000)
        let store = BridgeLocalStore(directory: dir)
        let keyStore = InMemoryBridgeKeyStore()
        try await store.update { state in
            state.bridgeURL = "https://mac-a.example.test"
            state.grantVersion = "gv-shared-1"
        }
        let client = BridgeClient(
            store: store,
            keyStore: keyStore,
            now: { clockBox.withLock { $0 } },
            retryDelay: .milliseconds(1),
            transport: { try await mock.handle($0) }
        )

        await mock.armGate()
        let concurrentChat = Task { try await client.loadSharedAgents(force: false, retryOnServiceUnavailable: true) }
        await mock.waitUntilEntered()
        let concurrentCall = Task { try await client.loadSharedAgents(force: false, retryOnServiceUnavailable: false) }
        try await Task.sleep(for: .milliseconds(20))
        await mock.releaseGate()
        let (chatAgents, callAgents) = try await (concurrentChat.value, concurrentCall.value)
        try expect(chatAgents.map(\.id) == ["alpha"] && callAgents.map(\.id) == ["alpha"], "concurrent shared loads return same agents")
        let afterConcurrent = await mock.requestCount
        try expect(afterConcurrent == 1, "concurrent loads with different retry flags coalesce via BridgeReads (2 -> 1)")

        _ = try await client.loadSharedAgents(force: false)
        _ = try await client.loadSharedAgents(force: false, retryOnServiceUnavailable: false)
        _ = try await client.loadSharedAgents(force: false)
        let afterTabSwitches = await mock.requestCount
        try expect(afterTabSwitches == 1, "5 cross-screen loads within 15s use 1 request total (5 -> 1)")

        _ = try await client.loadSharedAgents(force: true)
        let afterForce = await mock.requestCount
        try expect(afterForce == 2, "explicit force:true always fetches fresh agents")

        clockBox.withLock { $0 += 16 }
        _ = try await client.loadSharedAgents(force: false)
        let afterExpiry = await mock.requestCount
        try expect(afterExpiry == 3, "expired freshness window fetches fresh agents")

        await mock.setFailNext(true)
        do {
            _ = try await client.loadSharedAgents(force: true, retryOnServiceUnavailable: false)
            throw CheckFailure(message: "503 must fail")
        } catch BridgeError.serviceUnavailable {}
        _ = try await client.loadSharedAgents(force: false)
        let afterFailureRecovery = await mock.requestCount
        try expect(afterFailureRecovery == 5, "live failure clears freshness so next load probes instead of returning stale list")

        await client.clearLocalSession()
        do {
            _ = try await client.loadSharedAgents(force: false)
            throw CheckFailure(message: "disconnected loadSharedAgents must throw notPaired")
        } catch BridgeError.notPaired {}

        await mock.setGrant("gv-shared-2", agentID: "beta")
        try await store.update { state in
            state.bridgeURL = "https://mac-a.example.test"
            state.grantVersion = "gv-shared-2"
        }
        let afterGrantChange = try await client.loadSharedAgents(force: false)
        let countAfterGrantChange = await mock.requestCount
        try expect(
            afterGrantChange.map(\.id) == ["beta"] && countAfterGrantChange == 6,
            "changed grantVersion invalidates freshness automatically without manual clear"
        )

        await mock.setGrant("gv-shared-2", agentID: "gamma")
        try await store.update { state in
            state.bridgeURL = "https://mac-b.example.test"
            state.grantVersion = "gv-shared-2"
        }
        let afterBaseChange = try await client.loadSharedAgents(force: false)
        let countAfterBaseChange = await mock.requestCount
        try expect(
            afterBaseChange.map(\.id) == ["gamma"] && countAfterBaseChange == 7,
            "changed Mac base URL invalidates freshness automatically without manual clear"
        )

        await mock.setMalformedNext(true)
        do {
            _ = try await client.loadSharedAgents(force: true, retryOnServiceUnavailable: false)
            throw CheckFailure(message: "malformed 200 must throw invalidResponse")
        } catch BridgeError.invalidResponse {}
        _ = try await client.loadSharedAgents(force: false)
        let countAfterMalformed = await mock.requestCount
        try expect(countAfterMalformed == 9, "malformed 200 clears freshness so next load probes")

        await mock.setFailCount(1)
        await mock.armGate()
        let callFirstTask = Task { try await client.loadSharedAgents(force: true, retryOnServiceUnavailable: false) }
        await mock.waitUntilEntered()
        let chatSecondTask = Task { try await client.loadSharedAgents(force: true, retryOnServiceUnavailable: true) }
        try await Task.sleep(for: .milliseconds(20))
        await mock.releaseGate()
        do {
            _ = try await callFirstTask.value
            throw CheckFailure(message: "call-first probe must fail fast on 503")
        } catch BridgeError.serviceUnavailable {}
        let chatSecondAgents = try await chatSecondTask.value
        let countAfterCallFirst503 = await mock.requestCount
        try expect(
            chatSecondAgents.map(\.id) == ["gamma"] && countAfterCallFirst503 == 11,
            "call-first 503 coalescing fails fast for probe while chat retries once and succeeds"
        )

        await mock.setFailCount(1)
        await mock.armGate()
        let chatFirstTask = Task { try await client.loadSharedAgents(force: true, retryOnServiceUnavailable: true) }
        await mock.waitUntilEntered()
        let callSecondTask = Task { try await client.loadSharedAgents(force: true, retryOnServiceUnavailable: false) }
        try await Task.sleep(for: .milliseconds(20))
        await mock.releaseGate()
        do {
            _ = try await callSecondTask.value
            throw CheckFailure(message: "chat-first joined probe must fail fast on 503")
        } catch BridgeError.serviceUnavailable {}
        let chatFirstAgents = try await chatFirstTask.value
        let countAfterChatFirst503 = await mock.requestCount
        try expect(
            chatFirstAgents.map(\.id) == ["gamma"] && countAfterChatFirst503 == 13,
            "chat-first 503 coalescing still fails fast for joined probe while chat retries and succeeds"
        )

        await mock.setGrant("gv-shared-3", agentID: "delta")
        await mock.armGate()
        let rotA = Task { try await client.loadSharedAgents(force: true) }
        await mock.waitUntilEntered()
        let rotB = Task { try await client.loadSharedAgents(force: true) }
        try await Task.sleep(for: .milliseconds(20))
        await mock.releaseGate()
        let (rotAgentsA, rotAgentsB) = try await (rotA.value, rotB.value)
        try expect(
            rotAgentsA.map(\.id) == ["delta"] && rotAgentsB.map(\.id) == ["delta"],
            "concurrent grant rotation v2 -> v3 succeeds for both joined callers"
        )

        let roDir = dir.appendingPathComponent("readonly-store", isDirectory: true)
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        let roStore = BridgeLocalStore(directory: roDir)
        try await roStore.update { state in
            state.bridgeURL = "https://mac-b.example.test"
            state.grantVersion = "gv-shared-3"
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path) }
        let roClient = BridgeClient(
            store: roStore,
            keyStore: keyStore,
            now: { clockBox.withLock { $0 } },
            retryDelay: .milliseconds(1),
            transport: { try await mock.handle($0) }
        )
        let roAgents = try await roClient.loadSharedAgents(force: true)
        try expect(
            roAgents.map(\.id) == ["delta"],
            "disk save failure still returns agents instead of throwing notPaired"
        )
    }
}
