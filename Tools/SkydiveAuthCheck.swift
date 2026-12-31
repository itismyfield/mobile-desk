#if SKYDIVE_AUTH_CHECK
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class InMemoryKeychainBox: SkydiveKeychainBox, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: Data] = [:]

    func read(account: String) -> Data? {
        lock.withLock { entries[account] }
    }

    func save(_ data: Data, account: String) {
        lock.withLock { entries[account] = data }
    }

    func delete(account: String) {
        lock.withLock { entries[account] = nil }
    }

    var saved: SkydiveAuthSession? {
        guard let data = read(account: "session") else { return nil }
        return try? JSONDecoder().decode(SkydiveAuthSession.self, from: data)
    }
}

@MainActor
private final class RefreshStub {
    private let response: SkydiveAuthSession
    private let pause: Bool
    private var arrival: CheckedContinuation<Void, Never>?
    private var suspended: CheckedContinuation<Void, Never>?
    private(set) var calls: [SkydiveAuthSession] = []

    init(_ response: SkydiveAuthSession, pause: Bool = false) {
        self.response = response
        self.pause = pause
    }

    func run(_ session: SkydiveAuthSession) async -> SkydiveAuthSession {
        calls.append(session)
        if pause && calls.count == 1 {
            await withCheckedContinuation {
                suspended = $0
                arrival?.resume()
                arrival = nil
            }
        }
        return response
    }

    func waitForRefresh() async {
        if suspended == nil { await withCheckedContinuation { arrival = $0 } }
    }

    func resume() {
        suspended?.resume()
        suspended = nil
    }
}

private actor ExchangeStub {
    private(set) var requests: [URLRequest] = []

    func send(_ request: URLRequest) throws -> (Data, URLResponse) {
        requests.append(request)
        let status = requests.count == 1 ? 401 : 200
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
        else { throw SkydiveAccountError.invalidRequest }
        let body = status == 401 ? "" : #"{"transport":{"sdp":"v=0\r\ns=answer\r\n"}}"#
        return (Data(body.utf8), response)
    }
}

@main
@MainActor
private enum SkydiveAuthCheck {
    private struct Failure: Error {
        let line: Int
    }

    private static var checks = 0

    private static func check(_ passed: Bool, line: Int = #line) throws {
        guard passed else { throw Failure(line: line) }
        checks += 1
    }

    private static func session(accountID: String? = UUID().uuidString, expires: Date = .distantFuture) -> SkydiveAuthSession {
        SkydiveAuthSession(accessToken: UUID().uuidString, refreshToken: UUID().uuidString,
                           accountID: accountID, expiresAt: expires)
    }

    private static func expect(
        _ expected: SkydiveAuthError, line: Int = #line, _ action: @MainActor () async throws -> SkydiveAccessToken
    ) async throws {
        do {
            _ = try await action()
            throw Failure(line: line)
        } catch let error as SkydiveAuthError {
            try check(error == expected, line: line)
        }
    }

    static func main() async throws {
        try await persistence()
        try await refresh()
        try await invalidateDuringRefresh()
        try await exchange()
        try history()
        try channel()
        print("SkydiveAuthCheck passed \(checks) checks")
    }

    private static func persistence() async throws {
        let box = InMemoryKeychainBox()
        let first = session()
        let cookie = UUID().uuidString
        let sensitive = [first.accessToken, first.refreshToken ?? "", first.accountID ?? "", cookie]
        let store = SkydiveAuthStore(keychain: box) { _ in
            throw NSError(domain: sensitive.joined(), code: 1)
        }
        try await expect(.unauthorized) { try await store.currentToken() }
        try await expect(.unauthorized) { try await store.refreshToken() }
        try await store.signIn(session: first)
        try check(box.saved?.accessToken == first.accessToken)
        try check(box.saved?.refreshToken == first.refreshToken)
        try check(box.saved?.accountID == first.accountID)
        try check(box.saved?.expiresAt == first.expiresAt)
        let reloaded = SkydiveAuthStore(keychain: box) { $0 }
        let token = try await reloaded.accessToken()
        do {
            _ = try await store.refreshToken()
            throw Failure(line: #line)
        } catch {
            try check(error as? SkydiveAuthError == .refreshFailed)
            let descriptions = [String(describing: first), String(reflecting: first), String(describing: token),
                                String(describing: error), error.localizedDescription,
                                String(describing: SkydiveAuthError.accountChanged)]
            for value in descriptions {
                try check(!sensitive.contains(where: { value.contains($0) }))
            }
        }
        _ = try await store.currentToken()
        try check(box.saved?.accessToken == first.accessToken && box.saved?.refreshToken == first.refreshToken)
        try await store.signOut()
        try check(box.read(account: "session") == nil)
        try await expect(.unauthorized) { try await store.currentToken() }
        let empty = SkydiveAuthStore(keychain: box) { $0 }
        try await expect(.unauthorized) { try await empty.accessToken() }
        box.save(Data([0xff]), account: "session")
        let corrupt = SkydiveAuthStore(keychain: box) { $0 }
        try await expect(.storage) { try await corrupt.currentToken() }
    }

    private static func refresh() async throws {
        let box = InMemoryKeychainBox()
        let first = session()
        let next = session(accountID: first.accountID)
        let stub = RefreshStub(next, pause: true)
        let store = SkydiveAuthStore(keychain: box) { await stub.run($0) }
        try await store.signIn(session: first)
        _ = try await store.currentToken()
        try check(stub.calls.isEmpty)
        let tasks = (0..<8).map { _ in Task { try await store.refreshToken() } }
        await stub.waitForRefresh()
        stub.resume()
        for task in tasks { _ = try await task.value }
        try check(stub.calls.count == 1)
        try check(stub.calls.first?.refreshToken == first.refreshToken)
        try check(box.saved?.accessToken == next.accessToken)
        try check(box.saved?.refreshToken == next.refreshToken)

        var renewed = session(accountID: first.accountID)
        renewed.refreshToken = nil
        let expiry = RefreshStub(renewed)
        let expired = SkydiveAuthStore(keychain: box) { await expiry.run($0) }
        let old = session(accountID: first.accountID, expires: .distantPast)
        try await expired.signIn(session: old)
        _ = try await expired.currentToken()
        try check(expiry.calls.count == 1)
        try check(box.saved?.refreshToken == old.refreshToken)
        try check(box.saved?.accessToken == renewed.accessToken)

        let rejected = SkydiveAuthStore(keychain: box) { _ in throw SkydiveAccountError.httpStatus(401) }
        try await expect(.unauthorized) { try await rejected.refreshToken() }
        let authRejected = SkydiveAuthStore(keychain: box) { _ in throw SkydiveAuthError.unauthorized }
        try await expect(.unauthorized) { try await authRejected.refreshToken() }
        let busy = SkydiveAuthStore(keychain: box) { _ in throw SkydiveAccountError.httpStatus(503) }
        try await expect(.refreshFailed) { try await busy.refreshToken() }
        try check(box.saved?.accessToken == renewed.accessToken)

        let other = session()
        let changed = SkydiveAuthStore(keychain: box) { _ in other }
        try await expect(.accountChanged) { try await changed.refreshToken() }
        try check(box.read(account: "session") == nil)
        try await expect(.unauthorized) { try await changed.currentToken() }
    }

    private static func invalidateDuringRefresh() async throws {
        for replace in [false, true] {
            let box = InMemoryKeychainBox()
            let first = session()
            let replacement = session()
            let stub = RefreshStub(session(accountID: first.accountID), pause: true)
            let store = SkydiveAuthStore(keychain: box) { await stub.run($0) }
            try await store.signIn(session: first)
            let task = Task { try await store.refreshToken() }
            await stub.waitForRefresh()
            if replace { try await store.signIn(session: replacement) }
            else { try await store.signOut() }
            try check(box.saved?.accessToken == (replace ? replacement.accessToken : nil))
            stub.resume()
            try await expect(.unauthorized) { try await task.value }
            try check(box.saved?.accessToken == (replace ? replacement.accessToken : nil))
        }
    }

    private static func exchange() async throws {
        let first = session()
        let next = session(accountID: first.accountID)
        let stub = RefreshStub(next)
        let store = SkydiveAuthStore(keychain: InMemoryKeychainBox()) { await stub.run($0) }
        try await store.signIn(session: first)
        let transport = ExchangeStub()
        let client = SkydiveAccountClient(tokenProvider: store) { try await transport.send($0) }
        let packet = try CallInstructionAssembler.assemble(
            baseRules: UUID().uuidString, ownerPrompt: "한글\n🎧", enabledSkills: [], memoryNotes: []
        )
        let start = CallStartRequest(route: .skydive, packet: packet)
        let answer = try await client.exchangeAnswer(request: start, sdpOffer: "v=0\r\ns=offer\r\n")
        let requests = await transport.requests
        try check(answer == "v=0\r\ns=answer\r\n")
        try check(requests.count == 2 && stub.calls.count == 1)
        try check(requests[0].httpBody == requests[1].httpBody)
        for (request, expected) in zip(requests, [first, next]) {
            try check(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + expected.accessToken)
            try check(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == first.accountID)
            try check(request.value(forHTTPHeaderField: "Cookie") == nil && !request.httpShouldHandleCookies)
            guard let data = request.httpBody,
                  let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let session = body["session"] as? [String: Any], let context = session["context"] as? String
            else { throw Failure(line: #line) }
            try check(Data(context.utf8) == Data(packet.instructions.utf8))
        }

        for expires in [Date.distantPast, Date.distantFuture] {
            let box = InMemoryKeychainBox()
            let previous = session(expires: expires)
            let offline = SkydiveAuthStore(keychain: box) { _ in throw URLError(.timedOut) }
            try await offline.signIn(session: previous)
            let saved = box.read(account: "session")
            let server = ExchangeStub()
            let client = SkydiveAccountClient(tokenProvider: offline) { try await server.send($0) }
            do {
                _ = try await client.exchangeAnswer(request: start, sdpOffer: "v=0\r\n")
                throw Failure(line: #line)
            } catch let error as SkydiveAccountError {
                try check(error == .transportFailed)
            }
            try check(await server.requests.count == (expires == .distantPast ? 0 : 1))
            try await expect(.refreshFailed) { try await offline.refreshToken() }
            if expires == .distantPast {
                try await expect(.refreshFailed) { try await offline.accessToken() }
                do {
                    _ = try await offline.currentToken()
                    throw Failure(line: #line)
                } catch let error as SkydiveAccountError {
                    try check(error == .transportFailed)
                }
            }
            try check(saved != nil && box.read(account: "session") == saved)
        }

        let box = InMemoryKeychainBox()
        let other = session()
        let changed = SkydiveAuthStore(keychain: box) { _ in other }
        try await changed.signIn(session: first)
        let blocked = ExchangeStub()
        let switched = SkydiveAccountClient(tokenProvider: changed) { try await blocked.send($0) }
        do {
            _ = try await switched.exchangeAnswer(request: start, sdpOffer: "v=0\r\n")
            throw Failure(line: #line)
        } catch let error as SkydiveAccountError {
            try check(error == .unauthorized)
        }
        try check(await blocked.requests.count == 1)
        try check(box.read(account: "session") == nil)
    }

    private static func decode(_ json: String) -> SkydiveInboundEvent {
        SkydiveChannelCodec.decode(Data(json.utf8))
    }

    private static func encoded(_ event: SkydiveOutboundEvent) throws -> [String: Any] {
        let data = try SkydiveChannelCodec.encode(event)
        guard let message = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw Failure(line: #line) }
        return message
    }

    private static func history() throws {
        var history = SkydiveHistory()
        let update = Data(#"{ "type":"memory.update", "update":{"update_id":"u1"} }"#.utf8)
        let event = SkydiveChannelCodec.decode(update)
        try check(event == .memoryEvent(update))
        guard let ack = event.ingestHistory({ history.ingest($0) }) else { throw Failure(line: #line) }
        try check(ack == .memoryUpdated(revision: 1, updateID: "u1"))
        let message = try encoded(ack)
        try check(message["type"] as? String == "memory.updated" && message["revision"] as? Int == 1)
        try check(message["update_id"] as? String == "u1" && message["outcome"] as? String == "committed")
        try check((message["event_id"] as? String).flatMap(UUID.init) != nil)
        let duplicate = event.ingestHistory { history.ingest($0) }
        try check(duplicate == .memoryUpdated(revision: 1, updateID: "u1"))
        let bytes = Data(#"{"type":"memory.update","update_id":"u2","base_revision":1}"#.utf8)
        func chunk(_ index: Int, _ type: String) throws -> Data {
            let part = index == 0 ? bytes.prefix(10) : bytes.dropFirst(10)
            let fields: [String: Any] = [
                "update_id": "u2", "index": index, "count": 2, "data": part.base64EncodedString()
            ]
            return try JSONSerialization.data(withJSONObject: ["type": type, "chunk": fields])
        }
        let last = try chunk(1, "memory.chunk")
        let partial = SkydiveChannelCodec.decode(last)
        try check(partial == .memoryEvent(last))
        try check(partial.ingestHistory { history.ingest($0) } == nil)
        let initial = SkydiveChannelCodec.decode(try chunk(0, "memory.update.chunk"))
        let committed = initial.ingestHistory { history.ingest($0) }
        try check(committed == .memoryUpdated(revision: 2, updateID: "u2"))
        try check(history.snapshot().revision == 2)
        try check(decode(#"{"type":"memory.updated","update":{"update_id":"u3"}}"#) == .ignored)
        let invalid = decode(#"{"type":"memory.update","update":{}}"#)
        try check(invalid.ingestHistory { history.ingest($0) } == nil)
    }

    private static func channel() throws {
        let event = decode("""
            {"type":"computer.commands","updates":[{"op":"ready","command_id":"c",
              "command":{"type":"computer.confirm","prompt":"확인"}}]}
            """)
        guard case .commands(let commands) = event else { throw Failure(line: #line) }
        try check(commands.map(\.id) == ["c"] && commands.first?.type == "computer.confirm")
        try check(!String(describing: event).contains("확인"))
        let reply = try encoded(.commandResults([.init(commandID: "c", succeeded: false, timestamp: 20)]))
        try check(reply["type"] as? String == "computer.command.results")
        try check((reply["results"] as? [[String: Any]])?.first?["code"] as? String == "execution_failed")
        for type in ["control.steps", "control.result", "control.approval", "computer.confirm", "computer.confirm.reply"] {
            try check(decode(#"{"type":"\#(type)"}"#) == .ignored)
        }
        try check(decode(#"{"type":"turn.completed"}"#) == .turnCompleted)
        try check(decode(#"{"type":"barge.in"}"#) == .bargeIn)
        try check(decode(#"{"type":"error","error":{"code":"busy","message":"detail"}}"#) == .remoteError(code: "busy"))
        try check(decode(#"{"type":"error","code":"bad value"}"#) == .remoteError(code: "unknown"))
        try check(decode(#"{"type":"session.created"}"#) == .sessionCreated)
        try check(decode("{") == .invalid)
        try check(SkydiveChannelCodec.decode(Data([0xff])) == .invalid)
    }
}
#endif
