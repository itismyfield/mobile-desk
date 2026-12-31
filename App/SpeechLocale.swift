import Foundation

struct SpeechLocale: Sendable {
    let supported: [String]
    private let choices: [Tag]

    init(supported: [String]) {
        self.supported = supported
        choices = supported.compactMap(Tag.init)
    }

    static func normalize(_ identifier: String) -> String {
        identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix { $0 != "@" }.lowercased().replacingOccurrences(of: "_", with: "-")
    }

    func resolve(_ saved: String, preferred: @autoclosure () -> [String],
                 current: @autoclosure () -> String) -> String {
        if supported.contains(saved) { return saved }
        guard let first = choices.first else { return saved }
        let current = current()
        let currentRegion = Tag(current)?.region

        for identifier in [saved] + preferred() + [current, "en-US"] {
            guard let target = Tag(identifier) else { continue }
            var matches = choices.filter { $0.language == target.language }
            if matches.contains(where: { $0.identifier == identifier }) { return identifier }
            if let exact = matches.first(where: { $0.base == target.base }) { return exact.identifier }

            if let script = target.script {
                let sameScript = matches.filter { $0.script == script }
                if !sameScript.isEmpty { matches = sameScript }
            }
            for region in [target.region, currentRegion].compactMap({ $0 }) {
                if let local = matches.first(where: { $0.region == region }) { return local.identifier }
            }
            if let match = matches.first { return match.identifier }
        }
        return first.identifier
    }

    private struct Tag {
        let identifier: String
        let base: Substring
        let language: Substring
        let region: Substring?
        let script: Locale.Script?

        init?(_ identifier: String) {
            let normalized = SpeechLocale.normalize(identifier)
            guard let match = normalized.wholeMatch(of: #/
                (?<base>
                    (?<language>[a-z]{2,3})
                    (?:-(?<script>[a-z]{4}))?
                    (?:-(?<region>[a-z]{2}|[0-9]{3}))?
                    (?:-(?:[a-z0-9]{5,8}|[0-9][a-z0-9]{3}))*
                )
                (?:-u(?:-[a-z0-9]{2,8})+)?
            /#), match.language != "und" else { return nil }
            self.identifier = identifier
            base = match.base
            language = match.language
            region = match.region
            script = match.script == nil && match.region == nil
                ? nil : Locale.Language(identifier: String(match.base)).script
        }
    }
}
