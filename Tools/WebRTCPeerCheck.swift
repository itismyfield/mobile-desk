#if WEBRTC_PEER_CHECK
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class MemoryVault: SkydiveKeychainBox, @unchecked Sendable {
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

private func reply(_ request: URLRequest, status: Int, body: String) throws -> (Data, URLResponse) {
    guard let url = request.url,
          let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
    else { throw SkydiveOAuthError.invalidResponse }
    return (Data(body.utf8), response)
}

private actor Fixture {
    private(set) var audio: [CallAudioPolicy] = []
    private(set) var active = false
    private(set) var grants: [URLRequest] = []
    private(set) var calls: [URLRequest] = []

    func setActive(_ value: Bool, policy: CallAudioPolicy) {
        active = value
        audio.append(policy)
    }

    func token(_ request: URLRequest) throws -> (Data, URLResponse) {
        grants.append(request)
        if grants.count == 1 {
            let claims = #"{"https:\/\/api.openai.com/auth":{"chatgpt_account_id":"account-a"}}"#
            let payload = Data(claims.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
            return try reply(request, status: 200, body: """
            {"access_token":"first","refresh_token":"renew","expires_in":3600,"id_token":"a.\(payload).b"}
            """)
        }
        return try reply(request, status: 200, body: #"{"access_token":"second","expires_in":7200}"#)
    }

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        calls.append(request)
        if calls.count == 1 { return try reply(request, status: 401, body: "") }
        return try reply(request, status: 200, body: #"{"transport":{"sdp":"v=0\r\ns=answer\r\n"}}"#)
    }
}

@main
@MainActor
private enum WebRTCPeerCheck {
    private struct Failure: Error {
        let line: Int
    }

    private static var count = 0

    private static func check(_ passed: Bool, line: Int = #line) throws {
        guard passed else { throw Failure(line: line) }
        count += 1
    }

    static func main() async throws {
        try await peerChecks()
        try await audioChecks()
        let pkce = try SkydivePKCE()
        try pkceChecks(pkce)
        let callback = URL(string: "\(SkydivePKCE.redirect)?code=fixture%2B%26%3D&state=\(pkce.state)")!
        try check(try pkce.authorizationCode(from: callback) == "fixture+&=")
        try await loginChecks(pkce, callback)
        try await errorChecks(pkce, callback)
        print("WebRTCPeerCheck passed \(count) offline checks")
    }

    private static func peerChecks() async throws {
        let config = WebRTCPeerConfig()
        try check(config.audioOnly)
        try check(!config.allowVideoTrack)
        try check(!config.allowScreenTrack)
        try check(config.useManualAudio)
        try check(config.dataChannelLabel == "" && config.iceServers.isEmpty)
        try check(config.acceptsAnswer("v=0\r\nm=video 9 RTP/AVP 96\r\nm=video 9 RTP/AVP 97\r\nm=text 9 RTP/AVP 98"))
        try check(config.acceptsAnswer("opaque"))
        try check(!config.acceptsAnswer(""))
        try check(!config.acceptsAnswer("v=0\r\ns=\0"))
        let valid = ["stun:example.org:3478", "stuns:example.org", "turn:192.0.2.1?transport=udp",
                     "turns:[2001:db8::1]:5349?transport=tcp"]
        let custom = try WebRTCPeerConfig(dataChannelLabel: "events", iceServers: valid)
        try check(custom.iceServers == valid && custom.dataChannelLabel == "events")
        try check(custom.audioOnly && custom.useManualAudio && !custom.allowVideoTrack && !custom.allowScreenTrack)
        for bad in ["", "https:" + "/" + "/example.org", "stun:", "stun:" + "/" + "/example.org", "turn: bad", "turn:host/path",
                    "turn:user@host", "turn:host:65536", "stun:host:0", "stun:host:x", "stun:host?transport=tcp",
                    "turn:host?transport=sctp", "turn:bad..org", "turn:[xyz]", "stun:300.0.0.1", "turn:host#text",
                    "stun:host:", "turn:host:18446744073709551616", "turns:host?transport=udp"] {
            do {
                _ = try WebRTCPeerConfig(iceServers: [valid[0], bad])
                throw Failure(line: #line)
            } catch WebRTCPeerError.invalidICEServer { count += 1 }
        }
        let empty = try WebRTCPeerConfig(dataChannelLabel: "")
        try check(empty.dataChannelLabel == "")
        do {
            _ = try WebRTCPeerConfig(dataChannelLabel: "bad\0label")
            throw Failure(line: #line)
        } catch WebRTCPeerError.invalidChannelLabel { count += 1 }
        #if !canImport(WebRTC)
        let peer = WebRTCPeerAdapter(onMessage: { _ in }, onDisconnected: {})
        do {
            _ = try await peer.createAudioOnlyOffer()
            throw Failure(line: #line)
        } catch WebRTCPeerError.frameworkUnavailable { count += 1 }
        do {
            try await peer.applyRemoteAnswer("v=0\r\n")
            throw Failure(line: #line)
        } catch WebRTCPeerError.frameworkUnavailable { count += 1 }
        do {
            try await peer.sendDataChannelMessage(Data())
            throw Failure(line: #line)
        } catch WebRTCPeerError.frameworkUnavailable { count += 1 }
        await peer.close()
        await peer.close()
        #endif
    }

    private static func audioChecks() async throws {
        let fixture = Fixture()
        let audio = SystemCallAudio(
            activate: { await fixture.setActive(true, policy: $0) },
            deactivate: { await fixture.setActive(false, policy: $0) }
        )
        let policy = CallAudioPolicy()
        try check(policy.routeMode == .a2dpMediaCoexistence)
        try check(policy.options == [.mixWithOthers, .allowBluetoothA2DP])
        try check(policy.requiresManualWebRTCAudio && policy.deactivatesWithNotifyOthers)
        try check(await fixture.active == false)
        try await audio.activate(policy: policy)
        try check(await fixture.active)
        await audio.deactivate(policy: policy)
        try check(await fixture.active == false)
        try check(await fixture.audio == [policy, policy])
    }

    private static func pkceChecks(_ pkce: SkydivePKCE) throws {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        try check(try SkydivePKCE.challenge(for: verifier) == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let fresh = try SkydivePKCE()
        try check(pkce.verifier != fresh.verifier && pkce.state != fresh.state)
        try check(pkce.verifier != pkce.state)
        for value in [pkce.verifier, pkce.challenge, pkce.state] {
            try check(value.utf8.count == 43 && value.allSatisfy { $0.isLetter || $0.isNumber || "-_".contains($0) })
        }
        try check(try SkydivePKCE.challenge(for: pkce.verifier) == pkce.challenge)
        let url = pkce.authorizationURL
        try check(url.scheme == "https" && url.host == "auth.openai.com" && url.path == "/oauth/authorize")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func field(_ name: String) -> String? { items.first { $0.name == name }?.value }
        try check(field("state") == pkce.state && field("redirect_uri") == SkydivePKCE.redirect)
        try check(field("code_challenge") == pkce.challenge && field("code_challenge_method") == "S256")
        try check(field("scope")?.contains("offline_access") == true && field("response_type") == "code")
        try check(!url.absoluteString.contains(pkce.verifier))
        try check(!String(reflecting: pkce).contains(pkce.verifier))
        let base = SkydivePKCE.redirect
        let state = "state=\(pkce.state)"
        let invalid: [(String, SkydiveOAuthError)] = [
            ("\(base)?code=a&state=wrong", .stateMismatch),
            ("\(base)?code=a", .stateMismatch),
            ("\(base)?code=a&\(state)&\(state)", .stateMismatch),
            ("\(base)?error=denied&code=a&\(state)", .accessDenied),
            ("\(base)?code=&\(state)", .invalidCallback),
            ("\(base)?code=a&code=b&\(state)", .invalidCallback),
            ("\(base)?\(state)", .invalidCallback),
            ("\(base)?code=a&\(state)#fragment", .invalidCallback),
            ("\(base)/other?code=a&\(state)", .invalidCallback),
            ("https:" + "/" + "/other.invalid/auth/callback?code=a&\(state)", .invalidCallback)
        ]
        for (target, expected) in invalid {
            do {
                _ = try pkce.authorizationCode(from: URL(string: target)!)
                throw Failure(line: #line)
            } catch let error as SkydiveOAuthError {
                try check(error == expected)
            }
        }
    }

    private static func loginChecks(_ pkce: SkydivePKCE, _ callback: URL) async throws {
        let fixture = Fixture()
        let oauth = SkydiveOAuthClient { try await fixture.token($0) }
        let vault = MemoryVault()
        let store = SkydiveAuthStore(keychain: vault, refresh: oauth.refresh(session:))
        let wrong = URL(string: "\(SkydivePKCE.redirect)?code=fixture&state=wrong")!
        do {
            _ = try await oauth.exchange(callback: wrong, pkce: pkce)
            throw Failure(line: #line)
        } catch SkydiveOAuthError.stateMismatch {
            try check(await fixture.grants.isEmpty)
        }
        let session = try await oauth.exchange(callback: callback, pkce: pkce)
        try check(session.accountID == "account-a" && session.refreshToken == "renew")
        try check((session.expiresAt?.timeIntervalSinceNow ?? 0) > 3500)
        try await store.signIn(session: session)
        try check(vault.saved?.accessToken == "first")
        let account = SkydiveAccountClient(tokenProvider: store) { try await fixture.answer($0) }
        let packet = try CallInstructionAssembler.assemble(
            baseRules: "fixture", ownerPrompt: "한글 e\u{301} é\n\"\\", enabledSkills: [], memoryNotes: []
        )
        let start = CallStartRequest(route: .skydive, packet: packet)
        let answer = try await account.exchangeAnswer(request: start, sdpOffer: "v=0\r\ns=offer\r\n")
        try check(answer == "v=0\r\ns=answer\r\n")
        let posts = await fixture.calls
        try check(posts.count == 2)
        try check(posts[0].value(forHTTPHeaderField: "Authorization") == "Bearer first")
        try check(posts[1].value(forHTTPHeaderField: "Authorization") == "Bearer second")
        try check(posts.allSatisfy { $0.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "account-a" })
        try check(posts[0].httpBody == posts[1].httpBody)
        for post in posts {
            let body = try JSONSerialization.jsonObject(with: post.httpBody ?? Data()) as? [String: Any]
            let fields = body?["session"] as? [String: Any]
            let context = fields?["context"] as? String
            try check(context?.utf8.elementsEqual(packet.instructions.utf8) == true)
        }
        let grants = await fixture.grants
        try check(grants.count == 2)
        for grant in grants {
            try check(grant.url?.absoluteString == "https:" + "/" + "/auth.openai.com/oauth/token")
            try check(grant.httpMethod == "POST" && !grant.httpShouldHandleCookies)
            try check(grant.value(forHTTPHeaderField: "Cache-Control") == "no-store")
            try check(grant.cachePolicy == .reloadIgnoringLocalCacheData)
        }
        let form = String(decoding: grants[0].httpBody ?? Data(), as: UTF8.self)
        try check(grants[0].value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        try check(form.contains("grant_type=authorization_code") && form.contains("code_verifier=" + pkce.verifier))
        try check(form.contains("code=fixture%2B%26%3D"))
        let refresh = try JSONDecoder().decode([String: String].self, from: grants[1].httpBody ?? Data())
        try check(refresh["grant_type"] == "refresh_token" && refresh["refresh_token"] == "renew")
        try check(refresh["code_verifier"] == nil && refresh["code"] == nil)
        try check(vault.saved?.accessToken == "second" && vault.saved?.refreshToken == "renew")
        try check(vault.saved?.accountID == "account-a")
        let rotation = SkydiveOAuthClient {
            try reply($0, status: 200, body: #"{"access_token":"third","refresh_token":"rotated"}"#)
        }
        let rotated = try await rotation.refresh(session: session)
        try check(rotated.refreshToken == "rotated" && rotated.accountID == session.accountID)
    }

    private static func errorChecks(_ pkce: SkydivePKCE, _ callback: URL) async throws {
        let sensitive = "fixture+&= \(pkce.verifier) private-token"
        let cases: [(SkydiveOAuthError, SkydiveOAuthClient.Transport)] = [
            (.transportFailed, { _ in throw NSError(domain: sensitive, code: 1) }),
            (.requestRejected, { try reply($0, status: 302, body: sensitive) }),
            (.requestRejected, { try reply($0, status: 400, body: sensitive) }),
            (.invalidResponse, { try reply($0, status: 200, body: sensitive) }),
            (.invalidResponse, { try reply($0, status: 200, body: #"{"access_token":""}"#) }),
            (.invalidResponse, { _ in
                let redirected = URLRequest(url: URL(string: "https:" + "/" + "/other.invalid/token")!)
                return try reply(redirected, status: 200, body: #"{"access_token":"private-token"}"#)
            })
        ]
        for (expected, transport) in cases {
            let oauth = SkydiveOAuthClient(transport: transport)
            do {
                _ = try await oauth.exchange(callback: callback, pkce: pkce)
                throw Failure(line: #line)
            } catch let error as SkydiveOAuthError {
                try check(error == expected)
                let text = "\(error) \(error.localizedDescription) \(oauth) \(pkce)"
                try check(!text.contains(pkce.verifier) && !text.contains("private-token") && !text.contains("fixture"))
            }
        }
        let previous = SkydiveAuthSession(accessToken: "first", refreshToken: "private-token",
                                          accountID: "account-a", expiresAt: nil)
        let failing = SkydiveOAuthClient { request in
            throw NSError(domain: String(decoding: request.httpBody ?? Data(), as: UTF8.self), code: 1)
        }
        do {
            _ = try await failing.refresh(session: previous)
            throw Failure(line: #line)
        } catch let error as SkydiveOAuthError {
            try check(error == .transportFailed)
            try check(!"\(error) \(error.localizedDescription) \(previous)".contains("private-token"))
        }
    }
}
#endif
