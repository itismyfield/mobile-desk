import Foundation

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

private final class BridgeNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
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

    static func makeSession(requestTimeout: TimeInterval = 60, resourceTimeout: TimeInterval) -> URLSession {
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
    let transport: Transport
    let fileUploadTransport: FileUploadTransport?
    let usesCustomTransport: Bool
    let now: NowProvider
    let retryDelay: Duration
    private let reads = BridgeReads()
    let agentsFreshness = BridgeAgentsFreshness()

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

    static func validPathSegment(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.contains("/") && !trimmed.contains("\\") && !trimmed.contains("..")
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

    func requireGrant() async throws -> (URL, String) {
        let snapshot = await store.current()
        guard let rawURL = snapshot.bridgeURL, let version = snapshot.grantVersion, !version.isEmpty else {
            throw BridgeError.notPaired
        }
        return (try Self.normalizedBaseURL(rawURL), version)
    }

    func buildRequest(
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

    func send(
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
        let singleAttempt: @Sendable () async throws -> (Data, Int) = {
            try await self.loadOnce(
                base: base,
                method: method,
                path: path,
                queryItems: queryItems,
                grantVersion: grantVersion,
                jsonBody: jsonBody,
                timeoutInterval: timeoutInterval
            )
        }
        let key = BridgeReads.Key(
            base: base, path: path, queryItems: queryItems, grantVersion: grantVersion,
            timeoutInterval: timeoutInterval
        )
        let execute: () async throws -> (Data, Int) = {
            for attempt in 0...retries {
                let (data, status) = method == "GET"
                    ? try await self.reads.response(for: key, load: singleAttempt)
                    : try await singleAttempt()
                guard status == 503 else { return (data, status) }
                guard attempt < retries else { break }
                try await Task.sleep(for: self.retryDelay)
                if verifyStoreGrant, let grantVersion, await self.store.current().grantVersion != grantVersion {
                    throw BridgeError.notPaired
                }
            }
            throw BridgeError.serviceUnavailable
        }
        guard method == "GET" else {
            let result: Result<(Data, Int), Error>
            do { result = .success(try await execute()) } catch { result = .failure(error) }
            await reads.startOver()
            return try result.get()
        }
        return try await execute()
    }

    private func loadOnce(
        base: URL,
        method: String,
        path: String,
        queryItems: [URLQueryItem],
        grantVersion: String?,
        jsonBody: Data?,
        timeoutInterval: TimeInterval
    ) async throws -> (Data, Int) {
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
        return (data, http.statusCode)
    }

    func handleFailure(status: Int, data: Data, expectedGrantVersion: String? = nil) async -> BridgeError {
        let err = mapFailure(status: status, data: data)
        if err == .unauthorized {
            if let expectedGrantVersion, await store.current().grantVersion != expectedGrantVersion {
                return err
            }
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

    func extractServerMessage(from data: Data) -> String? {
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

    func mapFailure(status: Int, data: Data) -> BridgeError {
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
