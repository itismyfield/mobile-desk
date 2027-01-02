import Foundation

struct EarlyAppOpenDecision: Sendable, Equatable {
    let app: InstalledAppEntry
    let matchedName: String
    let prefixWordCount: Int

    init(app: InstalledAppEntry, matchedName: String, prefixWordCount: Int = 0) {
        self.app = app
        self.matchedName = matchedName
        self.prefixWordCount = prefixWordCount
    }
}

enum EarlyAppOpenEvaluation: Sendable, Equatable {
    case open(EarlyAppOpenDecision)
    case wait(EarlyAppOpenDecision)
    case stop
    case ignore

    var decision: EarlyAppOpenDecision? {
        switch self {
        case .open(let decision), .wait(let decision): decision
        case .stop, .ignore: nil
        }
    }
}

struct EarlyAppOpenRule: Sendable {
    private struct IndexedApp: Sendable {
        let entry: InstalledAppEntry
        let normalizedName: String
        let words: [String]
    }

    private let apps: [IndexedApp]

    private static let wordDelimiters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: ".!?,~…\"'()[]"))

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
        "안열", "안켜", "않"
    ]

    private static let koreanImmediateConnectiveVerbs: Set<String> = [
        "열어서", "열고서",
        "켜서", "켜고서",
        "실행해서",
        "띄워서",
        "들어가서"
    ]

    private static let koreanGoConnectiveVerbs: Set<String> = [
        "열고",
        "켜고",
        "실행하고",
        "띄우고",
        "들어가고"
    ]

    private static let koreanGoAuxiliaryPrefixes = [
        "싶", "있", "계시", "계신", "계셔", "계셨", "말", "나니", "났"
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
    private static let englishAllowedPostAppWords: Set<String> = [
        "and", "then", "to", "for", "so", "please", "now", "instead"
    ]
    private static let englishCommaContinuationStarts: Set<String> = [
        "and", "then", "please", "now"
    ]

    init(installedApps: [InstalledAppEntry]) {
        apps = installedApps.filter(\.isVisible).map { entry in
            let normalized = Self.normalize(entry.name)
            return IndexedApp(entry: entry, normalizedName: normalized, words: normalized.split(whereSeparator: \.isWhitespace).map(String.init))
        }
    }

    static func wordCount(_ text: String) -> Int {
        text.components(separatedBy: wordDelimiters).filter { !$0.isEmpty }.count
    }

    static func textAfterPrefixWords(_ text: String, count: Int) -> String {
        guard count > 0 else { return text }
        let words = text.components(separatedBy: wordDelimiters).filter { !$0.isEmpty }
        guard words.count > count else { return "" }
        return words.dropFirst(count).joined(separator: " ")
    }

    func evaluate(partial raw: String) -> EarlyAppOpenEvaluation {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .ignore }
        if BridgeCallStopDetector.isStopUtterance(trimmed) { return .stop }
        if trimmed.contains("?") { return .ignore }

        let korean = evaluateKorean(trimmed)
        if korean == .stop { return .stop }
        let english = evaluateEnglish(trimmed)
        if english == .stop { return .stop }
        if containsSensitiveAction(trimmed) { return .ignore }
        if korean != .ignore { return korean }
        return english
    }

    func isStopAfterAppOpen(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("?") else { return false }
        return evaluateKorean(trimmed) == .stop || evaluateEnglish(trimmed) == .stop
    }

    func decide(partial raw: String) -> EarlyAppOpenDecision? {
        if case .open(let decision) = evaluate(partial: raw) {
            return decision
        }
        return nil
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

    private func hasLongerNamePrefix(than words: [String], excluding bundleID: String, nextWord: String) -> Bool {
        let normalizedQuery = words.map(Self.normalize)
        let normalizedNext = Self.normalize(nextWord)
        for app in apps where app.entry.bundleID != bundleID {
            guard app.words.count > normalizedQuery.count else { continue }
            guard Array(app.words.prefix(normalizedQuery.count)) == normalizedQuery else { continue }
            if app.words[normalizedQuery.count].hasPrefix(normalizedNext) {
                return true
            }
        }
        return false
    }

    private enum KoreanVerbKind {
        case immediateConnective
        case goConnective
        case request
    }

    private struct KoreanVerbMatch {
        let startIndex: Int
        let endIndex: Int
        let isEnterVerb: Bool
        let kind: KoreanVerbKind
    }

    private func evaluateKorean(_ text: String) -> EarlyAppOpenEvaluation {
        let clauses = splitClauses(text)
        guard let lastClause = clauses.last else { return .ignore }
        let wordsBeforeLastClause = clauses.dropLast().reduce(0) { $0 + Self.wordCount($1) }
        if clauses.count >= 2 && BridgeCallStopDetector.isStopUtterance(lastClause) {
            for earlier in clauses.dropLast().reversed() {
                if evaluateKoreanClause(earlier, wordsBeforeClause: 0).decision != nil {
                    return .stop
                }
            }
        }
        return evaluateKoreanClause(lastClause, wordsBeforeClause: wordsBeforeLastClause)
    }

    private func evaluateKoreanClause(_ clause: String, wordsBeforeClause: Int) -> EarlyAppOpenEvaluation {
        let allTokens = tokenize(Self.normalize(clause))
        guard !allTokens.isEmpty else { return .ignore }

        var startIndex = 0
        for (index, token) in allTokens.enumerated() {
            if Self.koreanCorrectionBoundaries.contains(token) {
                startIndex = index + 1
            }
        }
        if startIndex > 1 {
            let tailWithBoundary = allTokens[(startIndex - 1)...].joined(separator: " ")
            if BridgeCallStopDetector.isStopUtterance(tailWithBoundary) {
                let beforeBoundary = Array(allTokens[..<(startIndex - 1)])
                if evaluateKoreanTokens(beforeBoundary, wordsBeforeTokens: wordsBeforeClause).decision != nil {
                    return .stop
                }
            }
        }
        guard startIndex < allTokens.count else { return .ignore }
        return evaluateKoreanTokens(Array(allTokens[startIndex...]), wordsBeforeTokens: wordsBeforeClause + startIndex)
    }

    private func evaluateKoreanTokens(_ tokens: [String], wordsBeforeTokens: Int) -> EarlyAppOpenEvaluation {
        guard let verbMatch = findKoreanVerb(in: tokens) else { return .ignore }

        for token in tokens[..<verbMatch.endIndex] {
            if Self.koreanNegationTokens.contains(token) { return .ignore }
            if Self.koreanNegationStems.contains(where: { token.hasPrefix($0) || token.hasSuffix($0) }) {
                return .ignore
            }
        }

        var endIndex = verbMatch.startIndex
        while endIndex > 0 && Self.koreanFillers.contains(tokens[endIndex - 1]) {
            endIndex -= 1
        }
        guard endIndex > 0 else { return .ignore }

        let allowEnterParticles = verbMatch.isEnterVerb
        for span in [3, 2, 1] where span <= endIndex {
            let candidateStart = endIndex - span
            let rawSpan = Array(tokens[candidateStart..<endIndex])
            if let resolved = resolveKoreanSpan(rawSpan, allowEnterParticles: allowEnterParticles) {
                if hasKoreanPrecedingDisjunctionOrPair(tokens: tokens, before: candidateStart) {
                    return .ignore
                }
                if verbMatch.endIndex < tokens.count {
                    let trailing = tokens[verbMatch.endIndex...].joined(separator: " ")
                    if BridgeCallStopDetector.isStopUtterance(trailing) {
                        return .stop
                    }
                    for token in tokens[verbMatch.endIndex...] {
                        if Self.koreanNegationTokens.contains(token) { return .ignore }
                        if Self.koreanNegationStems.contains(where: { token.hasPrefix($0) || token.hasSuffix($0) }) {
                            return .ignore
                        }
                    }
                }
                let decision = EarlyAppOpenDecision(
                    app: resolved.app.entry,
                    matchedName: resolved.matchedName,
                    prefixWordCount: wordsBeforeTokens + verbMatch.endIndex
                )
                switch verbMatch.kind {
                case .immediateConnective:
                    return .open(decision)
                case .request:
                    guard verbMatch.endIndex == tokens.count else { return .ignore }
                    return .wait(decision)
                case .goConnective:
                    guard verbMatch.endIndex < tokens.count else {
                        return .wait(decision)
                    }
                    let nextWord = tokens[verbMatch.endIndex]
                    if Self.koreanGoAuxiliaryPrefixes.contains(where: { nextWord.hasPrefix($0) }) {
                        return .ignore
                    }
                    return .open(decision)
                }
            }
        }
        return .ignore
    }

    private func findKoreanVerb(in tokens: [String]) -> KoreanVerbMatch? {
        for index in tokens.indices {
            if Self.koreanImmediateConnectiveVerbs.contains(tokens[index]) {
                let isEnter = Self.koreanEnterStems.contains { tokens[index].hasPrefix($0) }
                return KoreanVerbMatch(startIndex: index, endIndex: index + 1, isEnterVerb: isEnter, kind: .immediateConnective)
            }
            if Self.koreanGoConnectiveVerbs.contains(tokens[index]) {
                let isEnter = Self.koreanEnterStems.contains { tokens[index].hasPrefix($0) }
                return KoreanVerbMatch(startIndex: index, endIndex: index + 1, isEnterVerb: isEnter, kind: .goConnective)
            }
            if index + 3 <= tokens.count && Self.koreanRequestVerbs3.contains(Array(tokens[index..<(index + 3)])) {
                return KoreanVerbMatch(startIndex: index, endIndex: index + 3, isEnterVerb: false, kind: .request)
            }
            if index + 2 <= tokens.count && Self.koreanRequestVerbs2.contains(Array(tokens[index..<(index + 2)])) {
                let isEnter = Self.koreanEnterStems.contains { tokens[index].hasPrefix($0) }
                return KoreanVerbMatch(startIndex: index, endIndex: index + 2, isEnterVerb: isEnter, kind: .request)
            }
            if Self.koreanRequestVerbs1.contains(tokens[index]) {
                let isEnter = Self.koreanEnterStems.contains { tokens[index].hasPrefix($0) }
                return KoreanVerbMatch(startIndex: index, endIndex: index + 1, isEnterVerb: isEnter, kind: .request)
            }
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

    private func evaluateEnglish(_ text: String) -> EarlyAppOpenEvaluation {
        let clauses = splitClauses(text)
        guard let lastClause = clauses.last else { return .ignore }
        let wordsBeforeLastClause = clauses.dropLast().reduce(0) { $0 + Self.wordCount($1) }
        if clauses.count >= 2 && BridgeCallStopDetector.isStopUtterance(lastClause) {
            for earlier in clauses.dropLast().reversed() {
                if evaluateEnglishClause(earlier, endedWithComma: false, wordsBeforeClause: 0).decision != nil {
                    return .stop
                }
            }
        }
        let endedWithComma = text.hasSuffix(",")
        let direct = evaluateEnglishClause(lastClause, endedWithComma: endedWithComma, wordsBeforeClause: wordsBeforeLastClause)
        if direct != .ignore {
            return direct
        }
        if clauses.count >= 2 && isAllowedEnglishCommaContinuation(lastClause) {
            let prevWords = clauses.dropLast(2).reduce(0) { $0 + Self.wordCount($1) }
            return evaluateEnglishClause(clauses[clauses.count - 2], endedWithComma: true, wordsBeforeClause: prevWords)
        }
        return .ignore
    }

    private func isAllowedEnglishCommaContinuation(_ clause: String) -> Bool {
        let tokens = tokenize(Self.normalize(clause))
        guard let first = tokens.first, Self.englishCommaContinuationStarts.contains(first) else {
            return false
        }
        for index in tokens.indices {
            if Self.englishClauseBlockers.contains(tokens[index]) { return false }
            if index + 1 < tokens.count && Self.englishPreVerbBlockers2.contains([tokens[index], tokens[index + 1]]) {
                return false
            }
        }
        if first == "and" && tokens.count >= 2 {
            let afterAnd = Array(tokens.dropFirst())
            for otherSpan in [2, 1] where otherSpan <= afterAnd.count {
                if matchUniqueApp(afterAnd.prefix(otherSpan).joined(separator: " ")) != nil {
                    return false
                }
            }
        }
        return true
    }

    private func evaluateEnglishClause(_ clause: String, endedWithComma: Bool, wordsBeforeClause: Int) -> EarlyAppOpenEvaluation {
        let tokens = tokenize(Self.normalize(clause))
        guard !tokens.isEmpty else { return .ignore }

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
                return .ignore
            }
            if Self.englishClauseBlockers.contains(tokens[index]) {
                return .ignore
            }
            if let verbLength = englishOpenVerbLength(tokens: tokens, at: index) {
                return matchEnglishAppAfterVerb(
                    tokens: tokens,
                    appStart: index + verbLength,
                    endedWithComma: endedWithComma,
                    wordsBeforeClause: wordsBeforeClause
                )
            }
            if index + 1 < tokens.count && Self.englishLeadIn2.contains([tokens[index], tokens[index + 1]]) {
                index += 2
                continue
            }
            if Self.englishLeadIn1.contains(tokens[index]) {
                index += 1
                continue
            }
            return .ignore
        }
        return .ignore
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

    private func matchEnglishAppAfterVerb(
        tokens: [String],
        appStart: Int,
        endedWithComma: Bool,
        wordsBeforeClause: Int
    ) -> EarlyAppOpenEvaluation {
        var start = appStart
        if start < tokens.count && Self.englishDeterminers.contains(tokens[start]) {
            start += 1
        }
        guard start < tokens.count else { return .ignore }
        let remaining = Array(tokens[start...])

        for span in [3, 2, 1] where span <= remaining.count {
            let candidateTokens = Array(remaining.prefix(span))
            let candidate = candidateTokens.joined(separator: " ")
            guard let matched = matchUniqueApp(candidate) else { continue }

            var appEnd = start + span
            var trailing = Array(remaining.dropFirst(span))
            if trailing.first == "app" {
                trailing.removeFirst()
                appEnd += 1
            }
            if !trailing.isEmpty {
                let trailingText = trailing.joined(separator: " ")
                if BridgeCallStopDetector.isStopUtterance(trailingText) {
                    return .stop
                }
                if (trailing[0] == "and" || trailing[0] == "then") && trailing.count >= 2 {
                    let afterConnector = trailing.dropFirst().joined(separator: " ")
                    if BridgeCallStopDetector.isStopUtterance(afterConnector) {
                        return .stop
                    }
                }
            }
            let baseDecision = EarlyAppOpenDecision(
                app: matched.entry,
                matchedName: candidate,
                prefixWordCount: wordsBeforeClause + appEnd
            )
            guard let nextWord = trailing.first else {
                return endedWithComma ? .open(baseDecision) : .wait(baseDecision)
            }
            if hasLongerNamePrefix(than: candidateTokens, excluding: matched.entry.bundleID, nextWord: nextWord) {
                return .ignore
            }
            guard Self.englishAllowedPostAppWords.contains(nextWord) else {
                return .ignore
            }
            if nextWord == "and" {
                let afterAnd = Array(trailing.dropFirst())
                for otherSpan in [2, 1] where otherSpan <= afterAnd.count {
                    if matchUniqueApp(afterAnd.prefix(otherSpan).joined(separator: " ")) != nil {
                        return .ignore
                    }
                }
            }
            let prefixWords = (nextWord == "and" || nextWord == "then") ? (wordsBeforeClause + appEnd + 1) : (wordsBeforeClause + appEnd)
            let openDecision = EarlyAppOpenDecision(
                app: matched.entry,
                matchedName: candidate,
                prefixWordCount: prefixWords
            )
            return .open(openDecision)
        }
        return .ignore
    }
}

struct EarlyAppOpenSession: Sendable {
    static let defaultSettleDelayMS = 700

    struct Pending: Sendable, Equatable {
        let decision: EarlyAppOpenDecision
        let heard: String
        let readyAtMS: Int
    }

    private let rule: EarlyAppOpenRule
    let settleDelayMS: Int
    private(set) var decided: EarlyAppOpenDecision?
    private(set) var decidedAtMS: Int?
    private(set) var decidedHeard: String?
    private(set) var pending: Pending?
    private(set) var lastPartialText: String?

    init(rule: EarlyAppOpenRule, settleDelayMS: Int = Self.defaultSettleDelayMS) {
        self.rule = rule
        self.settleDelayMS = settleDelayMS
    }

    mutating func observe(_ event: DictationEvent, atMS timeMS: Int) -> EarlyAppOpenDecision? {
        switch event {
        case .partial(let text):
            guard decided == nil else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == lastPartialText {
                return nil
            }
            lastPartialText = trimmed
            switch rule.evaluate(partial: trimmed) {
            case .open(let match):
                pending = nil
                decided = match
                decidedAtMS = timeMS
                decidedHeard = trimmed
                return match
            case .wait(let match):
                pending = Pending(decision: match, heard: trimmed, readyAtMS: timeMS + settleDelayMS)
                return nil
            case .stop, .ignore:
                pending = nil
                return nil
            }
        case .final, .failure:
            pending = nil
            return nil
        }
    }

    mutating func settle(atMS timeMS: Int) -> EarlyAppOpenDecision? {
        guard decided == nil, let current = pending, timeMS >= current.readyAtMS else { return nil }
        pending = nil
        decided = current.decision
        decidedAtMS = timeMS
        decidedHeard = current.heard
        return current.decision
    }

    mutating func reset() {
        decided = nil
        decidedAtMS = nil
        decidedHeard = nil
        pending = nil
        lastPartialText = nil
    }
}

#if MOBILE_DESK_DEVICE_CHECK
struct EarlyAppOpenReplayRequest: Sendable, Equatable {
    let text: String
    let earlyOpenEnabled: Bool

    static func parse(_ raw: String) -> Self? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for (prefix, enabled) in [("말하듯 기준:", false), ("말하듯:", true)] {
            if trimmed.hasPrefix(prefix) {
                let body = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty else { return nil }
                return Self(text: body, earlyOpenEnabled: enabled)
            }
        }
        return nil
    }
}

struct EarlyAppOpenProbe: Sendable {
    var enabled: Bool
    var startedAt: ContinuousClock.Instant
    var speechEndAt: ContinuousClock.Instant?
    var speechDurationMs: Int?
    var openFinishedAt: ContinuousClock.Instant?
    var nextActionAt: ContinuousClock.Instant?
    var opens: Int = 0

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }

    mutating func recordSpeechEnd(at instant: ContinuousClock.Instant, durationMs: Int) {
        speechEndAt = instant
        speechDurationMs = durationMs
    }

    mutating func recordEarlyOpenStarted() {
        opens += 1
    }

    mutating func recordOpenFinished(at instant: ContinuousClock.Instant) {
        if openFinishedAt == nil {
            openFinishedAt = instant
        }
    }

    mutating func recordNextActionStarted(at instant: ContinuousClock.Instant) {
        if openFinishedAt != nil && nextActionAt == nil {
            nextActionAt = instant
        }
    }

    var line: String {
        let mode = enabled ? "on" : "off"
        let speech = speechDurationMs.map { "\($0)ms" } ?? "-"
        let open: String
        if let speechEndAt, let openFinishedAt {
            open = "\(Self.milliseconds(speechEndAt.duration(to: openFinishedAt)))ms"
        } else {
            open = "-"
        }
        let next: String
        if let speechEndAt, let nextActionAt {
            next = "\(Self.milliseconds(speechEndAt.duration(to: nextActionAt)))ms"
        } else {
            next = "-"
        }
        return "E \(mode) speech=\(speech) open=\(open) next=\(next) opens=\(opens)"
    }
}

final class DeviceCheckDictationReplayBackend: DictationBackend, @unchecked Sendable {
    let kind: DictationBackendKind = .custom
    let text: String
    let leadIn: Duration
    let wordInterval: Duration
    let onSpeechEnd: @MainActor (ContinuousClock.Instant, Int) -> Void

    init(
        text: String,
        leadIn: Duration = .seconds(1),
        wordInterval: Duration = .milliseconds(300),
        onSpeechEnd: @escaping @MainActor (ContinuousClock.Instant, Int) -> Void = { _, _ in }
    ) {
        self.text = text
        self.leadIn = leadIn
        self.wordInterval = wordInterval
        self.onSpeechEnd = onSpeechEnd
    }

    @MainActor
    func start(
        configuration: DictationBackendConfiguration,
        onEvent: @escaping @MainActor (DictationEvent) -> Void,
        onAutoFinish: @escaping @MainActor () -> Void
    ) -> any DictationBackendSession {
        Session(
            text: text,
            language: configuration.language,
            autoFinish: configuration.autoFinish,
            leadIn: leadIn,
            wordInterval: wordInterval,
            onSpeechEnd: onSpeechEnd,
            onEvent: onEvent,
            onAutoFinish: onAutoFinish
        )
    }

    private final class Session: DictationBackendSession, @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        private var currentText = ""
        private var ended = false
        private let onEvent: @MainActor (DictationEvent) -> Void

        @MainActor
        init(
            text: String,
            language: String,
            autoFinish: Bool,
            leadIn: Duration,
            wordInterval: Duration,
            onSpeechEnd: @escaping @MainActor (ContinuousClock.Instant, Int) -> Void,
            onEvent: @escaping @MainActor (DictationEvent) -> Void,
            onAutoFinish: @escaping @MainActor () -> Void
        ) {
            self.onEvent = onEvent
            let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
            task = Task { @MainActor [weak self] in
                guard let self else { return }
                var endpoint = DictationEndpoint(language: language)
                let start = ContinuousClock.now
                let step = Duration.milliseconds(20)

                func secondsSinceStart() -> TimeInterval {
                    let elapsed = start.duration(to: .now)
                    return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                }

                func sleepTick(until deadline: ContinuousClock.Instant, voiced: Bool) async -> Bool {
                    while ContinuousClock.now < deadline {
                        if Task.isCancelled || self.isEnded { return false }
                        endpoint.observe(levelDB: voiced ? -17 : -62, at: secondsSinceStart())
                        let remaining = ContinuousClock.now.duration(to: deadline)
                        let nap = remaining < step ? remaining : step
                        do {
                            try await Task.sleep(for: nap)
                        } catch {
                            return false
                        }
                    }
                    return !Task.isCancelled && !self.isEnded
                }

                var cursor = start + leadIn
                guard await sleepTick(until: cursor, voiced: false) else { return }

                var spoken: [String] = []
                for word in words {
                    cursor += wordInterval
                    guard await sleepTick(until: cursor, voiced: true) else { return }
                    spoken.append(word)
                    let partial = spoken.joined(separator: " ")
                    self.lock.withLock { self.currentText = partial }
                    let nowSeconds = secondsSinceStart()
                    endpoint.observe(levelDB: -17, at: nowSeconds)
                    endpoint.transcript(partial, at: nowSeconds)
                    onEvent(.partial(partial))
                }

                let speechEnd = ContinuousClock.now
                let elapsed = start.duration(to: speechEnd)
                let durationMs = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
                onSpeechEnd(speechEnd, durationMs)

                guard autoFinish else { return }
                while !Task.isCancelled && !self.isEnded {
                    let nowSeconds = secondsSinceStart()
                    endpoint.observe(levelDB: -62, at: nowSeconds)
                    if endpoint.takePause(at: nowSeconds) {
                        onAutoFinish()
                        return
                    }
                    do {
                        try await Task.sleep(for: step)
                    } catch {
                        return
                    }
                }
            }
        }

        private var isEnded: Bool { lock.withLock { ended } }

        func finish() {
            let (running, transcript) = lock.withLock { () -> (Task<Void, Never>?, String)? in
                guard !ended else { return nil }
                ended = true
                let t = task
                task = nil
                return (t, currentText)
            } ?? (nil, "")
            guard running != nil || !transcript.isEmpty else { return }
            running?.cancel()
            let deliver = onEvent
            Task { @MainActor in
                deliver(.final(transcript))
            }
        }

        func cancel() {
            let running = lock.withLock { () -> Task<Void, Never>? in
                ended = true
                let t = task
                task = nil
                return t
            }
            running?.cancel()
        }
    }
}
#endif
