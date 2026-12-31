import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Darwin)
import Darwin
#endif

enum DeviceImageFileRole: String, Codable, CaseIterable, Sendable {
    case buildManifest = "build_manifest"
    case image = "image"
    case trustcache = "trustcache"
    case cryptexInfo = "cryptex_info"
    case rootHash = "root_hash"
}

struct DeviceImageManifest: Codable, Sendable, Equatable {
    struct FileEntry: Codable, Sendable, Equatable {
        let role: DeviceImageFileRole
        let path: String
        let url: String
        let sha256: String
    }

    struct BundleEntry: Codable, Sendable, Equatable {
        let files: [FileEntry]
    }

    let version: Int
    let bundles: [String: BundleEntry]
}

struct DeviceImageCacheIndex: Codable, Sendable, Equatable {
    struct Entry: Codable, Sendable, Equatable {
        let role: DeviceImageFileRole
        let path: String
        let sha256: String
    }

    let version: Int
    let osVersion: String
    let files: [Entry]

    enum CodingKeys: String, CodingKey {
        case version
        case osVersion = "os_version"
        case files
    }
}

enum DeviceImageCacheError: Error, Equatable, Sendable {
    case invalidManifestURL
    case insecureURL
    case invalidManifest
    case missingBundle
    case invalidPath
    case downloadFailed
    case hashMismatch
    case storageFailed
}

enum DeviceImageCacheFailure: String, Equatable, Sendable {
    case invalidURL
    case insecureURL
    case invalidManifest
    case missingBundle
    case invalidPath
    case downloadFailed
    case hashMismatch
    case storageFailed
    case ddiNotMounted
    case tssRejected
    case mountFailed
    case timeout

    init(_ error: DeviceImageCacheError) {
        switch error {
        case .invalidManifestURL: self = .invalidURL
        case .insecureURL: self = .insecureURL
        case .invalidManifest: self = .invalidManifest
        case .missingBundle: self = .missingBundle
        case .invalidPath: self = .invalidPath
        case .downloadFailed: self = .downloadFailed
        case .hashMismatch: self = .hashMismatch
        case .storageFailed: self = .storageFailed
        }
    }

    static func fromMountDetail(_ detail: String?) -> Self? {
        switch detail {
        case "ddi_not_mounted": .ddiNotMounted
        case "ddi_tss_rejected": .tssRejected
        case "ddi_digest_mismatch": .hashMismatch
        case "ddi_bundle_invalid": .invalidManifest
        case "ddi_insecure_endpoint": .insecureURL
        case "ddi_expired": .timeout
        case "ddi_tss_transport", "ddi_install_failed", "ddi_rehandshake_failed", "ddi_service_unavailable":
            .mountFailed
        default: nil
        }
    }
}

enum DeviceImageCacheStatus: Equatable, Sendable {
    case unconfigured
    case cached(osVersion: String, usedFallback: Bool)
    case pending
    case failed(DeviceImageCacheFailure)
}

struct DeviceImageSettings: Sendable, Equatable {
    static let manifestURLKey = "ddiManifestURL"
    static let lastPrefetchedOSKey = "ddiLastPrefetchedOSVersion"
    static let cachedFallbackKey = "ddiCachedUsedFallback"
    static let cachedURLHashKey = "ddiCachedManifestURLHash"

    static func loadManifestURL(defaults: UserDefaults = .standard) -> String {
        (defaults.string(forKey: manifestURLKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func saveManifestURL(_ raw: String, defaults: UserDefaults = .standard) throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            defaults.removeObject(forKey: manifestURLKey)
            return
        }
        _ = try validateHTTPSURL(trimmed)
        defaults.set(trimmed, forKey: manifestURLKey)
    }

    static func validateHTTPSURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }),
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil,
              let url = components.url
        else { throw DeviceImageCacheError.invalidManifestURL }
        return url
    }

    static func resolveFileURL(_ raw: String, relativeTo manifestURL: URL) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }),
              let resolved = URL(string: trimmed, relativeTo: manifestURL)?.absoluteURL,
              let components = URLComponents(url: resolved, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil
        else { throw DeviceImageCacheError.insecureURL }
        return resolved
    }
}

private final class HTTPSRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private final class SharedDownload: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Result<URL, Error>?
    private var waiters = [UUID: CheckedContinuation<URL, Error>]()
    private var task: Task<Void, Never>?

    func start(_ operation: @escaping @Sendable () async throws -> URL) {
        let work = Task { [weak self] in
            let result: Result<URL, Error>
            do {
                result = .success(try await operation())
            } catch {
                result = .failure(error)
            }
            self?.finish(result)
        }
        lock.withLock {
            if outcome != nil { work.cancel() }
            else { task = work }
        }
    }

    func wait() async throws -> URL {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<URL, Error>? = lock.withLock {
                    if let outcome { return outcome }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    waiters[waiterID] = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: { [weak self] in
            self?.cancelWaiter(waiterID)
        }
    }

    func cancelAll() {
        let (pending, work): ([CheckedContinuation<URL, Error>], Task<Void, Never>?) = lock.withLock {
            guard outcome == nil else { return ([], nil) }
            outcome = .failure(CancellationError())
            let current = Array(waiters.values)
            waiters.removeAll()
            let active = task
            task = nil
            return (current, active)
        }
        work?.cancel()
        for waiter in pending { waiter.resume(throwing: CancellationError()) }
    }

    private func cancelWaiter(_ id: UUID) {
        let (waiter, work): (CheckedContinuation<URL, Error>?, Task<Void, Never>?) = lock.withLock {
            guard outcome == nil, let removed = waiters.removeValue(forKey: id) else { return (nil, nil) }
            if waiters.isEmpty {
                outcome = .failure(CancellationError())
                let active = task
                task = nil
                return (removed, active)
            }
            return (removed, nil)
        }
        work?.cancel()
        waiter?.resume(throwing: CancellationError())
    }

    private func finish(_ result: Result<URL, Error>) {
        let pending: [CheckedContinuation<URL, Error>] = lock.withLock {
            guard outcome == nil else { return [] }
            outcome = result
            task = nil
            let current = Array(waiters.values)
            waiters.removeAll()
            return current
        }
        for waiter in pending { waiter.resume(with: result) }
    }
}

actor DeviceImageCache {
    typealias Fetch = @Sendable (URL) async throws -> (Data, Int)

    static let shared = DeviceImageCache()
    static let indexFileName = "cache_index.json"
    private static let directoryName = "MobileDeskDDI"

    private let rootDirectory: URL
    private let defaults: UserDefaults
    private let osVersionProvider: @Sendable () -> String
    private let fetch: Fetch
    private var generation: UInt64 = 0
    private var inFlight = [String: (generation: UInt64, download: SharedDownload)]()
    private var activeStaging = Set<String>()
    private var lastFailure: DeviceImageCacheFailure?

    init(
        rootDirectory: URL? = nil,
        suiteName: String? = nil,
        osVersionProvider: @escaping @Sendable () -> String = DeviceImageCache.defaultOSVersion,
        fetch: Fetch? = nil
    ) {
        self.rootDirectory = rootDirectory ?? Self.defaultRootDirectory()
        self.defaults = suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        self.osVersionProvider = osVersionProvider
        self.fetch = fetch ?? Self.makeFetch()
    }

    nonisolated static func defaultOSVersion() -> String {
        let ver = ProcessInfo.processInfo.operatingSystemVersion
        let base = "\(ver.majorVersion).\(ver.minorVersion).\(ver.patchVersion)"
        #if canImport(Darwin)
        var size = 0
        if sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 {
            var buffer = [CChar](repeating: 0, count: size)
            if sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 {
                let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                let build = String(decoding: bytes, as: UTF8.self)
                if !build.isEmpty {
                    return "\(base)-\(build)"
                }
            }
        }
        #endif
        return base
    }

    static func defaultRootDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent(directoryName, isDirectory: true)
    }

    static func makeFetch(protocolClasses: [AnyClass]? = nil) -> Fetch {
        { url in
            guard url.scheme?.lowercased() == "https" else {
                throw DeviceImageCacheError.insecureURL
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpShouldSetCookies = false
            configuration.httpCookieAcceptPolicy = .never
            configuration.urlCache = nil
            configuration.urlCredentialStorage = nil
            configuration.timeoutIntervalForRequest = 60
            if let protocolClasses {
                configuration.protocolClasses = protocolClasses
            }
            let guardDelegate = HTTPSRedirectGuard()
            let session = URLSession(configuration: configuration, delegate: guardDelegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.httpShouldHandleCookies = false
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw DeviceImageCacheError.downloadFailed
            }
            if (300...399).contains(http.statusCode) {
                throw DeviceImageCacheError.insecureURL
            }
            guard http.url?.scheme?.lowercased() == "https" else {
                throw DeviceImageCacheError.insecureURL
            }
            return (data, http.statusCode)
        }
    }

    nonisolated static func sanitizedVersionKey(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let mapped = raw.unicodeScalars.map { scalar -> Character in
            allowed.contains(scalar) ? Character(scalar) : "_"
        }
        let collapsed = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
        return collapsed.isEmpty ? "unknown" : collapsed
    }

    nonisolated static func sha256Hex(_ data: Data) -> String {
        #if canImport(CryptoKit)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #else
        return PortableSHA256.hashHex(data)
        #endif
    }

    nonisolated static func validateRelativePath(_ raw: String) throws -> [String] {
        guard !raw.isEmpty, !raw.hasPrefix("/"), !raw.contains("\\"),
              !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { throw DeviceImageCacheError.invalidPath }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw DeviceImageCacheError.invalidPath
        }
        return parts
    }

    nonisolated static func isValidSHA256Hex(_ raw: String) -> Bool {
        guard raw.count == 64 else { return false }
        return raw.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
        }
    }

    func currentOSVersion() -> String {
        osVersionProvider()
    }

    func versionDirectory(for osVersion: String? = nil) -> URL {
        let key = Self.sanitizedVersionKey(osVersion ?? osVersionProvider())
        return rootDirectory.appendingPathComponent(key, isDirectory: true)
    }

    func cachedBundleDirectory(for osVersion: String? = nil) -> URL? {
        let version = osVersion ?? osVersionProvider()
        let dir = versionDirectory(for: version)
        guard Self.verifyCachedDirectory(dir) else { return nil }
        return dir
    }

    func status(for osVersion: String? = nil) -> DeviceImageCacheStatus {
        let version = osVersion ?? osVersionProvider()
        if let failure = lastFailure {
            return .failed(failure)
        }
        if cachedBundleDirectory(for: version) != nil {
            let fallback = defaults.bool(forKey: DeviceImageSettings.cachedFallbackKey)
            return .cached(osVersion: version, usedFallback: fallback)
        }
        let configured = DeviceImageSettings.loadManifestURL(defaults: defaults)
        return configured.isEmpty ? .unconfigured : .pending
    }

    func recordMountFailure(detail: String?) {
        if let mapped = DeviceImageCacheFailure.fromMountDetail(detail) {
            lastFailure = mapped
        }
    }

    func clearMountFailure() {
        lastFailure = nil
    }

    func updateManifestURL(_ raw: String) throws {
        let previous = DeviceImageSettings.loadManifestURL(defaults: defaults)
        try DeviceImageSettings.saveManifestURL(raw, defaults: defaults)
        let updated = DeviceImageSettings.loadManifestURL(defaults: defaults)
        lastFailure = nil
        guard previous != updated else { return }
        generation &+= 1
        let active = Array(inFlight.values)
        inFlight.removeAll()
        for entry in active { entry.download.cancelAll() }
        try? clearCache()
    }

    func invalidateCurrentBundle(for osVersion: String? = nil) {
        let version = osVersion ?? osVersionProvider()
        let dir = versionDirectory(for: version)
        try? FileManager.default.removeItem(at: dir)
        defaults.removeObject(forKey: DeviceImageSettings.lastPrefetchedOSKey)
        defaults.removeObject(forKey: DeviceImageSettings.cachedFallbackKey)
        defaults.removeObject(forKey: DeviceImageSettings.cachedURLHashKey)
    }

    func ensureBundle(for osVersion: String? = nil, forceRefresh: Bool = false) async throws -> URL? {
        try Task.checkCancellation()
        let version = osVersion ?? osVersionProvider()
        let configured = DeviceImageSettings.loadManifestURL(defaults: defaults)
        let urlHash = configured.isEmpty ? "" : Self.sha256Hex(Data(configured.utf8))
        let storedHash = defaults.string(forKey: DeviceImageSettings.cachedURLHashKey) ?? ""
        let cacheMatchesURL = storedHash.isEmpty || urlHash.isEmpty || storedHash == urlHash

        if !forceRefresh, cacheMatchesURL, let existing = cachedBundleDirectory(for: version) {
            lastFailure = nil
            return existing
        }
        guard !configured.isEmpty else {
            if let existing = cachedBundleDirectory(for: version) {
                return existing
            }
            return nil
        }
        let manifestURL: URL
        do {
            manifestURL = try DeviceImageSettings.validateHTTPSURL(configured)
        } catch let err as DeviceImageCacheError {
            lastFailure = DeviceImageCacheFailure(err)
            throw err
        }

        let currentGen = generation
        let key = "\(currentGen):\(version)"
        let shared: SharedDownload
        if let existing = inFlight[key], existing.generation == currentGen {
            shared = existing.download
        } else {
            let download = SharedDownload()
            inFlight[key] = (currentGen, download)
            let fetchFn = self.fetch
            download.start { [self] in
                try await self.runDownload(
                    manifestURL: manifestURL,
                    urlHash: urlHash,
                    osVersion: version,
                    expectedGeneration: currentGen,
                    fetch: fetchFn
                )
            }
            shared = download
        }
        defer {
            if inFlight[key]?.download === shared {
                inFlight.removeValue(forKey: key)
            }
        }
        do {
            let result = try await shared.wait()
            if generation == currentGen {
                lastFailure = nil
            }
            return result
        } catch let err as DeviceImageCacheError {
            if generation == currentGen {
                lastFailure = DeviceImageCacheFailure(err)
            }
            throw err
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if generation == currentGen {
                lastFailure = .downloadFailed
            }
            throw DeviceImageCacheError.downloadFailed
        }
    }

    @discardableResult
    func proactiveRefreshIfNeeded(for osVersion: String? = nil) async -> Bool {
        let configured = DeviceImageSettings.loadManifestURL(defaults: defaults)
        guard !configured.isEmpty else { return false }
        let version = osVersion ?? osVersionProvider()
        let lastVersion = defaults.string(forKey: DeviceImageSettings.lastPrefetchedOSKey)
        let urlHash = Self.sha256Hex(Data(configured.utf8))
        let storedHash = defaults.string(forKey: DeviceImageSettings.cachedURLHashKey) ?? ""
        let usedFallback = defaults.bool(forKey: DeviceImageSettings.cachedFallbackKey)
        if lastVersion == version, storedHash == urlHash, !usedFallback,
           cachedBundleDirectory(for: version) != nil {
            cleanupStaleDirectories(keeping: Self.sanitizedVersionKey(version))
            return false
        }
        do {
            guard try await ensureBundle(for: version, forceRefresh: usedFallback || storedHash != urlHash) != nil else {
                return false
            }
            cleanupStaleDirectories(keeping: Self.sanitizedVersionKey(version))
            return true
        } catch {
            return false
        }
    }

    func clearCache() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: rootDirectory.path) {
            try fm.removeItem(at: rootDirectory)
        }
        defaults.removeObject(forKey: DeviceImageSettings.lastPrefetchedOSKey)
        defaults.removeObject(forKey: DeviceImageSettings.cachedFallbackKey)
        defaults.removeObject(forKey: DeviceImageSettings.cachedURLHashKey)
        lastFailure = nil
    }

    private func runDownload(
        manifestURL: URL,
        urlHash: String,
        osVersion: String,
        expectedGeneration: UInt64,
        fetch: Fetch
    ) async throws -> URL {
        try Task.checkCancellation()
        guard generation == expectedGeneration else { throw CancellationError() }
        let (manifestData, status) = try await fetch(manifestURL)
        try Task.checkCancellation()
        guard generation == expectedGeneration else { throw CancellationError() }
        guard status == 200 else { throw DeviceImageCacheError.downloadFailed }
        let manifest: DeviceImageManifest
        do {
            manifest = try JSONDecoder().decode(DeviceImageManifest.self, from: manifestData)
        } catch {
            throw DeviceImageCacheError.invalidManifest
        }
        guard manifest.version == 1 else { throw DeviceImageCacheError.invalidManifest }
        guard let selected = Self.selectBundle(from: manifest, osVersion: osVersion) else {
            throw DeviceImageCacheError.missingBundle
        }
        let entries = try Self.validateBundleEntries(selected.entry.files)
        let fm = FileManager.default
        try ensureRootDirectory()
        let stagingName = ".staging-\(UUID().uuidString)"
        let staging = rootDirectory.appendingPathComponent(stagingName, isDirectory: true)
        activeStaging.insert(stagingName)
        defer { activeStaging.remove(stagingName) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        Self.excludeFromBackup(staging)
        do {
            var indexEntries = [DeviceImageCacheIndex.Entry]()
            for entry in entries {
                try Task.checkCancellation()
                guard generation == expectedGeneration else { throw CancellationError() }
                let parts = try Self.validateRelativePath(entry.path)
                let fileURL = try DeviceImageSettings.resolveFileURL(entry.url, relativeTo: manifestURL)
                let (data, code) = try await fetch(fileURL)
                try Task.checkCancellation()
                guard generation == expectedGeneration else { throw CancellationError() }
                guard code == 200 else { throw DeviceImageCacheError.downloadFailed }
                let digest = Self.sha256Hex(data)
                guard digest.caseInsensitiveCompare(entry.sha256) == .orderedSame else {
                    throw DeviceImageCacheError.hashMismatch
                }
                let destination = Self.appendPath(parts, to: staging)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: destination, options: .atomic)
                Self.excludeFromBackup(destination)
                indexEntries.append(.init(role: entry.role, path: entry.path, sha256: digest))
            }
            let index = DeviceImageCacheIndex(version: 1, osVersion: osVersion, files: indexEntries)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let indexData = try encoder.encode(index)
            let indexURL = staging.appendingPathComponent(Self.indexFileName)
            try indexData.write(to: indexURL, options: .atomic)
            Self.excludeFromBackup(indexURL)
            guard Self.verifyCachedDirectory(staging) else {
                throw DeviceImageCacheError.storageFailed
            }
            guard generation == expectedGeneration else { throw CancellationError() }
            let finalDir = versionDirectory(for: osVersion)
            if fm.fileExists(atPath: finalDir.path) {
                try fm.removeItem(at: finalDir)
            }
            try fm.moveItem(at: staging, to: finalDir)
            Self.excludeFromBackup(finalDir)
            defaults.set(osVersion, forKey: DeviceImageSettings.lastPrefetchedOSKey)
            defaults.set(selected.usedFallback, forKey: DeviceImageSettings.cachedFallbackKey)
            defaults.set(urlHash, forKey: DeviceImageSettings.cachedURLHashKey)
            return finalDir
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    private func ensureRootDirectory() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: rootDirectory.path) {
            try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        }
        Self.excludeFromBackup(rootDirectory)
    }

    private func cleanupStaleDirectories(keeping currentKey: String) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil) else {
            return
        }
        for child in children {
            let name = child.lastPathComponent
            if name == currentKey || activeStaging.contains(name) { continue }
            try? fm.removeItem(at: child)
        }
    }

    private static func selectBundle(
        from manifest: DeviceImageManifest,
        osVersion: String
    ) -> (entry: DeviceImageManifest.BundleEntry, usedFallback: Bool)? {
        if let exact = manifest.bundles[osVersion] { return (exact, false) }
        let versionPart = osVersion.split(separator: "-", maxSplits: 1).first.map(String.init) ?? osVersion
        if let exactNumeric = manifest.bundles[versionPart] { return (exactNumeric, false) }
        if let majorMinor = extractMajorMinor(versionPart), let matched = manifest.bundles[majorMinor] {
            return (matched, false)
        }
        if let fallback = manifest.bundles["default"] { return (fallback, true) }
        return nil
    }

    private static func extractMajorMinor(_ raw: String) -> String? {
        var digits = ""
        var seenDot = false
        for ch in raw {
            if ch.isNumber {
                digits.append(ch)
            } else if ch == ".", !digits.isEmpty, !seenDot {
                digits.append(ch)
                seenDot = true
            } else if !digits.isEmpty {
                break
            }
        }
        guard !digits.isEmpty, !digits.hasSuffix(".") else { return nil }
        return digits
    }

    private static func validateBundleEntries(
        _ files: [DeviceImageManifest.FileEntry]
    ) throws -> [DeviceImageManifest.FileEntry] {
        guard files.count == DeviceImageFileRole.allCases.count else {
            throw DeviceImageCacheError.invalidManifest
        }
        var seen = Set<DeviceImageFileRole>()
        for entry in files {
            guard seen.insert(entry.role).inserted else {
                throw DeviceImageCacheError.invalidManifest
            }
            _ = try validateRelativePath(entry.path)
            guard isValidSHA256Hex(entry.sha256) else {
                throw DeviceImageCacheError.invalidManifest
            }
        }
        guard seen.count == DeviceImageFileRole.allCases.count else {
            throw DeviceImageCacheError.invalidManifest
        }
        return files
    }

    private static func appendPath(_ parts: [String], to base: URL) -> URL {
        parts.reduce(base) { partial, part in
            partial.appendingPathComponent(part)
        }
    }

    private static func excludeFromBackup(_ url: URL) {
        #if os(iOS) || os(macOS)
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
        #endif
    }

    private static func verifyCachedDirectory(_ dir: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return false }
        let indexURL = dir.appendingPathComponent(indexFileName)
        guard let indexData = try? Data(contentsOf: indexURL),
              let index = try? JSONDecoder().decode(DeviceImageCacheIndex.self, from: indexData),
              index.version == 1,
              index.files.count == DeviceImageFileRole.allCases.count else { return false }
        var seen = Set<DeviceImageFileRole>()
        for entry in index.files {
            guard seen.insert(entry.role).inserted,
                  isValidSHA256Hex(entry.sha256),
                  let parts = try? validateRelativePath(entry.path) else { return false }
            let fileURL = appendPath(parts, to: dir)
            guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  let data = try? Data(contentsOf: fileURL),
                  sha256Hex(data).caseInsensitiveCompare(entry.sha256) == .orderedSame else { return false }
        }
        return seen.count == DeviceImageFileRole.allCases.count
    }
}

#if !canImport(CryptoKit)
private enum PortableSHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]

    static func hashHex(_ data: Data) -> String {
        var bytes = [UInt8](data)
        let bitLen = UInt64(bytes.count) &* 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8(truncatingIfNeeded: bitLen >> shift))
        }
        var h: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
        ]
        var w = [UInt32](repeating: 0, count: 64)
        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            for i in 0..<16 {
                let b = chunkStart + i * 4
                w[i] = (UInt32(bytes[b]) << 24) | (UInt32(bytes[b + 1]) << 16)
                    | (UInt32(bytes[b + 2]) << 8) | UInt32(bytes[b + 3])
            }
            for i in 16..<64 {
                let s0 = ror(w[i - 15], 7) ^ ror(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = ror(w[i - 2], 17) ^ ror(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = ror(e, 6) ^ ror(e, 11) ^ ror(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = ror(a, 2) ^ ror(a, 13) ^ ror(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ temp1
                d = c; c = b; b = a; a = temp1 &+ temp2
            }
            h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d
            h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
        }
        return h.map { String(format: "%08x", $0) }.joined()
    }

    private static func ror(_ value: UInt32, _ bits: UInt32) -> UInt32 {
        (value >> bits) | (value << (32 - bits))
    }
}
#endif
