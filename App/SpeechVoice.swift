import Foundation

#if canImport(AVFAudio)
import AVFAudio
import NaturalLanguage
#endif

private struct VoiceLanguage: Equatable, Sendable {
    let tag: String
    let code: String

    init(_ identifier: String) {
        tag = SpeechLocale.normalize(identifier)
        code = String(tag.prefix { $0 != "-" })
    }
}

struct SpeechVoiceDescriptor: Equatable, Sendable {
    enum Quality: Int, Sendable {
        case `default`, enhanced, premium
    }

    let identifier: String
    let name: String
    let language: String
    let quality: Quality
    let isPersonalVoice: Bool
    let isNoveltyVoice: Bool

    init(identifier: String, name: String, language: String, quality: Quality,
         isPersonalVoice: Bool = false, isNoveltyVoice: Bool = false) {
        self.identifier = identifier
        self.name = name
        self.language = language
        self.quality = quality
        self.isPersonalVoice = isPersonalVoice
        self.isNoveltyVoice = isNoveltyVoice
    }

    fileprivate var isLegacy: Bool {
        let id = identifier.lowercased()
        return isNoveltyVoice || id.contains("com.apple.speech.synthesis.voice.") || id.contains("eloquence")
    }
}

struct VoiceQualityAdvisory: Equatable, Sendable {
    let recommendsEnhancedDownload: Bool
}

struct SpeechVoiceCatalog: Equatable, Sendable {
    let voices: [SpeechVoiceDescriptor]

    func select(language: String, preferredID: String? = nil,
                preferredLanguages: [String] = []) -> SpeechVoiceDescriptor? {
        let requested = VoiceLanguage(language)
        guard !requested.code.isEmpty, requested.code != "und", requested.code != "zxx" else { return nil }
        var target = requested
        if requested.tag == requested.code {
            target = preferredLanguages.lazy.map(VoiceLanguage.init).first {
                $0.code == requested.code && $0.tag != $0.code
            } ?? requested
        }

        let locale = Locale.Language(identifier: target.tag)
        let maximal = locale.maximalIdentifier
        let representative = Locale.Language(identifier: target.code).maximalIdentifier
        var best: SpeechVoiceDescriptor?
        var bestRank: (Int, Int, Int, Int, String, String)?
        for voice in voices {
            let candidate = VoiceLanguage(voice.language)
            guard candidate.code == target.code else { continue }
            if voice.identifier == preferredID { return voice }
            guard !voice.isPersonalVoice else { continue }

            let match: Int
            let candidateLocale = Locale.Language(identifier: candidate.tag)
            let candidateMaximal = candidateLocale.maximalIdentifier
            if candidate.tag == target.tag {
                match = 0
            } else if candidateMaximal == maximal {
                match = 1
            } else if candidateLocale.script == locale.script {
                match = candidateMaximal == representative ? 2 : 3
            } else {
                match = 4
            }
            let name = voice.name.lowercased()
            let preferredName = target.code == "ko" && ["yuna", "sora", "유나", "소라"].contains(name)
            let legacy = voice.isLegacy ? 1 : 0
            let quality = -voice.quality.rawValue
            let rank = (requested.tag == "ko" ? legacy : match, quality, requested.tag == "ko" ? match : legacy,
                        preferredName ? 0 : 1, name, voice.identifier)
            if let bestRank, bestRank <= rank { continue }
            best = voice
            bestRank = rank
        }
        return best
    }

    func advisory(for selected: SpeechVoiceDescriptor?) -> VoiceQualityAdvisory {
        guard let selected, selected.quality == .default, !selected.isPersonalVoice,
              VoiceLanguage(selected.language).code == "ko" else {
            return VoiceQualityAdvisory(recommendsEnhancedDownload: false)
        }
        let upgraded = voices.contains {
            !$0.isPersonalVoice && $0.quality != .default && VoiceLanguage($0.language).code == "ko"
        }
        return VoiceQualityAdvisory(recommendsEnhancedDownload: !upgraded)
    }
}

enum SpokenTextFormatter {
    private static let replacements: [(NSRegularExpression, String)] = [
        (#"(?ms)```.*?(?:```|\z)|^\h*~~~.*?(?:^\h*~~~|\z)"#, " "),
        (#"!?\[([^\[\]\r\n]*)\]\((?:[^()\r\n]|\([^()\r\n]*\))*\)"#, "$1"),
        (#"(?i)(?:[:：]\h*)?[<(]?(?:https?:[/]{2}|www\.)(?:[^\s<>()]|\([^\s()]*\))+(?<![.,!?;:。！？…])[>)]?"#, " "),
        (#"\p{Extended_Pictographic}[\p{Emoji_Modifier}\x{FE0F}\x{200D}]*|[0-9#*]\x{FE0F}?\x{20E3}"#, " "),
        (#"(?m)^\h*(?:>\h*)+"#, ""),
        (#"(?m)^\h*(?:[-+*•]|\d{1,3}[.)])\h+"#, ""),
        (#"(?<=\d)(\h*)\*(?=\h*\d)"#, "$1×"),
        (#"(?<![\p{L}\p{N}_])_{1,2}([^_\r\n]+)_{1,2}"#, "$1"),
        (#"[*`]+|(?<![\p{L}\p{N}])#+|_{2,}|~{2,}|-{3,}|={3,}"#, ""),
        (#"\h{2,}|\t"#, " "),
        (#" (?=[.,!?;:。！？…](?:\s|\z))"#, "")
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    static func format(_ text: String) -> String {
        var cleaned = text
        for (expression, replacement) in replacements {
            cleaned = expression.stringByReplacingMatches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned),
                                                          withTemplate: replacement)
        }

        var result = ""
        for raw in cleaned.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            if !result.isEmpty { result += " " }
            result += line
            if let last = line.last, !".,!?;:…。！？、，”’\"»".contains(last) {
                result += "."
            }
        }
        return result
    }
}

struct SpeechTuning: Equatable, Sendable {
    let rateMultiplier: Float
    let pitchMultiplier: Float
    let trailingPause: TimeInterval

    init(language: String, speed: Float = 1) {
        let speed = speed.isNaN ? 1 : min(1.35, max(0.75, speed))
        switch VoiceLanguage(language).code {
        case "ko":
            rateMultiplier = 0.96 * speed
            pitchMultiplier = 1.02
            trailingPause = 0.18
        case "ja", "zh":
            rateMultiplier = 0.98 * speed
            pitchMultiplier = 1
            trailingPause = 0.16
        default:
            rateMultiplier = speed
            pitchMultiplier = 1
            trailingPause = 0.12
        }
    }
}

struct SpeechVoice: Equatable, Sendable {
    struct Settings: Sendable {
        let preferredKoreanVoiceID: String?
        let speed: Float

        init(preferredKoreanVoiceID: String?, speed: Float) {
            self.preferredKoreanVoiceID = preferredKoreanVoiceID
            self.speed = speed
        }

        init(defaults: UserDefaults = .standard) {
            preferredKoreanVoiceID = defaults.string(forKey: "preferredKoreanVoiceID")
            speed = (defaults.object(forKey: "speechRateMultiplier") as? NSNumber)?.floatValue ?? 1
        }
    }

    let text: String
    let voice: SpeechVoiceDescriptor
    let tuning: SpeechTuning

    init?(text: String, language: String, catalog: SpeechVoiceCatalog, preferredID: String? = nil,
          preferredLanguages: [String] = [], speed: Float = 1) {
        self.init(spokenText: SpokenTextFormatter.format(text), language: language, catalog: catalog,
                  preferredID: preferredID, preferredLanguages: preferredLanguages, speed: speed)
    }

    init?(spokenText: String, language: String, catalog: SpeechVoiceCatalog, settings: Settings) {
        let korean = VoiceLanguage(language).code == "ko"
        self.init(spokenText: spokenText, language: korean ? "ko" : language, catalog: catalog,
                  preferredID: korean ? settings.preferredKoreanVoiceID : nil,
                  preferredLanguages: [language] + Locale.preferredLanguages, speed: settings.speed)
    }

    init?(spokenText: String, language: String, catalog: SpeechVoiceCatalog, preferredID: String?,
          preferredLanguages: [String], speed: Float) {
        guard !spokenText.isEmpty, let selected = catalog.select(language: language, preferredID: preferredID,
                                                                preferredLanguages: preferredLanguages) else { return nil }
        text = spokenText
        voice = selected
        tuning = SpeechTuning(language: selected.language, speed: speed)
    }
}

#if canImport(AVFAudio)
@available(iOS 17.0, macOS 14.0, *)
extension SpeechVoiceCatalog {
    @MainActor
    static func installed() -> SpeechVoiceCatalog {
        SpeechVoiceCatalog(voices: AVSpeechSynthesisVoice.speechVoices().map { voice in
            let quality: SpeechVoiceDescriptor.Quality
            switch voice.quality {
            case .premium: quality = .premium
            case .enhanced: quality = .enhanced
            default: quality = .default
            }
            return SpeechVoiceDescriptor(identifier: voice.identifier, name: voice.name, language: voice.language,
                                         quality: quality, isPersonalVoice: voice.voiceTraits.contains(.isPersonalVoice),
                                         isNoveltyVoice: voice.voiceTraits.contains(.isNoveltyVoice))
        })
    }
}

extension SpeechVoice {
    @available(iOS 17.0, macOS 14.0, *)
    @MainActor
    static func utterance(for rawText: String, language: String? = nil,
                          settings: Settings = Settings()) -> AVSpeechUtterance? {
        let spoken = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return nil }
        let target = language ?? detectedLanguage(for: spoken)
        let speech = SpeechVoice(spokenText: spoken, language: target, catalog: .installed(), settings: settings)
        if let utterance = speech?.utterance() { return utterance }
        return makeUtterance(text: spoken, voice: AVSpeechSynthesisVoice(language: target),
                             tuning: SpeechTuning(language: target, speed: settings.speed))
    }

    @available(iOS 17.0, macOS 14.0, *)
    @MainActor
    static func chatUtterance(for text: String, settings: Settings = Settings()) -> AVSpeechUtterance? {
        let spoken = SpokenTextFormatter.format(text)
        return SpeechVoice(spokenText: spoken, language: detectedLanguage(for: spoken), catalog: .installed(),
                           settings: settings)?.utterance()
    }

    @MainActor
    private static func detectedLanguage(for text: String) -> String {
        if text.range(of: #"\p{script=Hangul}"#, options: .regularExpression) != nil { return "ko" }
        return NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue
            ?? AVSpeechSynthesisVoice.currentLanguageCode()
    }

    @MainActor
    func utterance() -> AVSpeechUtterance? {
        guard let installed = AVSpeechSynthesisVoice(identifier: voice.identifier) else { return nil }
        return Self.makeUtterance(text: text, voice: installed, tuning: tuning)
    }

    @MainActor
    private static func makeUtterance(text: String, voice: AVSpeechSynthesisVoice?,
                                      tuning: SpeechTuning) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * tuning.rateMultiplier
        utterance.pitchMultiplier = tuning.pitchMultiplier
        utterance.postUtteranceDelay = tuning.trailingPause
        #if MOBILE_DESK_DEVICE_CHECK
        utterance.volume = 0
        #endif
        return utterance
    }
}
#endif
