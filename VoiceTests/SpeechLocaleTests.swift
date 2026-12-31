import XCTest
@testable import MobileDesk

final class SpeechLocaleTests: XCTestCase {
    func testEnglishSystemDoesNotDefaultToArabicWhenArabicIsFirst() {
        for supported in [["ar-SA", "en-US", "ko-KR"], ["ko-KR", "ar-SA", "en-US"]] {
            XCTAssertEqual(SpeechLocale(supported: supported)
                .resolve("fr-FR", preferred: ["en"], current: "en_US"), "en-US")
        }
    }

    func testExactSavedChoiceOverridesSystemLanguagesAndOtherRegions() {
        func unexpectedLookup() -> String {
            XCTFail("An explicit supported speech locale requires no system lookup")
            return "en-US"
        }
        XCTAssertEqual(SpeechLocale(supported: ["fr-FR", "en-US", "ko-KR", "fr-CA"])
            .resolve("fr-CA", preferred: [unexpectedLookup()], current: unexpectedLookup()), "fr-CA")
    }

    func testNormalizedSavedChoiceReturnsSupportedSpelling() {
        let supported = ["fr-FR", "en-US", "fr_CA"]
        XCTAssertEqual(SpeechLocale(supported: supported)
            .resolve("FR-ca@calendar=gregorian", preferred: ["en-US"], current: "en-US"), "fr_CA")
    }

    func testExplicitChineseScriptTakesPrecedenceOverSupportedOrder() {
        XCTAssertEqual(SpeechLocale(supported: ["zh-Hans-CN", "zh-Hant-TW"])
            .resolve("zh_Hant", preferred: [], current: "zh-Hans-CN"), "zh-Hant-TW")
        XCTAssertEqual(SpeechLocale(supported: ["zh-Hant-TW", "zh-Hans-CN"])
            .resolve("zh-Hans", preferred: [], current: "zh-Hant-TW"), "zh-Hans-CN")
    }

    func testLanguageOnlyAndRegionalIdentifiersMatchInEitherDirection() {
        for (language, regional) in [("en", "en-US"), ("ko", "ko-KR")] {
            XCTAssertEqual(SpeechLocale(supported: ["ar-SA", regional])
                .resolve(language, preferred: ["ar-SA"], current: "ar-SA"), regional)
            XCTAssertEqual(SpeechLocale(supported: ["ar-SA", language])
                .resolve(regional, preferred: ["ar-SA"], current: "ar-SA"), language)
        }
    }

    func testFirstAvailablePreferredLanguageWinsBeforeCurrent() {
        let supported = ["ar-SA", "en-US", "ko-KR"]
        XCTAssertEqual(SpeechLocale(supported: supported)
            .resolve("de-DE", preferred: ["it-IT", "ko", "en-US"], current: "ar-SA"), "ko-KR")
        XCTAssertEqual(SpeechLocale(supported: supported)
            .resolve("de-DE", preferred: ["it-IT", "en-US", "ko"], current: "ar-SA"), "en-US")
    }

    func testCurrentLocaleWinsBeforeEnglishFallback() {
        XCTAssertEqual(SpeechLocale(supported: ["ar-SA", "en-US", "ko-KR"])
            .resolve("de-DE", preferred: ["fr-FR"], current: "ko_KR"), "ko-KR")
    }

    func testEnglishFallbackPrefersUSWhenAvailable() {
        XCTAssertEqual(SpeechLocale(supported: ["ar-SA", "en-GB", "en-US"])
            .resolve("de-DE", preferred: [], current: "fr-FR"), "en-US")
        XCTAssertEqual(SpeechLocale(supported: ["ar-SA", "en-GB"])
            .resolve("de-DE", preferred: [], current: "fr-FR"), "en-GB")
    }

    func testFirstSupportedOrOriginalSavedValueWhenNothingMatches() {
        XCTAssertEqual(SpeechLocale(supported: ["ja-JP", "ar-SA"])
            .resolve("de-DE", preferred: [], current: "fr-FR"), "ja-JP")
        XCTAssertEqual(SpeechLocale(supported: []).resolve("de_DE", preferred: ["en-US"], current: "fr-FR"), "de_DE")
    }
}
