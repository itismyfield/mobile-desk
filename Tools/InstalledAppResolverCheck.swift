import Foundation

@main
private enum InstalledAppResolverCheck {
    private struct Failure: Error { let line: Int }

    private static func check(_ passed: Bool, line: Int = #line) throws {
        if !passed { throw Failure(line: line) }
    }

    static func main() throws {
        let json = """
        [
          {"bundle_id":"com.apple.calculator","name":"Calculator","path":"/Applications/Calculator.app"},
          {"bundle_id":"com.iwilab.KakaoTalk","name":"KakaoTalk","path":"Kakao.app"},
          {"bundle_id":"org.example.notion","name":"Notion","path":"Notion.app"},
          {"bundle_id":"org.example.carrot","name":"당근","path":"Carrot.app"},
          {"bundle_id":"org.example.delivery","name":"배달의민족","path":"Delivery.app"},
          {"bundle_id":"org.example.secret","name":"숨은 앱","path":"Hidden.app","hidden":true},
          {"bundle_id":"com.apple.demo","name":"System Tool","path":"/System/Applications/Test.app","system":true},
          {"bundle_id":"org.example.cafe","name":" Café ","path":"Cafe.app"},
          {"bundle_id":"org.example.memo","name":"음성 메모","path":"Memos.app"},
          {"bundle_id":"org.example.duplicate","name":"KakaoTalk","path":"Duplicate.app"}
        ]
        """
        let entries = try InstalledAppEntry.parse(Data(json.utf8))
        try check(entries.count == 10 && entries.first?.path == "/Applications/Calculator.app")
        try check((try? InstalledAppEntry.parse(Data("{}".utf8))) == nil)
        let resolver = InstalledAppResolver(installedApps: entries)
        let catalog = ControlAppCatalog(installedApps: entries)
        for (name, index) in [
            ("계산기", 0), ("  CALCULATOR\n", 0), ("카카오톡", 1), ("KakaoTalk", 1), ("com.iwilab.kakaotalk", 1),
            ("카 카오-톡", 1), ("Notion", 2), ("당근", 3), ("배달의민족", 4), ("배달의 민족", 4),
            ("숨은 앱", 5), ("System-Tool", 6), ("Cafe\u{301}", 7), ("Voice Memos", 8), ("VoiceMemos", 8)
        ] {
            try check(resolver.resolve(name) == .found(entries[index]))
            try check(catalog.bundleID(for: name) == entries[index].bundleID)
        }

        let collision = InstalledAppEntry(bundleID: "NOTION", name: "계산기", path: "")
        let compact = InstalledAppEntry(bundleID: "org.example.other", name: "계-산기", path: "")
        let priority = InstalledAppResolver(installedApps: [compact] + entries + [collision])
        try check(priority.resolve("Notion") == .found(collision))
        try check(priority.resolve("계산기") == .found(collision))
        try check(InstalledAppResolver(installedApps: [compact] + entries).resolve("계산기") == .found(entries[0]))
        try check(catalog.bundleID(for: "Safari") == nil && catalog.bundleID(for: "   ") == nil)
        try check(ControlAppCatalog(installedApps: []).bundleID(for: "Notion") == nil)
        try check(ControlAppCatalog().bundleID(for: " Any Studio ") == nil)
        let hiddenFirst = [
            InstalledAppEntry(bundleID: "com.apple.hidden", name: "Safari", path: "/a", isHidden: true),
            InstalledAppEntry(bundleID: "com.apple.mobilesafari", name: "Safari", path: "/b")
        ]
        try check(ControlAppCatalog(installedApps: hiddenFirst).bundleID(for: "Safari") == "com.apple.mobilesafari")

        let own = InstalledAppEntry(bundleID: "org.example.desk", name: "Desk Preview", path: "")
        let custom = ControlAppCatalog(ownBundleID: own.bundleID, installedApps: [own])
        try check(custom.bundleID(for: "자체 앱") == own.bundleID)
        try check(ControlAppCatalog(ownBundleID: own.bundleID, installedApps: []).bundleID(for: "자체 앱") == nil)
        try check(resolver.resolve("계산기".decomposedStringWithCanonicalMapping) == .found(entries[0]))
        try check(resolver.resolve("!!") == .notFound(suggestions: []))

        let typo = resolver.resolve("카카옥")
        guard case .notFound(let suggestions) = typo else { throw Failure(line: #line) }
        try check(suggestions.first == "KakaoTalk" && suggestions.count == 5 && Set(suggestions).count == 5)
        try check(typo.message == "그 이름의 앱이 없습니다. 비슷한 앱: " + suggestions.joined(separator: ", "))
        try check(InstalledAppResolver(installedApps: []).resolve("없는 앱").message == "그 이름의 앱이 없습니다.")
        for (query, first) in [("Noti", "Notion"), ("latOr", "Calculator"), ("Notoin", "Notion")] {
            guard case .notFound(let names) = resolver.resolve(query) else { throw Failure(line: #line) }
            try check(names.first == first)
        }
        print("InstalledAppResolverCheck passed")
    }
}
