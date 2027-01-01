import AVFAudio
import Foundation
import os

@main
private enum SpeechQualityCheck {
    static func main() throws {
        try sentences()
        timing()
        try results()
        try texts()
        print("SpeechQualityCheck passed")
    }

    private static func contains(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func sentences() throws {
        let all = try SpeechSentence.load(URL(fileURLWithPath: "Tools/SpeechQuality/sentences.json"))
        precondition(all.count >= 20)
        precondition(Set(all.map(\.id)).count == all.count && Set(all.map(\.text)).count == all.count)
        for kind in SpeechSentence.Kind.allCases {
            precondition(all.count { $0.kinds.contains(kind) } >= 5, "Too few \(kind) sentences")
        }
        for sentence in all {
            let digits = contains(sentence.text, "[0-9]")
            let latin = contains(sentence.text, "[A-Za-z]{2}")
            precondition(contains(sentence.text, "[가-힣]"), sentence.id)
            precondition(sentence.kinds.contains(.number) == digits, sentence.id)
            precondition(!sentence.kinds.contains(.date) || digits, sentence.id)
            precondition(sentence.kinds.contains(.mixed) == latin, sentence.id)
            precondition(!sentence.kinds.contains(.english) || latin, sentence.id)
            precondition(contains(sentence.reading, "^[가-힣 .,]+$"), sentence.id)
        }
    }

    private static func timing() {
        typealias Outcome = SpeechPlayback.Outcome
        let synthesizer = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string: "회의는 3시입니다.")
        let other = AVSpeechUtterance(string: "다른 문장")
        let requested = ContinuousClock.now
        let word = NSRange(location: 0, length: 3)

        func play(_ body: (SpeechPlayback, (Int) -> Void) -> Void) -> [Outcome] {
            let clock = OSAllocatedUnfairLock(initialState: requested)
            let ends = OSAllocatedUnfairLock(initialState: [Outcome]())
            let playback = SpeechPlayback(utterance, requested: requested, now: { clock.withLock { $0 } },
                                          onEnd: { outcome in ends.withLock { $0.append(outcome) } })
            body(playback) { milliseconds in
                clock.withLock { $0 = requested.advanced(by: .milliseconds(milliseconds)) }
            }
            return ends.withLock { $0 }
        }
        func began(_ playback: SpeechPlayback, _ utterance: AVSpeechUtterance) {
            (playback as AVSpeechSynthesizerDelegate).speechSynthesizer?(synthesizer, didStart: utterance)
        }

        precondition(play { playback, at in
            at(2); began(playback, utterance)
            at(40); playback.speechSynthesizer(synthesizer, willSpeakRangeOfSpeechString: word, utterance: other)
            at(231); playback.speechSynthesizer(synthesizer, willSpeakRangeOfSpeechString: word, utterance: utterance)
            at(900); playback.speechSynthesizer(synthesizer, willSpeakRangeOfSpeechString: word, utterance: utterance)
            at(950); playback.speechSynthesizer(synthesizer, didFinish: other)
            at(3904); playback.speechSynthesizer(synthesizer, didFinish: utterance)
        } == [Outcome(start: .milliseconds(231), finished: true)], "Audio starts at the first spoken word")

        precondition(play { playback, at in
            at(2); began(playback, utterance)
            at(50); playback.speechSynthesizer(synthesizer, didCancel: utterance)
            at(60); playback.speechSynthesizer(synthesizer, willSpeakRangeOfSpeechString: word, utterance: utterance)
            at(70); playback.speechSynthesizer(synthesizer, didFinish: utterance)
        } == [Outcome(start: nil, finished: false)], "Stopping before audio leaves no time")

        precondition(play { playback, at in
            at(2); began(playback, utterance)
            at(3000); playback.speechSynthesizer(synthesizer, didFinish: utterance)
        } == [Outcome(start: nil, finished: true)], "A voice without word events has no measured time")
    }

    private static func results() throws {
        let all = ["a", "b", "c", "d"].map {
            SpeechSentence(id: $0, kinds: [.number], text: "문장 \($0)", reading: "문장")
        }
        let yuna = SpokenVoice(name: "Yuna", language: "ko-KR", quality: "Compact")
        let enhanced = SpokenVoice(name: "Yuna", language: "ko-KR", quality: "Enhanced")
        var run = SpeechRun(voiceID: "", voiceTitle: "Automatic voice", device: "Test model", system: "iOS 27.2")
        run.heard("a", voice: yuna, start: .milliseconds(1734), firstAfterLaunch: true)
        run.heard("b", voice: yuna, start: nil, firstAfterLaunch: false)
        precondition(run.results["b"]?.startMilliseconds == nil)
        run.heard("b", voice: yuna, start: .microseconds(230_600), firstAfterLaunch: false)
        run.heard("b", voice: yuna, start: .milliseconds(90), firstAfterLaunch: false)
        precondition(run.results["b"]?.startMilliseconds == 231, "A replay keeps the first time")
        run.heard("c", voice: yuna, start: .milliseconds(431), firstAfterLaunch: false)
        run.results["a"]?.verdict = .correct
        run.results["b"]?.verdict = .wrong
        run.results["b"]?.errors = "3을 삼|셋으로\n읽음"

        let expected = """
        ### Test model · iOS 27.2 · Automatic voice

        Timed 3/4 · Checked 2/4 · Wrong 1 · Audio start median 331 ms, maximum 431 ms · First playback after launch 1734 ms

        | Sentence | Voice used | Audio start | Pronunciation |
        | --- | --- | --- | --- |
        | 문장 a | Yuna (ko-KR, Compact) | 1734 ms (first playback) | Correct |
        | 문장 b | Yuna (ko-KR, Compact) | 231 ms | Wrong: 3을 삼\\|셋으로 읽음 |
        | 문장 c | Yuna (ko-KR, Compact) | 431 ms | Not checked |
        | 문장 d | Not played |  |  |

        """
        precondition(run.markdown(all) == expected, run.markdown(all))
        let restored = try JSONDecoder().decode(SpeechRun.self, from: JSONEncoder().encode(run))
        precondition(restored == run)

        run.heard("b", voice: enhanced, start: .milliseconds(300), firstAfterLaunch: false)
        precondition(run.results["b"] == SpeechResult(voice: enhanced, startMilliseconds: 300),
                     "A different voice needs a new time and a new verdict")
    }

    private static func texts() throws {
        let tables = try ["en", "ko"].map { language in
            let path = "Tools/SpeechQuality/\(language).lproj/Localizable.strings"
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            return try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String] ?? [:]
        }
        precondition(!tables[0].isEmpty && Set(tables[0].keys) == Set(tables[1].keys))
        precondition(!tables[0].values.contains { contains($0, "[가-힣]") })
        let app = try String(contentsOfFile: "Tools/SpeechQuality/SpeechQualityApp.swift", encoding: .utf8)
        for match in app.matches(of: #/"(quality[A-Z][A-Za-z]*)/#) {
            precondition(tables[0].keys.contains { $0.split(separator: " ").first == match.1 }, String(match.1))
        }
    }
}
