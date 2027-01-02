import ActivityKit
import AVFoundation
import XCTest
@testable import MobileDesk

final class ControlLiveActivityTests: XCTestCase {
    func testGoalAlerts() throws {
        let first = ControlLiveActivitySnapshot(active: true, goalText: "Check weather")
        let next = ControlLiveActivitySnapshot(active: true, goalText: "Read 100% of %@")
        let question = ControlLiveActivitySnapshot(active: true, goalText: next.goalText, urgency: .needsAnswer)
        XCTAssertNil(first.alertConfiguration(after: first))
        XCTAssertNil(question.alertConfiguration(after: question))
        XCTAssertNil(next.alertConfiguration(after: question))
        let changed = try XCTUnwrap(next.alertConfiguration(after: first))
        let asked = try XCTUnwrap(question.alertConfiguration(after: next))
        XCTAssertEqual(question.alertConfiguration(after: first), asked)
        for alert in [changed, asked] {
            XCTAssertEqual(String(localized: alert.body), next.goalText)
            XCTAssertEqual(alert.sound, .named("Silence.wav"))
        }
        for (language, goal, answer) in [("en", "Controlling the screen", "Needs your answer"), ("ko", "화면 조작 중", "답변 필요")] {
            var title = changed.title
            title.locale = Locale(identifier: language)
            XCTAssertEqual(String(localized: title), goal)
            title = asked.title
            title.locale = Locale(identifier: language)
            XCTAssertEqual(String(localized: title), answer)
        }
    }

    func testSilentSoundInAppBundle() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "Silence", withExtension: "wav"))
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        XCTAssertGreaterThan(buffer.frameLength, 0)
        XCTAssertEqual(buffer.format.channelCount, 1)
        let samples = try XCTUnwrap(buffer.floatChannelData)
        XCTAssertTrue(UnsafeBufferPointer(start: samples[0], count: Int(buffer.frameLength)).allSatisfy { $0 == 0 })
    }
}
