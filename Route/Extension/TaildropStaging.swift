import Foundation

enum TaildropStaging {
    static func prepare() -> URL? {
        let files = FileManager.default
        guard let support = try? files.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ) else { return nil }
        let sandbox = support.appendingPathComponent("Taildrop", isDirectory: true)
        guard let app = containingAppIdentifier,
              let shared = TaildropStorage.sharedDirectory(appBundleIdentifier: app) else { return sandbox }
        if files.fileExists(atPath: sandbox.path), !files.fileExists(atPath: shared.path) {
            do {
                try files.moveItem(at: sandbox, to: shared)
            } catch {
                return sandbox
            }
        }
        return shared
    }

    private static var containingAppIdentifier: String? {
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        return Bundle(url: app)?.bundleIdentifier
    }
}
