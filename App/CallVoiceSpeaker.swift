#if canImport(AVFAudio)
import AVFAudio

@available(iOS 17.0, macOS 14.0, *)
@MainActor
final class CallVoiceSpeaker: NSObject, AVSpeechSynthesizerDelegate {
    enum PlaybackEvent: Sendable, Equatable {
        case started, finished, cancelled
    }

    private let synthesizer = AVSpeechSynthesizer()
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

    var isSpeaking: Bool { synthesizer.isSpeaking }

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
        synthesizer.speak(utterance)
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
    }

    func speak(_ utterance: AVSpeechUtterance) {
        speak(utterance.speechString, language: utterance.voice?.language)
    }

    @discardableResult
    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        synthesizer.stopSpeaking(at: boundary)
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
        Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.synthesizer.isSpeaking {
                self.onPlaybackEvent?(.finished)
            }
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            let ms = self.startedAt.map { Int($0.duration(to: .now) / .milliseconds(1)) } ?? 0
            self.startedAt = nil
            self.onSpeechEvent?("tts_finish(ms=\(ms))")
            #endif
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.synthesizer.isSpeaking {
                self.onPlaybackEvent?(.cancelled)
            }
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            let ms = self.startedAt.map { Int($0.duration(to: .now) / .milliseconds(1)) } ?? 0
            self.startedAt = nil
            self.onSpeechEvent?("tts_cancel(ms=\(ms))")
            #endif
        }
    }
}
#endif
