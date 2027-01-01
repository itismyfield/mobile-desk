import XCTest
#if canImport(AVFAudio)
import AVFAudio
#endif
@testable import MobileDesk

final class SpeechVoiceTests: XCTestCase {
    private typealias Descriptor = SpeechVoiceDescriptor
    private let compact = Descriptor(identifier: "compact", name: "Yuna", language: "ko-KR", quality: .default)
    private let enhanced = Descriptor(identifier: "enhanced", name: "Yuna", language: "ko-KR", quality: .enhanced)
    private let premium = Descriptor(identifier: "premium", name: "Sora", language: "ko_KR", quality: .premium)
    private let english = Descriptor(identifier: "us", name: "Alex", language: "en-US", quality: .default)

    func testQualityPriorityIsIndependentOfInstallationOrder() {
        for voices in [[premium, enhanced, compact], [compact, enhanced, premium]] {
            XCTAssertEqual(SpeechVoiceCatalog(voices: voices).select(language: "ko-KR"), premium)
        }
        XCTAssertEqual(SpeechVoiceCatalog(voices: [compact, enhanced]).select(language: "ko"), enhanced)
    }

    func testExactLocaleThenSameLanguageThenNoMatch() {
        let regional = Descriptor(identifier: "regional", name: "Ara", language: "ko-KP", quality: .premium)
        let catalog = SpeechVoiceCatalog(voices: [regional, compact, english])
        XCTAssertEqual(catalog.select(language: "KO_kr@calendar=gregorian"), compact)
        XCTAssertEqual(catalog.select(language: "ko-KR", preferredID: "regional"), regional)
        XCTAssertEqual(SpeechVoiceCatalog(voices: [regional]).select(language: "ko-KR"), regional)
        XCTAssertNil(catalog.select(language: "ja-JP", preferredID: "us"))
        XCTAssertNil(catalog.select(language: ""))
        XCTAssertNil(SpeechVoiceCatalog(voices: []).select(language: "ko"))
    }

    func testLanguageOnlyRequestsCanUsePreferredRegionOrScript() {
        let uk = Descriptor(identifier: "uk", name: "Daniel", language: "en-GB", quality: .premium)
        let hans = Descriptor(identifier: "cn", name: "Li", language: "zh-Hans-CN", quality: .premium)
        let hant = Descriptor(identifier: "tw", name: "Yu", language: "zh-Hant-TW", quality: .enhanced)
        let catalog = SpeechVoiceCatalog(voices: [english, uk, hans, hant])
        XCTAssertEqual(catalog.select(language: "en", preferredLanguages: ["ko-KR", "en_US"]), english)
        XCTAssertEqual(catalog.select(language: "en-GB", preferredLanguages: ["en-US"]), uk)
        XCTAssertEqual(catalog.select(language: "zh_Hant"), hant)
        XCTAssertEqual(catalog.select(language: "zh", preferredLanguages: ["zh-Hans"]), hans)
    }

    func testRepresentativeRegionBeatsUnrelatedPremiumVoices() {
        let uk = Descriptor(identifier: "uk", name: "Daniel", language: "en-GB", quality: .premium)
        let cn = Descriptor(identifier: "cn", name: "Li", language: "zh-CN", quality: .default)
        let tw = Descriptor(identifier: "tw", name: "Yu", language: "zh-TW", quality: .default)
        let hk = Descriptor(identifier: "hk", name: "An", language: "zh-HK", quality: .premium)
        let catalog = SpeechVoiceCatalog(voices: [uk, english, hk, tw, cn])
        XCTAssertEqual(catalog.select(language: "en", preferredLanguages: ["en-KR"]), english)
        XCTAssertEqual(catalog.select(language: "zh-Hans"), cn)
        XCTAssertEqual(catalog.select(language: "zh-Hant"), tw)
        XCTAssertEqual(catalog.select(language: "zh", preferredLanguages: ["zh_Hant"]), tw)
        XCTAssertEqual(catalog.select(language: "zh-Hant-HK"), hk)
    }

    func testSavedIdentifierMustStillExistAndMatchTheLanguage() {
        let catalog = SpeechVoiceCatalog(voices: [premium, compact, english])
        XCTAssertEqual(catalog.select(language: "ko", preferredID: "compact"), compact)
        XCTAssertEqual(catalog.select(language: "ko", preferredID: "removed"), premium)
        XCTAssertEqual(catalog.select(language: "ko", preferredID: "us"), premium)
    }

    func testLegacyAndNoveltyVoicesLoseTiesEvenWithEarlierNames() {
        let standard = Descriptor(identifier: "regular", name: "Zoe", language: "en-US", quality: .default)
        for id in ["com.apple.speech.synthesis.voice.A", "com.apple.Eloquence.B", "novelty"] {
            let old = Descriptor(identifier: id, name: "Aaron", language: "en-US", quality: .default,
                                 isNoveltyVoice: id == "novelty")
            let catalog = SpeechVoiceCatalog(voices: [old, standard])
            XCTAssertEqual(catalog.select(language: "en"), standard)
            XCTAssertEqual(catalog.select(language: "en", preferredID: id), old)
        }
    }

    func testKoreanNamesAndIdentifiersBreakQualityTies() {
        let ara = Descriptor(identifier: "ara", name: "Ara", language: "ko-KR", quality: .enhanced)
        let tie = Descriptor(identifier: "a", name: "Yuna", language: "ko-KR", quality: .enhanced)
        for voices in [[enhanced, tie, ara], [ara, tie, enhanced]] {
            XCTAssertEqual(SpeechVoiceCatalog(voices: voices).select(language: "ko"), tie)
        }
    }

    func testPersonalVoiceRequiresExplicitSelection() {
        let personal = Descriptor(identifier: "mine", name: "Me", language: "ko-KR", quality: .premium,
                                  isPersonalVoice: true)
        let catalog = SpeechVoiceCatalog(voices: [personal, compact])
        XCTAssertEqual(catalog.select(language: "ko"), compact)
        XCTAssertEqual(catalog.select(language: "ko", preferredID: "mine"), personal)
        XCTAssertTrue(catalog.advisory(for: compact).recommendsEnhancedDownload)
        XCTAssertNil(SpeechVoiceCatalog(voices: [personal]).select(language: "ko"))
    }

    func testDownloadAdviceRequiresCompactOnlyKorean() {
        let basic = SpeechVoiceCatalog(voices: [compact, english])
        XCTAssertTrue(basic.advisory(for: basic.select(language: "ko")).recommendsEnhancedDownload)
        XCTAssertFalse(basic.advisory(for: english).recommendsEnhancedDownload)
        XCTAssertFalse(basic.advisory(for: nil).recommendsEnhancedDownload)
        for upgrade in [enhanced, premium] {
            let catalog = SpeechVoiceCatalog(voices: [compact, upgrade])
            XCTAssertFalse(catalog.advisory(for: upgrade).recommendsEnhancedDownload)
            XCTAssertFalse(catalog.advisory(for: compact).recommendsEnhancedDownload)
        }
    }

    func testMixedMarkdownPreservesNumbersAndAttachedParticles() {
        let raw = "## **배포 안내**\r\n---\n- `Swift 6`과 API 3.14\n• 50%   완료!\n===\n오늘 시작해요"
        XCTAssertEqual(SpokenTextFormatter.format(raw), "배포 안내. Swift 6과 API 3.14. 50% 완료! 오늘 시작해요.")
    }

    func testListMarkerIsRemovedOnlyOnceAfterNestedQuotes() {
        let raw = "2026. 12. 29. 배포 완료\n> > 123) 12. 29. 배포\n1. 확인"
        XCTAssertEqual(SpokenTextFormatter.format(raw), "2026. 12. 29. 배포 완료. 12. 29. 배포. 확인.")
    }

    func testMultiplicationAndNumericEmphasis() {
        let raw = "2*3=6, 3 * 4, **50%**, **3**"
        XCTAssertEqual(SpokenTextFormatter.format(raw), "2×3=6, 3 × 4, 50%, 3.")
    }

    func testDotfileKeepsItsLeadingSpace() {
        XCTAssertEqual(SpokenTextFormatter.format("폴더의 .env 파일이 좋아요 ?"), "폴더의 .env 파일이 좋아요?")
    }

    func testLinksKeepLabelsAndRawAddressesAreOmitted() {
        let raw = "[문서](https://example.org/a_(b))를 보세요.\n참고 https://example.org?q=a#b, 다음 항목"
        XCTAssertEqual(SpokenTextFormatter.format(raw), "문서를 보세요. 참고, 다음 항목.")
        XCTAssertEqual(SpokenTextFormatter.format("<HTTPS://example.org>\nwww.example.org"), "")
    }

    func testHeadingAndEmphasisMarkersPreserveTechnicalTerms() {
        let raw = "### _제목_ ###\n- C#과 user_id\n참고: https://example.org."
        XCTAssertEqual(SpokenTextFormatter.format(raw), "제목. C#과 user_id. 참고.")
    }

    func testFencedCodeIsSkippedIncludingUnfinishedStreamingReply() {
        let raw = "먼저\n```swift\nprint(123)\n```\n다음 ```var x = 1``` 단계\n```python\nunfinished"
        XCTAssertEqual(SpokenTextFormatter.format(raw), "먼저. 다음 단계.")
    }

    func testLinePausesRespectExistingPunctuation() {
        let raw = "안녕하세요\n\n준비됐나요 ?\n네,\t\n진행할게요…\n完成。"
        let spoken = "안녕하세요. 준비됐나요? 네, 진행할게요… 完成。"
        XCTAssertEqual(SpokenTextFormatter.format(raw), spoken)
        XCTAssertEqual(SpokenTextFormatter.format(spoken), spoken)
    }

    func testNoSpeechForEmptyOrSymbolOnlyInput() {
        let catalog = SpeechVoiceCatalog(voices: [premium])
        for raw in ["", " \t\n", "✨👨‍👩‍👧‍👦", "!!!\n---\n===", "```swift\nlet x = 1\n```", "https://example.org"] {
            XCTAssertEqual(SpokenTextFormatter.format(raw), "")
            XCTAssertNil(SpeechVoice(text: raw, language: "ko", catalog: catalog))
        }
    }

    func testSpeedClampsBeforeApplyingLanguageDefaults() {
        let ko = SpeechTuning(language: "ko")
        XCTAssertEqual(SpeechTuning(language: "ko", speed: -1).rateMultiplier, 0.75 * ko.rateMultiplier, accuracy: 0.0001)
        XCTAssertEqual(SpeechTuning(language: "ko", speed: 5).rateMultiplier, 1.35 * ko.rateMultiplier, accuracy: 0.0001)
        XCTAssertEqual(SpeechTuning(language: "ko_KR", speed: .nan), ko)
        XCTAssertGreaterThan(ko.trailingPause, SpeechTuning(language: "en").trailingPause)
        XCTAssertEqual(SpeechTuning(language: "zh-Hant").rateMultiplier, 0.98, accuracy: 0.0001)
    }

    func testPreparedSpeechCombinesTextVoiceAndTuning() throws {
        let catalog = SpeechVoiceCatalog(voices: [premium, enhanced])
        let speech = try XCTUnwrap(SpeechVoice(text: "**안녕**", language: "ko", catalog: catalog,
                                               preferredID: "enhanced", speed: 1.1))
        XCTAssertEqual(speech.text, "안녕.")
        XCTAssertEqual(speech.voice, enhanced)
        XCTAssertEqual(speech.tuning, SpeechTuning(language: "ko", speed: 1.1))
        XCTAssertNil(SpeechVoice(text: "Hello", language: "en", catalog: catalog))
    }

    #if canImport(AVFAudio)
    @available(iOS 17.0, macOS 14.0, *)
    @MainActor
    func testInstalledVoiceRoundTripWithoutPlayback() async throws {
        let catalog = SpeechVoiceCatalog.installed()
        guard let voice = catalog.select(language: "ko") ?? catalog.select(language: "en") else {
            throw XCTSkip("No Korean or English voice installed")
        }
        let rates = AVSpeechUtteranceMinimumSpeechRate...AVSpeechUtteranceMaximumSpeechRate
        for speed: Float in [-.infinity, 0, 1, 5, .infinity, .nan] {
            let speech = try XCTUnwrap(SpeechVoice(text: "**테스트** Test", language: voice.language,
                                                   catalog: catalog, preferredID: voice.identifier, speed: speed))
            let utterance = try XCTUnwrap(speech.utterance())
            XCTAssertEqual(utterance.voice?.identifier, voice.identifier)
            XCTAssertEqual(utterance.speechString, speech.text)
            XCTAssertTrue(rates.contains(utterance.rate))
            XCTAssertTrue((0.5...2.0).contains(utterance.pitchMultiplier))
            XCTAssertEqual(utterance.rate, AVSpeechUtteranceDefaultSpeechRate * speech.tuning.rateMultiplier, accuracy: 0.0001)
            XCTAssertEqual(utterance.pitchMultiplier, speech.tuning.pitchMultiplier, accuracy: 0.0001)
            XCTAssertEqual(utterance.postUtteranceDelay, speech.tuning.trailingPause, accuracy: 0.0001)
        }
    }

    @MainActor
    func testVoiceUsesCleanedTextAndPreferredKoreanVoice() async throws {
        XCTAssertNil(SpeechVoice.chatUtterance(for: "https://example.org"))
        let catalog = SpeechVoiceCatalog.installed()
        guard let voice = catalog.voices.first(where: { !$0.isPersonalVoice && $0.language.hasPrefix("ko") }) else {
            throw XCTSkip("No Korean voice installed")
        }
        let text = "**음성으로 작성한 메시지를 확인해 주세요**"
        let utterance = try XCTUnwrap(SpeechVoice.chatUtterance(
            for: text, settings: .init(preferredKoreanVoiceID: voice.identifier, speed: 1.2)))
        XCTAssertEqual(utterance.speechString, "음성으로 작성한 메시지를 확인해 주세요.")
        XCTAssertEqual(utterance.voice?.identifier, voice.identifier)
        let tuning = SpeechTuning(language: "ko", speed: 1.2)
        XCTAssertEqual(utterance.rate, AVSpeechUtteranceDefaultSpeechRate * tuning.rateMultiplier, accuracy: 0.0001)
        XCTAssertEqual(utterance.pitchMultiplier, tuning.pitchMultiplier, accuracy: 0.0001)
        XCTAssertEqual(utterance.postUtteranceDelay, tuning.trailingPause, accuracy: 0.0001)
    }
    #endif
}
