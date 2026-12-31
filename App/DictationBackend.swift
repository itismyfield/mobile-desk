import Foundation
#if os(iOS)
import AVFoundation
import os
import Speech
#endif

enum DictationBackendKind: String, Sendable, Equatable {
    case appleSpeechTranscriber
    case appleLegacySpeech
    case custom
}

struct DictationBackendConfiguration: Sendable, Equatable {
    let language: String
    let autoFinish: Bool
}

struct ProgressiveTranscriptBuffer: Sendable, Equatable {
    private(set) var finalized = ""
    private(set) var volatile = ""

    var currentText: String {
        (finalized + volatile).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func apply(segment: String, isFinal: Bool) -> String {
        if isFinal {
            finalized += segment
            volatile = ""
        } else {
            volatile = segment
        }
        return currentText
    }
}

protocol DictationBackendSession: AnyObject, Sendable {
    func finish()
    func cancel()
}

protocol DictationBackend: Sendable {
    var kind: DictationBackendKind { get }
    var requiresLegacySpeechPermission: Bool { get }
    @MainActor
    func start(
        configuration: DictationBackendConfiguration,
        onEvent: @escaping @MainActor (DictationEvent) -> Void,
        onAutoFinish: @escaping @MainActor () -> Void
    ) -> any DictationBackendSession
}

extension DictationBackend {
    var requiresLegacySpeechPermission: Bool { kind == .appleLegacySpeech }
}

enum DictationBackendSelector {
    static func preferredKind(supportsSpeechTranscriber: Bool) -> DictationBackendKind {
        supportsSpeechTranscriber ? .appleSpeechTranscriber : .appleLegacySpeech
    }
}

#if os(iOS)
@available(iOS 26.0, *)
private final class SpeechTranscriberSession: DictationBackendSession, @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzer: SpeechAnalyzer?
    private var fallbackSession: (any DictationBackendSession)?
    private var configObserver: NSObjectProtocol?
    private var runner: Task<Void, Never>?
    private var finished = false
    private var cancelled = false

    @MainActor
    init(
        configuration: DictationBackendConfiguration,
        onEvent: @escaping @MainActor (DictationEvent) -> Void,
        onAutoFinish: @escaping @MainActor () -> Void,
        fallback: @escaping @MainActor () -> any DictationBackendSession
    ) {
        runner = Task { @MainActor [weak self] in
            await self?.run(configuration: configuration, onEvent: onEvent, onAutoFinish: onAutoFinish, fallback: fallback)
        }
    }

    private nonisolated static func makeTap(
        converter: AVAudioConverter?,
        inputFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        endpoint: AudioSink?,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        onAutoFinish: @escaping @MainActor () -> Void
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in
            if let endpoint {
                endpoint.observe(buffer) {
                    Task { @MainActor in
                        if endpoint.ready { onAutoFinish() }
                    }
                }
            }
            let outBuffer: AVAudioPCMBuffer
            if let converter {
                let ratio = targetFormat.sampleRate / inputFormat.sampleRate
                let cap = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio) + 32)
                guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: cap) else { return }
                var delivered = false
                var error: NSError?
                let status = converter.convert(to: converted, error: &error) { _, outStatus in
                    if delivered {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    delivered = true
                    outStatus.pointee = .haveData
                    return buffer
                }
                guard status != .error, error == nil, converted.frameLength > 0 else { return }
                outBuffer = converted
            } else {
                guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return }
                copy.frameLength = buffer.frameLength
                if let src = buffer.floatChannelData, let dst = copy.floatChannelData {
                    for ch in 0..<Int(buffer.format.channelCount) {
                        dst[ch].update(from: src[ch], count: Int(buffer.frameLength))
                    }
                } else if let src = buffer.int16ChannelData, let dst = copy.int16ChannelData {
                    for ch in 0..<Int(buffer.format.channelCount) {
                        dst[ch].update(from: src[ch], count: Int(buffer.frameLength))
                    }
                }
                outBuffer = copy
            }
            continuation.yield(AnalyzerInput(buffer: outBuffer))
        }
    }

    @MainActor
    private func run(
        configuration: DictationBackendConfiguration,
        onEvent: @escaping @MainActor (DictationEvent) -> Void,
        onAutoFinish: @escaping @MainActor () -> Void,
        fallback: @escaping @MainActor () -> any DictationBackendSession
    ) async {
        let requested = Locale(identifier: configuration.language)
        guard SpeechTranscriber.isAvailable,
              let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            guard !isStopped else { return }
            let legacy = fallback()
            let (wasCancelled, wasFinished) = lock.withLock { () -> (Bool, Bool) in
                fallbackSession = legacy
                return (cancelled, finished)
            }
            if wasCancelled { legacy.cancel() }
            else if wasFinished { legacy.finish() }
            return
        }
        guard !isStopped else { return }

        let transcriber = SpeechTranscriber(locale: resolved, preset: .progressiveTranscription)
        do {
            if let installation = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await installation.downloadAndInstall()
            }
        } catch {
            guard !isStopped else { return }
            let legacy = fallback()
            let (wasCancelled, wasFinished) = lock.withLock { () -> (Bool, Bool) in
                fallbackSession = legacy
                return (cancelled, finished)
            }
            if wasCancelled { legacy.cancel() }
            else if wasFinished { legacy.finish() }
            return
        }
        guard !isStopped else { return }

        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            onEvent(.failure)
            return
        }
        let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber], considering: inputFormat
        ) ?? inputFormat
        guard !isStopped else { return }

        let converter: AVAudioConverter?
        if inputFormat != targetFormat {
            guard let created = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                onEvent(.failure)
                return
            }
            converter = created
        } else {
            converter = nil
        }

        let (stream, sinkContinuation) = AsyncStream<AnalyzerInput>.makeStream()
        let endpoint = configuration.autoFinish ? AudioSink(autoFinishLanguage: configuration.language) : nil

        do {
            let speechAnalyzer = SpeechAnalyzer(modules: [transcriber])
            try await speechAnalyzer.prepareToAnalyze(in: targetFormat)
            guard !isStopped else {
                sinkContinuation.finish()
                await speechAnalyzer.cancelAndFinishNow()
                return
            }

            let observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main
            ) { [weak self, weak audioEngine] _ in
                if audioEngine?.isRunning != true {
                    self?.cancel()
                    Task { @MainActor in onEvent(.failure) }
                }
            }
            lock.withLock {
                self.engine = audioEngine
                self.continuation = sinkContinuation
                self.analyzer = speechAnalyzer
                self.configObserver = observer
            }

            let tap = Self.makeTap(
                converter: converter, inputFormat: inputFormat, targetFormat: targetFormat,
                endpoint: endpoint, continuation: sinkContinuation, onAutoFinish: onAutoFinish
            )
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat, block: tap)
            try audioEngine.start()
            try await speechAnalyzer.start(inputSequence: stream)

            var transcript = ProgressiveTranscriptBuffer()
            for try await result in transcriber.results {
                guard !isCancelled else { break }
                let segment = String(result.text.characters)
                let combined = transcript.apply(segment: segment, isFinal: result.isFinal)
                if !combined.isEmpty {
                    endpoint?.transcript(combined)
                    onEvent(.partial(combined))
                }
            }
            if !isCancelled {
                onEvent(.final(transcript.currentText))
            } else {
                await speechAnalyzer.cancelAndFinishNow()
            }
        } catch {
            if !isCancelled { onEvent(.failure) }
        }
        stopEngine()
    }

    private var isCancelled: Bool { lock.withLock { cancelled } }
    private var isStopped: Bool { lock.withLock { cancelled || finished } }

    private func stopEngine() {
        let (eng, cont, obs) = lock.withLock { () -> (AVAudioEngine?, AsyncStream<AnalyzerInput>.Continuation?, NSObjectProtocol?) in
            let triple = (engine, continuation, configObserver)
            engine = nil
            continuation = nil
            configObserver = nil
            return triple
        }
        if let obs { NotificationCenter.default.removeObserver(obs) }
        eng?.inputNode.removeTap(onBus: 0)
        eng?.stop()
        cont?.finish()
    }

    func finish() {
        let (fallback, speechAnalyzer) = lock.withLock { () -> ((any DictationBackendSession)?, SpeechAnalyzer?) in
            finished = true
            return (fallbackSession, analyzer)
        }
        fallback?.finish()
        stopEngine()
        if let speechAnalyzer {
            Task { try? await speechAnalyzer.finalizeAndFinishThroughEndOfInput() }
        }
    }

    func cancel() {
        let (task, fallback, speechAnalyzer) = lock.withLock { () -> (Task<Void, Never>?, (any DictationBackendSession)?, SpeechAnalyzer?) in
            cancelled = true
            let t = runner
            runner = nil
            let f = fallbackSession
            fallbackSession = nil
            let a = analyzer
            analyzer = nil
            return (t, f, a)
        }
        fallback?.cancel()
        stopEngine()
        if let speechAnalyzer {
            Task { await speechAnalyzer.cancelAndFinishNow() }
        }
        task?.cancel()
    }
}

private final class LegacySFSpeechSession: DictationBackendSession, @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var sink: AudioSink?
    private var configObserver: NSObjectProtocol?
    private var authTask: Task<Void, Never>?
    private var finished = false
    private var cancelled = false

    @MainActor
    init(
        configuration: DictationBackendConfiguration,
        onEvent: @escaping @MainActor (DictationEvent) -> Void,
        onAutoFinish: @escaping @MainActor () -> Void
    ) {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            beginRecognition(configuration: configuration, onEvent: onEvent, onAutoFinish: onAutoFinish)
        case .notDetermined:
            authTask = Task { @MainActor [weak self] in
                let status = await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { @Sendable resolved in
                        continuation.resume(returning: resolved)
                    }
                }
                guard let self, !self.isStopped else { return }
                guard status == .authorized else {
                    onEvent(.failure)
                    return
                }
                self.beginRecognition(configuration: configuration, onEvent: onEvent, onAutoFinish: onAutoFinish)
            }
        case .denied, .restricted:
            onEvent(.failure)
        @unknown default:
            onEvent(.failure)
        }
    }

    private var isStopped: Bool {
        lock.withLock { cancelled || finished }
    }

    @MainActor
    private func beginRecognition(
        configuration: DictationBackendConfiguration,
        onEvent: @escaping @MainActor (DictationEvent) -> Void,
        onAutoFinish: @escaping @MainActor () -> Void
    ) {
        guard !isStopped else { return }
        guard let service = SFSpeechRecognizer(locale: Locale(identifier: configuration.language)),
              service.supportsOnDeviceRecognition, service.isAvailable else {
            onEvent(.failure)
            return
        }
        do {
            let audioEngine = AVAudioEngine()
            let node = audioEngine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                onEvent(.failure)
                return
            }
            let audioSink = AudioSink(autoFinishLanguage: configuration.autoFinish ? configuration.language : nil)
            audioSink.request.requiresOnDeviceRecognition = true
            audioSink.request.addsPunctuation = configuration.autoFinish
            let tap = audioSink.tap {
                Task { @MainActor in
                    if audioSink.ready { onAutoFinish() }
                }
            }
            let observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main
            ) { [weak self, weak audioEngine] _ in
                if audioEngine?.isRunning != true {
                    self?.cancel()
                    Task { @MainActor in onEvent(.failure) }
                }
            }
            node.installTap(onBus: 0, bufferSize: 1024, format: format, block: tap)
            try audioEngine.start()
            let recognition = service.recognitionTask(with: audioSink.request) { @Sendable result, error in
                guard let event = DictationEvent(text: result?.bestTranscription.formattedString,
                                                 isFinal: result?.isFinal == true, failed: error != nil) else { return }
                Task { @MainActor in
                    if case .partial(let text) = event { audioSink.transcript(text) }
                    onEvent(event)
                }
            }
            lock.withLock {
                engine = audioEngine
                recognizer = service
                sink = audioSink
                task = recognition
                configObserver = observer
            }
        } catch {
            onEvent(.failure)
        }
    }

    func finish() {
        let (eng, audioSink, rec, obs, pendingAuth) = lock.withLock { () -> (AVAudioEngine?, AudioSink?, SFSpeechRecognitionTask?, NSObjectProtocol?, Task<Void, Never>?) in
            finished = true
            let tuple = (engine, sink, task, configObserver, authTask)
            engine = nil
            configObserver = nil
            authTask = nil
            return tuple
        }
        pendingAuth?.cancel()
        if let obs { NotificationCenter.default.removeObserver(obs) }
        eng?.inputNode.removeTap(onBus: 0)
        eng?.stop()
        audioSink?.request.endAudio()
        rec?.finish()
    }

    func cancel() {
        let (eng, audioSink, rec, obs, pendingAuth) = lock.withLock { () -> (AVAudioEngine?, AudioSink?, SFSpeechRecognitionTask?, NSObjectProtocol?, Task<Void, Never>?) in
            cancelled = true
            let tuple = (engine, sink, task, configObserver, authTask)
            engine = nil
            recognizer = nil
            sink = nil
            task = nil
            configObserver = nil
            authTask = nil
            return tuple
        }
        pendingAuth?.cancel()
        if let obs { NotificationCenter.default.removeObserver(obs) }
        eng?.inputNode.removeTap(onBus: 0)
        eng?.stop()
        audioSink?.request.endAudio()
        rec?.cancel()
    }
}

struct LegacySFSpeechBackend: DictationBackend {
    var kind: DictationBackendKind { .appleLegacySpeech }

    @MainActor
    func start(
        configuration: DictationBackendConfiguration,
        onEvent: @escaping @MainActor (DictationEvent) -> Void,
        onAutoFinish: @escaping @MainActor () -> Void
    ) -> any DictationBackendSession {
        LegacySFSpeechSession(configuration: configuration, onEvent: onEvent, onAutoFinish: onAutoFinish)
    }
}

struct AppleDictationBackend: DictationBackend {
    var kind: DictationBackendKind {
        if #available(iOS 26.0, *), SpeechTranscriber.isAvailable {
            return .appleSpeechTranscriber
        }
        return .appleLegacySpeech
    }

    @MainActor
    func start(
        configuration: DictationBackendConfiguration,
        onEvent: @escaping @MainActor (DictationEvent) -> Void,
        onAutoFinish: @escaping @MainActor () -> Void
    ) -> any DictationBackendSession {
        if #available(iOS 26.0, *), SpeechTranscriber.isAvailable {
            return SpeechTranscriberSession(
                configuration: configuration,
                onEvent: onEvent,
                onAutoFinish: onAutoFinish,
                fallback: { LegacySFSpeechBackend().start(configuration: configuration, onEvent: onEvent, onAutoFinish: onAutoFinish) }
            )
        }
        return LegacySFSpeechBackend().start(configuration: configuration, onEvent: onEvent, onAutoFinish: onAutoFinish)
    }
}
#endif
