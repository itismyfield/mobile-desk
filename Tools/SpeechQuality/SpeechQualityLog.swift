import Foundation

struct SpeechSentence: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable { case number, date, english, mixed }

    let id: String
    let kinds: [Kind]
    let text: String
    let reading: String

    static func load(_ url: URL) throws -> [SpeechSentence] {
        try JSONDecoder().decode([SpeechSentence].self, from: Data(contentsOf: url))
    }
}

struct SpokenVoice: Codable, Equatable, Sendable {
    let name: String
    let language: String
    let quality: String

    var title: String { "\(name) (\(language), \(quality))" }
}

struct SpeechResult: Codable, Equatable, Sendable {
    enum Verdict: String, Codable, Sendable { case correct, wrong }

    let voice: SpokenVoice
    var startMilliseconds: Int?
    var firstAfterLaunch = false
    var verdict: Verdict?
    var errors = ""
}

struct SpeechRun: Codable, Equatable, Sendable {
    let voiceID: String
    let voiceTitle: String
    let device: String
    let system: String
    var results: [String: SpeechResult] = [:]

    mutating func heard(_ id: String, voice: SpokenVoice, start: Duration?, firstAfterLaunch: Bool) {
        var result = results[id] ?? SpeechResult(voice: voice)
        if result.voice != voice { result = SpeechResult(voice: voice) }
        if result.startMilliseconds == nil, let start {
            result.startMilliseconds = Int((start / .milliseconds(1)).rounded())
            result.firstAfterLaunch = firstAfterLaunch
        }
        results[id] = result
    }

    func summary(_ sentences: [SpeechSentence]) -> String {
        let rows = sentences.compactMap { results[$0.id] }
        let starts = rows.filter { !$0.firstAfterLaunch }.compactMap(\.startMilliseconds).sorted()
        var parts = [
            "Timed \(rows.count { $0.startMilliseconds != nil })/\(sentences.count)",
            "Checked \(rows.count { $0.verdict != nil })/\(sentences.count)",
            "Wrong \(rows.count { $0.verdict == .wrong })",
        ]
        if !starts.isEmpty {
            let middle = (starts[(starts.count - 1) / 2] + starts[starts.count / 2]) / 2
            parts.append("Audio start median \(middle) ms, maximum \(starts[starts.count - 1]) ms")
        }
        if let first = rows.first(where: \.firstAfterLaunch)?.startMilliseconds {
            parts.append("First playback after launch \(first) ms")
        }
        return parts.joined(separator: " · ")
    }

    func markdown(_ sentences: [SpeechSentence]) -> String {
        let rows = sentences.map { sentence in
            guard let result = results[sentence.id] else { return [sentence.text, "Not played", "", ""] }
            let start = result.startMilliseconds.map { "\($0) ms" + (result.firstAfterLaunch ? " (first playback)" : "") }
            let verdict = switch result.verdict {
            case .correct: "Correct"
            case .wrong: result.errors.isEmpty ? "Wrong" : "Wrong: \(result.errors)"
            case nil: "Not checked"
            }
            return [sentence.text, result.voice.title, start ?? "Not reported", verdict]
        }.map { "| " + $0.map(Self.cell).joined(separator: " | ") + " |" }
        return """
        ### \(device) · \(system) · \(voiceTitle)

        \(summary(sentences))

        | Sentence | Voice used | Audio start | Pronunciation |
        | --- | --- | --- | --- |
        \(rows.joined(separator: "\n"))

        """
    }

    private static func cell(_ text: String) -> String {
        text.replacingOccurrences(of: "|", with: "\\|").split(whereSeparator: \.isNewline).joined(separator: " ")
    }
}
