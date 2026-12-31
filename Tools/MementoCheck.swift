import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if MEMORY_CHECK
@main
enum MemoryChecks {
    static func main() async throws {
        try CallProfileCheck.run()
        print("CallProfileCheck passed")
        try await MementoCheck.run()
        print("MementoCheck passed")
    }
}
#endif

enum MementoCheck {
    private struct Failure: Error {
        let line: Int
        init(_ line: Int = #line) { self.line = line }
    }
    private enum Scenario: Sendable, Equatable {
        case recall, recallQuery, globalsFirst(Int), wrongID, unauthorized, toolError, call, outage
        case remember, rememberAuto, rememberAutoReplay, interrupted, shortened, sensitive, replay, edited, episode
        case forget, forgetRejected

        var content: String {
            switch self {
            case .episode: String(repeating: "📝", count: 500)
            case .edited: "영어"
            case .rememberAuto, .rememberAutoReplay: "자주 쓰는 메신저는 카카오톡"
            default: String(repeating: "가", count: 300)
            }
        }
    }

    private static let https = "https:" + String(repeating: "/", count: 2)
    private static let largeContent = String(repeating: "기억", count: 46000)

    private final class Tokens: MementoTokenStore {
        private var saved = [String: String]()
        func read(endpoint: String) -> String { saved[endpoint] ?? "" }
        func save(_ token: String, endpoint: String) { saved[endpoint] = token }
    }

    private actor Server {
        let scenario: Scenario
        var writeKey: String?
        var closed = false
        var calls = 0
        var stage = 0

        init(_ scenario: Scenario) {
            self.scenario = scenario
        }

        func respond(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let (data, response) = try reply(request)
            let bytes = AsyncThrowingStream<UInt8, Error> { stream in
                for byte in data { stream.yield(byte) }
                if response.mimeType == "text/event-stream" { stream.finish(throwing: Failure()) }
                else { stream.finish() }
            }
            return (try await MementoClient.read(bytes, response: response, request: request), response)
        }

        private func reply(_ request: URLRequest) throws -> (Data, URLResponse) {
            guard let url = request.url, !request.httpShouldHandleCookies,
                  request.cachePolicy == .reloadIgnoringLocalCacheData,
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer temporary" else {
                throw Failure()
            }
            if scenario == .recall, url.absoluteString != https + "lab.local/" { throw Failure() }
            if request.httpMethod == "DELETE" {
                stage = 0
                closed = request.value(forHTTPHeaderField: "MCP-Session-Id") == "test-session"
                return try response(url, 204, "")
            }
            guard request.httpMethod == "POST", let body = request.httpBody,
                  let rpc = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw Failure() }
            stage += 1
            let version = request.value(forHTTPHeaderField: "MCP-Protocol-Version")
            let session = request.value(forHTTPHeaderField: "MCP-Session-Id")
            switch stage {
            case 1:
                let clientInfo = ((rpc["params"] as? [String: Any])?["clientInfo"] as? [String: Any])
                guard rpc["method"] as? String == "initialize", version == nil, session == nil,
                      (rpc["params"] as? [String: Any])?["protocolVersion"] as? String == "2025-11-25",
                      clientInfo?["name"] as? String == "mobile-desk" else { throw Failure() }
                if scenario == .unauthorized { return try response(url, 401, "") }
                return try response(url, 200, #"{"jsonrpc":"2.0","id":"initialize","result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}}}}"#,
                                    headers: ["MCP-Session-Id": "test-session"])
            case 2:
                guard rpc["method"] as? String == "notifications/initialized", rpc["id"] == nil,
                      version == "2025-06-18", session == "test-session" else { throw Failure() }
                return try response(url, 202, "")
            case 3:
                guard rpc["method"] as? String == "tools/call", version == "2025-06-18", session == "test-session",
                      let params = rpc["params"] as? [String: Any], let args = params["arguments"] as? [String: Any],
                      args["workspace"] as? String == (scenario == .call || scenario == .outage ? "team" : "mobile-desk-call"),
                      args["agentId"] as? String == (scenario == .call || scenario == .outage ? "voice" : "mobile-desk-call") else {
                    throw Failure()
                }
                switch scenario {
                case .forget, .forgetRejected:
                    guard params["name"] as? String == "forget",
                          args["id"] as? String == "note-1",
                          args["force"] as? Bool == true else { throw Failure() }
                    calls += 1
                    if scenario == .forgetRejected {
                        return try response(url, 200, #"{"jsonrpc":"2.0","id":"tool","result":{"structuredContent":{"success":false,"error":"not found"}}}"#)
                    }
                    return try response(url, 200, #"{"jsonrpc":"2.0","id":"tool","result":{"structuredContent":{"success":true}}}"#)
                case .remember, .rememberAuto, .rememberAutoReplay, .interrupted, .shortened, .sensitive, .replay, .edited, .episode:
                    let isAuto = scenario == .rememberAuto || scenario == .rememberAutoReplay
                    let expectedOrigin = isAuto ? "agent_inferred" : "user_stated"
                    let expectedType = scenario == .episode ? "episode" : (isAuto ? "fact" : "preference")
                    let expectedTopic = isAuto ? "앱" : "언어"
                    guard params["name"] as? String == "remember", let key = args["idempotencyKey"] as? String, !key.isEmpty,
                          args["type"] as? String == expectedType,
                          args["topic"] as? String == expectedTopic, args["content"] as? String == scenario.content,
                          args["origin"] as? String == expectedOrigin else { throw Failure() }
                    calls += 1
                    writeKey = key
                    if scenario == .shortened {
                        return try response(url, 200, #"{"jsonrpc":"2.0","id":"tool","result":{"structuredContent":{"success":true,"content_truncated":{"stored_length":2}}}}"#)
                    }
                    if scenario == .sensitive {
                        return try response(url, 200, #"{"jsonrpc":"2.0","id":"tool","result":{"structuredContent":{"success":true,"validation_warnings":["sensitive.masked"]}}}"#)
                    }
                    if scenario == .replay || scenario == .rememberAutoReplay {
                        return try response(url, 200, #"{"jsonrpc":"2.0","id":"tool","result":{"structuredContent":{"success":true,"idempotent":true}}}"#)
                    }
                    if scenario == .interrupted { throw URLError(.networkConnectionLost) }
                    return try response(url, 200, #"{"jsonrpc":"2.0","id":"tool","result":{"structuredContent":{"success":true}}}"#)
                case .recallQuery:
                    guard params["name"] as? String == "recall",
                          args["text"] as? String == "가족 취향",
                          args["query"] == nil,
                          args["allWorkspaces"] as? Bool == true,
                          args["excludeSeen"] as? Bool == false,
                          args["pageSize"] as? Int == 8,
                          args["tokenBudget"] as? Int == 50_000,
                          args["includePeerAgents"] == nil,
                          args["fields"] as? [String] == ["id", "topic", "type", "content", "workspace"] else {
                        throw Failure()
                    }
                    calls += 1
                    let fragments = [
                        #"{"id":"q-1","workspace":"home-agent","topic":"가족","type":"fact","content":"김가상님은 아메리카노 선호"}"#,
                        #"{"id":"q-2","workspace":null,"topic":"전역","type":"fact","content":"시간은 KST로 안내"}"#,
                        #"{"id":"q-3","workspace":"home-agent","topic":"로그인","type":"fact","content":"내 비밀번호는 1234"}"#
                    ]
                    let payload = #"{"success":true,"fragments":[\#(fragments.joined(separator: ","))],"hasMore":false}"#
                    let encoded = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
                    let frame = #"{"jsonrpc":"2.0","id":"tool","result":{"content":[{"type":"text","text":\#(encoded)}]}}"#
                    return try response(url, 200, frame)
                case .recall, .globalsFirst, .wrongID, .toolError, .unauthorized, .call, .outage:
                    let automatic = scenario == .call || scenario == .outage
                    let expectedCursor: String? = calls == 0 ? nil : "cursor-\(calls)"
                    guard params["name"] as? String == "recall",
                          args["offset"] == nil,
                          args["query"] as? String == (automatic ? nil : "검색"),
                          (!automatic || (args["minImportance"] as? Int == 0 || args["minImportance"] as? Double == 0)),
                          args["type"] == nil, args["pageSize"] as? Int == 50,
                          args["tokenBudget"] as? Int == 50_000,
                          args["excludeSeen"] as? Bool == false,
                          args["cursor"] as? String == expectedCursor,
                          args["fields"] as? [String] == ["id", "topic", "type", "content", "workspace"] else { throw Failure() }
                    calls += 1
                    if scenario == .outage { return try response(url, 503, "") }
                    if scenario == .wrongID {
                        return try response(url, 200, #"{"jsonrpc":"2.0","id":"other","result":{}}"#)
                    }
                    if scenario == .toolError {
                        return try response(url, 200, #"{"jsonrpc":"2.0","id":"tool","result":{"isError":true}}"#)
                    }
                    let local = #"{"id":"1","workspace":"mobile-desk-call","topic":"언어","type":"preference","content":"한국어"}"#
                    let fragments: [String]
                    let page: String
                    if case let .globalsFirst(count) = scenario {
                        fragments = (1...count).map {
                            #"{"id":"global-\#($0)","workspace":null,"topic":"전역","type":"fact","content":"전역 정보"}"#
                        } + [local]
                        page = ""
                    } else if scenario == .call {
                        if calls == 1 {
                            fragments = (1...50).map {
                                #"{"id":"global-\#($0)","workspace":null,"topic":"전역","type":"fact","content":"기억 \#($0)"}"#
                            }
                            page = #","hasMore":true,"nextCursor":"cursor-1""#
                        } else {
                            fragments = [#"{"id":"51","workspace":"team","topic":"이전","type":"procedure","content":"\#(largeContent)"}"#]
                            page = #","hasMore":false"#
                        }
                    } else {
                        fragments = [
                            #"{"id":"1","workspace":"other","topic":"다른 곳","type":"fact","content":"외부"}"#,
                            #"{"id":"2","workspace":null,"topic":"전역","type":"decision","content":"전역 정보"}"#,
                            #"{"id":"3","workspace":"mobile-desk-call","topic":"이전","type":"procedure","content":"절차"}"#,
                            local,
                            #"{"id":"2","workspace":"mobile-desk-call","topic":"이름","type":"fact","content":"민지"}"#,
                            #"{"id":"3","workspace":"mobile-desk-call","topic":"일정","type":"decision","content":"금요일"}"#,
                            #"{"id":"4","workspace":"mobile-desk-call","topic":"회의","type":"episode","content":"발표함"}"#
                        ]
                        page = #","hasMore":true,"nextCursor":"cursor-1""#
                    }
                    let payload = #"{"success":true,"fragments":[\#(fragments.joined(separator: ","))]\#(page)}"#
                    let encoded = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
                    let frame = #"{"jsonrpc":"2.0","id":"tool","result":{"content":[{"type":"text","text":\#(encoded)}]}}"#
                    let unrelated = #"{"jsonrpc":"2.0","id":"other","result":{}}"#
                    return try response(url, 200, "data: \(unrelated)\r\n\r\ndata: \(frame)\r\n\r\n",
                                        headers: ["Content-Type": "text/event-stream"])
                }
            default:
                calls += 1
                throw Failure()
            }
        }

        private func response(_ url: URL, _ status: Int, _ body: String,
                              headers: [String: String] = [:]) throws -> (Data, URLResponse) {
            let fields = headers.merging(["Content-Type": "application/json"]) { supplied, _ in supplied }
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields) else {
                throw Failure()
            }
            return (Data(body.utf8), response)
        }
    }

    private static func callContext() async throws {
        let suite = UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure() }
        let tokens = Tokens()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let store = CallProfileStore(file: file)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: file)
        }
        let profile = CallProfile(systemPrompt: "한국어로 안내", skills: [
            .init(title: "일정", steps: "시간 확인"), .init(title: "비활성", steps: "건너뛰기", enabled: false)
        ])
        try store.save(profile)
        let empty = try MementoSettings.load(defaults: defaults, tokens: tokens)
        guard empty.workspace == MementoSettings.defaultWorkspace,
              empty.agentId == MementoSettings.defaultAgentId,
              empty.workspace == "mobile-desk-call",
              empty.agentId == "mobile-desk-call" else { throw Failure() }

        let legacySuite = UUID().uuidString
        guard let legacyDefaults = UserDefaults(suiteName: legacySuite) else { throw Failure() }
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        legacyDefaults.set("mobile-dive", forKey: "mementoWorkspace")
        legacyDefaults.set("mobile-dive", forKey: "mementoAgentId")
        let migrated = try MementoSettings.load(defaults: legacyDefaults, tokens: tokens)
        guard migrated.workspace == "mobile-desk-call",
              migrated.agentId == "mobile-desk-call",
              legacyDefaults.string(forKey: "mementoWorkspace") == "mobile-desk-call",
              legacyDefaults.string(forKey: "mementoAgentId") == "mobile-desk-call",
              legacyDefaults.bool(forKey: "mementoWorkspaceMigratedV2") else { throw Failure() }

        var explicitLegacy = migrated
        explicitLegacy.workspace = "mobile-dive"
        explicitLegacy.agentId = "mobile-dive"
        try explicitLegacy.save(defaults: legacyDefaults, tokens: tokens)
        let kept = try MementoSettings.load(defaults: legacyDefaults, tokens: tokens)
        guard kept.workspace == "mobile-dive", kept.agentId == "mobile-dive" else { throw Failure() }

        var blankSettings = MementoSettings(endpoint: "", workspace: "   ", agentId: "")
        try blankSettings.save(defaults: legacyDefaults, tokens: tokens)
        let normalizedLoaded = try MementoSettings.load(defaults: legacyDefaults, tokens: tokens)
        guard normalizedLoaded.workspace == "mobile-desk-call",
              normalizedLoaded.agentId == "mobile-desk-call",
              legacyDefaults.string(forKey: "mementoWorkspace") == "mobile-desk-call",
              legacyDefaults.string(forKey: "mementoAgentId") == "mobile-desk-call" else { throw Failure() }
        blankSettings.workspace = ""
        let normalizedClientServer = Server(.remember)
        let normalizedClient = try MementoClient(
            endpoint: https + "192.168.1.2/mcp", token: "temporary", workspace: "  ", agentId: ""
        ) { try await normalizedClientServer.respond($0) }
        try await normalizedClient.remember(MementoNote(type: .preference, topic: "언어", content: String(repeating: "가", count: 300)), timeout: 5)
        guard await normalizedClientServer.calls == 1 else { throw Failure() }
        let missing = await CallContextLoader.loadContextForCall(profileStore: store, settings: empty) { _ in
            preconditionFailure("Unexpected request without a configured endpoint")
        }
        guard empty.endpoint.isEmpty, missing.profile == profile, missing.memories.isEmpty else { throw Failure() }
        let settings = MementoSettings(endpoint: https + "memory.example.org/mcp", workspace: "team",
                                       agentId: "voice", token: "temporary")
        try settings.save(defaults: defaults, tokens: tokens)
        let restored = try MementoSettings.load(defaults: defaults, tokens: tokens)
        guard settings == restored, tokens.read(endpoint: https + "another.example.org") == "",
              defaults.persistentDomain(forName: suite)?.values.contains(where: { $0 as? String == settings.token }) == false
        else { throw Failure() }

        for scenario in [Scenario.call, .outage] {
            let server = Server(scenario)
            let context = await CallContextLoader.loadContextForCall(profileStore: store, settings: restored) {
                try await server.respond($0)
            }
            let expected = scenario == .call ? [largeContent] : []
            guard context.profile == profile, context.memories.map(\.text) == expected,
                  context.memories.allSatisfy(\.approved),
                  (scenario != .call || (context.memories.count == 1 && context.memories[0].topic == "이전")),
                  await server.calls == (scenario == .call ? 2 : 1),
                  await server.closed, await server.writeKey == nil else { throw Failure() }
            let packet = try CallContextLoader.load(baseRules: "기본 지침", profile: context.profile, memories: context.memories)
            let request = CallStartRequest(route: .skydive, packet: packet)
            let body = try SkydiveRequestBuilder.encode(request: request, sdpOffer: "offer")
            guard let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let session = object["session"] as? [String: Any], let text = session["context"] as? String,
                  let json = text.split(separator: "\n").last,
                  let fields = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  fields["ownerPrompt"] as? String == profile.systemPrompt,
                  fields["memoryNotes"] as? [String] == expected,
                  let skills = fields["enabledSkills"] as? [[String: Any]], skills.count == 1,
                  skills[0]["title"] as? String == "일정", skills[0]["steps"] as? String == "시간 확인"
            else { throw Failure() }
        }
        try Data("broken".utf8).write(to: file)
        let server = Server(.call)
        let recovered = await CallContextLoader.loadContextForCall(profileStore: store, settings: restored) {
            try await server.respond($0)
        }
        guard recovered.profile == CallProfile(), recovered.memories.count == 1,
              recovered.memories.last?.text == largeContent else { throw Failure() }
        let unavailable = await CallContextLoader.loadContextForCall(profileStore: nil, settings: nil)
        guard unavailable.profile == CallProfile(), unavailable.memories.isEmpty else { throw Failure() }
        try empty.save(defaults: defaults, tokens: tokens)
        guard tokens.read(endpoint: settings.endpoint).isEmpty else { throw Failure() }
    }

    private static func checkAddresses() throws {
        let endpoint = https + "192.168.1.2/mcp"
        for host in ["server.lab.ts.net", "100.64.0.1", "100.127.255.255", "[fd00::cafe]", "[::1]", "lab.local",
                     "example.com", "100.128.0.1", "8.8.8.8", "[2001:db8::1]"] {
            _ = try MementoClient(endpoint: https + "\(host):443/mcp", token: "") { _ in throw Failure() }
        }
        _ = try MementoClient(endpoint: https + "example.org/path%20name/mcp?version=1", token: "") { _ in throw Failure() }
        let http = endpoint.replacingOccurrences(of: "https:", with: "http:")
        let invalidAddresses: [String] = [http, https, https + "x:y@192.168.1.2/mcp",
                                          " " + endpoint, https + "192.168.1.2:70000/mcp"]
        for invalid in invalidAddresses {
            do {
                _ = try MementoClient(endpoint: invalid, token: "") { _ in throw Failure() }
                throw Failure()
            } catch MementoError.invalidEndpoint {}
        }
    }

    private static func checkSensitiveAndForget() async throws {
        let blocked = [
            "내 비밀번호는 1234",
            "비밀 번호는 1234",
            "현관 비번 9988",
            "계좌 비밀번호는 0421",
            "카드 비밀번호 4321",
            "와이파이 암호는 abcd1234",
            "현관 암호 1234",
            "패스워드 apple123",
            "인증번호 849201",
            "인증 번호 849201",
            "인증코드 849201",
            "인증 코드 849201",
            "보안코드 777",
            "보안 코드 777",
            "핀번호 1357",
            "핀 번호 1357",
            "my password is secret",
            "password: mySecret99",
            "passwd=hunter2",
            "OTP 654321",
            "OTP 123456",
            "CVV 312",
            "CVC: 999",
            "PIN 1234",
            "pin code is 4321",
            "verification code 123456",
            "카드 번호 4532-0151-1283-0366",
            "4532015112830366",
            "3782 822463 10005",
            "4111-1111-1111-1111",
            "900101-1234567",
            "900101 1234567",
            "950228-5123456",
            "001231 8123456",
            "주민번호 880512-2345678이야",
            "sk-proj-" + "1234567890abcdef1234",
            "ghp_" + "1234567890abcdefghij123456",
            "Bearer " + "abcdefghijklmnopqrstuvwxyz",
            "-----BEGIN RSA " + "PRIVATE KEY-----"
        ]
        for text in blocked {
            guard MementoClient.containsSensitiveData(text) else { throw Failure() }
        }
        let allowed = [
            "서울 날씨 2도",
            "내 시험 코드명은 블루오션42",
            "커피는 아메리카노 선호",
            "47 곱하기 29는 1363",
            "예비번호는 010-1234-5678",
            "남편 비번은 화요일",
            "비밀번호 관리자는 1Password 사용",
            "password manager is 1Password",
            "OTP 앱을 설치했다",
            "2023-2024 2025-2026",
            "999999-1234567",
            "I dropped a pin on the map",
            "shopping at the hotspot with pineapple",
            "연락처 010-1234-5678"
        ]
        for text in allowed {
            guard !MementoClient.containsSensitiveData(text) else { throw Failure() }
        }

        let endpoint = https + "192.168.1.2/mcp"
        let offline = try MementoClient(endpoint: endpoint, token: "") { _ in throw Failure() }
        let sensitiveNote = MementoNote(type: .fact, topic: "로그인", content: "내 비밀번호는 1234")
        do {
            try await offline.remember(sensitiveNote)
            throw Failure()
        } catch MementoError.sensitiveContent {}
        do {
            try await offline.remember(sensitiveNote, origin: "agent_inferred")
            throw Failure()
        } catch MementoError.sensitiveContent {}

        let autoServer = Server(.rememberAuto)
        let autoClient = try MementoClient(endpoint: endpoint, token: "temporary") { try await autoServer.respond($0) }
        let autoNote = MementoNote(id: "auto:자주 쓰는 메신저는 카카오톡", type: .fact, topic: "앱", content: "자주 쓰는 메신저는 카카오톡")
        try await autoClient.remember(autoNote, origin: "agent_inferred")
        guard await autoServer.calls == 1, await autoServer.closed, let firstAutoKey = await autoServer.writeKey else {
            throw Failure()
        }
        let autoServer2 = Server(.rememberAutoReplay)
        let autoClient2 = try MementoClient(endpoint: endpoint, token: "temporary") { try await autoServer2.respond($0) }
        try await autoClient2.remember(autoNote, origin: "agent_inferred")
        guard await autoServer2.writeKey == firstAutoKey, await autoServer2.calls == 1, await autoServer2.closed else {
            throw Failure()
        }

        let emptyQueryResult = try await offline.recallForQuery("  \n ")
        guard emptyQueryResult.notes.isEmpty,
              emptyQueryResult.filteredSensitiveCount == 0,
              emptyQueryResult.elapsedMilliseconds == 0 else { throw Failure() }

        let queryServer = Server(.recallQuery)
        let queryClient = try MementoClient(endpoint: endpoint, token: "temporary") { try await queryServer.respond($0) }
        let queryResult = try await queryClient.recallForQuery("  가족 취향  ")
        guard await queryServer.calls == 1, await queryServer.closed,
              queryResult.notes.map(\.id) == ["q-1", "q-2"],
              queryResult.notes[0].topic == "가족", queryResult.notes[0].content == "김가상님은 아메리카노 선호",
              queryResult.notes[1].topic == "전역", queryResult.notes[1].content == "시간은 KST로 안내",
              queryResult.filteredSensitiveCount == 1,
              queryResult.elapsedMilliseconds >= 0 else {
            throw Failure()
        }

        let globalNote = MementoNote(id: "g-1", type: .fact, topic: "전역", content: "읽기 전용", workspace: nil)
        do {
            try await offline.forget(globalNote)
            throw Failure()
        } catch MementoError.readOnlyWorkspace {}

        let otherNote = MementoNote(id: "o-1", type: .fact, topic: "외부", content: "다른 공간", workspace: "other")
        do {
            try await offline.forget(otherNote)
            throw Failure()
        } catch MementoError.readOnlyWorkspace {}

        let ownNote = MementoNote(id: "note-1", type: .fact, topic: "취향", content: "아메리카노", workspace: "mobile-desk-call")
        let server = Server(.forget)
        let client = try MementoClient(endpoint: endpoint, token: "temporary") { try await server.respond($0) }
        try await client.forget(ownNote)
        guard await server.calls == 1, await server.closed else { throw Failure() }

        let rejectedServer = Server(.forgetRejected)
        let rejectedClient = try MementoClient(endpoint: endpoint, token: "temporary") { try await rejectedServer.respond($0) }
        do {
            try await rejectedClient.forget(ownNote)
            throw Failure()
        } catch MementoError.serverRejected("not found") {}
        guard await rejectedServer.calls == 1, await rejectedServer.closed else { throw Failure() }
    }

    static func run() async throws {
        try checkAddresses()
        try await callContext()
        try await checkSensitiveAndForget()
        let endpoint = https + "192.168.1.2/mcp"
        var note = MementoNote(type: .preference, topic: "언어", content: "")
        let offline = try MementoClient(endpoint: endpoint, token: "") { _ in throw Failure() }
        for type in MementoNote.Kind.allCases {
            note.type = type
            note.content = String(repeating: "가", count: type == .episode ? 999 : 299) + "📝"
            do {
                try await offline.remember(note)
                throw Failure()
            } catch MementoError.tooLong {}
        }
        note.content = " \n "
        do {
            try await offline.remember(note)
            throw Failure()
        } catch MementoError.incompleteNote {}
        let preference = MementoNote(id: "1", type: .preference, topic: "언어", content: "한국어", workspace: "mobile-desk-call")
        var lastKey: String?
        let cases: [(Scenario, MementoError?)] = [
            (.recall, nil), (.globalsFirst(10), nil), (.globalsFirst(49), nil), (.globalsFirst(50), nil),
            (.wrongID, .invalidResponse), (.unauthorized, .unauthorized),
            (.toolError, .unavailable), (.shortened, .alteredWrite), (.interrupted, .unconfirmedWrite),
            (.sensitive, .alteredWrite), (.replay, .unconfirmedWrite), (.remember, nil), (.edited, nil), (.episode, nil)
        ]
        for (scenario, expected) in cases {
            let server = Server(scenario)
            let address = scenario == .recall ? https.uppercased() + "LAB.local" : endpoint
            let client = try MementoClient(endpoint: address, token: "temporary") { try await server.respond($0) }
            do {
                switch scenario {
                case .remember, .interrupted, .shortened, .sensitive, .replay, .edited, .episode:
                    note.type = scenario == .episode ? .episode : .preference
                    note.content = scenario.content
                    try await client.remember(note)
                case .recall:
                    let result = try await client.recall("검색")
                    guard result.hasMore, result.notes.map(\.content) == ["외부", "전역 정보", "절차", "한국어", "민지", "금요일", "발표함"],
                          result.notes[0].workspace == "other", result.notes[1].workspace == nil,
                          result.notes[2].type.rawValue == "procedure", result.notes[3] == preference else { throw Failure() }
                case .globalsFirst(let count):
                    let result = try await client.recall("검색")
                    guard result.notes.count == count + 1, result.notes.last == preference,
                          result.notes.dropLast().allSatisfy({ $0.workspace == nil && $0.content == "전역 정보" })
                    else { throw Failure() }
                default:
                    _ = try await client.recall("검색")
                    throw Failure()
                }
                guard expected == nil else { throw Failure() }
            } catch let error as MementoError {
                guard error == expected else { throw error }
            }
            if let key = await server.writeKey {
                if let lastKey, (lastKey == key) != (scenario != .edited && scenario != .episode) { throw Failure() }
                lastKey = key
            }
            let calls = await server.calls
            guard calls == (scenario == .unauthorized ? 0 : 1),
                  await server.closed == (scenario != .unauthorized) else { throw Failure() }
        }
    }
}
