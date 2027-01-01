#if DEBUG && os(iOS) && targetEnvironment(simulator)
import AVFoundation
import XCTest

final class MediaContinuityTests: XCTestCase {
    private static func playbackFrame(_ player: AVAudioPlayerNode) -> AVAudioFramePosition? {
        guard player.engine?.isRunning == true, player.isPlaying,
              let time = player.lastRenderTime else { return nil }
        return player.playerTime(forNodeTime: time)?.sampleTime
    }

    @MainActor
    func testOfflinePreviewKeepsRunnerAudioPlaying() throws {
        let app = XCUIApplication()
        app.launch()
        let labels = NSPredicate(format: "label IN %@", ["Settings", "설정"])
        let settings = app.descendants(matching: .any).matching(labels).firstMatch
        guard settings.waitForExistence(timeout: 5) else { return XCTFail("Settings tab missing") }
        settings.tap()
        let preview = app.buttons["preview"]
        guard preview.waitForExistence(timeout: 5) else { return XCTFail("Preview button missing") }
        let speaking = app.staticTexts["speechPlaying"]
        XCTAssertFalse(speaking.exists)

        try Self.withRunnerAudio { frame, waitForProgress in
            let before = try frame()
            preview.tap()
            defer {
                let stop = app.buttons["stopPreview"]
                if stop.exists { stop.tap() }
            }
            guard speaking.exists || speaking.waitForExistence(timeout: 5) else {
                return XCTFail("Speech did not start")
            }
            let during = try frame()
            XCTAssertGreaterThan(during, before)
            XCTAssertTrue(waitForProgress(during), "Runner audio stalled during speech")
            XCTAssertTrue(speaking.exists, "Speech ended before runner progress was verified")

            let chat = NSPredicate(format: "label IN %@", ["Chat", "대화"])
            app.descendants(matching: .any).matching(chat).firstMatch.tap()
            XCTAssertTrue(app.descendants(matching: .any)["server"].waitForExistence(timeout: 5))
            settings.tap()
            XCTAssertTrue(preview.waitForExistence(timeout: 5))
            XCTAssertFalse(speaking.exists)
            preview.tap()
            XCTAssertTrue(speaking.waitForExistence(timeout: 5))
            XCTAssertTrue(waitForProgress(try frame()))
        }
    }

    @MainActor
    static func withRunnerAudio(_ check: (_ frame: () throws -> AVAudioFramePosition,
                                           _ waitForProgress: (AVAudioFramePosition) -> Bool) throws -> Void) throws {
        let session = AVAudioSession.sharedInstance()
        let category = session.category
        let mode = session.mode
        let policy = session.routeSharingPolicy
        let options = session.categoryOptions
        defer {
            XCTAssertNoThrow(try session.setActive(false, options: .notifyOthersOnDeactivation))
            XCTAssertNoThrow(try session.setCategory(category, mode: mode, policy: policy, options: options))
        }
        try session.setCategory(.playback, mode: .default, options: [])
        try session.setActive(true)
        let observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: nil
        ) { @Sendable _ in
            XCTFail("The runner audio session was interrupted")
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        silence.frameLength = silence.frameCapacity
        let channel = try XCTUnwrap(silence.floatChannelData?[0])
        channel.initialize(repeating: 0, count: Int(silence.frameLength))

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        try engine.connectNode(player, to: engine.mainMixerNode, format: format)
        defer {
            player.stop()
            engine.stop()
        }
        player.scheduleBuffer(silence, at: nil, options: .loops, completionHandler: nil)
        try engine.start()
        try player.playAudio()

        func waitForProgress(from start: AVAudioFramePosition) -> Bool {
            let target = start + AVAudioFramePosition(format.sampleRate * 0.25)
            let advancing = NSPredicate { object, _ in
                guard let node = object as? AVAudioPlayerNode,
                      let frame = Self.playbackFrame(node) else { return false }
                return frame >= target
            }
            let progress = XCTNSPredicateExpectation(predicate: advancing, object: player)
            return XCTWaiter.wait(for: [progress], timeout: 3) == .completed
        }

        guard waitForProgress(from: 0) else { return XCTFail("Runner audio did not start") }
        try check({ try XCTUnwrap(Self.playbackFrame(player)) }, waitForProgress)
    }
}
#endif
