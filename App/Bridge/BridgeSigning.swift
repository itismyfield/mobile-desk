import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif

protocol BridgeSigningKeyStore: Sendable {
    func loadOrCreateKey() throws -> P256.Signing.PrivateKey
    func resetKey() throws
}

final class KeychainBridgeKeyStore: BridgeSigningKeyStore {
    private static let sharedService = "MobileDesk.bridge.dpop"

    private let legacyService: String
    private let account: String
    private let accessGroup: String?
    private let canCreate: Bool

    init(
        service: String = (Bundle.main.bundleIdentifier ?? "MobileDesk") + ".bridge.dpop",
        account: String = "device-p256-v1",
        accessGroup: String? = KeychainBridgeKeyStore.configuredAccessGroup(),
        canCreate: Bool = true
    ) {
        self.legacyService = service
        self.account = account
        self.accessGroup = accessGroup
        self.canCreate = canCreate
    }

    private static func configuredAccessGroup() -> String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "MobileDeskKeychainGroup") as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("$(") else { return nil }
        return trimmed
    }

    private func sharedQuery() -> [String: Any]? {
        guard let accessGroup else { return nil }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.sharedService,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrSynchronizable as String: false
        ]
    }

    private func legacyQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }

    private func readKey(matching base: [String: Any]) -> (key: P256.Signing.PrivateKey?, status: OSStatus) {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data,
           let key = try? P256.Signing.PrivateKey(rawRepresentation: data) {
            return (key, status)
        }
        return (nil, status)
    }

    private func writeKey(_ key: P256.Signing.PrivateKey, matching base: [String: Any]) -> OSStatus {
        let attrs: [String: Any] = [
            kSecValueData as String: key.rawRepresentation,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let addQuery = base.merging(attrs) { _, new in new }
        return SecItemAdd(addQuery as CFDictionary, nil)
    }

    func loadOrCreateKey() throws -> P256.Signing.PrivateKey {
        if let shared = sharedQuery() {
            let found = readKey(matching: shared)
            if let key = found.key {
                return key
            }
            if !canCreate {
                throw BridgeError.storageFailed
            }
            if found.status == errSecItemNotFound {
                let legacy = readKey(matching: legacyQuery())
                if let legacyKey = legacy.key {
                    _ = writeKey(legacyKey, matching: shared)
                    return legacyKey
                }
                guard legacy.status == errSecItemNotFound else {
                    throw BridgeError.storageFailed
                }
                let created = P256.Signing.PrivateKey()
                let addStatus = writeKey(created, matching: shared)
                if addStatus == errSecSuccess {
                    return created
                }
                if addStatus != errSecMissingEntitlement {
                    throw BridgeError.storageFailed
                }
            } else if found.status != errSecMissingEntitlement {
                throw BridgeError.storageFailed
            }
        } else if !canCreate {
            throw BridgeError.storageFailed
        }

        let legacy = readKey(matching: legacyQuery())
        if let key = legacy.key {
            return key
        }
        guard legacy.status == errSecItemNotFound, canCreate else {
            throw BridgeError.storageFailed
        }
        let created = P256.Signing.PrivateKey()
        let addStatus = writeKey(created, matching: legacyQuery())
        guard addStatus == errSecSuccess else { throw BridgeError.storageFailed }
        return created
    }

    func resetKey() throws {
        var failure: OSStatus?
        if let shared = sharedQuery() {
            let status = SecItemDelete(shared as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound && status != errSecMissingEntitlement {
                failure = status
            }
        }
        let legacyStatus = SecItemDelete(legacyQuery() as CFDictionary)
        if legacyStatus != errSecSuccess && legacyStatus != errSecItemNotFound {
            failure = legacyStatus
        }
        if failure != nil {
            throw BridgeError.storageFailed
        }
    }
}

final class InMemoryBridgeKeyStore: BridgeSigningKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: P256.Signing.PrivateKey?

    init(key: P256.Signing.PrivateKey? = nil) {
        self.key = key
    }

    func loadOrCreateKey() throws -> P256.Signing.PrivateKey {
        lock.lock()
        defer { lock.unlock() }
        if let key { return key }
        let created = P256.Signing.PrivateKey()
        key = created
        return created
    }

    func resetKey() throws {
        lock.lock()
        defer { lock.unlock() }
        key = nil
    }
}

enum BridgeDPoP {
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func coordinates(_ key: P256.Signing.PublicKey) -> (x: String, y: String) {
        let raw = key.rawRepresentation
        return (base64URL(raw.prefix(32)), base64URL(raw.suffix(32)))
    }

    static func header(_ key: P256.Signing.PublicKey, type: String) -> String {
        let (x, y) = coordinates(key)
        let header = #"{"typ":"\#(type)","alg":"ES256","jwk":{"kty":"EC","crv":"P-256","x":"\#(x)","y":"\#(y)"}}"#
        return base64URL(Data(header.utf8))
    }

    static func sign(
        key: P256.Signing.PrivateKey,
        method: String,
        url: URL,
        issuedAt: Int64 = Int64(Date().timeIntervalSince1970),
        jti: UUID = UUID()
    ) throws -> String {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw BridgeError.invalidURL
        }
        comps.query = nil
        comps.fragment = nil
        guard let htu = comps.url?.absoluteString else { throw BridgeError.invalidURL }

        let claimsObj: [String: Any] = [
            "htm": method,
            "htu": htu,
            "iat": issuedAt,
            "jti": jti.uuidString.lowercased()
        ]
        let claimsData = try JSONSerialization.data(withJSONObject: claimsObj, options: [.sortedKeys])
        let signingInput = header(key.publicKey, type: "dpop+jwt") + "." + base64URL(claimsData)
        let signature = try key.signature(for: Data(signingInput.utf8)).rawRepresentation
        return signingInput + "." + base64URL(signature)
    }
}
