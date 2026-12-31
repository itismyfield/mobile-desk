#if SKYDIVE_ACCOUNT_CHECK
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main
private enum SkydiveAccountCheck {
    private struct Failure: Error {
        let name: String
        init(_ name: String) { self.name = name }
    }

    private enum Reply: Sendable {
        case http(Int, String)
        case nonHTTP
        case failed
    }

    private actor Mock: SkydiveTokenProvider {
        private let replies: [Reply]
        private let initial: SkydiveAccessToken
        private let renewed: SkydiveAccessToken?
        private(set) var requests: [URLRequest] = []
        private(set) var reads = 0
        private(set) var refreshes = 0

        init(_ replies: [Reply], initial: SkydiveAccessToken = .init("first", accountID: "fixture"),
             renewed: SkydiveAccessToken? = SkydiveAccessToken("second", accountID: "fixture")) {
            self.replies = replies
            self.initial = initial
            self.renewed = renewed
        }

        nonisolated var client: SkydiveAccountClient {
            SkydiveAccountClient(tokenProvider: self) { request in try await self.respond(request) }
        }

        func accessToken() async throws -> SkydiveAccessToken {
            reads += 1
            return initial
        }

        func refreshToken() async throws -> SkydiveAccessToken {
            refreshes += 1
            guard let renewed else { throw SkydiveAuthError.refreshFailed }
            return renewed
        }

        private func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
            let index = requests.count
            requests.append(request)
            guard let url = request.url, replies.indices.contains(index) else { throw Failure("unexpected request") }
            switch replies[index] {
            case .http(let status, let body):
                guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
                else { throw Failure("fixture response") }
                return (Data(body.utf8), response)
            case .nonHTTP:
                return (Data(), URLResponse(url: url, mimeType: nil, expectedContentLength: 0, textEncodingName: nil))
            case .failed:
                throw Failure("transport failure")
            }
        }
    }

    private typealias Check = (Bool, String) throws -> Void
    private static let offer = "v=0\r\ns=offer\r\n"
    private static let answer = "v=0\r\ns=answer\r\n"
    private static let success = #"{"transport":{"sdp":"v=0\r\ns=answer\r\n"}}"#
    private static let unauthorized = Reply.http(401, "")

    static func main() async throws {
        var count = 0
        func check(_ passed: Bool, _ name: String) throws {
            guard passed else { throw Failure(name) }
            count += 1
        }
        let packet = try CallInstructionAssembler.assemble(
            baseRules: "fixture rules", ownerPrompt: "한글 e\u{301} é \"\n\\\u{2028}",
            enabledSkills: [.init(title: "제목", steps: "한 단계", enabled: true)], memoryNotes: []
        )
        let start = CallStartRequest(route: .skydive, packet: packet)
        let token = SkydiveAccessToken("fixture-value")
        let direct = Mock([.http(200, success)], initial: token)
        let result = try await direct.client.exchangeAnswer(request: start, sdpOffer: offer)
        try check(result.utf8.elementsEqual(answer.utf8), "preserve answer bytes")
        let minimal = Mock([.http(200, #"{"transport":{"sdp":"v=0"}}"#)])
        try check(try await minimal.client.exchangeAnswer(request: start, sdpOffer: offer) == "v=0",
                  "only require SDP version prefix")
        let requests = await direct.requests
        try check(requests.count == 1, "one successful POST")
        try check(await direct.refreshes == 0, "no refresh on success")
        let session = try inspect(requests[0], packet: packet, check: check)
        try check(Set(session.keys) == ["type", "context", "computer"], "no history on fresh call")
        try check(requests[0].value(forHTTPHeaderField: "User-Agent") == "MobileDesk/1.0 (iOS) SkydiveEvents/1",
                  "SkydiveEvents user agent")
        try check(requests[0].value(forHTTPHeaderField: "ChatGPT-Account-Id") == nil, "optional account header")
        try check(!String(describing: token).contains("fixture-value") &&
                  !String(describing: packet).contains("fixture rules"), "redacted descriptions")

        let video = Mock([.http(200, success)])
        let computer = CallStartRequest(route: .skydive, packet: packet, computerVideoSize: (640, 960))
        _ = try await video.client.exchangeAnswer(request: computer, sdpOffer: offer)
        let sent = await video.requests
        let mobile = try inspect(sent[0], packet: packet, computer: true, check: check)
        try check((mobile["computer"] as? [String: Any])?["platform"] as? String == "macos", "mobile offer")

        let snapshot = try history(check)
        let retry = Mock([unauthorized, .http(201, success)])
        let retried = try await retry.client.exchangeAnswer(request: start, sdpOffer: offer, history: snapshot)
        try check(retried == answer, "successful 201 after refresh")
        let attempts = await retry.requests
        try check(attempts.count == 2, "one retry")
        try check(await retry.reads == 1, "single initial token read")
        try check(await retry.refreshes == 1, "single refresh")
        try check(attempts[0].httpBody == attempts[1].httpBody, "identical retry body")
        for (attempt, value) in zip(attempts, ["first", "second"]) {
            try check(attempt.value(forHTTPHeaderField: "Authorization") == "Bearer " + value, "bearer rotation")
            try check(attempt.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "fixture", "stable account")
            let resumed = try inspect(attempt, packet: packet, check: check)
            guard let offered = resumed["history"] as? [String: Any],
                  let state = resumed["state_snapshot"] as? [String: Any],
                  let tasks = state["tasks"] as? [[String: Any]] else { throw Failure("missing snapshot") }
            try check(offered["retention_days"] as? Int == 30, "history retention")
            try check(offered["resume"] as? Bool == false, "keep resume false on both attempts")
            try check(tasks.first?["context"] as? String == "task context", "preserve task context")
            try check((tasks.first?["transport"] as? [String: String])?["context"] == "nested",
                      "preserve nested transport and context")
        }

        let expired = Mock([unauthorized, unauthorized])
        try check(try await rejects(expired, start, .unauthorized), "second 401 ends exchange")
        try check(await expired.requests.count == 2, "no third POST")
        try check(await expired.refreshes == 1, "no second refresh")
        let failed = Mock([unauthorized], renewed: nil)
        try check(try await rejects(failed, start, .transportFailed), "refresh failure preserves login")
        try check(await failed.requests.count == 1, "no POST on failed refresh")
        let switched = Mock([unauthorized], renewed: SkydiveAccessToken("second", accountID: "different"))
        try check(try await rejects(switched, start, .unauthorized), "reject changed account")
        try check(await switched.requests.count == 1, "no cross-account replay")
        let invalid = Mock([], initial: .init("invalid\r\nheader"))
        try check(try await rejects(invalid, start, .unauthorized), "reject malformed credential")
        try check(await invalid.requests.isEmpty, "no POST with malformed credential")
        let wrong = Mock([])
        try check(try await rejects(wrong, .init(route: .direct, packet: packet), .invalidRequest), "route check")
        try check(await wrong.reads == 0, "check route before reading token")

        let failures: [(Reply, SkydiveAccountError, String)] = [
            (.http(200, #"{"transport":{"sdp":""}}"#), .invalidSDP, "empty answer"),
            (.http(201, #"{"transport":{"sdp":" \r\n\t"}}"#), .invalidSDP, "blank answer"),
            (.http(200, #"{"transport":{"sdp":"garbage"}}"#), .invalidSDP, "missing SDP version"),
            (.http(500, success), .httpStatus(500), "server error"),
            (.http(307, success), .httpStatus(307), "redirect response"),
            (.http(200, "{"), .invalidResponse, "malformed JSON"),
            (.http(200, #"{"sdp":"v=0"}"#), .invalidResponse, "missing transport"),
            (.http(200, #"{"transport":{"sdp":42}}"#), .invalidResponse, "non-string answer"),
            (.nonHTTP, .invalidResponse, "non-HTTP response"),
            (.failed, .transportFailed, "sanitize transport failure")
        ]
        for (reply, expected, name) in failures {
            let mock = Mock([reply])
            try check(try await rejects(mock, start, expected), name)
            try check(await mock.refreshes == 0, "only 401 triggers refresh")
            try check(await mock.requests.count == 1, "no retry after other failures")
        }
        print("SkydiveAccountCheck passed \(count) checks")
    }

    private static func inspect(
        _ request: URLRequest, packet: CallInstructionPacket, computer: Bool = false, check: Check
    ) throws -> [String: Any] {
        try check(request.httpMethod == "POST" && request.url?.absoluteString == "https:" + "/" + "/chatgpt.com/realtime/sd",
                  "signaling endpoint")
        try check(request.value(forHTTPHeaderField: "Content-Type") == "application/json", "JSON content type")
        try check(request.value(forHTTPHeaderField: "Cache-Control") == "no-store" &&
                  request.cachePolicy == .reloadIgnoringLocalCacheData, "no request caching")
        try check(!request.httpShouldHandleCookies && request.value(forHTTPHeaderField: "Cookie") == nil, "no cookies")
        guard let data = request.httpBody,
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let session = body["session"] as? [String: Any], let context = session["context"] as? String,
              let transport = body["transport"] as? [String: Any] else { throw Failure("missing body") }
        try check(Set(body.keys) == ["session", "transport"] && session["type"] as? String == "skydive", "envelope")
        try check(context.utf8.elementsEqual(packet.instructions.utf8), "exact packet bytes")
        try check(session["screen_size"] == nil && session["computer"] != nil && session["transport"] == nil,
                  "always send computer config")
        try check(transport["type"] as? String == "webrtc" && transport["dcid"] as? Int == 0 &&
                  transport["sdp"] as? String == offer, "WebRTC offer")
        return session
    }

    private static func rejects(
        _ mock: Mock, _ start: CallStartRequest, _ expected: SkydiveAccountError
    ) async throws -> Bool {
        do {
            _ = try await mock.client.exchangeAnswer(request: start, sdpOffer: offer)
            return false
        } catch let error as SkydiveAccountError {
            return error == expected
        }
    }

    private static func history(_ check: Check) throws -> SkydiveHistorySnapshot {
        var history = SkydiveHistory()
        let event = Data("""
        {"type":"memory.update","update":{"update_id":"direct","base_revision":0,
         "context":"override","transport":{},"screen_size":{},
         "upsert_tasks":[{"id":1,"context":"task context","transport":{"context":"nested"}}]}}
        """.utf8)
        try check(history.ingest(event) == .applied(revision: 1, updateID: "direct"), "apply update")
        try check(history.ingest(event) == .duplicate(revision: 1, updateID: "direct"), "duplicate before stale base check")

        func part(_ id: Int, _ index: Int) throws -> Data {
            let bytes = Data(#"{"update_id":"part-\#(id)","base_revision":\#(id)}"#.utf8)
            let split = bytes.count / 2
            let slice = index == 0 ? bytes.prefix(split) : bytes.dropFirst(split)
            let chunk: [String: Any] = [
                "update_id": "part-\(id)", "count": 2, "index": index, "data": slice.base64EncodedString()
            ]
            return try JSONSerialization.data(withJSONObject: ["type": "memory.update.chunk", "chunk": chunk])
        }
        for id in 1...8 {
            try check(history.ingest(try part(id, 1)) == .buffered, "buffer eight concurrent updates")
        }
        try check(history.ingest(try part(9, 1)) == .rejected, "reject ninth update while full")
        try check(history.ingest(try part(1, 0)) == .applied(revision: 2, updateID: "part-1"), "finish first update")
        try check(history.ingest(try part(9, 1)) == .buffered, "reuse released slot")
        for id in 2...9 {
            try check(history.ingest(try part(id, 0)) == .applied(revision: id + 1, updateID: "part-\(id)"), "retain interleaved pieces")
        }
        return history.snapshot()
    }
}
#endif
