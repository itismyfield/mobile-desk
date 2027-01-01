import Foundation
#if canImport(Security)
import Security
#endif

struct SkydiveAuthSession: Codable, Sendable, CustomStringConvertible, CustomReflectable {
    let accessToken: String
    var refreshToken: String?
    let accountID: String?
    let expiresAt: Date?

    init(
        accessToken: String,
        refreshToken: String? = nil,
        accountID: String? = nil,
        expiresAt: Date? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.accountID = accountID
        self.expiresAt = expiresAt
    }

    var description: String { "SkydiveAuthSession(redacted)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    fileprivate var token: SkydiveAccessToken {
        SkydiveAccessToken(accessToken, accountID: accountID)
    }

    fileprivate var expired: Bool {
        expiresAt.map { $0 <= Date() } ?? false
    }
}

protocol SkydiveKeychainBox: Sendable {
    func read(account: String) throws -> Data?
    func save(_ data: Data, account: String) throws
    func delete(account: String) throws
}

#if canImport(Security)
struct SkydiveKeychain: SkydiveKeychainBox {
    private let service: String
    private let unlockedOnly: Bool

    init(namespace: String = "skydive", unlockedOnly: Bool = false) {
        service = (Bundle.main.bundleIdentifier ?? "MobileDesk") + "." + namespace + ".auth.v1"
        self.unlockedOnly = unlockedOnly
    }

    private func query(account: String) -> [String: Any] {
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "credentials." + account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
        #if os(macOS)
        attributes[kSecUseDataProtectionKeychain as String] = true
        #endif
        return attributes
    }

    func read(account: String) throws -> Data? {
        var request = query(account: account)
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound || status == errSecMissingEntitlement { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw SkydiveAuthError.storage
        }
        return data
    }

    func save(_ data: Data, account: String) throws {
        let key = query(account: account)
        let fields: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: unlockedOnly ? kSecAttrAccessibleWhenUnlockedThisDeviceOnly : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(key as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            let item = key.merging(fields) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(key as CFDictionary, fields as CFDictionary)
            }
        }
        guard status == errSecSuccess else { throw SkydiveAuthError.storage }
    }

    func delete(account: String) throws {
        let status = SecItemDelete(query(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SkydiveAuthError.storage
        }
    }
}
#endif

actor SkydiveAuthStore: SkydiveTokenProvider {
    typealias Refresh = @Sendable (SkydiveAuthSession) async throws -> SkydiveAuthSession

    private let keychain: any SkydiveKeychainBox
    private let refresh: Refresh
    private let account = "session"
    private var session: SkydiveAuthSession?
    private var needsRestore = true
    private var flight: Task<SkydiveAccessToken, Error>?

    init(keychain: any SkydiveKeychainBox, refresh: @escaping Refresh) {
        self.keychain = keychain
        self.refresh = refresh
    }

    func signIn(session: SkydiveAuthSession) throws {
        try persist(session)
        flight?.cancel()
        flight = nil
    }

    func signOut() throws {
        flight?.cancel()
        flight = nil
        session = nil
        needsRestore = false
        do {
            try keychain.delete(account: account)
        } catch {
            throw SkydiveAuthError.storage
        }
    }

    func accessToken() async throws -> SkydiveAccessToken {
        try await token(forceRefresh: false)
    }

    func currentToken() async throws -> SkydiveAccessToken {
        do {
            return try await accessToken()
        } catch SkydiveAuthError.refreshFailed {
            throw SkydiveAccountError.transportFailed
        }
    }

    func refreshToken() async throws -> SkydiveAccessToken {
        try await token(forceRefresh: true)
    }

    private func token(forceRefresh: Bool) async throws -> SkydiveAccessToken {
        try Task.checkCancellation()
        if let flight { return try await flight.value }
        if needsRestore {
            do {
                if let data = try keychain.read(account: account) {
                    session = try JSONDecoder().decode(SkydiveAuthSession.self, from: data)
                }
                needsRestore = false
            } catch {
                throw SkydiveAuthError.storage
            }
        }
        guard let session, !session.accessToken.isEmpty else { throw SkydiveAuthError.unauthorized }
        if !forceRefresh && !session.expired { return session.token }
        guard let value = session.refreshToken, !value.isEmpty else { throw SkydiveAuthError.unauthorized }
        let task = Task { try await renew(session) }
        flight = task
        return try await task.value
    }

    private func renew(_ previous: SkydiveAuthSession) async throws -> SkydiveAccessToken {
        guard !Task.isCancelled else { throw SkydiveAuthError.unauthorized }
        defer {
            if !Task.isCancelled { flight = nil }
        }
        var next: SkydiveAuthSession
        do {
            next = try await refresh(previous)
        } catch {
            guard !Task.isCancelled else { throw SkydiveAuthError.unauthorized }
            switch error {
            case SkydiveAuthError.unauthorized, SkydiveAccountError.unauthorized, SkydiveAccountError.httpStatus(401):
                throw SkydiveAuthError.unauthorized
            case SkydiveAuthError.accountChanged:
                try signOut()
                throw SkydiveAuthError.accountChanged
            default:
                throw SkydiveAuthError.refreshFailed
            }
        }
        guard !Task.isCancelled else { throw SkydiveAuthError.unauthorized }
        guard next.accountID == previous.accountID else {
            try signOut()
            throw SkydiveAuthError.accountChanged
        }
        guard !next.expired, !next.accessToken.isEmpty else { throw SkydiveAuthError.refreshFailed }
        if next.refreshToken == nil { next.refreshToken = previous.refreshToken }
        try persist(next)
        return next.token
    }

    private func persist(_ value: SkydiveAuthSession) throws {
        guard !value.accessToken.isEmpty else { throw SkydiveAuthError.unauthorized }
        do {
            try keychain.save(JSONEncoder().encode(value), account: account)
        } catch {
            throw SkydiveAuthError.storage
        }
        session = value
        needsRestore = false
    }
}
