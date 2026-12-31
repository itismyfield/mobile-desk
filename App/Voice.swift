import AVFoundation
import Accelerate
import NaturalLanguage
import os
import Speech
import SwiftUI

final class AudioSink: @unchecked Sendable {
    let request = SFSpeechAudioBufferRecognitionRequest()
    private let endpoint: OSAllocatedUnfairLock<DictationEndpoint>?
    private let start = ContinuousClock.now

    init(autoFinishLanguage: String?) {
        endpoint = autoFinishLanguage.map { OSAllocatedUnfairLock(initialState: DictationEndpoint(language: $0)) }
    }

    private var elapsed: TimeInterval {
        let duration = start.duration(to: .now).components
        return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
    }

    @MainActor
    func transcript(_ text: String, at time: TimeInterval? = nil) {
        guard let endpoint else { return }
        let snapshot = endpoint.withLock { $0 }
        guard let update = snapshot.prepareTranscript(text, at: time ?? elapsed) else { return }
        endpoint.withLock { $0.apply(update) }
    }

    var ready: Bool { ready(at: nil) }

    func ready(at time: TimeInterval?) -> Bool {
        endpoint?.withLock { $0.shouldFinish(at: time ?? elapsed) } == true
    }

    static func levelDB(_ buffer: AVAudioPCMBuffer) -> Double? {
        guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else { return nil }
        var rms: Float = 0
        vDSP_rmsqv(samples, vDSP_Stride(buffer.stride), &rms, vDSP_Length(buffer.frameLength))
        return 20 * log10(max(0.00001, Double(rms)))
    }

    func observe(_ buffer: AVAudioPCMBuffer, at time: TimeInterval? = nil, onPause: () -> Void) {
        guard let endpoint, let level = Self.levelDB(buffer) else { return }
        let paused = endpoint.withLock { detector in
            let now = time ?? elapsed
            detector.observe(levelDB: level, at: now)
            return detector.takePause(at: now)
        }
        if paused { onPause() }
    }

    func tap(onPause: @escaping @Sendable () -> Void) -> AVAudioNodeTapBlock {
        { [self] buffer, _ in
            request.append(buffer)
            observe(buffer, onPause: onPause)
        }
    }
}

final class AudioEvents: NSObject, AVSpeechSynthesizerDelegate {
    private let utteranceID: ObjectIdentifier?
    private let onStart: @Sendable () -> Void
    private let onStop: @Sendable (Bool) -> Void
    private let state = OSAllocatedUnfairLock(initialState: (started: false, cancelled: false))
    var acceptsInput: Bool { state.withLock { !$0.cancelled } }

    init(utterance: AVSpeechUtterance? = nil, start: @escaping @Sendable () -> Void = {},
         stop: @escaping @Sendable (Bool) -> Void) {
        self.utteranceID = utterance.map(ObjectIdentifier.init)
        self.onStart = start
        self.onStop = stop
        super.init()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        center.addObserver(self, selector: #selector(interrupted(_:)), name: AVAudioSession.interruptionNotification, object: session)
        center.addObserver(self, selector: #selector(routeChanged(_:)), name: AVAudioSession.routeChangeNotification, object: session)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    func observe(_ engine: AVAudioEngine) {
        NotificationCenter.default.addObserver(self, selector: #selector(configurationChanged(_:)),
                                               name: .AVAudioEngineConfigurationChange, object: engine)
    }

    func stopObserving(_ engine: AVAudioEngine) {
        NotificationCenter.default.removeObserver(self, name: .AVAudioEngineConfigurationChange, object: engine)
    }

    @objc private func configurationChanged(_ note: Notification) {
        guard let engine = note.object as? AVAudioEngine, !engine.isRunning else { return }
        stop()
    }

    private func stop(finished: Bool = false) {
        let natural = state.withLock { state in
            if !finished || !state.started { state.cancelled = true }
            return !state.cancelled
        }
        onStop(natural)
    }

    @objc private func interrupted(_ note: Notification) {
        if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
            stop()
        }
    }

    @objc private func routeChanged(_ note: Notification) {
        if note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
            stop()
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        guard ObjectIdentifier(utterance) == utteranceID else { return }
        state.withLock { $0.started = true }
        onStart()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        if ObjectIdentifier(utterance) == utteranceID { stop(finished: true) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        if ObjectIdentifier(utterance) == utteranceID { stop() }
    }
}

@MainActor @Observable
final class Voice {
    @ObservationIgnored private let dictationBackend: any DictationBackend
    @ObservationIgnored private var dictationSession: (any DictationBackendSession)?
    @ObservationIgnored private var synth: AVSpeechSynthesizer?
    @ObservationIgnored private var engine: AVAudioEngine?
    private var finalTimeout: Task<Void, Never>?
    @ObservationIgnored private var onEnd: (@MainActor (Bool) -> Void)?
    private var events: AudioEvents?
    private var sink: AudioSink?
    private var task: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var generation = 0
    private var active = false
    private(set) var requesting = false
    private(set) var playing = false
    private(set) var listening = false
    var finishing: Bool { finalTimeout != nil }
    var warning: LocalizedStringKey?
    static let languages = SpeechLocale(supported: SFSpeechRecognizer.supportedLocales().map(\.identifier).sorted())

    static func dictationLanguage(_ stored: String) -> String {
        languages.resolve(stored, preferred: Locale.preferredLanguages, current: Locale.current.identifier)
    }

    init(dictationBackend: any DictationBackend = AppleDictationBackend()) {
        self.dictationBackend = dictationBackend
    }

    private func observeAudio(utterance: AVSpeechUtterance? = nil) {
        let id = generation
        events = AudioEvents(utterance: utterance, start: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.acceptsInput(id) else { return }
                self.playing = true
            }
        }) { [weak self] natural in
            Task { @MainActor [weak self] in
                guard let self, self.generation == id else { return }
                self.end(naturally: natural)
            }
        }
    }

    private func endCapture() {
        guard let engine else { return }
        events?.stopObserving(engine)
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        self.engine = nil
        sink?.request.endAudio()
        sink = nil
    }

    func finish() {
        guard listening, !requesting, finalTimeout == nil else { stop(); return }
        endCapture()
        dictationSession?.finish()
        let id = generation
        finalTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) }
            catch { return }
            if self?.generation == id { self?.end(naturally: true) }
        }
    }

    private func begin(_ completion: (@MainActor (Bool) -> Void)?) -> Bool {
        let id = generation + 1
        stop()
        guard generation == id else { completion?(false); return false }
        warning = nil
        onEnd = completion
        return true
    }

    func stop() { end() }

    private func end(naturally: Bool = false, warning: LocalizedStringKey? = nil) {
        generation += 1
        let completion = onEnd
        onEnd = nil
        finalTimeout?.cancel()
        finalTimeout = nil
        requesting = false
        listening = false
        playing = false
        synth?.delegate = nil
        synth?.stopSpeaking(at: .immediate)
        synth = nil
        endCapture()
        dictationSession?.cancel()
        dictationSession = nil
        task?.cancel()
        task = nil
        recognizer = nil
        if active {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                active = false
            } catch { self.warning = "audioError" }
        }
        if let warning { self.warning = warning }
        let success = naturally && !active && events?.acceptsInput == true
        events = nil
        completion?(success)
    }

    static func configure(_ session: AVAudioSession, recording: Bool) throws {
        if recording {
            try CallAudioPolicy.saved.configure(session)
            AppHaptics.enableDuringRecording(on: session)
        } else {
            try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
        }
    }

    static func koreanVoiceOptions() -> (voices: [SpeechVoiceDescriptor], recommendsEnhancedKoreanVoice: Bool) {
        let catalog = SpeechVoiceCatalog.installed()
        let voices = catalog.voices.filter {
            SpeechLocale.normalize($0.language).prefix { $0 != "-" } == "ko"
        }.sorted {
            if $0.quality != $1.quality { return $0.quality.rawValue > $1.quality.rawValue }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        let advisory = catalog.advisory(for: catalog.select(language: "ko"))
        return (voices, advisory.recommendsEnhancedDownload)
    }

    static func utterance(for text: String) -> AVSpeechUtterance? {
        utterance(for: text, preferredVoiceID: nil, speed: 1)
    }

    static func utterance(for text: String, preferredVoiceID: String? = nil, speed: Float = 1) -> AVSpeechUtterance? {
        let spoken = SpokenTextFormatter.format(text)
        guard !spoken.isEmpty else { return nil }
        let language = NLLanguageRecognizer.dominantLanguage(for: spoken)?.rawValue
            ?? AVSpeechSynthesisVoice.currentLanguageCode()
        return SpeechVoice(spokenText: spoken, language: language, catalog: .installed(),
                           preferredID: preferredVoiceID, preferredLanguages: Locale.preferredLanguages,
                           speed: speed)?.utterance()
    }

    func play(_ text: String) {
        play(text) { _ in }
    }

    func playbackAfterWait() -> @MainActor (String) -> Void {
        let id = generation
        let route = AudioEvents { _ in }
        return { [weak self] text in
            guard let self, generation == id, route.acceptsInput, UIApplication.shared.applicationState == .active else { return }
            play(text)
        }
    }

    func play(_ text: String, onEnd: @escaping @MainActor (Bool) -> Void) {
        guard begin(onEnd) else { return }
        let defaults = UserDefaults.standard
        let preferredVoiceID = defaults.string(forKey: "preferredKoreanVoiceID")
        let speechRateMultiplier = (defaults.object(forKey: "speechRateMultiplier") as? NSNumber)?.floatValue ?? 1
        guard let utterance = Self.utterance(for: text, preferredVoiceID: preferredVoiceID,
                                            speed: speechRateMultiplier) else {
            end(warning: "missing")
            return
        }
        observeAudio(utterance: utterance)
        do {
            let session = AVAudioSession.sharedInstance()
            try Self.configure(session, recording: false)
            try session.setActive(true)
            active = true
            guard events?.acceptsInput == true else { end(); return }
            let synth = AVSpeechSynthesizer()
            self.synth = synth
            synth.usesApplicationAudioSession = true
            synth.delegate = events
            synth.speak(utterance)
        } catch { end(warning: "audioError") }
    }

    typealias TranscriptHandler = @MainActor @Sendable (DictationEvent) -> Void

    private static func requestSpeechPermission() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in continuation.resume(returning: status) }
        }
    }

    private func acceptsInput(_ id: Int) -> Bool {
        generation == id && events?.acceptsInput == true
    }

    func listen(_ language: String, autoFinish: Bool = false, requestPermissions: Bool = true,
                permission: @MainActor () async -> Bool = { await AVAudioApplication.requestRecordPermission() },
                speechPermission: @MainActor () async -> SFSpeechRecognizerAuthorizationStatus = Voice.requestSpeechPermission,
                start: (@MainActor (String, @escaping TranscriptHandler) -> Void)? = nil,
                ended: (@MainActor (Bool) -> Void)? = nil,
                update: @escaping @MainActor (String) -> Void) async {
        guard begin(ended) else { return }
        let id = generation
        observeAudio()
        listening = true
        requesting = requestPermissions
        let allowed = requestPermissions ? await permission() : AVAudioApplication.shared.recordPermission == .granted
        guard acceptsInput(id) else { return }
        guard allowed else { end(warning: "permission"); return }
        if dictationBackend.requiresLegacySpeechPermission {
            let status = requestPermissions ? await speechPermission() : SFSpeechRecognizer.authorizationStatus()
            guard acceptsInput(id) else { return }
            guard status == .authorized else { end(warning: "permission"); return }
        }
        requesting = false
        let handle: TranscriptHandler = { [weak self] event in
            guard let self, self.acceptsInput(id) else { return }
            if case .partial(let text) = event { self.sink?.transcript(text) }
            if let text = event.draftText { update(text) }
            guard self.generation == id else { return }
            switch event {
            case .partial: break
            case .final: self.end(naturally: true)
            case .failure: self.end(warning: "audioError")
            }
        }
        if let start {
            start(language, handle)
        } else {
            startRecognition(language, autoFinish: autoFinish, handle: handle)
        }
    }

    private func startRecognition(_ language: String, autoFinish: Bool, handle: @escaping TranscriptHandler) {
        guard UIApplication.shared.applicationState == .active else { end(warning: "tryAgain"); return }
        do {
            let session = AVAudioSession.sharedInstance()
            try CallAudioPolicy.saved.activate(session)
            AppHaptics.enableDuringRecording(on: session)
            active = true
            let id = generation
            dictationSession = dictationBackend.start(
                configuration: DictationBackendConfiguration(language: language, autoFinish: autoFinish),
                onEvent: handle,
                onAutoFinish: { [weak self] in
                    guard let self, self.acceptsInput(id) else { return }
                    self.finish()
                }
            )
        } catch { end(warning: "audioError") }
    }

    private enum CaptureError: Error { case invalidState, invalidFormat }

    func startCapture(_ engine: AVAudioEngine, autoFinishLanguage: String?) throws -> SFSpeechAudioBufferRecognitionRequest {
        guard listening, !requesting, finalTimeout == nil, self.engine == nil, !engine.isRunning,
              let events, events.acceptsInput else { throw CaptureError.invalidState }
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CaptureError.invalidFormat }
        let sink = AudioSink(autoFinishLanguage: autoFinishLanguage)
        sink.request.requiresOnDeviceRecognition = true
        sink.request.addsPunctuation = autoFinishLanguage != nil
        let id = generation
        let tap = sink.tap { [weak self] in
            Task { @MainActor in
                guard let self, self.acceptsInput(id), self.sink?.ready == true else { return }
                self.finish()
            }
        }
        node.installTap(onBus: 0, bufferSize: 1024, format: format, block: tap)
        self.sink = sink
        self.engine = engine
        events.observe(engine)
        do {
            try engine.start()
        } catch {
            endCapture()
            throw error
        }
        return sink.request
    }
}
