import Foundation
import XCTest
@testable import MobileDesk

final class DictationEndpointTests: XCTestCase {
    private func feed(_ endpoint: inout DictationEndpoint, _ levelDB: Double,
                      from start: TimeInterval, to end: TimeInterval, step: TimeInterval = 0.05) {
        for time in stride(from: start, to: end, by: step) {
            endpoint.observe(levelDB: levelDB, at: time)
        }
    }

    private func spoken(_ text: String, language: String = "ko-KR",
                        duration: TimeInterval = 0.5) -> DictationEndpoint {
        var endpoint = DictationEndpoint(language: language)
        feed(&endpoint, -20, from: 0, to: duration)
        endpoint.transcript(text, at: duration)
        endpoint.observe(levelDB: -75, at: duration)
        return endpoint
    }

    func testTextSilenceAndOneLoudBufferAreInsufficient() {
        var endpoint = DictationEndpoint(language: "ko-KR")
        endpoint.transcript("안녕하세요", at: 0)
        XCTAssertFalse(endpoint.shouldFinish(at: 4))
        feed(&endpoint, -90, from: 4, to: 8)
        XCTAssertFalse(endpoint.shouldFinish(at: 8))
        endpoint.observe(levelDB: -12, at: 8)
        feed(&endpoint, -90, from: 8.05, to: 12)
        XCTAssertFalse(endpoint.shouldFinish(at: 12))
    }

    func testSpeechRequiresNonblankCurrentText() {
        var endpoint = spoken("")
        XCTAssertFalse(endpoint.shouldFinish(at: 4))
        endpoint.transcript("초안", at: 4)
        endpoint.transcript(" \n\t", at: 4.1)
        XCTAssertFalse(endpoint.shouldFinish(at: 8))
    }

    func testIdenticalPartialsDoNotRestartStability() {
        var endpoint = spoken("다 했어")
        XCTAssertFalse(endpoint.shouldFinish(at: 1.4))
        endpoint.transcript("다 했어", at: 1.5)
        endpoint.transcript(" 다 했어\n", at: 1.55)
        XCTAssertTrue(endpoint.shouldFinish(at: 1.65))
    }

    func testKoreanCorrectionMustSettleAfterRevision() {
        var endpoint = spoken("내일 세 시 아니", language: "ko_KR")
        XCTAssertFalse(endpoint.shouldFinish(at: 2.6))
        endpoint.transcript("내일 세 시 아니 네 시에 봐요", at: 2.7)
        XCTAssertFalse(endpoint.shouldFinish(at: 3))
        XCTAssertTrue(endpoint.shouldFinish(at: 3.3))
    }

    func testResumedSpeechRestartsQuietEvenWithUnchangedText() {
        var endpoint = spoken("확인했어요")
        feed(&endpoint, -75, from: 0.55, to: 1.4)
        feed(&endpoint, -21, from: 1.4, to: 1.7)
        XCTAssertFalse(endpoint.shouldFinish(at: 1.7))
        feed(&endpoint, -75, from: 1.7, to: 2.5)
        XCTAssertFalse(endpoint.shouldFinish(at: 2.5))
        feed(&endpoint, -75, from: 2.5, to: 2.9)
        XCTAssertTrue(endpoint.shouldFinish(at: 2.9))
    }

    func testSteadyRoadNoiseAndContinuousSpeech() {
        var endpoint = DictationEndpoint(language: "en-US")
        endpoint.transcript("Ready", at: 0)
        feed(&endpoint, -45, from: 0, to: 1)
        feed(&endpoint, -40, from: 1, to: 3)
        feed(&endpoint, -36, from: 3, to: 5)
        XCTAssertFalse(endpoint.shouldFinish(at: 5))
        feed(&endpoint, -23, from: 5, to: 11)
        XCTAssertFalse(endpoint.shouldFinish(at: 11))
        feed(&endpoint, -37, from: 11, to: 13)
        XCTAssertTrue(endpoint.shouldFinish(at: 13))
    }

    func testSoftSpeechAboveQuietFloorAtBothBufferLimits() {
        for step in [0.02, 0.065] {
            var endpoint = DictationEndpoint(language: "es-MX")
            feed(&endpoint, -70, from: 0, to: 1.3, step: step)
            feed(&endpoint, -44, from: 1.3, to: 1.95, step: step)
            endpoint.transcript("Listo", at: 1.95)
            feed(&endpoint, -70, from: 1.95, to: 3.25, step: step)
            XCTAssertTrue(endpoint.shouldFinish(at: 3.25))
        }
    }

    func testLongSpeechAllowsMoreQuietThanShortSpeech() {
        let short = spoken("예약해 줘")
        let long = spoken("다음 주 금요일 저녁에 여섯 명이 앉을 자리로 예약해 줘", duration: 7)
        XCTAssertTrue(short.shouldFinish(at: 0.5 + 1.2))
        XCTAssertFalse(long.shouldFinish(at: 7 + 1.2))
        XCTAssertTrue(long.shouldFinish(at: 7 + 2))
    }

    func testUnfinishedPausesAreBounded() {
        for (language, text) in [
            ("ko-KR", "음"), ("ko-KR", "잠깐 어"), ("ko-KR", "그리고"), ("ko-KR", "세 시 아니"),
            ("en-US", "Coffee AND"), ("en_GB", "I want to"), ("en", "Wait..."),
            ("ko", "오늘은… "), ("fr-FR", "Demain,")
        ] {
            let endpoint = spoken(text, language: language)
            XCTAssertFalse(endpoint.shouldFinish(at: 0.5 + 2.4), text)
            XCTAssertTrue(endpoint.shouldFinish(at: 0.5 + 3), text)
        }
    }

    func testCompleteWordsAndOtherLanguagesUseNormalTiming() {
        for (language, text) in [
            ("ko", "좋은 마음"), ("ko", "밥 먹었어"), ("ko", "아니요."), ("en", "Send the photo"),
            ("ja-JP", "明日会いましょう。"), ("es-ES", "Hasta mañana")
        ] {
            let endpoint = spoken(text, language: language)
            XCTAssertFalse(endpoint.shouldFinish(at: 0.5 + 0.8), text)
            XCTAssertTrue(endpoint.shouldFinish(at: 0.5 + 1.2), text)
        }
    }
}
