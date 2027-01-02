import Foundation

enum PressRequest {
    private static let koreanEndings = [
        "눌러 주세요", "눌러주세요",
        "눌러 줄래요", "눌러줄래요",
        "눌러 줄래", "눌러줄래",
        "눌러 줘요", "눌러줘요",
        "눌러 줘", "눌러줘",
        "눌러요",
        "눌러"
    ]

    private static let englishVerbs = ["press ", "tap ", "click "]
    private static let koreanControlSuffixes = ["버튼", "단추", "키"]
    private static let englishControlSuffixes = [" button", " key"]
    private static let trailingPunctuation = CharacterSet(charactersIn: ".?!,。？！…")
    private static let disallowedInnerPunctuation = CharacterSet(charactersIn: ",.?!。？！…")

    static func names(in raw: String) -> [String]? {
        let normalized = raw.precomposedStringWithCanonicalMapping
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: {
                  CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0)
              })
        else { return nil }

        var stripped = trimmed
        while let last = stripped.unicodeScalars.last,
              trailingPunctuation.contains(last) || CharacterSet.whitespaces.contains(last) {
            stripped.unicodeScalars.removeLast()
        }
        guard !stripped.isEmpty,
              !stripped.unicodeScalars.contains(where: { disallowedInnerPunctuation.contains($0) })
        else { return nil }

        let cleaned = stripped.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let target = extractTarget(from: cleaned), !target.isEmpty else { return nil }
        let list = candidates(for: target)
        return list.isEmpty ? nil : list
    }

    private static func extractTarget(from text: String) -> String? {
        for ending in koreanEndings where text.hasSuffix(ending) {
            var prefix = String(text.dropLast(ending.count)).trimmingCharacters(in: .whitespaces)
            if prefix == "좀" { return nil }
            if prefix.hasSuffix(" 좀") {
                prefix = String(prefix.dropLast(2)).trimmingCharacters(in: .whitespaces)
            }
            return prefix.isEmpty ? nil : prefix
        }

        var working = text
        if let rest = dropPrefixIgnoringCase(working, "please ") {
            working = rest.trimmingCharacters(in: .whitespaces)
        }
        for verb in englishVerbs {
            guard var target = dropPrefixIgnoringCase(working, verb)?.trimmingCharacters(in: .whitespaces) else {
                continue
            }
            if target.caseInsensitiveCompare("please") == .orderedSame { return nil }
            if let before = dropSuffixIgnoringCase(target, " please") {
                target = before.trimmingCharacters(in: .whitespaces)
            }
            if target.caseInsensitiveCompare("the") == .orderedSame { return nil }
            if let after = dropPrefixIgnoringCase(target, "the ") {
                target = after.trimmingCharacters(in: .whitespaces)
            }
            return target.isEmpty ? nil : target
        }
        return nil
    }

    private static func candidates(for target: String) -> [String] {
        var result = [String]()
        func appendUnique(_ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, !result.contains(trimmed) {
                result.append(trimmed)
            }
        }
        appendUnique(target)
        var current = target
        if current.hasSuffix("을") || current.hasSuffix("를") {
            let shorter = String(current.dropLast()).trimmingCharacters(in: .whitespaces)
            if !shorter.isEmpty {
                current = shorter
                appendUnique(current)
            }
        }
        for suffix in koreanControlSuffixes where current.hasSuffix(suffix) {
            let shorter = String(current.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if !shorter.isEmpty {
                appendUnique(shorter)
            }
            return result
        }
        for suffix in englishControlSuffixes {
            if let shorter = dropSuffixIgnoringCase(current, suffix)?.trimmingCharacters(in: .whitespaces),
               !shorter.isEmpty {
                appendUnique(shorter)
                return result
            }
        }
        return result
    }

    private static func dropPrefixIgnoringCase(_ text: String, _ prefix: String) -> String? {
        guard let range = text.range(of: prefix, options: [.caseInsensitive, .anchored]) else { return nil }
        return String(text[range.upperBound...])
    }

    private static func dropSuffixIgnoringCase(_ text: String, _ suffix: String) -> String? {
        guard let range = text.range(of: suffix, options: [.caseInsensitive, .anchored, .backwards]) else { return nil }
        return String(text[..<range.lowerBound])
    }
}
