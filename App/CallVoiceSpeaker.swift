#if canImport(AVFAudio)
import AVFAudio

struct SpeechPlaybackQueue {
    private var playing: Set<ObjectIdentifier> = []

    var isEmpty: Bool { playing.isEmpty }

    mutating func add(_ id: ObjectIdentifier) { playing.insert(id) }

    mutating func endedLast(_ id: ObjectIdentifier) -> Bool {
        playing.remove(id) != nil && playing.isEmpty
    }

    mutating func clear() -> Bool {
        defer { playing.removeAll() }
        return !playing.isEmpty
    }
}

@available(iOS 17.0, macOS 14.0, *)
@MainActor
final class CallVoiceSpeaker: NSObject, AVSpeechSynthesizerDelegate {
    enum PlaybackEvent: Sendable, Equatable {
        case started, finished, cancelled
    }

    private let synthesizer = AVSpeechSynthesizer()
    private var queue = SpeechPlaybackQueue()
    private var utterances: [AVSpeechUtterance] = []
    var onPlaybackEvent: (@MainActor (PlaybackEvent) -> Void)?
    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    var testVolume: Float?
    var onSpeechEvent: (@MainActor (String) -> Void)?
    private var startedAt: ContinuousClock.Instant?
    #endif

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    var isSpeaking: Bool { !queue.isEmpty }

    func speak(_ text: String, language: String? = nil, useCallAudio: Bool = true) {
        guard let utterance = SpeechVoice.utterance(for: text, language: language) else { return }
        #if os(iOS)
        if synthesizer.usesApplicationAudioSession != useCallAudio {
            synthesizer.usesApplicationAudioSession = useCallAudio
        }
        #endif
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        if let testVolume { utterance.volume = testVolume }
        #endif
        queue.add(ObjectIdentifier(utterance))
        utterances.append(utterance)
        synthesizer.speak(utterance)
    }

    func stop() {
        let wasSpeaking = queue.clear()
        utterances.removeAll()
        synthesizer.stopSpeaking(at: .immediate)
        guard wasSpeaking else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.isSpeaking else { return }
            self.onPlaybackEvent?(.cancelled)
        }
    }

    private func ended(_ id: ObjectIdentifier, _ event: PlaybackEvent) {
        let last = queue.endedLast(id)
        utterances.removeAll { ObjectIdentifier($0) == id }
        if last { onPlaybackEvent?(event) }
    }

    func speak(_ utterance: AVSpeechUtterance) {
        speak(utterance.speechString, language: utterance.voice?.language)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        let chars = utterance.speechString.count
        let vol = utterance.volume
        #endif
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.onPlaybackEvent?(.started)
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            self.startedAt = .now
            self.onSpeechEvent?("tts_start(chars=\(chars),vol=\(String(format: "%.2f", vol)))")
            #endif
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.ended(id, .finished)
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            let ms = self.startedAt.map { Int($0.duration(to: .now) / .milliseconds(1)) } ?? 0
            self.startedAt = nil
            self.onSpeechEvent?("tts_finish(ms=\(ms))")
            #endif
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.ended(id, .cancelled)
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            let ms = self.startedAt.map { Int($0.duration(to: .now) / .milliseconds(1)) } ?? 0
            self.startedAt = nil
            self.onSpeechEvent?("tts_cancel(ms=\(ms))")
            #endif
        }
    }
}
#endif
