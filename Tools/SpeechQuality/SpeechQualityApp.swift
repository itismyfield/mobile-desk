import AVFAudio
import SwiftUI

@main
struct SpeechQualityApp: App {
    @State private var lab = SpeechLab()

    var body: some Scene {
        WindowGroup { SpeechQualityView(lab: lab) }
    }
}

@MainActor @Observable
final class SpeechLab {
    private static let runsKey = "speechQualityRuns"
    private static var launched = false

    let sentences: [SpeechSentence]
    private(set) var voices = SpeechLab.koreanVoices()
    var voiceID = "" { didSet { stop() } }
    private(set) var playingID: String?
    private(set) var failed = false
    private(set) var runs: [SpeechRun] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(runs), forKey: Self.runsKey) }
    }
    @ObservationIgnored private var synthesizer: AVSpeechSynthesizer?
    @ObservationIgnored private var playback: SpeechPlayback?
    private var waiting: [SpeechSentence] = []

    init() {
        guard let url = Bundle.main.url(forResource: "sentences", withExtension: "json"),
              let sentences = try? SpeechSentence.load(url) else { fatalError("sentences.json") }
        self.sentences = sentences
        runs = UserDefaults.standard.data(forKey: Self.runsKey)
            .flatMap { try? JSONDecoder().decode([SpeechRun].self, from: $0) } ?? []
    }

    let system = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
    let device: String = {
        #if targetEnvironment(simulator)
        return "Simulator"
        #else
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        #endif
    }()

    var report: String { runs.map { $0.markdown(sentences) }.joined(separator: "\n") }

    private var runIndex: Int? {
        runs.firstIndex { $0.voiceID == voiceID && $0.device == device && $0.system == system }
    }

    var results: [String: SpeechResult] { runIndex.map { runs[$0].results } ?? [:] }
    var unmeasured: [SpeechSentence] { sentences.filter { results[$0.id]?.startMilliseconds == nil } }

    func judge(_ id: String, _ change: (inout SpeechResult) -> Void) {
        guard let runIndex, var result = runs[runIndex].results[id] else { return }
        change(&result)
        runs[runIndex].results[id] = result
    }

    func refreshVoices() { voices = Self.koreanVoices() }

    private static func koreanVoices() -> [SpeechVoiceDescriptor] {
        SpeechVoiceCatalog.installed().voices.filter { $0.language.hasPrefix("ko") }
    }

    func playUnmeasured() {
        let next = unmeasured
        guard let first = next.first else { return }
        play(first)
        if playingID != nil { waiting = Array(next.dropFirst()) }
    }

    func play(_ sentence: SpeechSentence) {
        stop()
        failed = false
        let firstAfterLaunch = !Self.launched
        Self.launched = true
        let requested = ContinuousClock.now
        let utterance = SpeechVoice.chatUtterance(for: sentence.text,
                                                  settings: .init(preferredKoreanVoiceID: voiceID, speed: 1))
        guard let utterance, let voice = utterance.voice else { failed = true; return }
        let spoken = Self.spoken(voice)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, options: .mixWithOthers)
            try session.setActive(true)
        } catch { failed = true; return }
        let playback = SpeechPlayback(utterance, requested: requested) { [weak self] outcome in
            Task { @MainActor in
                self?.ended(sentence, spoken, outcome, firstAfterLaunch: firstAfterLaunch)
            }
        }
        let synthesizer = AVSpeechSynthesizer()
        synthesizer.usesApplicationAudioSession = true
        synthesizer.delegate = playback
        self.playback = playback
        self.synthesizer = synthesizer
        playingID = sentence.id
        synthesizer.speak(utterance)
    }

    func stop() {
        waiting = []
        playingID = nil
        playback = nil
        guard let synthesizer else { return }
        self.synthesizer = nil
        synthesizer.delegate = nil
        synthesizer.stopSpeaking(at: .immediate)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func ended(_ sentence: SpeechSentence, _ voice: SpokenVoice, _ outcome: SpeechPlayback.Outcome,
                       firstAfterLaunch: Bool) {
        guard playingID == sentence.id else { return }
        let next = waiting
        stop()
        guard outcome.finished else { return }
        let index = runIndex ?? runs.endIndex
        if index == runs.endIndex {
            let title = AVSpeechSynthesisVoice(identifier: voiceID).map { Self.spoken($0).title } ?? "Automatic voice"
            runs.append(SpeechRun(voiceID: voiceID, voiceTitle: title, device: device, system: system))
        }
        runs[index].heard(sentence.id, voice: voice, start: outcome.start, firstAfterLaunch: firstAfterLaunch)
        if let first = next.first {
            play(first)
            if playingID != nil { waiting = Array(next.dropFirst()) }
        }
    }

    private static func spoken(_ voice: AVSpeechSynthesisVoice) -> SpokenVoice {
        let quality = switch voice.quality {
        case .premium: "Premium"
        case .enhanced: "Enhanced"
        default: "Compact"
        }
        return SpokenVoice(name: voice.name, language: voice.language, quality: quality)
    }
}

struct SpeechQualityView: View {
    @Bindable var lab: SpeechLab
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack {
            List {
                setup
                ForEach(lab.sentences) { sentence in
                    Section { SentenceRow(lab: lab, sentence: sentence) }
                }
            }
            .listSectionSpacing(.compact)
            .navigationTitle("qualityTitle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: lab.report) {
                        Label("qualityShare", systemImage: "square.and.arrow.up")
                    }
                    .disabled(lab.runs.isEmpty)
                }
            }
        }
        .onChange(of: phase) { if phase == .active { lab.refreshVoices() } else { lab.stop() } }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                == AVAudioSession.InterruptionType.began.rawValue { lab.stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { note in
            if note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { lab.stop() }
        }
    }

    private var setup: some View {
        Section {
            LabeledContent("qualityDevice") { Text(verbatim: "\(lab.device) · \(lab.system)") }
            Picker("qualityVoice", selection: $lab.voiceID) {
                Text("qualityVoiceAutomatic").tag("")
                ForEach(lab.voices, id: \.identifier) { voice in
                    switch voice.quality {
                    case .premium: Text("qualityVoicePremium \(voice.name)").tag(voice.identifier)
                    case .enhanced: Text("qualityVoiceEnhanced \(voice.name)").tag(voice.identifier)
                    case .default: Text("qualityVoiceCompact \(voice.name)").tag(voice.identifier)
                    }
                }
            }
            .accessibilityIdentifier("qualityVoice")
            LabeledContent("qualityMeasured") {
                Text(verbatim: "\(lab.sentences.count - lab.unmeasured.count)/\(lab.sentences.count)")
                    .accessibilityIdentifier("measuredCount")
            }
            Button(lab.playingID == nil ? "qualityPlayRest" : "qualityStop") {
                if lab.playingID == nil { lab.playUnmeasured() } else { lab.stop() }
            }
            .disabled(lab.playingID == nil && lab.unmeasured.isEmpty)
            .accessibilityIdentifier("qualityPlayRest")
            if lab.failed { Text("qualityFailed").foregroundStyle(.red) }
        } footer: {
            Text("qualityHelp")
        }
    }
}

private struct SentenceRow: View {
    let lab: SpeechLab
    let sentence: SpeechSentence

    var body: some View {
        let result = lab.results[sentence.id]
        let playing = lab.playingID == sentence.id
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: sentence.text).font(.headline)
            Text(verbatim: sentence.reading).font(.subheadline).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        Button {
            if playing { lab.stop() } else { lab.play(sentence) }
        } label: {
            Label(playing ? "qualityStop" : "qualityPlay", systemImage: playing ? "stop.fill" : "play.fill")
        }
        .accessibilityIdentifier("qualityPlay-\(sentence.id)")
        if let result {
            VStack(alignment: .leading, spacing: 4) {
                if let start = result.startMilliseconds { Text("qualityStart \(start)") }
                else { Text("qualityStartMissing") }
                Text(verbatim: "\(result.voice.name) (\(result.voice.language))")
                    .foregroundStyle(result.voice.language.hasPrefix("ko") ? Color.secondary : Color.red)
            }
            .font(.footnote)
            .monospacedDigit()
            Picker("qualityVerdict", selection: Binding(get: { result.verdict }, set: { verdict in
                lab.judge(sentence.id) { $0.verdict = verdict }
            })) {
                Text("qualityUnchecked").tag(SpeechResult.Verdict?.none)
                Text("qualityCorrect").tag(SpeechResult.Verdict?.some(.correct))
                Text("qualityWrong").tag(SpeechResult.Verdict?.some(.wrong))
            }
            .accessibilityIdentifier("qualityVerdict-\(sentence.id)")
            if result.verdict == .wrong {
                TextField("qualityErrors", text: Binding(get: { result.errors }, set: { errors in
                    lab.judge(sentence.id) { $0.errors = errors }
                }), axis: .vertical)
                .accessibilityIdentifier("qualityErrors-\(sentence.id)")
            }
        }
    }
}
