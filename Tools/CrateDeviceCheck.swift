import CryptoKit
import Foundation
import LocalAuthentication
import Security

private final class TestKeys: CrateDeviceKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: P256.Signing.PrivateKey?

    init(_ key: P256.Signing.PrivateKey) { self.key = key }

    func loadOrCreateKey() -> CrateDeviceKey {
        lock.withLock {
            if let key { return .software(key) }
            let fresh = P256.Signing.PrivateKey()
            key = fresh
            return .software(fresh)
        }
    }

    func resetKey() { lock.withLock { key = nil } }
}

@main
@MainActor
struct CrateDeviceCheck {
    private static let now: Int64 = 1_800_000_000
    private static let origin = "https://mobile.example.test"
    private static var passed = 0
    private static let newThumb = "y8J8viN4a8-OY2BasA5gRiVGGRcCvF30CvX_lq4w2Fs"
    private static let oldThumb = "BXWBcEpyGxqgB0COf3sIG3nnCZcjOIAJOy9YNjRKh-A"
    private static let newD = #"qVFiaKr664wU81x0h25F2kaFUqMW5MNDqlex9ft0KuA"#
    private static let oldD = #"Q4bTJ91Za78-CVMzbgAHjUalw50-UifP4skRDBKy7lI"#
    private static let link = #"eyJ0eXAiOiJhZGstbGluaytqd3QiLCJhbGciOiJFUzI1NiIsImp3ayI6eyJrdHkiOiJFQyIsImNydiI6IlAtMjU2IiwieCI6ImRiMEZBZmpNNm5sQ0pQdnJ3UnhINUU4WGNzZ1NnY1pwQklqSTFjUjQ1M0kiLCJ5IjoiN2s0QnQ2cDkxNXpKSF9GVjJOaUFVV1hpQWYtT2todXZEdUNqX3VOR0lzVSJ9fQ.eyJhdWQiOiJodHRwczovL21vYmlsZS5leGFtcGxlLnRlc3QiLCJpYXQiOjE4MDAwMDAwMDAsIm5ld19rZXlfdGh1bWJwcmludCI6Ink4Sjh2aU40YTgtT1kyQmFzQTVnUmlWR0dSY0N2RjMwQ3ZYX2xxNHcyRnMifQ.qPOY0SOqs-jlqdACDv2rNVzDYJjRYvD_NFvQ-tE3BkB9ORM_wZykC6bNe6LEaDWxGLmiy1E74zsPFq0MNiF6xw"#
    private static let body = #"{"device_name":"시험용 폰","link_proof":"eyJ0eXAiOiJhZGstbGluaytqd3QiLCJhbGciOiJFUzI1NiIsImp3ayI6eyJrdHkiOiJFQyIsImNydiI6IlAtMjU2IiwieCI6ImRiMEZBZmpNNm5sQ0pQdnJ3UnhINUU4WGNzZ1NnY1pwQklqSTFjUjQ1M0kiLCJ5IjoiN2s0QnQ2cDkxNXpKSF9GVjJOaUFVV1hpQWYtT2todXZEdUNqX3VOR0lzVSJ9fQ.eyJhdWQiOiJodHRwczovL21vYmlsZS5leGFtcGxlLnRlc3QiLCJpYXQiOjE4MDAwMDAwMDAsIm5ld19rZXlfdGh1bWJwcmludCI6Ink4Sjh2aU40YTgtT1kyQmFzQTVnUmlWR0dSY0N2RjMwQ3ZYX2xxNHcyRnMifQ.qPOY0SOqs-jlqdACDv2rNVzDYJjRYvD_NFvQ-tE3BkB9ORM_wZykC6bNe6LEaDWxGLmiy1E74zsPFq0MNiF6xw"}"#
    private static let post = #"eyJ0eXAiOiJkcG9wK2p3dCIsImFsZyI6IkVTMjU2IiwiandrIjp7Imt0eSI6IkVDIiwiY3J2IjoiUC0yNTYiLCJ4IjoiSlVWTWFuRDdzZ3Axbk1ZU284NVIzQlZoZVYxNXlGYlpneXBucDRxV2R3OCIsInkiOiIwNmlQdEh2aWZCRE91TDROTWRsbDFPa3ZrVlhJOGkwQ0ZPVFhqUE9KbkRZIn19.eyJodG0iOiJQT1NUIiwiaHR1IjoiaHR0cHM6Ly9tb2JpbGUuZXhhbXBsZS50ZXN0L2FwaS9tb2JpbGUvdjIvcGFpcmluZ3MiLCJpYXQiOjE4MDAwMDAwMDAsImp0aSI6IjNmMGMyYTZlLTViMWQtNGM3ZS05YTIxLTZkOGU0YjdmMWMwMSIsImJvZHlfc2hhMjU2IjoibGQ0Wl8zdDhOU3AzWERfMUdiaXEyaGlLUHBBdW50dUpzLUphN0xaRnVTTSJ9.XqlJsUXwTGFW6kPwjxc2O8LIClqgEdCJ9MyrHy4osGG2iVLux6gGT0I70s-bLhGVuSsR0v-n-MVAsJ_vs7GcmA"#
    private static let delete = #"eyJ0eXAiOiJkcG9wK2p3dCIsImFsZyI6IkVTMjU2IiwiandrIjp7Imt0eSI6IkVDIiwiY3J2IjoiUC0yNTYiLCJ4IjoiSlVWTWFuRDdzZ3Axbk1ZU284NVIzQlZoZVYxNXlGYlpneXBucDRxV2R3OCIsInkiOiIwNmlQdEh2aWZCRE91TDROTWRsbDFPa3ZrVlhJOGkwQ0ZPVFhqUE9KbkRZIn19.eyJodG0iOiJERUxFVEUiLCJodHUiOiJodHRwczovL21vYmlsZS5leGFtcGxlLnRlc3QvYXBpL21vYmlsZS92Mi9kZXZpY2UiLCJpYXQiOjE4MDAwMDAwMDAsImp0aSI6IjNmMGMyYTZlLTViMWQtNGM3ZS05YTIxLTZkOGU0YjdmMWMwMiIsImJvZHlfc2hhMjU2IjoiNDdERVFwajhIQlNhLV9USW1XLTVKQ2V1UWVSa201Tk1wSldaRzNoU3VGVSJ9.1qKd8t5C5Onvwx3Cv02I6KsItZd17cCyY3Wlu9et15n4-Ix0iP20v0Z2hEnPRfKka8_TlUZATgIjDGJoQi-snQ"#

    private static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        precondition(condition, "line \(line) \(message)")
        passed += 1
    }

    private static func checkStorage() throws {
        let attributes = KeychainCrateDeviceKeyStore().storageAttributes(for: Data())
        check(attributes[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
              "Keychain access must be local to this device after first unlock")
        check(attributes[kSecAttrSynchronizable as String] as? Bool == false, "Key must not sync")
        check(attributes[kSecAttrAccessControl as String] == nil, "Keychain item must not require user presence")
        check(KeychainCrateDeviceKeyStore.accessFlags == [.privateKeyUsage], "No biometric or presence flags")
        do {
            let context = try KeychainCrateDeviceKeyStore.authenticationContext()
            check(context.interactionNotAllowed, "No authentication UI")
        } catch BridgeError.storageFailed {
            let context = LAContext()
            context.interactionNotAllowed = true
            check(!context.interactionNotAllowed, "Only reject an unavailable noninteractive context")
            print("Noninteractive LAContext unavailable, key access rejected")
        }
    }

    private static func decode(_ text: String) -> Data {
        let base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4))!
    }

    private static func input(_ token: String) -> String {
        token.split(separator: ".").dropLast().joined(separator: ".")
    }

    private static func validSignature(_ token: String, key: P256.Signing.PublicKey) -> Bool {
        let parts = token.components(separatedBy: ".")
        guard parts.count == 3, !token.contains("="),
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: decode(parts[2]))
        else { return false }
        return signature.rawRepresentation.count == 64 &&
            key.isValidSignature(signature, for: Data(input(token).utf8))
    }

    private struct Claims: Decodable {
        let htm: String
        let htu: String
        let iat: Int64
        let jti: UUID
        let body_sha256: String
    }

    private static func claims(_ token: String) throws -> Claims {
        let data = decode(token.components(separatedBy: ".")[1])
        return try JSONDecoder().decode(Claims.self, from: data)
    }

    private static func token(_ request: URLRequest) -> String {
        request.value(forHTTPHeaderField: "DPoP")!
    }

    private static func vectors(_ identity: CrateDeviceIdentity, old: P256.Signing.PrivateKey) throws {
        let key = identity.key.publicKey
        check(CrateDeviceIdentity.thumbprint(key) == newThumb, "new RFC 7638 thumbprint")
        check(CrateDeviceIdentity.thumbprint(old.publicKey) == oldThumb, "old RFC 7638 thumbprint")
        let proof = try identity.linkProof(oldKey: old, timestamp: now)
        check(input(proof) == input(link), "example 1 signing input")
        for value in [proof, link] {
            check(validSignature(value, key: old.publicKey), "example 1 ES256")
        }
        func registration(_ name: String) -> CrateDeviceIdentity.Endpoint {
            .pair(name: name, proof: link, oldKey: old.publicKey)
        }
        let pairing = try identity.request(registration("시험용 폰"), timestamp: now,
                                          jti: UUID(uuidString: "3f0c2a6e-5b1d-4c7e-9a21-6d8e4b7f1c01")!)
        let revoke = try identity.request(.revoke, timestamp: now,
                                         jti: UUID(uuidString: "3f0c2a6e-5b1d-4c7e-9a21-6d8e4b7f1c02")!)
        check(pairing.httpBody == Data(body.utf8) && pairing.httpBody?.count == 523, "example 2 exact body")
        check(revoke.httpBody == nil, "example 3 empty body")
        for (request, vector, hash) in [
            (pairing, post, "ld4Z_3t8NSp3XD_1Gbiq2hiKPpAuntuJs-Ja7LZFuSM"),
            (revoke, delete, "47DEQpj8HBSa-_TImW-5JCeuQeRkm5NMpJWZG3hSuFU")
        ] {
            let generated = token(request)
            check(input(generated) == input(vector), "exact DPoP signing input")
            check(CrateDeviceIdentity.digest(request.httpBody ?? Data()) == hash, "body SHA-256")
            check(try claims(generated).body_sha256 == hash, "signed body hash")
            for value in [vector, generated] {
                check(validSignature(value, key: key), "ES256 raw signature")
                check(!validSignature(value, key: old.publicKey), "wrong signer")
            }
        }

        var used = Set<UUID>()
        func rejection(_ jwt: String, _ request: URLRequest, at time: Int64 = now) -> String? {
            guard jwt.split(separator: ".").first == post.split(separator: ".").first,
                  validSignature(jwt, key: key), let payload = try? claims(jwt),
                  payload.htm == request.httpMethod, payload.htu == request.url?.absoluteString else {
                return "invalid_proof"
            }
            guard abs(time - payload.iat) <= 60 else { return "clock_skew" }
            let digest = SHA256.hash(data: request.httpBody ?? Data())
            guard Data(digest) == decode(payload.body_sha256) else { return "body_mismatch" }
            return used.insert(payload.jti).inserted ? nil : "proof_reused"
        }
        var changed = pairing
        changed.httpBody = Data(body.replacingOccurrences(of: "시험용 폰", with: "시험용 손").utf8)
        check(rejection(post, changed) == "body_mismatch", "one character changed")
        check(rejection(post, pairing) == nil, "first use")
        check(rejection(post, pairing) == "proof_reused", "second use")
        let get = try identity.request(.device, timestamp: now)
        check(rejection(delete, get) == "invalid_proof", "wrong method")
        check(rejection(link, pairing) == "invalid_proof", "link in DPoP")
        check(rejection(delete, revoke, at: 1_800_000_061) == "clock_skew", "61 seconds")
        check(rejection(delete, revoke, at: now + 60) == nil, "60 seconds allowed")

        for name in ["", " leading", "trailing ", "in\u{7f}side", "in\nside", String(repeating: "a", count: 65)] {
            check((try? identity.request(registration(name), timestamp: now)) == nil,
                  "device name boundary")
        }
        for code in Array(0x202A...0x202E) + Array(0x2066...0x2069) + [0x200B, 0x200F, 0xFEFF] {
            let name = "A\(Unicode.Scalar(code)!)B"
            check((try? identity.request(registration(name), timestamp: now)) == nil, "format control in name")
        }
        let maxName = String(repeating: "가", count: 64)
        check(try identity.request(registration(maxName), timestamp: now + 60).httpBody != nil,
              "64 characters, not bytes")
        check((try? identity.request(registration(maxName), timestamp: now + 61)) == nil,
              "expired link")
        let other = try CrateDeviceIdentity(origin: origin, keyStore: TestKeys(.init()))
        check((try? other.request(registration(maxName), timestamp: now)) == nil,
              "link thumbprint mismatch")
        let same = try CrateDeviceIdentity(origin: origin, keyStore: TestKeys(old))
        check((try? same.linkProof(oldKey: old, timestamp: now)) == nil, "identical keys")
        for invalid in [origin + "/", origin + "?", origin + "?tag=x", origin + "/path", origin + "#",
                        "https://user@example.test", "http://mobile.example.test"] {
            check((try? CrateDeviceIdentity.validate(invalid)) == nil, "invalid origin")
        }
    }

    @MainActor
    private final class Server {
        struct Reply {
            let status: Int
            let text: String
            var retry: String?

            init(_ status: Int, _ text: String, retry: String? = nil) {
                self.status = status
                self.text = text
                self.retry = retry
            }
        }

        var replies: [Reply]
        var requests = [URLRequest]()
        var delays = [Int]()
        var onWait: (() throws -> Void)?

        init(_ replies: [Reply]) { self.replies = replies }

        func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
            requests.append(request)
            precondition(!replies.isEmpty, "unexpected request")
            let reply = replies.removeFirst()
            if reply.status == 0 { throw URLError(.networkConnectionLost) }
            let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil,
                                           headerFields: reply.retry.map { ["Retry-After": $0] })!
            return (Data(reply.text.utf8), response)
        }

        func wait(_ seconds: Int) throws {
            delays.append(seconds)
            try onWait?()
        }
    }

    private static let pending = #"{"pairing":{"pairing_id":"7d1f0f5e-7d0c-4f0e-9a53-0d5f6f1f2a11","display_code":"42","state":"pending","dm_state":"sent","expires_at":"2027-01-15T08:05:00.123Z","extra":42}}"#
    private static let device = #"{"device":{"device_id":"b8c0b1c6-3a53-4b52-8d0e-5a0f2b1f6c22","name":"Phone","linked":true,"connected_at":"2027-01-15T08:01:00Z","expires_at":"2027-04-15T08:01:00Z"},"extra":1}"#

    private static func failure(_ reason: String) -> String {
        #"{"error":"device_revoked","code":"device_expired","context":{"reason":"\#(reason)","server_time":1800000100}}"#
    }

    private static func checkCards(_ app: CrateDeviceSession, server: Server, key: P256.Signing.PublicKey) async throws {
        let first = server.requests.count
        let large = Data(#"{"values":"\#(String(repeating: "x", count: 20_000))"}"#.utf8)
        server.replies = [.init(401, failure("clock_skew")), .init(401, failure("proof_reused")), .init(200, "{}"),
                          .init(409, failure("card_changed")), .init(0, "")]
        guard case .answered(200, _) = await app.send(.cards(Data("{}".utf8))) else { preconditionFailure("card list") }
        guard case .answered(409, _) = await app.send(.press(card: "a1-2", body: large)) else { preconditionFailure("card answer") }
        guard case .lost = await app.send(.press(card: "a1-2", body: large)) else { preconditionFailure("lost answer") }
        let requests = server.requests[first...]
        check(requests.map { $0.url!.path } == Array(repeating: "/api/mobile/v2/cards/sync", count: 3)
              + Array(repeating: "/api/mobile/v2/cards/a1-2/press", count: 2), "one retry per reason, none after a lost answer")
        var seen = Set<UUID>()
        for request in requests {
            let payload = try claims(token(request))
            check(validSignature(token(request), key: key) && request.httpMethod == "POST" && payload.htm == "POST", "card signature")
            check(payload.htu == request.url?.absoluteString && seen.insert(payload.jti).inserted, "card address and fresh jti")
            check(payload.body_sha256 == CrateDeviceIdentity.digest(request.httpBody!), "card body")
        }
        guard case .unsent = await app.send(.press(card: "a/../b?c", body: large)),
              case .unsent = await app.send(.press(card: "a b", body: large)) else { preconditionFailure("card id") }
        check(server.requests.count == first + 5, "an unsafe card id is not sent")
        let revision = app.revision
        server.replies = [.init(401, failure("device_revoked"))]
        guard case .answered(401, _) = await app.send(.cards(Data("{}".utf8))) else { preconditionFailure("revoked") }
        check(app.revision == revision + 1, "a revoked device is looked up again")
    }

    private static func checkSession(new: P256.Signing.PrivateKey, old: P256.Signing.PrivateKey) async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let keys = TestKeys(new)
        let bridge = BridgeClient(store: BridgeLocalStore(directory: directory), keyStore: InMemoryBridgeKeyStore(key: old))
        try await bridge.store.update { $0.grantVersion = "existing" }
        let server = Server([
            .init(503, failure("mobile_not_open")), .init(503, failure("device_revoked")),
            .init(401, failure("clock_skew")), .init(401, failure("proof_reused")),
            .init(429, failure("pairing_rate_limited"), retry: "7"),
            .init(201, pending), .init(202, pending), .init(503, failure("database_unavailable")),
            .init(0, ""), .init(410, failure("pairing_expired")), .init(200, device)
        ])
        func session() throws -> CrateDeviceSession {
            try CrateDeviceSession(origin: origin, bridge: bridge, keys: keys, defaults: defaults,
                                   now: { 1_800_000_000 }, wait: server.wait,
                                   transport: { try await server.handle($0) })
        }
        let app = try session()
        app.begin(name: "Phone")
        await app.run()
        check(app.notice == "crateNotOpen" && app.needsRetry && app.canCancelPairing, "registration paused")
        check(server.requests.count == 1 && server.delays.isEmpty, "no polling while closed")
        app.retry()
        server.onWait = {
            check(keys.loadOrCreateKey().publicKey.rawRepresentation == new.publicKey.rawRepresentation, "new key kept")
            check(try bridge.keyStore.loadOrCreateKey().publicKey.rawRepresentation == old.publicKey.rawRepresentation,
                  "old key kept")
            if server.requests.count >= 6 {
                guard case .pending(let item, _) = app.state else { preconditionFailure("lost pairing") }
                check(item.display_code == "42", "preserved code")
            }
        }
        await app.run()
        server.onWait = nil
        guard case .paired(let phone) = app.state else { preconditionFailure("failed to recover claim") }
        check(phone.linked && !app.cards, "cards default off")
        check(server.replies.isEmpty, "all retries performed")
        check(server.delays == [2, 7, 2, 2, 2, 2], "poll delays and Retry-After")
        var seen = Set<UUID>()
        let claim = "/api/mobile/v2/pairings/7d1f0f5e-7d0c-4f0e-9a53-0d5f6f1f2a11/claim"
        for (index, request) in server.requests.enumerated() {
            let jwt = token(request)
            let payload = try claims(jwt)
            check(seen.insert(payload.jti).inserted, "fresh jti")
            check(payload.iat == (index < 3 ? now : now + 100), "clock offset")
            check(validSignature(jwt, key: new.publicKey), "same signing key")
            check(payload.htu == request.url?.absoluteString && request.url?.query == nil, "htu")
            check(!request.httpShouldHandleCookies, "cookie handling off")
            for name in ["Authorization", "Cookie", "x-agent-id", "x-channel-id"] {
                check(request.value(forHTTPHeaderField: name) == nil, "forbidden header")
            }
            check(payload.body_sha256 == CrateDeviceIdentity.digest(request.httpBody ?? Data()), "actual bytes")
            if index < 6 {
                let body = try JSONDecoder().decode([String: String].self, from: request.httpBody!)
                check(body.count == 2 && body["device_name"] == "Phone", "only named fields")
                check(validSignature(body["link_proof"]!, key: old.publicKey), "old signer")
                check(request.httpMethod == "POST" && request.url?.path == "/api/mobile/v2/pairings", "pair")
            } else if index < 10 {
                check(request.httpBody == nil && request.httpMethod == "POST" && request.url?.path == claim, "claim")
            } else {
                check(request.httpBody == nil && request.httpMethod == "GET" && request.url?.path == "/api/mobile/v2/device",
                      "single lookup after lost claim")
            }
        }
        let restored = try session()
        check(restored.state == app.state, "saved device")
        server.replies = [.init(503, failure("database_unavailable")), .init(200, device.replacingOccurrences(
            of: #""extra":1"#, with: #""features":{"cards":true}"#))]
        server.onWait = { check(restored.state == app.state, "503 preserves pairing") }
        await restored.run()
        check(restored.cards, "server enabled cards")
        try await checkCards(restored, server: server, key: new.publicKey)
        server.replies = [.init(0, ""), .init(503, "{}"), .init(200, "{}")]
        server.onWait = {
            check(restored.state == .revoking, "pending delete")
            check(keys.loadOrCreateKey().publicKey.rawRepresentation == new.publicKey.rawRepresentation, "retain new key")
            check(try bridge.keyStore.loadOrCreateKey().publicKey.rawRepresentation == old.publicKey.rawRepresentation,
                  "retain old key")
        }
        restored.revoke()
        await restored.run()
        server.onWait = nil
        check(restored.state == .revoking && restored.needsRetry && server.replies.count == 1,
              "503 pauses disconnect until retry")
        check(try bridge.keyStore.loadOrCreateKey().publicKey.rawRepresentation == old.publicKey.rawRepresentation,
              "disconnect 503 preserves bridge key")
        check(keys.loadOrCreateKey().publicKey.rawRepresentation == new.publicKey.rawRepresentation,
              "disconnect 503 preserves device key")
        check(await bridge.store.current().grantVersion == "existing", "disconnect 503 preserves grant")
        restored.retry()
        await restored.run()
        check(server.requests.suffix(3).allSatisfy { $0.httpMethod == "DELETE" && $0.httpBody == nil }, "retry DELETE")
        check(restored.state == .unpaired && !restored.cards, "revoked")
        check(await bridge.store.current().grantVersion == nil, "old grant cleared")
        check(keys.loadOrCreateKey().publicKey.rawRepresentation != new.publicKey.rawRepresentation, "new key deleted")
        check(try bridge.keyStore.loadOrCreateKey().publicKey.rawRepresentation != old.publicKey.rawRepresentation,
              "old key deleted")

        for (status, reason) in [(401,"device_revoked"), (401,"device_expired"), (409,"key_ended"), (409,"link_key_in_use")] {
            let first = keys.loadOrCreateKey().publicKey.rawRepresentation
            let second = try bridge.keyStore.loadOrCreateKey().publicKey.rawRepresentation
            if status == 409 {
                restored.begin(name: "Phone")
            } else {
                server.replies = [.init(200, device)]
                await restored.run()
                if reason == "device_revoked" { restored.revoke() }
            }
            server.replies = [.init(status, failure(reason))]
            await restored.run()
            check(restored.state == .unpaired, reason)
            check(keys.loadOrCreateKey().publicKey.rawRepresentation != first, "reset new")
            check(try bridge.keyStore.loadOrCreateKey().publicKey.rawRepresentation != second, "reset old")
        }

        restored.begin(name: "Phone")
        server.replies = [.init(200, pending), .init(200, device)]
        server.onWait = { throw CancellationError() }
        await restored.run()
        check(server.replies.count == 1, "no poll in background")
        server.onWait = nil
        let resumed = try session()
        await resumed.run()
        guard case .paired = resumed.state else { preconditionFailure("resume claim") }
        check(server.replies.isEmpty, "resumed in foreground")
        for (status, reason) in [(401, "invalid_proof"), (401, "body_mismatch"), (403, "agent_request"),
                                 (400, "device_revoked"), (409, "device_expired")] {
            let original = resumed.state
            server.replies = [.init(status, failure(reason))]
            await resumed.run()
            check(resumed.state == original && resumed.notice == "pairingUnavailable", "terminal error by tuple")
        }
        for reason in ["proof_reused", "clock_skew"] {
            server.replies = [.init(401, failure(reason)), .init(401, failure(reason))]
            await resumed.run()
            check(server.replies.isEmpty && resumed.notice == "pairingUnavailable", "only one retry")
        }
        server.replies = [.init(401, failure("device_unknown"))]
        await resumed.run()
        check(resumed.state == .unpaired, "unknown device")
        for reason in ["mobile_not_open", "owner_not_configured"] {
            resumed.begin(name: "Phone")
            server.replies = [.init(201, pending), .init(503, failure(reason))]
            await resumed.run()
            guard case .pending = resumed.state else { preconditionFailure("pending pairing lost") }
            check(resumed.needsRetry && resumed.canCancelPairing, "pending claim paused")
            resumed.cancelPairing()
            check(resumed.state == .unpaired && !resumed.needsRetry, "cancel pending claim")
            resumed.begin(name: "Phone")
            server.replies = [.init(409, failure("device_connected")), .init(503, failure(reason))]
            let before = server.delays.count
            await resumed.run()
            check(resumed.state == .checking && resumed.canCancelPairing, "device lookup paused")
            check(resumed.notice == (reason == "mobile_not_open" ? "crateNotOpen" : "crateOwnerNotConfigured"),
                  "specific configuration notice")
            check(server.delays.count == before, "no retry until user or foreground")
            resumed.cancelPairing()
            check(resumed.state == .unpaired, "cancel checking")
        }
        for (status, reason, notice) in [(404, "pairing_not_found", "pairingEnded"),
                                         (410, "pairing_expired", "pairingEnded"),
                                         (409, "pairing_rejected", "crateRejected")] {
            resumed.begin(name: "Phone")
            server.replies = [.init(201, pending), .init(status, failure(reason))]
            await resumed.run()
            check(resumed.state == .unpaired && resumed.notice == notice, "claim result")
        }
        resumed.begin(name: "Phone")
        server.replies = [.init(201, pending), .init(0, ""), .init(404, failure("pairing_not_found")),
                          .init(401, failure("device_unknown"))]
        await resumed.run()
        check(resumed.state == .unpaired && server.requests.last?.httpMethod == "GET", "lost claim 404 lookup")
        resumed.begin(name: "Phone")
        server.replies = [.init(201, pending.replacingOccurrences(of: "sent", with: "failed"))]
        await resumed.run()
        check(resumed.state == .unpaired && resumed.notice == "crateDMFailed", "retry failed DM")
        resumed.begin(name: "Phone")
        server.replies = [.init(429, failure("pairing_rate_limited"), retry: "9")]
        server.onWait = { resumed.cancelPairing() }
        await resumed.run()
        check(resumed.state == .unpaired && resumed.notice == nil, "cancel prevents delayed registration")
        resumed.begin(name: "Phone")
        server.replies = [.init(429, failure("pairing_rate_limited"), retry: "9")]
        server.onWait = { throw CancellationError() }
        await resumed.run()
        server.onWait = nil
        let retrying = try session()
        server.replies = [.init(400, failure("invalid_link_proof")), .init(409, failure("device_connected")),
                          .init(200, device)]
        await retrying.run()
        check(server.delays.suffix(2) == [9, 9], "honor Retry-After across suspension")
        guard case .paired = retrying.state else { preconditionFailure("connected device lookup") }
        check(server.replies.isEmpty && server.requests.last?.httpMethod == "GET", "already connected lookup")

        final class VPNTestBox: @unchecked Sendable {
            private let lock = NSLock()
            private var connected = false
            private var count = 0
            func isConnected() -> Bool { lock.withLock { connected } }
            func setConnected(_ next: Bool) { lock.withLock { connected = next } }
            func bump() -> Int { lock.withLock { count += 1; return count } }
            func calls() -> Int { lock.withLock { count } }
        }
        let vpnBox = VPNTestBox()
        let fixedNow = now
        let deviceJSON = device
        let pendingJSON = pending
        let vpnDefaults = UserDefaults(suiteName: "crate.vpn.guard.\(UUID().uuidString)")!
        let guarded = try CrateDeviceSession(
            origin: origin,
            bridge: bridge,
            keys: TestKeys(new),
            defaults: vpnDefaults,
            now: { fixedNow },
            wait: { _ in },
            isVPNConnected: { vpnBox.isConnected() },
            transport: { req in
                _ = vpnBox.bump()
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(deviceJSON.utf8), resp)
            }
        )
        await guarded.run()
        check(vpnBox.calls() == 0, "unpaired lookup blocked while VPN disconnected")
        check(guarded.notice == "crateVPNRequired" && guarded.needsRetry, "VPN required notice shown")
        check(guarded.state == .unpaired, "unpaired state preserved")

        guarded.begin(name: "Phone")
        await guarded.run()
        check(vpnBox.calls() == 0, "pairing POST blocked while VPN disconnected")
        check(guarded.notice == "crateVPNRequired" && guarded.needsRetry, "pairing waits for VPN")
        guard case .requesting("Phone", nil) = guarded.state else { preconditionFailure("requesting state preserved") }

        vpnBox.setConnected(true)
        let pairBox = VPNTestBox()
        pairBox.setConnected(true)
        let resumedVPN = try CrateDeviceSession(
            origin: origin,
            bridge: bridge,
            keys: TestKeys(new),
            defaults: vpnDefaults,
            now: { fixedNow },
            wait: { _ in },
            isVPNConnected: { pairBox.isConnected() },
            transport: { req in
                let call = pairBox.bump()
                let code = call == 1 ? 201 : 200
                let bodyText = call == 1 ? pendingJSON : deviceJSON
                let resp = HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
                return (Data(bodyText.utf8), resp)
            }
        )
        guard case .unsent = await resumedVPN.send(.cards(Data())) else { preconditionFailure("unpaired card request") }
        check(pairBox.calls() == 0, "no card request before the device is connected")
        await resumedVPN.run()
        check(pairBox.calls() == 2, "pairing proceeds once VPN connects")
        guard case .paired = resumedVPN.state else { preconditionFailure("paired after VPN connects") }
        check(resumedVPN.notice == nil, "VPN notice cleared after success")

        pairBox.setConnected(false)
        guard case .unsent = await resumedVPN.send(.cards(Data())) else { preconditionFailure("card request without VPN") }
        check(pairBox.calls() == 2, "no card request while VPN disconnected")
        resumedVPN.revoke()
        await resumedVPN.run()
        check(pairBox.calls() == 2, "revoke DELETE blocked while VPN disconnected")
        check(resumedVPN.notice == "crateVPNRequired" && resumedVPN.state == .revoking, "revoking state preserved")
    }

    static func main() async throws {
        try checkStorage()
        let new = try P256.Signing.PrivateKey(rawRepresentation: decode(newD))
        let old = try P256.Signing.PrivateKey(rawRepresentation: decode(oldD))
        let identity = try CrateDeviceIdentity(origin: origin, keyStore: TestKeys(new))
        try vectors(identity, old: old)
        try await checkSession(new: new, old: old)
        print("CrateDeviceCheck passed (\(passed) checks)")
    }
}
