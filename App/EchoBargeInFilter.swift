import Foundation

struct EchoBargeInFilter: Sendable {
    enum Decision: Sendable, Equatable {
        case echo, bargeIn, noise, speech
    }

    private let playbackTokens: Set<String>?
    private let playbackPairs: [String: Int]
    private let playbackSkipPairs: Set<String>
    private let playbackStops: Set<String>
    private static let hangul: ClosedRange<Character> = "가"..."힣"
    private static let stops: Set<String> = [
        "잠깐", "잠깐만", "잠깐만요", "멈춰", "멈춰요", "그만", "그만해", "그만해요",
        "stop", "wait", "cancel"
    ]

    init(playback: String?) {
        let parsed = playback.map(Self.tokenize)
        playbackTokens = parsed.map { Set($0.tokens) }
        playbackStops = parsed?.stops ?? []
        var pairs: [String: Int] = [:]
        let tokens = parsed?.tokens ?? []
        for (left, right) in zip(tokens, tokens.dropFirst()) {
            pairs[left + " " + right, default: 0] += 1
        }
        var skips = Set<String>()
        if tokens.count >= 3 {
            for index in 0..<(tokens.count - 2) {
                skips.insert(tokens[index] + " " + tokens[index + 2])
            }
        }
        playbackPairs = pairs
        playbackSkipPairs = skips
    }

    func classify(_ transcript: String) -> Decision {
        let (heard, stops) = Self.tokenize(transcript)
        guard let first = heard.first, heard.count > 1 || first.count > 1 else { return .noise }
        guard let playbackTokens else { return .speech }
        if !stops.isSubset(of: playbackStops) { return .bargeIn }
        if heard.count == 1 { return playbackTokens.contains(first) ? .echo : .bargeIn }

        var remaining = playbackPairs
        var matched = 0
        var unmatchedTail = 0
        for (left, right) in zip(heard, heard.dropFirst()) {
            if !playbackTokens.contains(left) && !playbackTokens.contains(right) { return .bargeIn }
            let pair = left + " " + right
            if let count = remaining[pair], count > 0 {
                remaining[pair] = count - 1
                matched += 1
                unmatchedTail = 0
            } else {
                unmatchedTail += 1
            }
        }
        if unmatchedTail >= 2 {
            let singlePenultimateSubstitution = unmatchedTail == 2
                && heard.count >= 3
                && playbackSkipPairs.contains(heard[heard.count - 3] + " " + heard[heard.count - 1])
            if !singlePenultimateSubstitution { return .bargeIn }
        }
        let overlap = Double(matched) / Double(heard.count - 1)
        return overlap >= 0.7 ? .echo : .bargeIn
    }

    private static func tokenize(_ text: String) -> (tokens: [String], stops: Set<String>) {
        let normalized = text.precomposedStringWithCompatibilityMapping.lowercased()
        let words = normalized.split { $0.isWhitespace || $0.isPunctuation }
        let stopWords = Set(words.lazy.map(String.init).filter(stops.contains))
        var tokens: [String] = []
        var word = ""
        for character in normalized {
            let syllable = hangul.contains(character)
            if !syllable && (character.isLetter || character.isNumber) {
                word.append(character)
                continue
            }
            if !word.isEmpty {
                tokens.append(word)
                word = ""
            }
            if syllable { tokens.append(String(character)) }
        }
        if !word.isEmpty { tokens.append(word) }
        return (tokens, stopWords)
    }
}
