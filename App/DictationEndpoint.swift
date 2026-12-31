import Foundation

struct DictationEndpoint: Sendable {
    private static let minimumFloorDB = -60.0
    private static let initialFloorLimitDB = -38.0
    private static let speechMarginDB = 7.0
    private static let floorResponse = 0.5
    private static let maximumBuffer = 0.065
    private static let minimumSpeech = 0.08
    private static let stableText = 0.5
    private static let shortPause = 1.0
    private static let longPause = 1.8
    private static let extraPausePerSecond = 0.15
    private static let unfinishedPause = 2.8

    private let language: String
    private var floorDB: Double?
    private var lastBuffer: TimeInterval?
    private var voicedTime: TimeInterval = 0
    private var quietSince: TimeInterval?
    private var partial = Partial(text: "", changedAt: 0, unfinished: false)
    private var pauseSignaled = false

    struct Partial: Sendable {
        fileprivate let text: String
        fileprivate let changedAt: TimeInterval
        fileprivate let unfinished: Bool
    }

    init(language: String) {
        self.language = language.prefix { $0 != "-" && $0 != "_" }.lowercased()
    }

    mutating func observe(levelDB: Double, at time: TimeInterval) {
        guard levelDB.isFinite else { return }
        let elapsed = min(Self.maximumBuffer, time - (lastBuffer ?? time))
        lastBuffer = time
        let level = max(Self.minimumFloorDB, levelDB)
        let floor = floorDB ?? min(level, Self.initialFloorLimitDB)
        if level >= floor + Self.speechMarginDB {
            if quietSince == nil { voicedTime += elapsed }
            quietSince = nil
            pauseSignaled = false
            floorDB = floor
        } else {
            floorDB = floor + (level - floor) * elapsed / Self.floorResponse
            if quietSince == nil { quietSince = time }
        }
    }

    mutating func transcript(_ text: String, at time: TimeInterval) {
        if let update = prepareTranscript(text, at: time) { apply(update) }
    }

    func prepareTranscript(_ text: String, at time: TimeInterval) -> Partial? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != partial.text else { return nil }
        return Partial(text: trimmed, changedAt: time, unfinished: isUnfinished(trimmed))
    }

    mutating func apply(_ update: Partial) {
        partial = update
        pauseSignaled = false
    }

    func shouldFinish(at time: TimeInterval) -> Bool {
        guard voicedTime >= Self.minimumSpeech, let quietSince,
              !partial.text.isEmpty, time - partial.changedAt >= Self.stableText else { return false }
        let pause = min(Self.longPause, Self.shortPause + voicedTime * Self.extraPausePerSecond)
        return time - quietSince >= (partial.unfinished ? Self.unfinishedPause : pause)
    }

    mutating func takePause(at time: TimeInterval) -> Bool {
        guard !pauseSignaled, shouldFinish(at: time) else { return false }
        pauseSignaled = true
        return true
    }

    private func isUnfinished(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        if "…,，、".contains(last) || text.hasSuffix("...") { return true }
        guard last.isLetter else { return false }
        let word = text.split { $0.isWhitespace || $0.isPunctuation }.last?.lowercased() ?? ""
        switch language {
        case "ko": return ["음", "어", "그리고", "아니", "그러니까", "근데"].contains(word)
        case "en": return ["and", "to", "or", "but", "because", "um", "uh"].contains(word)
        default: return false
        }
    }
}
