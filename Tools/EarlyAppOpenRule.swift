import Foundation

struct EarlyAppOpenDecision: Sendable, Equatable {
    let app: InstalledAppEntry
    let matchedName: String
}

struct EarlyAppOpenRule: Sendable {
    private struct IndexedApp: Sendable {
        let entry: InstalledAppEntry
        let normalizedName: String
        let words: [String]
    }

    private let apps: [IndexedApp]

    private static let koreanSensitiveKeywords = [
        "입력", "타이핑", "작성", "전송", "보내", "발송", "답장", "전달", "공유",
        "결제", "송금", "이체", "구매", "주문", "지불", "삭제", "지워", "제거", "비워", "초기화"
    ]

    private static let koreanSensitiveExact: Set<String> = [
        "써줘", "써", "쓰고", "써서", "보내줘", "보내서", "보내고", "지워줘", "지우고", "지워서"
    ]

    private static let englishSensitiveWords: Set<String> = [
        "type", "typing", "write", "writing", "enter", "input", "compose", "draft", "fill",
        "send", "sending", "text", "texting", "reply", "forward", "submit", "post", "publish", "share",
        "pay", "paying", "payment", "purchase", "buy", "checkout", "transfer", "wire", "order",
        "delete", "deleting", "remove", "removing", "erase", "clear", "purge", "trash", "wipe", "unsubscribe"
    ]

    private static let koreanCorrectionBoundaries: Set<String> = [
        "말고", "아니라", "대신", "대신에", "아니", "아니야", "아니요", "아니다", "아닌데"
    ]

    private static let koreanNegationTokens: Set<String> = [
        "마", "마요", "마세요", "마라", "말아", "말아줘", "말아요", "말아주세요",
        "안", "안돼", "안돼요", "안됩니다", "못", "없어", "없어요", "필요",
        "닫아", "닫아줘", "꺼", "꺼줘", "꺼요", "꺼주세요", "종료", "종료해", "종료해줘", "나가", "나가줘",
        "만약", "혹시"
    ]

    private static let koreanNegationStems = [
        "열지", "켜지", "들어가지", "실행하지", "띄우지", "하지", "두지", "놓지", "열면", "켜면", "열어도", "켜도",
        "열었", "켰", "열려", "켜져", "닫고", "닫아", "끄고", "꺼", "볼까", "할까", "될까", "인가", "있어", "있나",
        "안열", "안켜"
    ]

    private static let koreanConnectiveVerbs: Set<String> = [
        "열어서", "열고", "열고서",
        "켜서", "켜고", "켜고서",
        "실행해서", "실행하고",
        "띄워서", "띄우고",
        "들어가서", "들어가고"
    ]

    private static let koreanRequestVerbs1: Set<String> = [
        "열어줘", "열어줘요", "열어주세요", "열어줄래", "열어줄래요", "열어주실래요", "열어봐줘",
        "켜줘", "켜줘요", "켜주세요", "켜줄래", "켜줄래요",
        "실행해줘", "실행해줘요", "실행해주세요",
        "띄워줘", "띄워줘요", "띄워주세요",
        "들어가줘", "들어가줘요", "들어가주세요"
    ]

    private static let koreanRequestVerbs2: Set<[String]> = [
        ["열어", "줘"], ["열어", "줘요"], ["열어", "주세요"], ["열어", "줄래"], ["열어", "줄래요"], ["열어", "주실래요"],
        ["열어", "봐줘"], ["열어봐", "줘"],
        ["켜", "줘"], ["켜", "줘요"], ["켜", "주세요"], ["켜", "줄래"], ["켜", "줄래요"],
        ["실행해", "줘"], ["실행해", "줘요"], ["실행해", "주세요"],
        ["띄워", "줘"], ["띄워", "줘요"], ["띄워", "주세요"],
        ["들어가", "줘"], ["들어가", "줘요"], ["들어가", "주세요"]
    ]

    private static let koreanRequestVerbs3: Set<[String]> = [
        ["열어", "봐", "줘"], ["열어", "봐", "주세요"]
    ]

    private static let koreanEnterStems = ["들어가"]

    private static let koreanFillers: Set<String> = [
        "앱", "앱을", "앱좀", "좀", "한번", "번", "한", "먼저", "바로", "지금", "다시", "어서", "빨리", "그냥", "일단"
    ]

    private static let koreanObjectParticles = ["을", "를", "은", "는", "이", "가", "만", "도", "좀"]
    private static let koreanEnterParticles = ["으로", "로", "에"]
    private static let koreanConjunctiveParticles = ["이랑", "랑", "하고", "와", "과", "이나", "나", "거나"]
    private static let koreanDisjunctiveWords: Set<String> = ["또는", "혹은", "아니면"]

    private static let englishLeadIn1: Set<String> = [
        "hey", "hi", "ok", "okay", "um", "uh", "well", "so", "now", "first", "just", "please", "pls", "actually"
    ]

    private static let englishLeadIn2: Set<[String]> = [
        ["can", "you"], ["could", "you"], ["would", "you"], ["will", "you"], ["help", "me"], ["go", "ahead"]
    ]

    private static let englishOpenVerbs1: Set<String> = ["open", "launch", "start"]
    private static let englishOpenVerbs2: Set<[String]> = [
        ["switch", "to"], ["go", "to"], ["bring", "up"], ["pull", "up"], ["open", "up"], ["head", "to"], ["jump", "to"]
    ]

    private static let englishClauseBlockers: Set<String> = [
        "don't", "dont", "didn't", "didnt", "never", "not", "no", "nope", "stop", "avoid", "without",
        "if", "when", "whether", "unless", "before", "after", "did", "have", "has", "had",
        "was", "were", "is", "are", "why", "how", "what", "who", "where", "should", "shall",
        "maybe", "might", "close", "quit", "exit", "hide", "forgot", "forget", "tried", "used", "rather"
    ]

    private static let englishPreVerbBlockers2: Set<[String]> = [
        ["do", "not"], ["do", "you"], ["instead", "of"], ["rather", "than"], ["not", "to"], ["try", "not"]
    ]

    private static let englishDeterminers: Set<String> = ["the", "my"]
    private static let englishPostAppAbortWords: Set<String> = [
        "or", "no", "not", "nope", "wait", "actually", "never", "stop", "cancel"
    ]

    init(installedApps: [InstalledAppEntry]) {
        apps = installedApps.filter(\.isVisible).map { entry in
            let normalized = Self.normalize(entry.name)
            return IndexedApp(entry: entry, normalizedName: normalized, words: normalized.split(whereSeparator: \.isWhitespace).map(String.init))
        }
    }

    func decide(partial raw: String) -> EarlyAppOpenDecision? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if BridgeCallStopDetector.isStopUtterance(trimmed) { return nil }
        if trimmed.contains("?") { return nil }
        if containsSensitiveAction(trimmed) { return nil }

        if let korean = decideKorean(trimmed) {
            return korean
        }
        return decideEnglish(trimmed)
    }

    private static func normalize(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().precomposedStringWithCanonicalMapping
    }

    private func containsSensitiveAction(_ text: String) -> Bool {
        let lowered = Self.normalize(text)
        let tokens = tokenize(lowered)
        for token in tokens {
            if Self.englishSensitiveWords.contains(token) || Self.koreanSensitiveExact.contains(token) {
                return true
            }
            if Self.koreanSensitiveKeywords.contains(where: { token.contains($0) }) {
                return true
            }
        }
        return false
    }

    private func tokenize(_ text: String) -> [String] {
        let cleaned = text.map { character -> Character in
            if character == "'" || character == "\u{2019}" {
                return "'"
            }
            if character.isLetter || character.isNumber || character.isWhitespace {
                return character
            }
            return " "
        }
        return String(cleaned).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private func splitClauses(_ text: String) -> [String] {
        let separators: Set<Character> = [".", "!", "?", ";", "\n", ",", "—", "–"]
        return text.split(whereSeparator: { separators.contains($0) })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func matchUniqueApp(_ candidate: String) -> IndexedApp? {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let matched = apps.filter { InstalledAppResolver.matches(trimmed, name: $0.entry.name) }
        guard matched.count == 1 else { return nil }
        return matched[0]
    }

    private func hasLongerNamePrefix(than words: [String], excluding bundleID: String, nextWord: String?) -> Bool {
        let normalizedQuery = words.map(Self.normalize)
        for app in apps where app.entry.bundleID != bundleID {
            guard app.words.count > normalizedQuery.count else { continue }
            guard Array(app.words.prefix(normalizedQuery.count)) == normalizedQuery else { continue }
            if let nextWord {
                let targetNext = app.words[normalizedQuery.count]
                if targetNext.hasPrefix(Self.normalize(nextWord)) {
                    return true
                }
            } else {
                return true
            }
        }
        return false
    }

    private func decideKorean(_ text: String) -> EarlyAppOpenDecision? {
        guard let lastClause = splitClauses(text).last else { return nil }
        let allTokens = tokenize(Self.normalize(lastClause))
        guard !allTokens.isEmpty else { return nil }

        var startIndex = 0
        for (index, token) in allTokens.enumerated() {
            if Self.koreanCorrectionBoundaries.contains(token) {
                startIndex = index + 1
            }
        }
        guard startIndex < allTokens.count else { return nil }
        let tokens = Array(allTokens[startIndex...])

        for token in tokens {
            if Self.koreanNegationTokens.contains(token) { return nil }
            if Self.koreanNegationStems.contains(where: { token.hasPrefix($0) || token.hasSuffix($0) }) {
                return nil
            }
        }

        guard let verbMatch = findKoreanVerb(in: tokens) else { return nil }
        var endIndex = verbMatch.startIndex
        while endIndex > 0 && Self.koreanFillers.contains(tokens[endIndex - 1]) {
            endIndex -= 1
        }
        guard endIndex > 0 else { return nil }

        let allowEnterParticles = verbMatch.isEnterVerb
        for span in [3, 2, 1] where span <= endIndex {
            let candidateStart = endIndex - span
            let rawSpan = Array(tokens[candidateStart..<endIndex])
            if let resolved = resolveKoreanSpan(rawSpan, allowEnterParticles: allowEnterParticles) {
                if hasKoreanPrecedingDisjunctionOrPair(tokens: tokens, before: candidateStart) {
                    return nil
                }
                return EarlyAppOpenDecision(app: resolved.app.entry, matchedName: resolved.matchedName)
            }
        }
        return nil
    }

    private struct KoreanVerbMatch {
        let startIndex: Int
        let isEnterVerb: Bool
    }

    private func findKoreanVerb(in tokens: [String]) -> KoreanVerbMatch? {
        for index in tokens.indices {
            if Self.koreanConnectiveVerbs.contains(tokens[index]) {
                let isEnter = Self.koreanEnterStems.contains { tokens[index].hasPrefix($0) }
                return KoreanVerbMatch(startIndex: index, isEnterVerb: isEnter)
            }
        }
        let count = tokens.count
        if count >= 3 && Self.koreanRequestVerbs3.contains(Array(tokens[(count - 3)...])) {
            return KoreanVerbMatch(startIndex: count - 3, isEnterVerb: false)
        }
        if count >= 2 && Self.koreanRequestVerbs2.contains(Array(tokens[(count - 2)...])) {
            let isEnter = Self.koreanEnterStems.contains { tokens[count - 2].hasPrefix($0) }
            return KoreanVerbMatch(startIndex: count - 2, isEnterVerb: isEnter)
        }
        if count >= 1 && Self.koreanRequestVerbs1.contains(tokens[count - 1]) {
            let isEnter = Self.koreanEnterStems.contains { tokens[count - 1].hasPrefix($0) }
            return KoreanVerbMatch(startIndex: count - 1, isEnterVerb: isEnter)
        }
        return nil
    }

    private func resolveKoreanSpan(_ span: [String], allowEnterParticles: Bool) -> (app: IndexedApp, matchedName: String)? {
        let joined = span.joined(separator: " ")
        if let exact = matchUniqueApp(joined) {
            return (exact, joined)
        }
        guard let last = span.last else { return nil }
        let particles = allowEnterParticles
            ? (Self.koreanEnterParticles + Self.koreanObjectParticles)
            : Self.koreanObjectParticles
        for particle in particles {
            guard last.hasSuffix(particle), last.count > particle.count else { continue }
            let stem = String(last.dropLast(particle.count))
            var adjusted = span
            adjusted[adjusted.count - 1] = stem
            let candidate = adjusted.joined(separator: " ")
            if let matched = matchUniqueApp(candidate) {
                return (matched, candidate)
            }
        }
        return nil
    }

    private func hasKoreanPrecedingDisjunctionOrPair(tokens: [String], before index: Int) -> Bool {
        guard index > 0 else { return false }
        let previous = tokens[index - 1]
        if Self.koreanDisjunctiveWords.contains(previous) {
            return true
        }
        for suffix in Self.koreanConjunctiveParticles {
            guard previous.hasSuffix(suffix), previous.count > suffix.count else { continue }
            let stem = String(previous.dropLast(suffix.count))
            if matchUniqueApp(stem) != nil {
                return true
            }
        }
        return false
    }

    private func decideEnglish(_ text: String) -> EarlyAppOpenDecision? {
        guard let lastClause = splitClauses(text).last else { return nil }
        let tokens = tokenize(Self.normalize(lastClause))
        guard !tokens.isEmpty else { return nil }

        var index = 0
        if tokens.count >= 4 && tokens[0] == "not" {
            for appSpan in [2, 1] where 1 + appSpan < tokens.count {
                let rejected = tokens[1..<(1 + appSpan)].joined(separator: " ")
                if matchUniqueApp(rejected) != nil && englishOpenVerbLength(tokens: tokens, at: 1 + appSpan) != nil {
                    index = 1 + appSpan
                    break
                }
            }
        }
        while index < tokens.count {
            if index + 1 < tokens.count && Self.englishPreVerbBlockers2.contains([tokens[index], tokens[index + 1]]) {
                return nil
            }
            if Self.englishClauseBlockers.contains(tokens[index]) {
                return nil
            }
            if let verbLength = englishOpenVerbLength(tokens: tokens, at: index) {
                return matchEnglishAppAfterVerb(tokens: tokens, appStart: index + verbLength)
            }
            if index + 1 < tokens.count && Self.englishLeadIn2.contains([tokens[index], tokens[index + 1]]) {
                index += 2
                continue
            }
            if Self.englishLeadIn1.contains(tokens[index]) {
                index += 1
                continue
            }
            return nil
        }
        return nil
    }

    private func englishOpenVerbLength(tokens: [String], at index: Int) -> Int? {
        if index + 1 < tokens.count && Self.englishOpenVerbs2.contains([tokens[index], tokens[index + 1]]) {
            return 2
        }
        if Self.englishOpenVerbs1.contains(tokens[index]) {
            return 1
        }
        return nil
    }

    private func matchEnglishAppAfterVerb(tokens: [String], appStart: Int) -> EarlyAppOpenDecision? {
        var start = appStart
        if start < tokens.count && Self.englishDeterminers.contains(tokens[start]) {
            start += 1
        }
        guard start < tokens.count else { return nil }
        let remaining = Array(tokens[start...])

        for span in [3, 2, 1] where span <= remaining.count {
            let candidateTokens = Array(remaining.prefix(span))
            let candidate = candidateTokens.joined(separator: " ")
            guard let matched = matchUniqueApp(candidate) else { continue }

            let trailing = Array(remaining.dropFirst(span))
            let nextWord = trailing.first
            if hasLongerNamePrefix(than: candidateTokens, excluding: matched.entry.bundleID, nextWord: nextWord) {
                return nil
            }
            if let nextWord, Self.englishPostAppAbortWords.contains(nextWord) {
                return nil
            }
            if trailing.count >= 2 && trailing[0] == "instead" && trailing[1] == "of" {
                return nil
            }
            if trailing.count >= 2 && trailing[0] == "and" {
                let afterAnd = Array(trailing.dropFirst())
                for otherSpan in [2, 1] where otherSpan <= afterAnd.count {
                    if matchUniqueApp(afterAnd.prefix(otherSpan).joined(separator: " ")) != nil {
                        return nil
                    }
                }
            }
            return EarlyAppOpenDecision(app: matched.entry, matchedName: candidate)
        }
        return nil
    }
}

struct EarlyAppOpenSession: Sendable {
    private let rule: EarlyAppOpenRule
    private(set) var decided: EarlyAppOpenDecision?
    private(set) var decidedAtMS: Int?

    init(rule: EarlyAppOpenRule) {
        self.rule = rule
    }

    mutating func observe(_ event: DictationEvent, atMS timeMS: Int) -> EarlyAppOpenDecision? {
        switch event {
        case .partial(let text):
            guard decided == nil else { return nil }
            guard let match = rule.decide(partial: text) else { return nil }
            decided = match
            decidedAtMS = timeMS
            return match
        case .final, .failure:
            return nil
        }
    }

    mutating func reset() {
        decided = nil
        decidedAtMS = nil
    }
}
