import Foundation
#if canImport(Security)
import Security
#endif

enum ControlTrustError: Error, Equatable {
    case invalidSize, locked, missing, corrupt, passcodeRequired, unavailable
}

protocol ControlTrustKeychainBox: Sendable {
    func read() throws -> Data
    func write(_ bytes: Data) throws
    func delete() throws
}

struct ControlTrustKeychain: ControlTrustKeychainBox {
    #if canImport(Security)
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MobileDesk") + ".control.trust.v1",
            kSecAttrAccount as String: "device-trust",
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
    }

    private func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecInteractionNotAllowed: throw ControlTrustError.locked
        case errSecItemNotFound: throw ControlTrustError.missing
        case errSecDecode: throw ControlTrustError.corrupt
        default: throw ControlTrustError.unavailable
        }
    }

    func read() throws -> Data {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        try check(SecItemCopyMatching(request as CFDictionary, &item))
        guard let bytes = item as? Data else { throw ControlTrustError.corrupt }
        return bytes
    }

    func write(_ bytes: Data) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: bytes,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = query.merging(attributes) { _, new in new }
            try check(SecItemAdd(item as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    func delete() throws {
        try check(SecItemDelete(query as CFDictionary))
    }
    #else
    func read() throws -> Data { throw ControlTrustError.unavailable }
    func write(_ bytes: Data) throws { throw ControlTrustError.unavailable }
    func delete() throws { throw ControlTrustError.unavailable }
    #endif
}

struct ControlTrustRecord: Sendable, Equatable, CustomStringConvertible {
    let bytes: Data
    let m2Verified: Bool
    var description: String { "ControlTrustRecord(redacted)" }
}

struct ControlTrustStore: Sendable, CustomStringConvertible {
    typealias Record = ControlTrustRecord
    static let `default` = ControlTrustStore()
    private static let signature = Data("MDTrust".utf8)
    private static let version: UInt8 = 1
    private let box: any ControlTrustKeychainBox
    var description: String { "ControlTrustStore(redacted)" }

    init(box: any ControlTrustKeychainBox = ControlTrustKeychain()) {
        self.box = box
    }

    func save(_ bytes: Data, m2Verified: Bool = false) throws {
        guard (1...65535).contains(bytes.count) else { throw ControlTrustError.invalidSize }
        var data = Self.signature
        data.append(contentsOf: [Self.version, m2Verified ? 1 : 0, UInt8(bytes.count >> 8), UInt8(bytes.count & 255)])
        data.append(bytes)
        try box.write(data)
    }

    func load() throws -> Record {
        let data = try box.read()
        guard data.starts(with: Self.signature) else {
            guard (1...65535).contains(data.count) else { throw ControlTrustError.corrupt }
            return Record(bytes: data, m2Verified: false)
        }
        let header = Array(data.dropFirst(Self.signature.count).prefix(4))
        guard header.count == 4, header[0] == Self.version, header[1] <= 1 else { throw ControlTrustError.corrupt }
        let count = Int(header[2]) << 8 | Int(header[3])
        guard count > 0, data.count == Self.signature.count + header.count + count else { throw ControlTrustError.corrupt }
        return Record(bytes: Data(data.suffix(count)), m2Verified: header[1] == 1)
    }

    func promoteM2Verified(matching expected: Record? = nil) throws {
        let current = try load()
        if let expected, current.bytes != expected.bytes { throw ControlTrustError.corrupt }
        guard !current.m2Verified else { return }
        try save(current.bytes, m2Verified: true)
    }

    func delete(ifProvisional expected: Record) throws -> Bool {
        guard !expected.m2Verified, try load() == expected else { return false }
        try delete()
        return true
    }

    func delete() throws {
        do { try box.delete() }
        catch ControlTrustError.missing {}
    }
}
