#if CONTROL_TRUST_STORE_CHECK
import Foundation

private final class TestKeychain: ControlTrustKeychainBox, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    private var locked = false

    func setLocked(_ value: Bool) {
        lock.withLock { locked = value }
    }

    func read() throws -> Data {
        try lock.withLock {
            guard !locked else { throw ControlTrustError.locked }
            guard let stored else { throw ControlTrustError.missing }
            return stored
        }
    }

    func write(_ bytes: Data) throws {
        try lock.withLock {
            guard !locked else { throw ControlTrustError.locked }
            stored = bytes
        }
    }

    func delete() throws {
        try lock.withLock {
            guard !locked else { throw ControlTrustError.locked }
            guard stored != nil else { throw ControlTrustError.missing }
            stored = nil
        }
    }
}

@main
enum ControlTrustStoreCheck {
    private static func expect(_ expected: ControlTrustError, _ action: () throws -> Void) throws {
        do {
            try action()
            preconditionFailure("Expected trust store error")
        } catch let error as ControlTrustError {
            precondition(error == expected)
        }
    }

    static func main() throws {
        let box = TestKeychain()
        let store = ControlTrustStore(box: box)
        try expect(.missing) { _ = try store.load() }
        try expect(.missing) { try store.promoteM2Verified() }
        let secret = "synthetic-only-trust-marker"
        let bytes = Data(secret.utf8)
        try box.write(bytes)
        let legacy = try store.load()
        precondition(legacy.bytes == bytes && !legacy.m2Verified)
        try store.promoteM2Verified()
        let migrated = try ControlTrustStore(box: box).load()
        precondition(migrated.bytes == bytes && migrated.m2Verified)
        try store.save(bytes)
        let record = try store.load()
        precondition(record.bytes == bytes && !record.m2Verified)
        for value in [store.description, record.description, String(reflecting: store), String(reflecting: record)] {
            precondition(!value.contains(secret) && value.contains("redacted"))
        }
        for count in [0, 65536] {
            try expect(.invalidSize) { try store.save(Data(count: count)) }
        }
        box.setLocked(true)
        try expect(.locked) { _ = try store.load() }
        try expect(.locked) { try store.save(Data([1])) }
        try expect(.locked) { try store.promoteM2Verified() }
        try expect(.locked) { try store.delete() }
        box.setLocked(false)
        let preserved = try store.load()
        precondition(preserved == record)
        try store.promoteM2Verified(matching: record)
        try store.promoteM2Verified()
        let promoted = try ControlTrustStore(box: box).load()
        precondition(promoted.bytes == bytes && promoted.m2Verified)
        let removedPromoted = try store.delete(ifProvisional: promoted)
        let removedAfterPromotion = try store.delete(ifProvisional: record)
        precondition(!removedPromoted && !removedAfterPromotion)
        let retained = try store.load()
        precondition(retained == promoted)
        try store.save(promoted.bytes, m2Verified: promoted.m2Verified)
        let saved = try store.load()
        precondition(saved == promoted)
        for count in [1, 65535] {
            let replacement = Data(repeating: 42, count: count)
            try store.save(replacement)
            try expect(.corrupt) { try store.promoteM2Verified(matching: record) }
            let removedReplacement = try store.delete(ifProvisional: record)
            precondition(!removedReplacement)
            let loaded = try store.load()
            precondition(loaded.bytes == replacement && !loaded.m2Verified)
            let removed = try store.delete(ifProvisional: loaded)
            precondition(removed)
            try expect(.missing) { _ = try store.load() }
        }
        try store.delete()
        try expect(.missing) { _ = try store.load() }
        try expect(.missing) { try store.promoteM2Verified() }
        try store.delete()
        try store.save(bytes, m2Verified: true)
        let encoded = try box.read()
        try box.write(encoded.dropLast())
        try expect(.corrupt) { _ = try store.load() }
        for count in [0, 65536] {
            try box.write(Data(count: count))
            try expect(.corrupt) { _ = try store.load() }
        }
        print("ControlTrustStoreCheck passed")
    }
}
#endif
