import CryptoKit
import Foundation
import LocalAuthentication
import Observation
import Security

enum CrateDeviceKey: Sendable {
    case enclave(SecureEnclave.P256.Signing.PrivateKey)
    case software(P256.Signing.PrivateKey)

    var publicKey: P256.Signing.PublicKey {
        switch self {
        case .enclave(let key): key.publicKey
        case .software(let key): key.publicKey
        }
    }

    func signature(for data: Data) throws -> P256.Signing.ECDSASignature {
        switch self {
        case .enclave(let key): try key.signature(for: data)
        case .software(let key): try key.signature(for: data)
        }
    }
}

protocol CrateDeviceKeyStore: Sendable {
    func loadOrCreateKey() throws -> CrateDeviceKey
    func resetKey() throws
}

struct KeychainCrateDeviceKeyStore: CrateDeviceKeyStore {
    static var accessibility: CFString { kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }
    static let accessFlags: SecAccessControlCreateFlags = [.privateKeyUsage]

    static func authenticationContext() throws -> LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        guard context.interactionNotAllowed else { throw BridgeError.storageFailed }
        return context
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MobileDesk") + ".crate.device",
            kSecAttrAccount as String: "enclave-p256-v1",
            kSecAttrSynchronizable as String: false
        ]
    }

    func storageAttributes(for data: Data) -> [String: Any] {
        var attributes = query
        attributes[kSecAttrAccessible as String] = Self.accessibility
        attributes[kSecValueData as String] = data
        return attributes
    }

    private func read() throws -> CrateDeviceKey? {
        let context = try Self.authenticationContext()
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        lookup[kSecUseAuthenticationContext as String] = context
        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw BridgeError.storageFailed }
        return .enclave(try SecureEnclave.P256.Signing.PrivateKey(
            dataRepresentation: data, authenticationContext: context
        ))
    }

    func resetKey() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw BridgeError.storageFailed }
    }

    func loadOrCreateKey() throws -> CrateDeviceKey {
        if let existing = try read() { return existing }
        guard SecureEnclave.isAvailable, let access = SecAccessControlCreateWithFlags(
            nil, Self.accessibility, Self.accessFlags, nil
        ) else { throw BridgeError.storageFailed }
        let key = try SecureEnclave.P256.Signing.PrivateKey(
            accessControl: access, authenticationContext: Self.authenticationContext()
        )
        let status = SecItemAdd(storageAttributes(for: key.dataRepresentation) as CFDictionary, nil)
        if status == errSecDuplicateItem, let existing = try read() { return existing }
        guard status == errSecSuccess else { throw BridgeError.storageFailed }
        return .enclave(key)
    }
}

struct CrateDeviceIdentity: Sendable {
    let key: CrateDeviceKey
    let origin: String

    init(origin: String, keyStore: any CrateDeviceKeyStore) throws {
        self.origin = try Self.validate(origin)
        key = try keyStore.loadOrCreateKey()
    }

    static func validate(_ origin: String) throws -> String {
        guard origin.hasPrefix("https://"),
              let parts = URLComponents(string: origin, encodingInvalidCharacters: false),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.path.isEmpty, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              parts.url?.absoluteString == origin else { throw BridgeError.invalidURL }
        return origin
    }

    static func digest(_ data: Data) -> String {
        BridgeDPoP.base64URL(Data(SHA256.hash(data: data)))
    }

    static func thumbprint(_ publicKey: P256.Signing.PublicKey) -> String {
        let (x, y) = BridgeDPoP.coordinates(publicKey)
        return digest(Data(#"{"crv":"P-256","kty":"EC","x":"\#(x)","y":"\#(y)"}"#.utf8))
    }

    private func linkInput(_ oldKey: P256.Signing.PublicKey, timestamp: Int64) throws -> String {
        guard oldKey.rawRepresentation != key.publicKey.rawRepresentation else { throw BridgeError.invalidInput }
        let thumbprint = Self.thumbprint(key.publicKey)
        let payload = #"{"aud":"\#(origin)","iat":\#(timestamp),"new_key_thumbprint":"\#(thumbprint)"}"#
        return BridgeDPoP.header(oldKey, type: "adk-link+jwt") + "." + BridgeDPoP.base64URL(Data(payload.utf8))
    }

    func linkProof(oldKey: P256.Signing.PrivateKey, timestamp: Int64) throws -> String {
        let input = try linkInput(oldKey.publicKey, timestamp: timestamp)
        let signature = try oldKey.signature(for: Data(input.utf8))
        return input + "." + BridgeDPoP.base64URL(signature.rawRepresentation)
    }

    private struct PairingBody: Encodable {
        let device_name: String
        let link_proof: String

        init(name: String, proof: String) throws {
            guard (1...64).contains(name.unicodeScalars.count),
                  name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.unicodeScalars.contains(where: {
                      let category = $0.properties.generalCategory
                      return category == .control || category == .format
                  })
            else { throw BridgeError.invalidInput }
            device_name = name
            link_proof = proof
        }
    }

    private func pairingBody(name: String, proof: String, oldKey: P256.Signing.PublicKey, now: Int64) throws -> PairingBody {
        struct Link: Decodable { let iat: Int64 }
        func decode(_ part: Substring) -> Data? {
            let normalized = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            let padded = normalized + String(repeating: "=", count: (4 - normalized.count % 4) % 4)
            guard let data = Data(base64Encoded: padded), BridgeDPoP.base64URL(data) == part else { return nil }
            return data
        }
        let parts = proof.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let data = decode(parts[1]),
              let link = try? JSONDecoder().decode(Link.self, from: data),
              link.iat >= 0, now >= 0, abs(now - link.iat) <= 60,
              let signatureData = decode(parts[2]),
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signatureData)
        else { throw BridgeError.invalidInput }
        let input = try linkInput(oldKey, timestamp: link.iat)
        guard parts.dropLast().joined(separator: ".") == input,
              oldKey.isValidSignature(signature, for: Data(input.utf8)) else { throw BridgeError.invalidInput }
        return try PairingBody(name: name, proof: proof)
    }

    enum Endpoint {
        case pair(name: String, proof: String, oldKey: P256.Signing.PublicKey)
        case claim(UUID)
        case device
        case revoke
        case cards(Data)
        case press(card: String, body: Data)
    }

    func request(_ endpoint: Endpoint, timestamp: Int64, jti: UUID = UUID()) throws -> URLRequest {
        let method: String
        let path: String
        var body = Data()
        var limit = 16 * 1024
        switch endpoint {
        case .pair(let name, let proof, let oldKey):
            let registration = try pairingBody(name: name, proof: proof, oldKey: oldKey, now: timestamp)
            method = "POST"
            path = "/pairings"
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            body = try encoder.encode(registration)
        case .claim(let id):
            method = "POST"
            path = "/pairings/\(id.uuidString.lowercased())/claim"
        case .device:
            method = "GET"
            path = "/device"
        case .revoke:
            method = "DELETE"
            path = "/device"
        case .cards(let query):
            method = "POST"
            path = "/cards/sync"
            body = query
        case .press(let card, let answer):
            guard card.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil else { throw BridgeError.invalidInput }
            method = "POST"
            path = "/cards/\(card)/press"
            body = answer
            limit = .max
        }
        let htu = origin + "/api/mobile/v2" + path
        guard let url = URL(string: htu), body.count <= limit else { throw BridgeError.invalidInput }
        let payload = #"{"htm":"\#(method)","htu":"\#(htu)","iat":\#(timestamp),"jti":"\#(jti.uuidString.lowercased())","body_sha256":"\#(Self.digest(body))"}"#
        let input = BridgeDPoP.header(key.publicKey, type: "dpop+jwt") + "." + BridgeDPoP.base64URL(Data(payload.utf8))
        let signature = try key.signature(for: Data(input.utf8))
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue(input + "." + BridgeDPoP.base64URL(signature.rawRepresentation), forHTTPHeaderField: "DPoP")
        if !body.isEmpty {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }
}

@MainActor
@Observable
final class CrateDeviceSession {
    static let configured: CrateDeviceSession? = {
        guard let origin = Bundle.main.object(forInfoDictionaryKey: "CrateOrigin") as? String else { return nil }
        return try? CrateDeviceSession(origin: origin)
    }()

    struct Pairing: Codable, Equatable {
        let pairing_id: UUID
        let display_code: String
        let state: String
        let dm_state: String
        let expires_at: String
    }

    struct Device: Codable, Equatable {
        let device_id: UUID
        let name: String
        let linked: Bool
        let connected_at: String
        let expires_at: String
    }

    enum State: Codable, Equatable {
        case unpaired
        case requesting(String, retryAt: Int64?)
        case pending(Pairing, interrupted: Bool)
        case checking
        case paired(Device)
        case revoking
        case resetting
    }

    private struct PairingReply: Decodable { let pairing: Pairing }
    private struct DeviceReply: Decodable {
        struct Features: Decodable { let cards: Bool? }
        let device: Device
        let features: Features?
    }
    private struct ErrorReply: Decodable {
        struct Context: Decodable {
            let reason: String
            let server_time: Int64?
        }
        let context: Context
    }

    private let origin: String
    private let bridge: BridgeClient
    private let keys: any CrateDeviceKeyStore
    private let defaults: UserDefaults
    private let storageKey: String
    private let transport: BridgeClient.Transport
    private let isVPNConnected: @Sendable () async -> Bool
    private let now: BridgeClient.NowProvider
    private let wait: @MainActor (Int) async throws -> Void
    private var offset: Int64 = 0
    private(set) var revision = 0
    private(set) var notice: String?
    private(set) var cards = false
    private(set) var state: State {
        didSet {
            defaults.set(try? JSONEncoder().encode(state), forKey: storageKey)
            if case .paired = state { return }
            cards = false
        }
    }

    init(origin: String, bridge: BridgeClient = .shared,
         keys: any CrateDeviceKeyStore = KeychainCrateDeviceKeyStore(), defaults: UserDefaults = .standard,
         now: @escaping BridgeClient.NowProvider = { Int64(Date().timeIntervalSince1970) },
         wait: @escaping @MainActor (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         isVPNConnected: @escaping @Sendable () async -> Bool = { await TunnelVPNStatus.isConnected() },
         transport: @escaping BridgeClient.Transport = { try await BridgeClient.session.data(for: $0) }) throws {
        self.origin = try CrateDeviceIdentity.validate(origin)
        self.bridge = bridge
        self.keys = keys
        self.defaults = defaults
        let storageKey = "crate.device." + origin
        self.storageKey = storageKey
        state = defaults.data(forKey: storageKey).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? .unpaired
        self.now = now
        self.wait = wait
        self.isVPNConnected = isVPNConnected
        self.transport = transport
    }

    static func sanitizeDeviceName(_ raw: String) -> String {
        let stripped = String(raw.unicodeScalars.filter { scalar in
            let category = scalar.properties.generalCategory
            return category != .format
        })
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func begin(name: String) {
        guard state == .unpaired else { return }
        state = .requesting(Self.sanitizeDeviceName(name), retryAt: nil)
        revision += 1
    }

    func revoke() {
        guard case .paired = state else { return }
        state = .revoking
        revision += 1
    }

    func retry() { revision += 1 }

    var canCancelPairing: Bool {
        switch state {
        case .requesting, .pending, .checking: return true
        default: return false
        }
    }

    func cancelPairing() {
        guard canCancelPairing else { return }
        state = .unpaired
        notice = nil
        revision += 1
    }

    var setupBlocked: Bool { notice == "crateNotOpen" || notice == "crateOwnerNotConfigured" }

    var needsRetry: Bool {
        setupBlocked || notice == "crateVPNRequired" || notice == "pairingUnavailable" || notice == "bridgeRevokeUnavailable"
    }

    private func reset() async throws {
        state = .resetting
        try keys.resetKey()
        try bridge.keyStore.resetKey()
        try await bridge.store.clearGrant()
        state = .unpaired
        notice = "deviceRevoked"
    }

    private func endpoint(identity: CrateDeviceIdentity, timestamp: Int64) throws -> CrateDeviceIdentity.Endpoint {
        switch state {
        case .requesting(let name, _):
            let old = try bridge.keyStore.loadOrCreateKey()
            let proof = try identity.linkProof(oldKey: old, timestamp: timestamp)
            return .pair(name: name, proof: proof, oldKey: old.publicKey)
        case .pending(let pairing, _): return .claim(pairing.pairing_id)
        case .revoking: return .revoke
        case .paired, .checking, .unpaired: return .device
        case .resetting: throw BridgeError.storageFailed
        }
    }

    func run() async {
        notice = nil
        let current = revision
        do {
            if state == .resetting {
                try await reset()
                return
            }
            if case .requesting(let name, let deadline?) = state {
                try await waitForRetry(name: name, deadline: deadline)
            }
            let identity = try CrateDeviceIdentity(origin: origin, keyStore: keys)
            while current == revision {
                try Task.checkCancellation()
                if case .pending(let pairing, let interrupted) = state {
                    try await wait(2)
                    try Task.checkCancellation()
                    guard current == revision else { return }
                    guard await isVPNConnected() else {
                        try Task.checkCancellation()
                        guard current == revision else { return }
                        notice = "crateVPNRequired"
                        return
                    }
                    state = .pending(pairing, interrupted: true)
                    try await exchange(identity, revision: current, interrupted: interrupted)
                } else {
                    try await exchange(identity, revision: current, interrupted: false)
                }
                guard !setupBlocked, notice != "crateVPNRequired" else { return }
                switch state {
                case .checking, .pending: continue
                default: return
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, current == revision else { return }
            if case .requesting = state { state = .unpaired }
            notice = error as? BridgeError == .invalidInput ? "crateInvalidName" : "pairingUnavailable"
        }
    }

    private func waitForRetry(name: String, deadline: Int64) async throws {
        let current = revision
        notice = "bridgeRateLimited"
        let remaining = deadline - now()
        if remaining > 0 { try await wait(Int(remaining)) }
        try Task.checkCancellation()
        guard current == revision else { throw CancellationError() }
        state = .requesting(name, retryAt: nil)
    }

    static let endings: Set<String> = ["device_revoked", "device_expired", "device_unknown"]

    enum Delivery: Sendable { case answered(Int, Data), unsent, lost }

    func send(_ endpoint: CrateDeviceIdentity.Endpoint) async -> Delivery {
        var retried = Set<String>()
        while true {
            guard case .paired = state, await isVPNConnected(),
                  let identity = try? CrateDeviceIdentity(origin: origin, keyStore: keys),
                  let request = try? signed(identity, { _ in endpoint }).request else { return .unsent }
            guard let (data, response) = try? await transport(request),
                  let status = (response as? HTTPURLResponse)?.statusCode else { return .lost }
            guard status == 401 else { return .answered(status, data) }
            let context = try? JSONDecoder().decode(ErrorReply.self, from: data).context
            guard !resign(after: context, retried: &retried) else { continue }
            if let reason = context?.reason, Self.endings.contains(reason) { retry() }
            return .answered(status, data)
        }
    }

    private func signed(
        _ identity: CrateDeviceIdentity, _ endpoint: (Int64) throws -> CrateDeviceIdentity.Endpoint
    ) throws -> (route: CrateDeviceIdentity.Endpoint, request: URLRequest) {
        let (timestamp, overflow) = now().addingReportingOverflow(offset)
        guard !overflow else { throw BridgeError.invalidResponse }
        let route = try endpoint(timestamp)
        return (route, try identity.request(route, timestamp: timestamp))
    }

    private func resign(after context: ErrorReply.Context?, retried: inout Set<String>) -> Bool {
        switch context?.reason {
        case "clock_skew":
            guard let server = context?.server_time, server >= 0, retried.insert("clock_skew").inserted else { return false }
            offset = server - now()
            return true
        case "proof_reused": return retried.insert("proof_reused").inserted
        default: return false
        }
    }

    private func exchange(_ identity: CrateDeviceIdentity, revision current: Int, interrupted: Bool) async throws {
        var lostClaim = interrupted
        var retried = Set<String>()
        while current == revision {
            try Task.checkCancellation()
            guard await isVPNConnected() else {
                try Task.checkCancellation()
                guard current == revision else { throw CancellationError() }
                notice = "crateVPNRequired"
                return
            }
            try Task.checkCancellation()
            guard current == revision else { throw CancellationError() }
            let (route, request) = try signed(identity) { try endpoint(identity: identity, timestamp: $0) }
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await transport(request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                guard current == revision else { throw CancellationError() }
                if case .claim = route { lostClaim = true }
                notice = "crateRetrying"
                try await wait(2)
                continue
            }
            try Task.checkCancellation()
            guard current == revision else { throw CancellationError() }
            guard let http = response as? HTTPURLResponse else { throw BridgeError.invalidResponse }
            notice = nil
            let status = http.statusCode
            let decoder = JSONDecoder()
            switch (route, status) {
            case (.pair, 200), (.pair, 201), (.claim, 202):
                let pairing = try decoder.decode(PairingReply.self, from: data).pairing
                if pairing.dm_state == "failed" {
                    state = .unpaired
                    notice = "crateDMFailed"
                } else {
                    state = .pending(pairing, interrupted: false)
                }
                return
            case (.claim, 200), (.device, 200):
                let result = try decoder.decode(DeviceReply.self, from: data)
                state = .paired(result.device)
                cards = result.features?.cards == true
                return
            case (.revoke, 200):
                try await reset()
                return
            default: break
            }
            let context = try? decoder.decode(ErrorReply.self, from: data).context
            let reason = context?.reason ?? ""
            switch (status, reason) {
            case (503, "mobile_not_open"), (503, "owner_not_configured"):
                notice = reason == "mobile_not_open" ? "crateNotOpen" : "crateOwnerNotConfigured"
                return
            case (503, _):
                if case .revoke = route {
                    notice = "bridgeRevokeUnavailable"
                    return
                }
                notice = "crateRetrying"
                try await wait(2)
            case (401, "clock_skew"), (401, "proof_reused"):
                guard resign(after: context, retried: &retried) else { throw BridgeError.unauthorized }
            case (400, "invalid_link_proof"):
                guard case .pair = route, retried.insert(reason).inserted else { throw BridgeError.invalidInput }
            case (429, "pairing_rate_limited"):
                guard case .requesting(let name, _) = state,
                      let header = http.value(forHTTPHeaderField: "Retry-After"),
                      let seconds = Int64(header), seconds >= 0 else { throw BridgeError.rateLimited }
                let (deadline, overflow) = now().addingReportingOverflow(seconds)
                guard !overflow else { throw BridgeError.rateLimited }
                state = .requesting(name, retryAt: deadline)
                try await waitForRetry(name: name, deadline: deadline)
            case (401, "device_revoked"), (401, "device_expired"), (409, "key_ended"), (409, "link_key_in_use"):
                try await reset()
                return
            case (409, "device_connected"):
                guard case .pair = route else { throw BridgeError.invalidResponse }
                state = .checking
                return
            case (401, "device_unknown"):
                state = .unpaired
                return
            case (404, "pairing_not_found"), (410, "pairing_expired"):
                guard case .claim = route else { throw BridgeError.invalidResponse }
                state = lostClaim ? .checking : .unpaired
                if !lostClaim { notice = "pairingEnded" }
                return
            case (409, "pairing_rejected"), (409, "pairing_conflict"), (400, "invalid_request"):
                state = .unpaired
                switch reason {
                case "pairing_rejected": notice = "crateRejected"
                case "pairing_conflict": notice = "crateConflict"
                default: notice = "crateInvalidName"
                }
                return
            default: throw BridgeError.invalidResponse
            }
        }
        throw CancellationError()
    }
}
