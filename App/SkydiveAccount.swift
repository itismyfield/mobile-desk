import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct SkydiveAccessToken: Sendable, CustomStringConvertible {
    fileprivate let value: String
    fileprivate let accountID: String?
    var description: String { "SkydiveAccessToken(redacted)" }

    init(_ value: String, accountID: String? = nil) {
        self.value = value
        self.accountID = accountID
    }
}

protocol SkydiveTokenProvider: Sendable {
    func accessToken() async throws -> SkydiveAccessToken
    func refreshToken() async throws -> SkydiveAccessToken
}

enum SkydiveAuthError: Error, Sendable, Equatable {
    case unauthorized, accountChanged, storage, refreshFailed
}

enum SkydiveAccountError: Error, Sendable, Equatable {
    case invalidRequest, unauthorized, transportFailed
    case httpStatus(Int)
    case invalidResponse, invalidSDP
}

private final class SkydiveRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct SkydiveAccountClient: Sendable, CustomStringConvertible {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: SkydiveRedirectBlocker(), delegateQueue: nil)
    }()

    private let tokenProvider: any SkydiveTokenProvider
    private let transport: Transport
    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    private let onHTTPStatus: (@Sendable (Int) -> Void)?
    #endif
    var description: String { "SkydiveAccountClient(redacted)" }

    init(tokenProvider: any SkydiveTokenProvider, transport: @escaping Transport = {
        try await SkydiveAccountClient.session.data(for: $0)
    }) {
        self.tokenProvider = tokenProvider
        self.transport = transport
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        onHTTPStatus = nil
        #endif
    }

    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    init(tokenProvider: any SkydiveTokenProvider, onHTTPStatus: @escaping @Sendable (Int) -> Void,
         transport: @escaping Transport = { try await SkydiveAccountClient.session.data(for: $0) }) {
        self.tokenProvider = tokenProvider
        self.transport = transport
        self.onHTTPStatus = onHTTPStatus
    }
    #endif

    func exchangeAnswer(
        request: CallStartRequest, sdpOffer: String, history: SkydiveHistorySnapshot = .empty
    ) async throws -> String {
        try Task.checkCancellation()
        guard let body = try? SkydiveRequestBuilder.encode(request: request, sdpOffer: sdpOffer, history: history),
              let url = URL(string: "https:" + "/" + "/chatgpt.com/realtime/sd")
        else { throw SkydiveAccountError.invalidRequest }
        let initial = try await token(refresh: false)
        var post = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        post.httpMethod = "POST"
        post.httpBody = body
        post.httpShouldHandleCookies = false
        post.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.setValue("MobileDesk/1.0 (iOS) SkydiveEvents/1", forHTTPHeaderField: "User-Agent")
        post.setValue("mobiledesk", forHTTPHeaderField: "originator")
        post.setValue(initial.accountID, forHTTPHeaderField: "ChatGPT-Account-Id")

        var (data, status) = try await send(post, token: initial)
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        onHTTPStatus?(status)
        #endif
        if status == 401 {
            let renewed = try await token(refresh: true)
            guard renewed.accountID == initial.accountID else { throw SkydiveAccountError.unauthorized }
            (data, status) = try await send(post, token: renewed)
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            onHTTPStatus?(status)
            #endif
        }
        switch status {
        case 200, 201:
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let transport = json["transport"] as? [String: Any],
                  let answer = transport["sdp"] as? String else { throw SkydiveAccountError.invalidResponse }
            guard answer.hasPrefix("v=0") else { throw SkydiveAccountError.invalidSDP }
            return answer
        case 401:
            throw SkydiveAccountError.unauthorized
        default:
            throw SkydiveAccountError.httpStatus(status)
        }
    }

    private func token(refresh: Bool) async throws -> SkydiveAccessToken {
        try Task.checkCancellation()
        let token: SkydiveAccessToken
        do {
            if refresh {
                token = try await tokenProvider.refreshToken()
            } else {
                token = try await tokenProvider.accessToken()
            }
        } catch {
            try Task.checkCancellation()
            switch error {
            case SkydiveAuthError.unauthorized, SkydiveAuthError.accountChanged,
                 SkydiveAccountError.unauthorized, SkydiveAccountError.httpStatus(401):
                throw SkydiveAccountError.unauthorized
            default:
                throw SkydiveAccountError.transportFailed
            }
        }
        func validHeader(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.allSatisfy { (33...126).contains($0) }
        }
        guard validHeader(token.value), token.accountID.map(validHeader) ?? true
        else { throw SkydiveAccountError.unauthorized }
        return token
    }

    private func send(_ post: URLRequest, token: SkydiveAccessToken) async throws -> (Data, Int) {
        try Task.checkCancellation()
        var request = post
        request.setValue("Bearer " + token.value, forHTTPHeaderField: "Authorization")
        let result: (Data, URLResponse)
        do {
            result = try await transport(request)
        } catch {
            try Task.checkCancellation()
            throw SkydiveAccountError.transportFailed
        }
        try Task.checkCancellation()
        guard let response = result.1 as? HTTPURLResponse else { throw SkydiveAccountError.invalidResponse }
        return (result.0, response.statusCode)
    }
}
