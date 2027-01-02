import CryptoKit
import Foundation
import Security

enum ScreenControlError: Error, Equatable {
    case invalidCallback, accessDenied, invalidIdentity, unauthorized, invalidResponse, invalidCommand
    case rateLimited(retryAfter: TimeInterval?, planLimit: Bool)
    case usageUnavailable(retryAfter: TimeInterval?)
    case expiredGrant
    case http(Int)
    case actionFailed, dictationFailed
    case notSent(String)
    case textUnconfirmed(sent: Bool)
    case nameNotUnique

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch is DecodingError { throw Self.invalidResponse }
    }

    static func usage(code: String?, retryAfter: TimeInterval?) -> Self? {
        switch code {
        case "subscription_sharing_usage_limit_exceeded": .rateLimited(retryAfter: retryAfter, planLimit: true)
        case "subscription_sharing_usage_unavailable": .usageUnavailable(retryAfter: retryAfter)
        case "rate_limit_exceeded": .rateLimited(retryAfter: retryAfter, planLimit: false)
        default: nil
        }
    }
}

protocol ScreenControlRedacted: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

extension ScreenControlRedacted {
    var description: String { "\(Self.self)(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

struct ScreenControlHTTPResponse: Sendable {
    let status: Int
    let data: Data
    var retryAfter: TimeInterval? = nil
    var body: AsyncThrowingStream<UInt8, any Error>? = nil

    private var error: Any? { (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] }

    var errorCode: String? { (error as? [String: Any])?["code"] as? String ?? error as? String }

    var rejectsReasoning: Bool {
        guard status == 400, let param = (error as? [String: Any])?["param"] as? String else { return false }
        return param == "reasoning" || param.hasPrefix("reasoning.")
    }

    var failure: ScreenControlError {
        ScreenControlError.usage(code: errorCode, retryAfter: retryAfter)
            ?? (status == 429 ? .rateLimited(retryAfter: retryAfter, planLimit: false) : .http(status))
    }
}

typealias ScreenControlTransport = @Sendable (URLRequest) async throws -> ScreenControlHTTPResponse

struct ScreenControlTokens: Codable, Sendable, ScreenControlRedacted {
    let clientID: String
    let subject: String
    let access: String
    let refresh: String
    let expiresAt: Date
}

protocol ScreenControlKeychain: Sendable {
    func load() throws -> ScreenControlTokens
    func save(_ tokens: ScreenControlTokens) throws
    func clear() throws
}

private struct ScreenControlGrant: Decodable, ScreenControlRedacted {
    let access_token: String
    let refresh_token: String?
    let expires_in: TimeInterval
    let id_token: String?
    let scope: String?

    func tokens(clientID: String, subject: String, previous: ScreenControlTokens? = nil) throws -> ScreenControlTokens {
        guard !access_token.isEmpty, expires_in > 0,
              let refresh = refresh_token ?? previous?.refresh, !refresh.isEmpty,
              scope?.split(separator: " ").contains("chatgpt.tokens.use.direct") ?? (previous != nil)
        else { throw ScreenControlError.unauthorized }
        return ScreenControlTokens(clientID: clientID, subject: subject, access: access_token,
                              refresh: refresh, expiresAt: Date().addingTimeInterval(expires_in))
    }
}

struct ScreenControlAuth: Sendable, ScreenControlRedacted {
    private static let resource = "https:" + "/" + "/api.openai.com/v1"
    private static let accounts = "https:" + "/" + "/auth.openai.com/api/accounts/"
    private static let dynamic = "dynamic_agent_client"
    private let clientID: String?
    private let host: UUID
    let redirect: String
    let state = random()
    let nonce = random()
    private let verifier = random()

    init(host: UUID, port: UInt16, clientID: String? = nil) {
        self.host = host
        self.clientID = clientID
        redirect = "http:" + "/" + "/127.0.0.1:\(port)/auth/callback"
    }

    private static func random() -> String {
        encode(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }))
    }

    private static func encode(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func challenge(_ verifier: String) -> String {
        encode(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    var authorizationURL: URL {
        var url = URLComponents(string: Self.accounts + "authorize")!
        var items = [
            "client_id": clientID ?? Self.dynamic, "ext_agent_host_id": "urn:uuid:" + host.uuidString,
            "redirect_uri": redirect, "response_type": "code", "resource": Self.resource,
            "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct",
            "state": state, "nonce": nonce, "code_challenge_method": "S256",
            "code_challenge": Self.challenge(verifier)
        ]
        if clientID == nil { items["agent_name_hint"] = "Mobile Desk" }
        url.queryItems = items.map(URLQueryItem.init)
        return url.url!
    }

    struct Exchange: Sendable, ScreenControlRedacted {
        let clientID: String
        let request: URLRequest
        fileprivate let nonce: String

        func accept(_ data: Data, verifyIDToken: (String, String) throws -> (subject: String, nonce: String)) throws -> ScreenControlTokens {
            let grant = try ScreenControlError.decode(ScreenControlGrant.self, from: data)
            guard let id = grant.id_token else { throw ScreenControlError.invalidIdentity }
            let identity = try verifyIDToken(id, clientID)
            guard !identity.subject.isEmpty, identity.nonce == nonce else { throw ScreenControlError.invalidIdentity }
            return try grant.tokens(clientID: clientID, subject: identity.subject)
        }
    }

    func exchange(callback: URL) throws -> Exchange {
        guard var parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              let items = parts.queryItems else { throw ScreenControlError.invalidCallback }
        parts.query = nil
        var fields = [String: String]()
        for item in items {
            guard let value = item.value, fields.updateValue(value, forKey: item.name) == nil
            else { throw ScreenControlError.invalidCallback }
        }
        guard parts.string == redirect, fields["state"] == state else { throw ScreenControlError.invalidCallback }
        if fields["error"] == "access_denied" { throw ScreenControlError.accessDenied }
        guard fields["error"] == nil, let code = fields["code"], !code.isEmpty,
              let issued = fields["client_id"] ?? clientID, !issued.isEmpty, issued != Self.dynamic,
              clientID == nil || clientID == issued else { throw ScreenControlError.invalidCallback }
        let request = Self.form(["grant_type": "authorization_code", "client_id": issued,
                                 "code": code, "code_verifier": verifier, "redirect_uri": redirect])
        return Exchange(clientID: issued, request: request, nonce: nonce)
    }

    private static func form(_ fields: [String: String], endpoint: URL? = nil) -> URLRequest {
        var request = URLRequest(url: endpoint ?? URL(string: accounts + "oauth/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        var parameters = fields
        if endpoint == nil { parameters["resource"] = resource }
        let body = parameters.map { key, value in
            key + "=" + value.addingPercentEncoding(withAllowedCharacters: allowed)!
        }.joined(separator: "&")
        request.httpBody = Data(body.utf8)
        return request
    }

    static func revoke(_ tokens: ScreenControlTokens, using send: ScreenControlTransport) async throws {
        let metadata = try await ScreenControlMetadata.discover(using: send, timeout: 3)
        guard let endpoint = metadata.revocation_endpoint, endpoint.scheme == "https",
              endpoint.host == "auth.openai.com" else { throw ScreenControlError.invalidIdentity }
        var request = form(["client_id": tokens.clientID, "token": tokens.refresh,
                            "token_type_hint": "refresh_token"], endpoint: endpoint)
        request.timeoutInterval = 3
        _ = try await send(request)
    }

    static func refresh(_ tokens: ScreenControlTokens, using send: ScreenControlTransport) async throws -> ScreenControlTokens {
        let response = try await send(form(["grant_type": "refresh_token", "client_id": tokens.clientID,
                                            "refresh_token": tokens.refresh]))
        switch response.status {
        case 200:
            let grant = try ScreenControlError.decode(ScreenControlGrant.self, from: response.data)
            return try grant.tokens(clientID: tokens.clientID, subject: tokens.subject, previous: tokens)
        case 400, 401:
            let terminal = ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
                            "refresh_token_invalidated", "refresh_token_reused"]
            if let code = response.errorCode, terminal.contains(code) { throw ScreenControlError.expiredGrant }
            throw ScreenControlError.unauthorized
        default: throw response.failure
        }
    }
}

struct ScreenControlCredentials: ScreenControlKeychain {
    let box: any SkydiveKeychainBox

    init(box: any SkydiveKeychainBox = SkydiveKeychain(namespace: "screen-control", unlockedOnly: true)) {
        self.box = box
    }

    func load() throws -> ScreenControlTokens {
        guard let data = try box.read(account: "session") else { throw ScreenControlError.unauthorized }
        return try JSONDecoder().decode(ScreenControlTokens.self, from: data)
    }

    func save(_ tokens: ScreenControlTokens) throws {
        try box.save(JSONEncoder().encode(tokens), account: "session")
    }

    func clear() throws { try box.delete(account: "session") }

    static func send(_ request: URLRequest) async throws -> ScreenControlHTTPResponse {
        let session = SkydiveOAuthClient.makeSession()
        defer { session.finishTasksAndInvalidate() }
        let (body, response) = try await session.byteStream(for: request)
        guard let http = response as? HTTPURLResponse else { throw ScreenControlError.invalidResponse }
        let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
        if http.statusCode == 200, request.value(forHTTPHeaderField: "Accept") == "text/event-stream" {
            return .init(status: 200, data: Data(), retryAfter: retryAfter, body: body)
        }
        var data = Data()
        for try await byte in body { data.append(byte) }
        try Task.checkCancellation()
        return .init(status: http.statusCode, data: data, retryAfter: retryAfter)
    }

    @MainActor
    func signIn() async throws {
        #if os(iOS) && canImport(AuthenticationServices)
        let host: UUID
        if let data = try box.read(account: "host") {
            host = try JSONDecoder().decode(UUID.self, from: data)
        } else {
            host = UUID()
            try box.save(JSONEncoder().encode(host), account: "host")
        }
        let client = try box.read(account: "client").map { String(decoding: $0, as: UTF8.self) }
        var attempt: ScreenControlAuth?
        let callback = try await CallLogin.authenticate { port in
            let auth = ScreenControlAuth(host: host, port: port, clientID: client)
            attempt = auth
            return (auth.authorizationURL, auth.validate)
        }
        guard let attempt else { throw ScreenControlError.invalidCallback }
        let exchange = try attempt.exchange(callback: callback)
        try box.save(Data(exchange.clientID.utf8), account: "client")
        let response = try await Self.send(exchange.request)
        guard response.status == 200 else { throw response.failure }
        let identity = try await ScreenControlIdentity.discover()
        let tokens = try exchange.accept(response.data, verifyIDToken: identity.verify)
        try Task.checkCancellation()
        try save(tokens)
        #else
        throw ScreenControlError.unauthorized
        #endif
    }
}

extension ScreenControlAuth {
    func validate(_ url: URL) throws {
        do { _ = try exchange(callback: url) }
        catch ScreenControlError.accessDenied { throw SkydiveOAuthError.accessDenied }
    }
}

struct ScreenControlAudience: Decodable {
    let values: [String]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let single = try? container.decode(String.self) {
            values = [single]
        } else {
            values = try container.decode([String].self)
        }
    }
}

private struct ScreenControlMetadata: Decodable {
    let issuer: String
    let jwks_uri: URL?
    let revocation_endpoint: URL?

    static func discover(using send: ScreenControlTransport, timeout: TimeInterval = 60) async throws -> Self {
        let origin = "https:" + "/" + "/auth.openai.com"
        var request = URLRequest(url: URL(string: origin + "/.well-known/openid-configuration")!)
        request.timeoutInterval = timeout
        let meta = try await send(request)
        guard meta.status == 200 else { throw meta.failure }
        let config = try ScreenControlError.decode(Self.self, from: meta.data)
        guard config.issuer == origin || config.issuer == origin + "/" else { throw ScreenControlError.invalidIdentity }
        return config
    }
}

private struct ScreenControlIdentity {
    private struct Key: Decodable {
        let kty: String
        let kid: String?
        let n, e: String?
        let alg, use: String?
    }
    private let issuer: String
    private let keys: [Key]

    static func discover() async throws -> Self {
        struct KeySet: Decodable { let keys: [Key] }
        let config = try await ScreenControlMetadata.discover(using: ScreenControlCredentials.send)
        guard let url = config.jwks_uri, url.scheme == "https" else { throw ScreenControlError.invalidIdentity }
        let response = try await ScreenControlCredentials.send(URLRequest(url: url))
        guard response.status == 200 else { throw response.failure }
        return Self(issuer: config.issuer, keys: try ScreenControlError.decode(KeySet.self, from: response.data).keys)
    }

    func verify(_ jwt: String, _ audience: String) throws -> (subject: String, nonce: String) {
        func decode(_ value: String) throws -> Data {
            let base = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            guard let data = Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4)),
                  !data.isEmpty else { throw ScreenControlError.invalidIdentity }
            return data
        }
        func der(_ tag: UInt8, _ bytes: Data) -> Data {
            let size = bytes.count
            let length: [UInt8] = size < 128 ? [UInt8(size)] : size < 256 ? [129, UInt8(size)]
                : [130, UInt8(size >> 8), UInt8(size & 255)]
            return Data([tag] + length) + bytes
        }
        func integer(_ value: String) throws -> Data {
            var bytes = try decode(value)
            guard bytes.count <= 1024 else { throw ScreenControlError.invalidIdentity }
            if bytes[0] >= 128 { bytes.insert(0, at: 0) }
            return der(2, bytes)
        }
        struct Header: Decodable { let kid, alg: String }
        struct Claims: Decodable { let iss, sub, nonce: String; let aud: ScreenControlAudience; let exp: Double }
        let parts = jwt.components(separatedBy: ".")
        guard parts.count == 3 else { throw ScreenControlError.invalidIdentity }
        let header = try ScreenControlError.decode(Header.self, from: decode(parts[0]))
        guard header.alg == "RS256", let key = keys.first(where: { $0.kid == header.kid && $0.kty == "RSA" }),
              key.use ?? "sig" == "sig", key.alg ?? header.alg == header.alg,
              let n = key.n, let e = key.e else { throw ScreenControlError.invalidIdentity }
        let bytes = try der(48, integer(n) + integer(e))
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        guard let publicKey = SecKeyCreateWithData(bytes as CFData, attributes, nil),
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data((parts[0] + "." + parts[1]).utf8) as CFData,
                                    try decode(parts[2]) as CFData, nil) else { throw ScreenControlError.invalidIdentity }
        let claims = try ScreenControlError.decode(Claims.self, from: decode(parts[1]))
        guard claims.iss == issuer, claims.aud.values.contains(audience), claims.exp > Date().timeIntervalSince1970 else {
            throw ScreenControlError.invalidIdentity
        }
        return (claims.sub, claims.nonce)
    }
}
