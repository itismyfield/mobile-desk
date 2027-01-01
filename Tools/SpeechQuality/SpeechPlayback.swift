import AVFAudio
import os

final class SpeechPlayback: NSObject, AVSpeechSynthesizerDelegate, Sendable {
    struct Outcome: Equatable, Sendable {
        let start: Duration?
        let finished: Bool
    }

    private let id: ObjectIdentifier
    private let requested: ContinuousClock.Instant
    private let now: @Sendable () -> ContinuousClock.Instant
    private let onEnd: @Sendable (Outcome) -> Void
    private let state = OSAllocatedUnfairLock(initialState: (start: Duration?.none, ended: false))

    init(_ utterance: AVSpeechUtterance, requested: ContinuousClock.Instant,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         onEnd: @escaping @Sendable (Outcome) -> Void) {
        id = ObjectIdentifier(utterance)
        self.requested = requested
        self.now = now
        self.onEnd = onEnd
    }

    private func end(finished: Bool) {
        let outcome = state.withLock { state -> Outcome? in
            guard !state.ended else { return nil }
            state.ended = true
            return Outcome(start: state.start, finished: finished)
        }
        if let outcome { onEnd(outcome) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange,
                           utterance: AVSpeechUtterance) {
        guard ObjectIdentifier(utterance) == id else { return }
        let elapsed = requested.duration(to: now())
        state.withLock { if !$0.ended, $0.start == nil { $0.start = elapsed } }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        if ObjectIdentifier(utterance) == id { end(finished: true) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        if ObjectIdentifier(utterance) == id { end(finished: false) }
    }
}
