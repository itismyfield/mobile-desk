import Foundation

struct InstalledAppEntry: Decodable, Sendable, Equatable {
    let bundleID: String
    let name: String
    let path: String
    let isHidden: Bool
    let isAppClip: Bool
    let isInternal: Bool

    enum CodingKeys: String, CodingKey {
        case bundleID = "bundle_id"
        case name, path
        case isHidden = "hidden"
        case isAppClip = "app_clip"
        case isInternal = "internal"
    }

    init(bundleID: String, name: String, path: String,
         isHidden: Bool = false, isAppClip: Bool = false, isInternal: Bool = false) {
        self.bundleID = bundleID
        self.name = name
        self.path = path
        self.isHidden = isHidden
        self.isAppClip = isAppClip
        self.isInternal = isInternal
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bundleID = try c.decode(String.self, forKey: .bundleID)
        name = try c.decode(String.self, forKey: .name)
        path = try c.decode(String.self, forKey: .path)
        isHidden = try c.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
        isAppClip = try c.decodeIfPresent(Bool.self, forKey: .isAppClip) ?? false
        isInternal = try c.decodeIfPresent(Bool.self, forKey: .isInternal) ?? false
    }

    var isVisible: Bool { !isHidden && !isAppClip && !isInternal }

    static func parse(_ data: Data) throws -> [Self] {
        try JSONDecoder().decode([Self].self, from: data)
    }
}

enum InstalledAppLookupResult: Sendable, Equatable {
    case found(InstalledAppEntry)
    case notFound(suggestions: [String])

    var message: String? {
        guard case .notFound(let suggestions) = self else { return nil }
        let missing = "그 이름의 앱이 없습니다."
        return suggestions.isEmpty ? missing : missing + " 비슷한 앱: " + suggestions.prefix(5).joined(separator: ", ")
    }
}

struct InstalledAppResolver: Sendable {
    private static let aliases = [
        ["계산기", "Calculator"], ["사파리", "Safari"], ["메모", "Notes"], ["캘린더", "Calendar"],
        ["미리 알림", "Reminders"], ["지도", "Maps"], ["설정", "Settings"], ["카카오톡", "KakaoTalk"],
        ["유튜브", "YouTube"], ["사진", "Photos"], ["시계", "Clock"], ["날씨", "Weather"],
        ["음악", "Music"], ["전화", "Phone"], ["메시지", "Messages"], ["메일", "Mail"],
        ["연락처", "Contacts"], ["파일", "Files"], ["건강", "Health"], ["지갑", "Wallet"],
        ["번역", "Translate"], ["음성 메모", "Voice Memos"], ["단축어", "Shortcuts"],
        ["앱스토어", "App Store"], ["모바일 데스크", "Mobile Desk", "자체 앱"]
    ].map { $0.map(normalize) }

    private static let expansions: [String: [String]] = {
        var result = [String: [String]]()
        for group in aliases {
            for name in group {
                result[name] = group
                result[compact(name)] = group
            }
        }
        return result
    }()

    private static func normalize(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().precomposedStringWithCanonicalMapping
    }

    private static func compact(_ text: String) -> String {
        String(text.filter { $0.isLetter || $0.isNumber })
    }

    static func matches(_ query: String, name: String) -> Bool {
        let lhs = normalize(query)
        let rhs = normalize(name)
        if lhs == rhs { return !lhs.isEmpty }
        let key = compact(lhs)
        let target = compact(rhs)
        return !key.isEmpty && (key == target || expansions[key]?.contains { compact($0) == target } == true)
    }

    private struct Candidate: Sendable {
        let entry: InstalledAppEntry
        let name: String
        let key: String
        let searchKeys: [String]

        init(_ entry: InstalledAppEntry) {
            self.entry = entry
            name = normalize(entry.name)
            key = compact(name)
            searchKeys = expansions[key]?.map(compact) ?? [key]
        }
    }

    private let apps: [Candidate]

    init(installedApps: [InstalledAppEntry]) {
        let ordered = installedApps.filter(\.isVisible) + installedApps.filter { !$0.isVisible }
        apps = ordered.map(Candidate.init)
    }

    func resolve(_ query: String, ownBundleID: String? = nil) -> InstalledAppLookupResult {
        let name = Self.normalize(query)
        guard !name.isEmpty else { return .notFound(suggestions: []) }
        if let app = apps.first(where: { $0.entry.bundleID.lowercased() == name }) {
            return .found(app.entry)
        }
        if let app = apps.first(where: { $0.name == name }) { return .found(app.entry) }
        if let aliases = Self.expansions[name], aliases.contains(name),
           let app = apps.first(where: { aliases.contains($0.name) }) {
            return .found(app.entry)
        }
        let key = Self.compact(name)
        guard !key.isEmpty else { return .notFound(suggestions: []) }
        if let app = apps.first(where: { $0.key == key }) { return .found(app.entry) }
        if let app = apps.first(where: { $0.searchKeys.contains(key) }) { return .found(app.entry) }
        if let ownBundleID, Self.matches(name, name: "Mobile Desk"),
           let app = apps.first(where: { $0.entry.bundleID.caseInsensitiveCompare(ownBundleID) == .orderedSame }) {
            return .found(app.entry)
        }
        return .notFound(suggestions: suggestions(for: key))
    }

    private func suggestions(for key: String) -> [String] {
        let query = Array(key)
        var seen = Set<String>()
        var ranked = [(rank: Int, distance: Int, prefix: Int, name: String)]()
        for app in apps where !app.key.isEmpty && seen.insert(app.name).inserted {
            var best = (Int.max, Int.max, Int.max)
            for candidate in app.searchKeys {
                let rank: Int
                if candidate.hasPrefix(key) { rank = 0 }
                else if candidate.contains(key) || key.contains(candidate) { rank = 1 }
                else { rank = 2 }
                let prefix = zip(query, candidate).prefix { $0 == $1 }.count
                let score = (rank, Self.distance(query, candidate), -prefix)
                if score < best { best = score }
            }
            let display = app.entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            ranked.append((best.0, best.1, best.2, display))
        }
        return ranked.sorted { $0 < $1 }.prefix(5).map(\.name)
    }

    private static func distance(_ query: [Character], _ name: String) -> Int {
        var row = Array(0...query.count)
        for character in name {
            var diagonal = row[0]
            row[0] += 1
            for index in query.indices {
                let above = row[index + 1]
                let substitution = diagonal + (query[index] == character ? 0 : 1)
                row[index + 1] = min(above + 1, row[index] + 1, substitution)
                diagonal = above
            }
        }
        return row[query.count]
    }
}

struct ControlAppCatalog {
    let ownBundleID: String?
    private let resolver: InstalledAppResolver?

    init(ownBundleID: String? = Bundle.main.bundleIdentifier, installedApps: [InstalledAppEntry]? = nil) {
        self.ownBundleID = ownBundleID
        resolver = installedApps.map(InstalledAppResolver.init)
    }

    func bundleID(for name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let resolver {
            guard case .found(let app) = resolver.resolve(trimmed, ownBundleID: ownBundleID) else { return nil }
            return app.bundleID
        }
        if let ownBundleID, InstalledAppResolver.matches(trimmed, name: "Mobile Desk") { return ownBundleID }
        return nil
    }
}
