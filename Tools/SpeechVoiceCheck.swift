import Foundation
#if canImport(AVFAudio)
import AVFAudio
#endif

enum SpeechVoiceCheck {
    @MainActor
    static func run() {
        let first = NSObject(), second = NSObject(), unknown = NSObject()
        var queue = SpeechPlaybackQueue()
        precondition(queue.isEmpty && !queue.clear())
        queue.add(ObjectIdentifier(first))
        queue.add(ObjectIdentifier(second))
        precondition(!queue.endedLast(ObjectIdentifier(first)) && !queue.isEmpty)
        precondition(!queue.endedLast(ObjectIdentifier(unknown)))
        precondition(queue.endedLast(ObjectIdentifier(second)) && queue.isEmpty)
        queue.add(ObjectIdentifier(first))
        precondition(queue.clear() && queue.isEmpty)
        queue.add(ObjectIdentifier(second))
        precondition(!queue.endedLast(ObjectIdentifier(first)) && !queue.isEmpty)

        typealias Voice = SpeechVoiceDescriptor
        let compact = Voice(identifier: "compact", name: "Yuna", language: "ko-KR", quality: .default)
        let enhanced = Voice(identifier: "enhanced", name: "Yuna", language: "ko-KR", quality: .enhanced)
        let premium = Voice(identifier: "premium", name: "Sora", language: "ko_KR", quality: .premium)
        let other = Voice(identifier: "north", name: "Ara", language: "ko-KP", quality: .premium)
        let english = Voice(identifier: "us", name: "Alex", language: "en-US", quality: .premium)
        let british = Voice(identifier: "gb", name: "Daniel", language: "en-GB", quality: .default)
        let catalog = SpeechVoiceCatalog(voices: [compact, enhanced, other, english, british, premium])

        precondition(catalog.select(language: "ko-KR") == premium)
        precondition(SpeechVoiceCatalog(voices: [compact, enhanced]).select(language: "ko") == enhanced)
        precondition(SpeechVoiceCatalog(voices: [other, compact]).select(language: "KO_kr") == compact)
        precondition(SpeechVoiceCatalog(voices: [other]).select(language: "ko-KR") == other)
        precondition(catalog.select(language: "ko-KR", preferredID: "compact") == compact)
        precondition(catalog.select(language: "ko-KR", preferredID: "north") == other)
        precondition(catalog.select(language: "ko-KR", preferredID: "removed") == premium)
        precondition(catalog.select(language: "en", preferredID: "premium") == english)
        precondition(catalog.select(language: "en", preferredLanguages: ["ko-KR", "en_GB"]) == british)
        precondition(catalog.select(language: "en-AU") == english)
        precondition(catalog.select(language: "ja-JP") == nil)
        precondition(catalog.select(language: "") == nil)
        precondition(SpeechVoiceCatalog(voices: []).select(language: "ko") == nil)

        let us = Voice(identifier: "us", name: "Alex", language: "en-US", quality: .default)
        let uk = Voice(identifier: "gb", name: "Daniel", language: "en-GB", quality: .premium)
        let cn = Voice(identifier: "cn", name: "Li", language: "zh-CN", quality: .default)
        let tw = Voice(identifier: "tw", name: "Yu", language: "zh-TW", quality: .default)
        let hk = Voice(identifier: "hk", name: "An", language: "zh-HK", quality: .premium)
        let regions = SpeechVoiceCatalog(voices: [uk, us, hk, cn, tw])
        precondition(regions.select(language: "en", preferredLanguages: ["en-KR"]) == us)
        precondition(regions.select(language: "zh-Hans") == cn)
        precondition(regions.select(language: "zh-Hant") == tw)
        precondition(regions.select(language: "zh", preferredLanguages: ["zh_Hant"]) == tw)

        let regular = Voice(identifier: "regular", name: "Zoe", language: "ko-KR", quality: .enhanced)
        let legacy = Voice(identifier: "com.apple.speech.synthesis.voice.A", name: "A", language: "ko-KR", quality: .enhanced)
        let eloquence = Voice(identifier: "com.apple.Eloquence.B", name: "B", language: "ko-KR", quality: .enhanced)
        let novelty = Voice(identifier: "fun", name: "C", language: "ko-KR", quality: .enhanced, isNoveltyVoice: true)
        let personal = Voice(identifier: "mine", name: "Me", language: "ko-KR", quality: .premium, isPersonalVoice: true)
        let alternatives = SpeechVoiceCatalog(voices: [legacy, eloquence, novelty, personal, regular])
        precondition(alternatives.select(language: "ko") == regular)
        precondition(alternatives.select(language: "ko", preferredID: "mine") == personal)
        precondition(SpeechVoiceCatalog(voices: [personal]).select(language: "ko") == nil)
        precondition(SpeechVoiceCatalog(voices: [legacy, compact]).select(language: "ko") == compact)
        precondition(SpeechVoiceCatalog(voices: [legacy]).select(language: "ko") == legacy)
        precondition(SpeechVoiceCatalog(voices: [other, compact]).select(language: "ko") == other)
        let ara = Voice(identifier: "ara", name: "Ara", language: "ko-KR", quality: .enhanced)
        precondition(SpeechVoiceCatalog(voices: [ara, enhanced]).select(language: "ko") == enhanced)
        let tie = Voice(identifier: "a", name: "Yuna", language: "ko-KR", quality: .enhanced)
        precondition(SpeechVoiceCatalog(voices: [enhanced, tie]).select(language: "ko") == tie)
        precondition(SpeechVoiceCatalog(voices: [tie, enhanced]).select(language: "ko") == tie)

        let basic = SpeechVoiceCatalog(voices: [compact, english, personal])
        precondition(basic.advisory(for: basic.select(language: "ko")).recommendsEnhancedDownload)
        precondition(!catalog.advisory(for: compact).recommendsEnhancedDownload)
        precondition(!catalog.advisory(for: premium).recommendsEnhancedDownload)
        precondition(!catalog.advisory(for: british).recommendsEnhancedDownload)
        precondition(!catalog.advisory(for: nil).recommendsEnhancedDownload)

        let url = "https:" + String(repeating: "/", count: 2) + "example.org"
        let format = SpokenTextFormatter.format
        precondition(format("2026. 12. 29. 배포 완료") == "2026. 12. 29. 배포 완료.")
        precondition(format("> > 123) 12. 29. 배포\n1. 확인") == "12. 29. 배포. 확인.")
        precondition(format("2*3=6, 3 * 4, **50%**, **3**") == "2×3=6, 3 × 4, 50%, 3.")
        precondition(format("폴더의 .env 파일이 좋아요 ?") == "폴더의 .env 파일이 좋아요?")
        precondition(format("### _제목_ ###\n- C#과 user_id\n참고: \(url).") == "제목. C#과 user_id. 참고.")
        precondition(format("~~~python\nprint(1)\n~~~\n계속합니다") == "계속합니다.")
        precondition(format("## **업데이트**\n- `Swift 6` 적용\n• API 확인") == "업데이트. Swift 6 적용. API 확인.")
        precondition(format("전체 [문서](\(url)/a_(b))를 보세요.") == "전체 문서를 보세요.")
        precondition(format("참고 \(url)/a?q=1#part, 다음 단계") == "참고, 다음 단계.")
        precondition(format("\(url.uppercased())\n<\(url)>") == "")
        precondition(format("예시입니다\n```swift\nprint(123)\n```\n마쳤어요!") == "예시입니다. 마쳤어요!")
        precondition(format("앞 ```skip``` 뒤") == "앞 뒤.")
        precondition(format("```unclosed\n내용") == "")
        precondition(format("좋아요 ?\r\n---\n===\n  네\t  좋아요!") == "좋아요? 네 좋아요!")
        precondition(format("버전 3.14, 50% 완료…\n계속할까요?") == "버전 3.14, 50% 완료… 계속할까요?")
        precondition(format("  \n\t") == "")
        precondition(format("") == "")
        precondition(format("😄✨\n** !!! ---") == "")
        precondition(format("1️⃣ 2️⃣") == "")

        let ko = SpeechTuning(language: "ko")
        precondition(ko == SpeechTuning(language: "KO_kr", speed: .nan))
        precondition(SpeechTuning(language: "ko", speed: 0).rateMultiplier == ko.rateMultiplier * 0.75)
        precondition(SpeechTuning(language: "ko", speed: 2).rateMultiplier == ko.rateMultiplier * 1.35)
        precondition(ko.trailingPause > SpeechTuning(language: "en").trailingPause)
        let speech = SpeechVoice(text: "**안녕하세요**", language: "ko-KR", catalog: catalog)
        precondition(speech?.text == "안녕하세요." && speech?.voice == premium && speech?.tuning == ko)
        for raw in ["✨", "!!!", url, "```swift\nprint(123)\n```"] {
            precondition(format(raw).isEmpty)
            precondition(SpeechVoice(text: " \n\(raw)\t ", language: "ko", catalog: catalog) == nil)
            #if canImport(AVFAudio)
            if #available(iOS 17.0, macOS 14.0, *) {
                precondition(SpeechVoice.utterance(for: " \n\(raw)\t ", language: "ko")?.speechString == raw)
            }
            #endif
        }
        precondition(SpeechVoice(text: " \n\t", language: "ko", catalog: catalog) == nil)
        precondition(SpeechVoice(text: "Hola", language: "es", catalog: catalog) == nil)

        let suite = "SpeechVoiceCheck.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func configured(_ language: String = "ko-KR") -> SpeechVoice? {
            SpeechVoice(spokenText: "테스트", language: language, catalog: catalog,
                        settings: .init(defaults: defaults))
        }
        precondition(configured()?.voice == premium && configured()?.tuning == ko)
        defaults.set(compact.identifier, forKey: "preferredKoreanVoiceID")
        defaults.set(1.2, forKey: "speechRateMultiplier")
        precondition(configured()?.voice == compact)
        precondition(configured()?.tuning == SpeechTuning(language: "ko", speed: 1.2))
        precondition(configured("en-US")?.voice == english)
        for id in ["", "removed", "us"] {
            defaults.set(id, forKey: "preferredKoreanVoiceID")
            precondition(configured()?.voice == premium)
        }

        #if canImport(AVFAudio)
        if #available(iOS 17.0, macOS 14.0, *) {
            let installed = SpeechVoiceCatalog.installed()
            precondition(SpeechVoice.utterance(for: " \(url) ", language: "ko")?.speechString == url)
            if let korean = installed.select(language: "ko") {
                defaults.set(korean.identifier, forKey: "preferredKoreanVoiceID")
                let utterance = SpeechVoice.utterance(for: "API 확인", settings: .init(defaults: defaults))
                precondition(utterance?.voice?.identifier == korean.identifier)
                precondition(utterance?.rate == AVSpeechUtteranceDefaultSpeechRate * ko.rateMultiplier * 1.2)
            }
            let plain = SpeechVoice.Settings(preferredKoreanVoiceID: nil, speed: 1)
            let koreanVoice = installed.select(language: "ko")
            let mixed = [
                "회의는 오후 3시 30분에 시작합니다.",
                "Xcode 27.3과 Swift 6으로 빌드했습니다.",
                "iPhone 17 Pro와 iPad mini를 연결하세요.",
                "Mobile Desk의 Catch-Up 카드 3개를 확인해 주세요.",
                "Tailscale VPN이 꺼져 있습니다.",
                "PR #46을 merge하기 전에 review해 주세요.",
                "README.md와 project.yml을 고쳤습니다.",
                "Release build passed, 이제 배포해도 됩니다.",
                "GitHub Actions에서 Swift 6 빌드가 실패했습니다.",
                "OAuth token을 refresh한 뒤 다시 로그인하세요."
            ]
            for text in mixed {
                let chat = SpeechVoice.chatUtterance(for: text, settings: plain)
                precondition(chat?.voice?.identifier == koreanVoice?.identifier, "Chat must read in Korean: \(text)")
                guard let koreanVoice else { continue }
                let call = SpeechVoice.utterance(for: text, settings: plain)
                precondition(call?.voice?.identifier == koreanVoice.identifier, "Calls must read in Korean: \(text)")
            }
            for (text, language) in [
                ("Your message is ready for review.", "en"),
                ("Votre message est prêt à être relu avant demain matin.", "fr"),
                ("「メッセージ」を開いて、内容を確認してください。", "ja"),
                ("请打开消息，确认内容。", "zh-Hans")
            ] {
                let expected = installed.select(language: language, preferredLanguages: Locale.preferredLanguages)
                let chat = SpeechVoice.chatUtterance(for: text, settings: plain)
                precondition(chat?.voice?.identifier == expected?.identifier, "Chat must read in \(language): \(text)")
                guard let expected else { continue }
                let call = SpeechVoice.utterance(for: text, settings: plain)
                precondition(call?.voice?.identifier == expected.identifier, "Calls must read in \(language): \(text)")
            }
            guard let voice = installed.select(language: "ko") ?? installed.select(language: "en") else {
                preconditionFailure("No Korean or English voice installed")
            }
            let rates = AVSpeechUtteranceMinimumSpeechRate...AVSpeechUtteranceMaximumSpeechRate
            for speed: Float in [-.infinity, 0, 1, 5, .infinity, .nan] {
                guard let speech = SpeechVoice(text: "테스트", language: voice.language, catalog: installed,
                                               preferredID: voice.identifier, speed: speed),
                      let utterance = speech.utterance() else { preconditionFailure("Missing utterance") }
                #if MOBILE_DESK_DEVICE_CHECK
                precondition(utterance.volume == 0)
                #else
                precondition(utterance.volume == 1)
                #endif
                precondition(rates.contains(utterance.rate))
                precondition((0.5...2.0).contains(utterance.pitchMultiplier))
                precondition(utterance.rate == AVSpeechUtteranceDefaultSpeechRate * speech.tuning.rateMultiplier)
                precondition(utterance.pitchMultiplier == speech.tuning.pitchMultiplier)
                precondition(utterance.postUtteranceDelay == speech.tuning.trailingPause)
            }
        }
        #endif
    }
}

#if SPEECH_VOICE_CHECK
@main
private enum SpeechVoiceCheckRunner {
    static func main() {
        SpeechVoiceCheck.run()
        print("SpeechVoiceCheck passed")
    }
}
#endif
