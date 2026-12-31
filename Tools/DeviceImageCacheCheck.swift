import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main
private enum DeviceImageCacheCheck {
    private struct Failure: Error {
        let line: Int
        init(_ line: Int = #line) { self.line = line }
    }

    private static let httpsPrefix = "https:" + "/" + "/"
    private static let httpPrefix = "http:" + "/" + "/"

    private actor MockHTTPSServer {
        var online = true
        var corruptImage = false
        var insecureFileURL = false
        var traversalPath = false
        var stallDelayMS: UInt64 = 0
        var requests = [URL]()
        let manifestPath = "/ddi/manifest.json"
        var bundles: [String: [DeviceImageFileRole: (path: String, data: Data)]]

        init(bundles: [String: [DeviceImageFileRole: (path: String, data: Data)]]) {
            self.bundles = bundles
        }

        func setOnline(_ value: Bool) { online = value }
        func setCorruptImage(_ value: Bool) { corruptImage = value }
        func setInsecureFileURL(_ value: Bool) { insecureFileURL = value }
        func setTraversalPath(_ value: Bool) { traversalPath = value }
        func setStallDelayMS(_ value: UInt64) { stallDelayMS = value }
        func setBundles(_ value: [String: [DeviceImageFileRole: (path: String, data: Data)]]) { bundles = value }
        func requestCount() -> Int { requests.count }
        func resetRequests() { requests.removeAll() }

        func fetch(_ url: URL) async throws -> (Data, Int) {
            if stallDelayMS > 0 {
                try await Task.sleep(for: .milliseconds(Int(stallDelayMS)))
            }
            guard online else { throw URLError(.cannotConnectToHost) }
            guard url.scheme?.lowercased() == "https" else { throw DeviceImageCacheError.insecureURL }
            requests.append(url)
            if url.path == manifestPath {
                var manifestBundles = [String: DeviceImageManifest.BundleEntry]()
                for (version, files) in bundles {
                    var entries = [DeviceImageManifest.FileEntry]()
                    for role in DeviceImageFileRole.allCases {
                        guard let item = files[role] else { continue }
                        let relativePath = traversalPath && role == .image ? "../escape.dmg" : item.path
                        let fileURL: String
                        if insecureFileURL && role == .image {
                            fileURL = httpPrefix + "mac.local/files/\(version)/\(item.path)"
                        } else {
                            fileURL = "files/\(version)/\(item.path)"
                        }
                        entries.append(.init(
                            role: role,
                            path: relativePath,
                            url: fileURL,
                            sha256: DeviceImageCache.sha256Hex(item.data)
                        ))
                    }
                    manifestBundles[version] = .init(files: entries)
                }
                let data = try JSONEncoder().encode(DeviceImageManifest(version: 1, bundles: manifestBundles))
                return (data, 200)
            }
            for (version, files) in bundles {
                let prefix = "/ddi/files/\(version)/"
                if url.path.hasPrefix(prefix) {
                    let rel = String(url.path.dropFirst(prefix.count))
                    for (role, item) in files where item.path == rel {
                        if corruptImage && role == .image {
                            return (Data("CORRUPTED-DDI-IMAGE".utf8), 200)
                        }
                        return (item.data, 200)
                    }
                }
            }
            return (Data(), 404)
        }
    }

    private final class MutableOSVersion: @unchecked Sendable {
        private let lock = NSLock()
        private var current: String

        init(_ initial: String) {
            current = initial
        }

        var value: String {
            get { lock.withLock { current } }
            set { lock.withLock { current = newValue } }
        }
    }

    private final class RedirectStubProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url,
                  let target = URL(string: httpPrefix + "downgrade.local/ddi.dmg"),
                  let redirect = HTTPURLResponse(
                    url: url,
                    statusCode: 307,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": target.absoluteString]
                  ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)
            client?.urlProtocol(self, didReceive: redirect, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private static func makeBundle(tag: String) -> [DeviceImageFileRole: (path: String, data: Data)] {
        [
            .buildManifest: ("BuildManifest.plist", Data("<plist>manifest-\(tag)</plist>".utf8)),
            .image: ("090-\(tag).dmg", Data("dmg-payload-\(tag)".utf8)),
            .trustcache: ("090-\(tag).dmg.trustcache", Data("trustcache-\(tag)".utf8)),
            .cryptexInfo: ("090-\(tag).dmg.cryptex_info", Data("cryptex-info-\(tag)".utf8)),
            .rootHash: ("090-\(tag).dmg.root_hash", Data("root-hash-\(tag)".utf8))
        ]
    }

    private static func makeTempRoot() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("md-ddi-cache-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeDefaults() throws -> (defaults: UserDefaults, suite: String) {
        let suite = "org.example.MobileDesk.ddiCheck.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure() }
        return (defaults, suite)
    }

    private static func checkLocaleIndependentOSVersionAndSettings() throws {
        let detected = DeviceImageCache.defaultOSVersion()
        guard !detected.isEmpty,
              !detected.contains(" "),
              !detected.contains("Version"),
              !detected.contains("Build"),
              detected.first?.isNumber == true else { throw Failure() }

        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        guard DeviceImageSettings.loadManifestURL(defaults: defaults).isEmpty else { throw Failure() }
        for bad in [
            httpPrefix + "mac.local/ddi/manifest.json",
            httpsPrefix + "user:pass@mac.local/ddi/manifest.json",
            httpsPrefix + "mac.local/ddi/manifest.json#frag",
            httpsPrefix + "mac.local/ddi/manifest .json",
            "ftp:" + "/" + "/mac.local/ddi/manifest.json",
            "not-a-url"
        ] {
            var rejected = false
            do {
                try DeviceImageSettings.saveManifestURL(bad, defaults: defaults)
            } catch DeviceImageCacheError.invalidManifestURL {
                rejected = true
            }
            guard rejected else { throw Failure() }
        }
        let valid = httpsPrefix + "mac.local/ddi/manifest.json"
        try DeviceImageSettings.saveManifestURL("  \(valid)  ", defaults: defaults)
        guard DeviceImageSettings.loadManifestURL(defaults: defaults) == valid else { throw Failure() }
        try DeviceImageSettings.saveManifestURL("", defaults: defaults)
        guard DeviceImageSettings.loadManifestURL(defaults: defaults).isEmpty else { throw Failure() }
    }

    private static func checkRealURLSessionRejectsRedirect() async throws {
        let fetch = DeviceImageCache.makeFetch(protocolClasses: [RedirectStubProtocol.self])
        let url = URL(string: httpsPrefix + "mac.local/ddi/manifest.json")!
        var rejected = false
        do {
            _ = try await fetch(url)
        } catch DeviceImageCacheError.insecureURL {
            rejected = true
        }
        guard rejected else { throw Failure() }
    }

    private static func checkDisabledOfflineProactiveAndPreservation() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let v1 = "27.0.0-24A100"
        let v2 = "27.1.0-24B200"
        let osVersion = MutableOSVersion(v1)
        let server = MockHTTPSServer(bundles: [
            "27.0": makeBundle(tag: "270"),
            "27.1": makeBundle(tag: "271")
        ])
        let cache = DeviceImageCache(
            rootDirectory: root,
            suiteName: suite,
            osVersionProvider: { osVersion.value },
            fetch: { try await server.fetch($0) }
        )

        guard await cache.status() == .unconfigured else { throw Failure() }
        guard try await cache.ensureBundle() == nil else { throw Failure() }
        guard await !cache.proactiveRefreshIfNeeded() else { throw Failure() }
        guard await server.requestCount() == 0 else { throw Failure() }

        let leftoverStaging = root.appendingPathComponent(".staging-orphan", isDirectory: true)
        try FileManager.default.createDirectory(at: leftoverStaging, withIntermediateDirectories: true)

        let manifestURL = httpsPrefix + "mac.local/ddi/manifest.json"
        try await cache.updateManifestURL(manifestURL)
        guard await cache.status() == .pending else { throw Failure() }

        guard let cachedDir = try await cache.ensureBundle() else { throw Failure() }
        guard await server.requestCount() == 6 else { throw Failure() }
        guard await cache.status() == .cached(osVersion: v1, usedFallback: false) else { throw Failure() }
        let expectedFiles = Set([
            "BuildManifest.plist",
            "090-270.dmg",
            "090-270.dmg.trustcache",
            "090-270.dmg.cryptex_info",
            "090-270.dmg.root_hash",
            DeviceImageCache.indexFileName
        ])
        let onDisk = Set(try FileManager.default.contentsOfDirectory(atPath: cachedDir.path))
        guard onDisk == expectedFiles else { throw Failure() }

        #if os(iOS) || os(macOS)
        let values = try cachedDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        guard values.isExcludedFromBackup == true else { throw Failure() }
        #endif

        await server.setOnline(false)
        await server.resetRequests()
        var refreshFailed = false
        do {
            _ = try await cache.ensureBundle(forceRefresh: true)
        } catch DeviceImageCacheError.downloadFailed {
            refreshFailed = true
        }
        guard refreshFailed else { throw Failure() }
        guard await cache.status() == .failed(.downloadFailed) else { throw Failure() }
        guard let preserved = await cache.cachedBundleDirectory(), preserved == cachedDir else { throw Failure() }

        await server.resetRequests()
        guard let ensuredOffline = try await cache.ensureBundle(), ensuredOffline == cachedDir else { throw Failure() }
        guard await cache.status() == .cached(osVersion: v1, usedFallback: false) else { throw Failure() }
        guard await !cache.proactiveRefreshIfNeeded() else { throw Failure() }
        guard await server.requestCount() == 0 else { throw Failure() }
        guard !FileManager.default.fileExists(atPath: leftoverStaging.path) else { throw Failure() }

        osVersion.value = v2
        guard await !cache.proactiveRefreshIfNeeded() else { throw Failure() }
        guard await cache.status() == .failed(.downloadFailed) else { throw Failure() }

        await server.setOnline(true)
        await server.resetRequests()
        guard await cache.proactiveRefreshIfNeeded() else { throw Failure() }
        guard await server.requestCount() == 6 else { throw Failure() }
        guard await cache.status() == .cached(osVersion: v2, usedFallback: false) else { throw Failure() }
        guard let v2Dir = await cache.cachedBundleDirectory() else { throw Failure() }
        let v2Files = Set(try FileManager.default.contentsOfDirectory(atPath: v2Dir.path))
        guard v2Files.contains("090-271.dmg"), !v2Files.contains("090-270.dmg") else { throw Failure() }
        guard !FileManager.default.fileExists(atPath: cachedDir.path) else { throw Failure() }

        await cache.recordMountFailure(detail: "ddi_tss_rejected")
        guard await cache.status() == .failed(.tssRejected) else { throw Failure() }
        await cache.clearMountFailure()
        guard await cache.status() == .cached(osVersion: v2, usedFallback: false) else { throw Failure() }

        try Data("TAMPERED".utf8).write(to: v2Dir.appendingPathComponent("090-271.dmg"), options: .atomic)
        guard await cache.cachedBundleDirectory() == nil else { throw Failure() }
    }

    private static func checkConcurrencyCancellationURLChangeAndFallback() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let version = "27.2.0-24C10"
        let server = MockHTTPSServer(bundles: ["default": makeBundle(tag: "fallback")])
        await server.setStallDelayMS(40)
        let cache = DeviceImageCache(
            rootDirectory: root,
            suiteName: suite,
            osVersionProvider: { version },
            fetch: { try await server.fetch($0) }
        )

        let urlA = httpsPrefix + "mac-a.local/ddi/manifest.json"
        try await cache.updateManifestURL(urlA)

        async let first = cache.ensureBundle()
        async let second = cache.ensureBundle()
        let (dirA, dirB) = try await (first, second)
        guard let dirA, dirA == dirB else { throw Failure() }
        guard await server.requestCount() == 6 else { throw Failure() }
        guard await cache.status() == .cached(osVersion: version, usedFallback: true) else { throw Failure() }

        await server.setStallDelayMS(0)
        await server.setBundles([
            "default": makeBundle(tag: "fallback"),
            "27.2": makeBundle(tag: "exact272")
        ])
        await server.resetRequests()
        guard await cache.proactiveRefreshIfNeeded() else { throw Failure() }
        guard await cache.status() == .cached(osVersion: version, usedFallback: false) else { throw Failure() }
        guard let refreshedDir = await cache.cachedBundleDirectory() else { throw Failure() }
        let refreshedFiles = Set(try FileManager.default.contentsOfDirectory(atPath: refreshedDir.path))
        guard refreshedFiles.contains("090-exact272.dmg") else { throw Failure() }

        await server.setStallDelayMS(250)
        let urlB = httpsPrefix + "mac-b.local/ddi/manifest.json"
        try await cache.updateManifestURL(urlB)
        guard await cache.cachedBundleDirectory() == nil else { throw Failure() }

        let cancellingTask = Task { try await cache.ensureBundle() }
        try await Task.sleep(for: .milliseconds(30))
        cancellingTask.cancel()
        var cancelled = false
        do {
            _ = try await cancellingTask.value
        } catch is CancellationError {
            cancelled = true
        }
        guard cancelled else { throw Failure() }

        await server.setStallDelayMS(0)
        let urlC = httpsPrefix + "mac-c.local/ddi/manifest.json"
        try await cache.updateManifestURL(urlC)
        guard try await cache.ensureBundle() != nil else { throw Failure() }
        try await cache.clearCache()
        guard await cache.cachedBundleDirectory() == nil else { throw Failure() }
    }

    private static func checkCorruptedHashAndSecurityRejections() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let manifestURL = httpsPrefix + "mac.local/ddi/manifest.json"
        let server = MockHTTPSServer(bundles: ["default": makeBundle(tag: "def")])
        let cache = DeviceImageCache(
            rootDirectory: root,
            suiteName: suite,
            osVersionProvider: { "27.2.0-24C1" },
            fetch: { try await server.fetch($0) }
        )
        try await cache.updateManifestURL(manifestURL)

        await server.setCorruptImage(true)
        var hashRejected = false
        do {
            _ = try await cache.ensureBundle()
        } catch DeviceImageCacheError.hashMismatch {
            hashRejected = true
        }
        guard hashRejected else { throw Failure() }
        guard await cache.status() == .failed(.hashMismatch) else { throw Failure() }
        guard await cache.cachedBundleDirectory() == nil else { throw Failure() }
        let leftover = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        guard leftover.isEmpty else { throw Failure() }

        await server.setCorruptImage(false)
        await server.setInsecureFileURL(true)
        var insecureRejected = false
        do {
            _ = try await cache.ensureBundle()
        } catch DeviceImageCacheError.insecureURL {
            insecureRejected = true
        }
        guard insecureRejected else { throw Failure() }
        guard await cache.status() == .failed(.insecureURL) else { throw Failure() }

        await server.setInsecureFileURL(false)
        await server.setTraversalPath(true)
        var pathRejected = false
        do {
            _ = try await cache.ensureBundle()
        } catch DeviceImageCacheError.invalidPath {
            pathRejected = true
        }
        guard pathRejected else { throw Failure() }
        guard await cache.status() == .failed(.invalidPath) else { throw Failure() }
    }

    static func main() async throws {
        try checkLocaleIndependentOSVersionAndSettings()
        try await checkRealURLSessionRejectsRedirect()
        try await checkDisabledOfflineProactiveAndPreservation()
        try await checkConcurrencyCancellationURLChangeAndFallback()
        try await checkCorruptedHashAndSecurityRejections()
        print("DeviceImageCacheCheck passed")
    }
}
