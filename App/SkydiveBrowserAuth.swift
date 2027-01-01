import Foundation
#if canImport(Network)
import Network
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if os(iOS) && canImport(AuthenticationServices)
import AuthenticationServices
import UIKit
#endif

enum SkydiveOAuthError: Error, Sendable, Equatable {
    case digestUnavailable, invalidCallback, stateMismatch, accessDenied
    case missingRefreshToken, transportFailed, requestRejected, invalidResponse
}

private let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"

struct SkydivePKCE: Sendable, CustomStringConvertible, CustomReflectable {
    static let redirect = "http://127.0.0.1:1455/auth/callback"
    let verifier: String
    let challenge: String
    let state: String

    var description: String { "SkydivePKCE(redacted)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    init() throws {
        var generator = SystemRandomNumberGenerator()
        verifier = Self.randomValue(using: &generator)
        state = Self.randomValue(using: &generator)
        challenge = try Self.challenge(for: verifier)
    }

    private static func randomValue(using generator: inout SystemRandomNumberGenerator) -> String {
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func challenge(for verifier: String) throws -> String {
        guard verifier.utf8.allSatisfy({ $0 < 128 }) else { throw SkydiveOAuthError.digestUnavailable }
        #if canImport(CryptoKit)
        return base64URL(Data(CryptoKit.SHA256.hash(data: Data(verifier.utf8))))
        #else
        return base64URL(PKCESHA256.hash(Array(verifier.utf8)))
        #endif
    }

    var authorizationURL: URL {
        var components = URLComponents(string: "https://auth.openai.com/oauth/authorize")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: Self.redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "openid profile email offline_access"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "id_token_add_organizations", value: "true"),
            URLQueryItem(name: "codex_cli_simplified_flow", value: "true"),
            URLQueryItem(name: "originator", value: "mobiledesk")
        ]
        return components.url!
    }

    func authorizationCode(from callback: URL) throws -> String {
        guard var parts = URLComponents(url: callback, resolvingAgainstBaseURL: true) else {
            throw SkydiveOAuthError.invalidCallback
        }
        let items = parts.queryItems ?? []
        parts.query = nil
        guard parts.string == Self.redirect else { throw SkydiveOAuthError.invalidCallback }
        let fields = Dictionary(grouping: items, by: \.name)
        guard let states = fields["state"], states.count == 1, states[0].value == state else {
            throw SkydiveOAuthError.stateMismatch
        }
        guard fields["error"] == nil else { throw SkydiveOAuthError.accessDenied }
        guard fields.values.allSatisfy({ $0.count == 1 }),
              let code = fields["code"]?.first?.value, !code.isEmpty else {
            throw SkydiveOAuthError.invalidCallback
        }
        return code
    }
}

struct SkydiveOAuthClient: Sendable, CustomStringConvertible, CustomReflectable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let endpoint = URL(string: "https://auth.openai.com/oauth/token")!
    private let transport: Transport

    var description: String { "SkydiveOAuthClient(redacted)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    init(transport: @escaping Transport = SkydiveOAuthClient.send) {
        self.transport = transport
    }

    func exchange(callback: URL, pkce: SkydivePKCE) async throws -> SkydiveAuthSession {
        let code = try pkce.authorizationCode(from: callback)
        let fields = [
            ("grant_type", "authorization_code"),
            ("client_id", clientID),
            ("redirect_uri", SkydivePKCE.redirect),
            ("code", code),
            ("code_verifier", pkce.verifier)
        ]
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let form = try fields.map { name, value in
            guard let escaped = value.addingPercentEncoding(withAllowedCharacters: allowed) else {
                throw SkydiveOAuthError.invalidCallback
            }
            return name + "=" + escaped
        }.joined(separator: "&")
        return try await post(Data(form.utf8), contentType: "application/x-www-form-urlencoded")
    }

    func refresh(session: SkydiveAuthSession) async throws -> SkydiveAuthSession {
        guard let token = session.refreshToken, !token.isEmpty else { throw SkydiveOAuthError.missingRefreshToken }
        let fields = ["grant_type": "refresh_token", "client_id": clientID, "refresh_token": token]
        guard let body = try? JSONEncoder().encode(fields) else { throw SkydiveOAuthError.invalidResponse }
        return try await post(body, contentType: "application/json", previous: session)
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        let id_token: String?
        let expires_in: TimeInterval?

        var accountID: String? {
            guard let parts = id_token?.split(separator: ".", omittingEmptySubsequences: false),
                  parts.count == 3 else { return nil }
            var payload = parts[1].replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            payload += String(repeating: "=", count: (4 - payload.utf8.count % 4) % 4)
            guard let data = Data(base64Encoded: payload),
                  let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let auth = claims["https://api.openai.com/auth"] as? [String: Any],
                  let id = auth["chatgpt_account_id"] as? String, !id.isEmpty else { return nil }
            return id
        }
    }

    private func post(
        _ body: Data, contentType: String, previous: SkydiveAuthSession? = nil
    ) async throws -> SkydiveAuthSession {
        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(request)
        } catch {
            throw SkydiveOAuthError.transportFailed
        }
        let received = Date()
        guard let http = response as? HTTPURLResponse, http.url == Self.endpoint else {
            throw SkydiveOAuthError.invalidResponse
        }
        if previous != nil, http.statusCode == 400 || http.statusCode == 401 {
            throw SkydiveAuthError.unauthorized
        }
        guard http.statusCode == 200 else { throw SkydiveOAuthError.requestRejected }
        guard let result = try? JSONDecoder().decode(TokenResponse.self, from: data),
              !result.access_token.isEmpty else { throw SkydiveOAuthError.invalidResponse }
        return SkydiveAuthSession(
            accessToken: result.access_token,
            refreshToken: result.refresh_token ?? previous?.refreshToken,
            accountID: result.accountID ?? previous?.accountID,
            expiresAt: result.expires_in.map { received.addingTimeInterval($0) }
        )
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    static func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let session = makeSession()
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }
}

#if !canImport(CryptoKit)
private enum PKCESHA256 {
    private static let constants: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]

    private static func rotate(_ x: UInt32, _ bits: Int) -> UInt32 {
        (x >> bits) | (x << (32 - bits))
    }

    static func hash(_ input: [UInt8]) -> Data {
        var message = input
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        withUnsafeBytes(of: (UInt64(input.count) &* 8).bigEndian) { message.append(contentsOf: $0) }

        var state: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
        ]
        var words = [UInt32](repeating: 0, count: 64)
        for block in stride(from: 0, to: message.count, by: 64) {
            for i in 0..<16 {
                let p = block + 4 * i
                words[i] = UInt32(message[p]) << 24 | UInt32(message[p + 1]) << 16
                    | UInt32(message[p + 2]) << 8 | UInt32(message[p + 3])
            }
            for i in 16..<64 {
                let x = words[i - 15], y = words[i - 2]
                let s0 = rotate(x, 7) ^ rotate(x, 18) ^ (x >> 3)
                let s1 = rotate(y, 17) ^ rotate(y, 19) ^ (y >> 10)
                words[i] = words[i - 16] &+ s0 &+ words[i - 7] &+ s1
            }

            var a = state[0], b = state[1], c = state[2], d = state[3]
            var e = state[4], f = state[5], g = state[6], h = state[7]
            for i in 0..<64 {
                let sum1 = rotate(e, 6) ^ rotate(e, 11) ^ rotate(e, 25)
                let choose = (e & f) ^ (~e & g)
                let t1 = h &+ sum1 &+ choose &+ constants[i] &+ words[i]
                let sum0 = rotate(a, 2) ^ rotate(a, 13) ^ rotate(a, 22)
                let majority = (a & b) ^ (a & c) ^ (b & c)
                let t2 = sum0 &+ majority
                (a, b, c, d, e, f, g, h) = (t1 &+ t2, a, b, c, d &+ t1, e, f, g)
            }
            let result = [a, b, c, d, e, f, g, h]
            for i in state.indices { state[i] &+= result[i] }
        }
        var digest = Data()
        for word in state {
            withUnsafeBytes(of: word.bigEndian) { digest.append(contentsOf: $0) }
        }
        return digest
    }
}
#endif

#if canImport(Network)
@MainActor
final class CallLogin: NSObject {
    typealias ResultStream = AsyncThrowingStream<URL, Error>.Continuation
    typealias Validate = @Sendable (URL) throws -> Void

    static func receive(
        port: NWEndpoint.Port = .any,
        ready: (UInt16, ResultStream) throws -> Validate
    ) async throws -> URL {
        let tcp = NWParameters.tcp
        tcp.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        tcp.requiredInterfaceType = .loopback
        let listener = try NWListener(using: tcp)
        let (events, result) = AsyncThrowingStream<URL, Error>.makeStream()
        let (ports, bound) = AsyncThrowingStream<UInt16, Error>.makeStream()
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready:
                if let port = listener?.port { bound.yield(port.rawValue) }
                else { bound.finish(throwing: SkydiveOAuthError.invalidCallback) }
            case .waiting(let error), .failed(let error):
                bound.finish(throwing: error)
                result.finish(throwing: error)
            default: break
            }
        }
        let login = CallLogin()
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated {
                guard let validate = login.validate, let base = login.base else { return connection.cancel() }
                connection.start(queue: .main)
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { connection.cancel() }
                read(connection, buffer: Data(), base: base, validate: validate, result: result)
            }
        }
        listener.start(queue: .main)
        defer {
            listener.cancel()
            bound.finish()
            result.finish()
        }
        for try await port in ports {
            try Task.checkCancellation()
            login.base = URL(string: "http:" + "/" + "/127.0.0.1:\(port)")
            login.validate = try ready(port, result)
            break
        }
        for try await callback in events { return callback }
        throw CancellationError()
    }

    private var base: URL?
    private var validate: Validate?
    #if os(iOS) && canImport(AuthenticationServices)
    private var window: UIWindow?
    private var session: ASWebAuthenticationSession?

    static func authenticate(_ pkce: SkydivePKCE) async throws -> URL {
        guard let value = URL(string: SkydivePKCE.redirect)?.port,
              let port = NWEndpoint.Port(rawValue: UInt16(value)) else { throw SkydiveOAuthError.invalidCallback }
        return try await authenticate(port: port) { _ in
            (pkce.authorizationURL, { _ = try pkce.authorizationCode(from: $0) })
        }
    }

    static func authenticate(
        port: NWEndpoint.Port = .any, prepare: (UInt16) -> (URL, Validate)
    ) async throws -> URL {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow else {
            throw SkydiveOAuthError.accessDenied
        }
        let browser = CallLogin()
        browser.window = window
        defer { browser.session?.cancel() }
        return try await receive(port: port) { port, result in
            let (url, validate) = prepare(port)
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { _, error in
                if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    result.finish(throwing: CancellationError())
                } else { result.finish(throwing: error ?? SkydiveOAuthError.invalidCallback) }
            }
            browser.session = session
            session.presentationContextProvider = browser
            guard window.isKeyWindow, session.start() else { throw SkydiveOAuthError.accessDenied }
            return validate
        }
    }
    #endif

    nonisolated static func callback(_ line: Substring, base: URL, validate: Validate) throws -> URL {
        let parts = line.split(separator: " ")
        guard parts.count == 3, parts[0] == "GET", parts[1].hasPrefix("/auth/callback?"),
              let url = URL(string: String(parts[1]), relativeTo: base)?.absoluteURL
        else { throw SkydiveOAuthError.invalidCallback }
        try validate(url)
        return url
    }

    private nonisolated static func read(
        _ connection: NWConnection, buffer: Data, base: URL, validate: @escaping Validate,
        result: ResultStream
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192 - buffer.count) { data, _, done, error in
            guard let data, error == nil else { return connection.cancel() }
            let bytes = buffer + data
            let request = String(decoding: bytes, as: UTF8.self)
            guard let end = request.range(of: "\r\n") else {
                guard !done, bytes.count < 8192 else { return connection.cancel() }
                return read(connection, buffer: bytes, base: base, validate: validate, result: result)
            }
            let url: URL
            do {
                url = try callback(request[..<end.lowerBound], base: base, validate: validate)
            } catch SkydiveOAuthError.accessDenied {
                result.finish(throwing: SkydiveOAuthError.accessDenied)
                return connection.cancel()
            } catch {
                return connection.cancel()
            }
            let response = "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
                result.yield(url)
            })
        }
    }
}
#endif
#if os(iOS) && canImport(AuthenticationServices)
extension CallLogin: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window! }
}
#endif
