import AVFoundation
import Speech
import SwiftUI
import UIKit
import XCTest
@testable import MobileDesk

@MainActor
final class VoiceTests: XCTestCase {
    private func unexpectedSpeechRequest() async -> SFSpeechRecognizerAuthorizationStatus {
        XCTFail("Unexpected speech permission request")
        return .denied
    }

    private func unexpectedStart(_ language: String, _ handler: @escaping Voice.TranscriptHandler) {
        XCTFail("Recognition started without permission")
    }

    func testSystemMicrophoneDenial() async throws {
        try XCTSkipUnless(AVAudioApplication.shared.recordPermission == .denied, "Requires revoked simulator microphone access")
        let voice = Voice()
        await voice.listen("en-US") { _ in XCTFail("Unexpected transcription") }
        XCTAssertNotNil(voice.warning)
        XCTAssertFalse(voice.listening)
        XCTAssertFalse(voice.requesting)
    }

    func testDeniedPermissionKeepsDraft() async {
        let voice = Voice()
        var draft = "Keep this"
        var outcomes: [Bool] = []
        AppHaptics.shared.resetRecordedEvents()
        await voice.listen("en-US", permission: { false }, speechPermission: unexpectedSpeechRequest,
                           start: unexpectedStart, ended: { outcomes.append($0) }) { draft = $0 }
        XCTAssertEqual(outcomes, [false])
        XCTAssertEqual(draft, "Keep this")
        XCTAssertFalse(voice.requesting)
        XCTAssertFalse(voice.listening)
        XCTAssertNotNil(voice.warning)
        XCTAssertEqual(AppHaptics.shared.recordedEvents, [.replyFailed])
    }

    func testSpeechDenialAfterMicrophoneGrantKeepsDraft() async {
        let voice = Voice()
        var draft = "Keep this"
        var requests: [String] = []
        var outcomes: [Bool] = []
        await voice.listen("en-US", permission: {
            requests.append("microphone")
            return true
        }, speechPermission: {
            XCTAssertTrue(voice.requesting)
            requests.append("speech")
            return .denied
        }, start: unexpectedStart, ended: { outcomes.append($0) }) { draft = $0 }
        XCTAssertEqual(outcomes, [false])
        XCTAssertEqual(requests, ["microphone", "speech"])
        XCTAssertEqual(draft, "Keep this")
        XCTAssertFalse(voice.requesting)
        XCTAssertFalse(voice.listening)
        XCTAssertEqual(voice.warning, "permission")
    }

    func testStopDuringPermissionDoesNotResume() async {
        let voice = Voice()
        await voice.listen("ko-KR", permission: {
            XCTAssertTrue(voice.requesting)
            voice.stop()
            return true
        }, speechPermission: unexpectedSpeechRequest, start: unexpectedStart) { _ in XCTFail("Unexpected transcription") }
        XCTAssertFalse(voice.listening)
        XCTAssertFalse(voice.requesting)
        XCTAssertNil(voice.warning)
    }

    func testStaleSpeechPermissionCannotStartOrStopNewDictation() async throws {
        for status in [SFSpeechRecognizerAuthorizationStatus.authorized, .denied] {
            let voice = Voice()
            var draft = "Keep this"
            var second: Voice.TranscriptHandler?
            await voice.listen("en-US", permission: { true }, speechPermission: {
                XCTAssertTrue(voice.requesting)
                voice.stop()
                XCTAssertFalse(voice.requesting)
                XCTAssertFalse(voice.listening)
                XCTAssertEqual(draft, "Keep this")

                await voice.listen("ko-KR", permission: { true }, speechPermission: { .authorized }, start: { _, handle in
                    second = handle
                    handle(.partial("New partial"))
                }) { draft = $0 }
                return status
            }, start: unexpectedStart) { _ in XCTFail("Unexpected transcription") }

            XCTAssertEqual(draft, "New partial")
            XCTAssertTrue(voice.listening)
            XCTAssertFalse(voice.requesting)
            XCTAssertNil(voice.warning)
            let receive = try XCTUnwrap(second)
            receive(.final("New final"))
            XCTAssertEqual(draft, "New final")
            XCTAssertFalse(voice.listening)
        }
    }

    @diagnose(DeprecatedDeclaration, as: ignored, reason: "The app still listens for this notification")
    private static let stopEvents = [
        (AVAudioSession.interruptionNotification, AVAudioSessionInterruptionTypeKey, AVAudioSession.InterruptionType.began.rawValue),
        (AVAudioSession.routeChangeNotification, AVAudioSessionRouteChangeReasonKey, AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue)
    ]

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testLatePlaybackCannotUseLostRouteOrReplaceNewDictation() async throws {
        let voice = Voice()
        defer { voice.stop() }
        for (name, key, value) in Self.stopEvents {
            let read = voice.playbackAfterWait()
            NotificationCenter.default.post(name: name, object: AVAudioSession.sharedInstance(), userInfo: [key: value])
            voice.warning = "tryAgain"
            read("This reply arrived too late.")
            XCTAssertEqual(voice.warning, "tryAgain")
            XCTAssertFalse(voice.playing)
        }
        let stale = voice.playbackAfterWait()
        var draft = ""
        let receive = try await startDictation(voice) { draft = $0 }
        stale("Previous request")
        XCTAssertTrue(voice.listening)
        receive(.final("Current draft"))
        XCTAssertEqual(draft, "Current draft")
    }

    func testInterruptionsAndLostRoutesStopListening() async {
        for (name, key, value) in Self.stopEvents {
            let voice = Voice()
            await voice.listen("en-US", permission: {
                NotificationCenter.default.post(name: name, object: AVAudioSession.sharedInstance(), userInfo: [key: value])
                return true
            }, speechPermission: unexpectedSpeechRequest, start: unexpectedStart) { _ in XCTFail("Unexpected transcription") }
            await drainMainQueue()
            XCTAssertFalse(voice.listening)
            XCTAssertFalse(voice.requesting)
            XCTAssertNil(voice.warning)

            await voice.listen("en-US", permission: { true }, speechPermission: {
                NotificationCenter.default.post(name: name, object: AVAudioSession.sharedInstance(), userInfo: [key: value])
                return .authorized
            }, start: unexpectedStart) { _ in XCTFail("Unexpected transcription") }
            await drainMainQueue()
            XCTAssertFalse(voice.listening)
            XCTAssertFalse(voice.requesting)
            XCTAssertNil(voice.warning)
        }
    }

    private func startDictation(_ voice: Voice,
                                ended: (@MainActor (Bool) -> Void)? = nil,
                                update: @escaping @MainActor (String) -> Void) async throws -> Voice.TranscriptHandler {
        var handler: Voice.TranscriptHandler?
        await voice.listen("ko-KR", permission: { true }, speechPermission: { .authorized },
                           start: { _, handle in handler = handle }, ended: ended, update: update)
        return try XCTUnwrap(handler)
    }

    nonisolated private static func supplyInput(to node: AVAudioInputNode, format: AVAudioFormat,
                                                 frames: AVAudioFrameCount) throws {
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        input.frameLength = frames
        try XCTUnwrap(input.floatChannelData)[0].initialize(repeating: 0.125, count: Int(frames))
        XCTAssertTrue(node.setManualRenderingInputPCMFormat(format) { count in
            count <= input.frameLength ? input.audioBufferList : nil
        })
    }

    private func startOfflineCapture(_ voice: Voice, autoFinish: Bool = false, update: @escaping @MainActor (String) -> Void)
        async throws -> (AVAudioEngine, Voice.TranscriptHandler) {
        let engine = AVAudioEngine()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let frames: AVAudioFrameCount = 4096
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: frames)
        try Self.supplyInput(to: engine.inputNode, format: format, frames: frames)
        try engine.connectNode(engine.inputNode, to: engine.outputNode, format: format)
        let receive = try await startDictation(voice, update: update)
        let request = try voice.startCapture(engine, autoFinishLanguage: autoFinish ? "ko-KR" : nil)
        XCTAssertTrue(request.requiresOnDeviceRecognition)
        XCTAssertEqual(request.addsPunctuation, autoFinish)
        XCTAssertTrue(engine.isRunning)
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        XCTAssertEqual(try engine.renderOffline(frames, to: output), .success)
        XCTAssertEqual(output.frameLength, frames)
        XCTAssertGreaterThan(try XCTUnwrap(AudioSink.levelDB(output)), -40)
        return (engine, receive)
    }

    func testOfflineCaptureFinishAcceptsCorrectionAfterConfigurationChange() async throws {
        let voice = Voice()
        var draft = ""
        let (engine, receive) = try await startOfflineCapture(voice, autoFinish: true) { draft = $0 }
        let center = NotificationCenter.default
        center.post(name: .AVAudioEngineConfigurationChange, object: engine)
        center.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
                    userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.categoryChange.rawValue])
        await drainMainQueue()
        XCTAssertTrue(engine.isRunning)
        receive(.partial("Three"))
        XCTAssertEqual(draft, "Three")
        voice.finish()
        XCTAssertFalse(engine.isRunning)
        center.post(name: .AVAudioEngineConfigurationChange, object: engine)
        await drainMainQueue()
        XCTAssertTrue(voice.listening)
        receive(.final("Four."))
        receive(.final("Late final"))
        XCTAssertEqual(draft, "Four.")
        XCTAssertFalse(voice.listening)
        XCTAssertNil(voice.warning)
    }

    func testStoppedCaptureConfigurationChangeBlocksQueuedAndLateFinals() async throws {
        let voice = Voice()
        var draft = ""
        let (engine, receive) = try await startOfflineCapture(voice) { draft = $0 }
        engine.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: AVAudioEngine())
        await drainMainQueue()
        receive(.partial("Keep this"))
        XCTAssertEqual(draft, "Keep this")
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        receive(.final("Queued"))
        XCTAssertEqual(draft, "Keep this")
        XCTAssertTrue(voice.listening)
        await drainMainQueue()
        XCTAssertFalse(voice.listening)
        XCTAssertFalse(voice.requesting)
        receive(.final("Late"))
        XCTAssertEqual(draft, "Keep this")
        XCTAssertNil(voice.warning)
    }

    func testFinishTimesOutWithoutFinal() async throws {
        let voice = Voice()
        var outcomes: [Bool] = []
        let receive = try await startDictation(voice, ended: { outcomes.append($0) }) { XCTAssertEqual($0, "Keep this") }
        receive(.partial("Keep this"))
        let start = ContinuousClock.now
        voice.finish()
        XCTAssertTrue(outcomes.isEmpty)
        let stopped = XCTestExpectation(description: "Dictation ended")
        withObservationTracking { _ = voice.listening } onChange: { stopped.fulfill() }
        let result = await XCTWaiter.fulfillment(of: [stopped], timeout: 8)
        XCTAssertEqual(result, .completed)
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .seconds(3))
        XCTAssertFalse(voice.listening)
        XCTAssertEqual(outcomes, [true])
        receive(.final("Late final"))
        XCTAssertEqual(outcomes, [true])
        XCTAssertNil(voice.warning)
    }

    func testStopCancelsDictationOnce() async throws {
        let voice = Voice()
        var outcomes: [Bool] = []
        let receive = try await startDictation(voice, ended: { outcomes.append($0) }) { _ in XCTFail("Unexpected transcription") }
        voice.stop()
        XCTAssertEqual(outcomes, [false])
        receive(.final("Late final"))
        voice.stop()
        XCTAssertEqual(outcomes, [false])
    }

    func testImmediatePlaybackStopCancelsOnce() async {
        let voice = Voice()
        var outcomes: [Bool] = []
        voice.play("A short reply.", onEnd: { outcomes.append($0) })
        voice.stop()
        XCTAssertFalse(voice.playing)
        XCTAssertEqual(outcomes, [false])
        voice.stop()
        await drainMainQueue()
        XCTAssertFalse(voice.playing)
        XCTAssertEqual(outcomes, [false])
    }

    func testSecondFinishStopsWaiting() async throws {
        let voice = Voice()
        let receive = try await startDictation(voice) { _ in XCTFail("Unexpected transcription") }
        voice.finish()
        XCTAssertTrue(voice.listening)
        voice.finish()
        XCTAssertFalse(voice.listening)
        receive(.final("Late final"))
    }

    func testFinishDuringPermissionStopsImmediately() async {
        let voice = Voice()
        await voice.listen("en-US", permission: {
            voice.finish()
            XCTAssertFalse(voice.requesting)
            XCTAssertFalse(voice.listening)
            return true
        }, speechPermission: unexpectedSpeechRequest, start: unexpectedStart) { _ in XCTFail("Unexpected transcription") }
        XCTAssertNil(voice.warning)
    }

    func testRestartWhileWaitingIgnoresStaleResults() async throws {
        let voice = Voice()
        var firstEnds: [Bool] = []
        var secondEnds: [Bool] = []
        let first = try await startDictation(voice, ended: { firstEnds.append($0) }) { _ in XCTFail("Stale transcription") }
        voice.finish()
        var draft = ""
        let second = try await startDictation(voice, ended: {
            XCTAssertFalse(voice.listening)
            XCTAssertEqual(draft, "New final")
            secondEnds.append($0)
        }) { draft = $0 }
        XCTAssertEqual(firstEnds, [false])
        voice.finish()
        first(.final("Old"))
        first(.failure)
        XCTAssertTrue(secondEnds.isEmpty)
        XCTAssertTrue(voice.listening)
        XCTAssertNil(voice.warning)
        second(.final("New final"))
        XCTAssertEqual(secondEnds, [true])
        second(.failure)
        XCTAssertEqual(firstEnds, [false])
        XCTAssertEqual(secondEnds, [true])
        XCTAssertEqual(draft, "New final")
        XCTAssertFalse(voice.listening)
    }

    func testCumulativePartialsAndCorrectedFinalReplaceDraft() async throws {
        let voice = Voice()
        var draft = ""
        let receive = try await startDictation(voice) { draft = $0 }
        receive(.partial("내일"))
        XCTAssertEqual(draft, "내일")
        receive(.partial("내일 세 시에 봐요"))
        XCTAssertEqual(draft, "내일 세 시에 봐요")
        XCTAssertTrue(voice.listening)

        receive(.final(" 내일 네 시에 봐요. "))
        XCTAssertEqual(draft, " 내일 네 시에 봐요. ")
        XCTAssertFalse(voice.listening)
        receive(.partial("늦은 결과"))
        receive(.failure)
        XCTAssertEqual(draft, " 내일 네 시에 봐요. ")
        XCTAssertNil(voice.warning)
    }

    func testBlankOrMissingFinalStopsWithoutReplacingDraft() async throws {
        for text: String? in [nil, "", " \t\n"] {
            let voice = Voice()
            var draft = "Keep this"
            let receive = try await startDictation(voice) { draft = $0 }
            receive(.partial(""))
            receive(.partial(" \n"))
            XCTAssertEqual(draft, "Keep this")
            XCTAssertTrue(voice.listening)

            receive(.final(text))
            XCTAssertFalse(voice.listening)
            receive(.final("Late final"))
            XCTAssertEqual(draft, "Keep this")
            XCTAssertNil(voice.warning)
        }
    }

    func testFailureKeepsLatestPartialAndReportsAudioError() async throws {
        let voice = Voice()
        var draft = ""
        var outcomes: [Bool] = []
        AppHaptics.shared.resetRecordedEvents()
        let receive = try await startDictation(voice, ended: { outcomes.append($0) }) { draft = $0 }
        receive(.partial(" Keep this "))
        XCTAssertEqual(AppHaptics.shared.recordedEvents, [])
        receive(.failure)
        XCTAssertFalse(voice.listening)
        receive(.failure)
        receive(.final("Late final"))
        XCTAssertEqual(AppHaptics.shared.recordedEvents, [.replyFailed])
        XCTAssertEqual(outcomes, [false])
        XCTAssertEqual(draft, " Keep this ")
        XCTAssertEqual(voice.warning, "audioError")
    }

    func testFailureWhileStartingReportsOnce() async {
        let voice = Voice()
        AppHaptics.shared.resetRecordedEvents()
        await voice.listen("en-US", permission: { true }, speechPermission: { .authorized },
                           start: { _, receive in receive(.failure) }) { _ in XCTFail("Unexpected transcription") }
        XCTAssertEqual(voice.warning, "audioError")
        XCTAssertEqual(AppHaptics.shared.recordedEvents, [.replyFailed])
    }

    func testStoppedDictationReportsNothing() async throws {
        let voice = Voice()
        AppHaptics.shared.resetRecordedEvents()
        let receive = try await startDictation(voice) { _ in }
        voice.stop()
        receive(.failure)
        XCTAssertEqual(AppHaptics.shared.recordedEvents, [])
    }

    func testOldDictationCannotReplaceOrStopNewDictation() async throws {
        let voice = Voice()
        var draft = ""
        let first = try await startDictation(voice) { draft = $0 }
        first(.partial("First"))
        let second = try await startDictation(voice) { draft = $0 }
        second(.partial("Second"))
        first(.partial("Old partial"))
        first(.final("Old final"))
        first(.failure)
        XCTAssertEqual(draft, "Second")
        XCTAssertTrue(voice.listening)
        XCTAssertNil(voice.warning)

        second(.final("Second final"))
        XCTAssertEqual(draft, "Second final")
        XCTAssertFalse(voice.listening)
    }

    func testQueuedInterruptionCannotStopRestartedDictation() async throws {
        for (name, key, value) in Self.stopEvents {
            let voice = Voice()
            var draft = ""
            let first = try await startDictation(voice) { draft = $0 }
            first(.partial("Keep this"))
            NotificationCenter.default.post(name: name, object: AVAudioSession.sharedInstance(), userInfo: [key: value])
            first(.partial("Queued partial"))
            first(.failure)
            XCTAssertEqual(draft, "Keep this")
            XCTAssertNil(voice.warning)

            let second = try await startDictation(voice) { draft = $0 }
            first(.final("Interrupted final"))
            XCTAssertEqual(draft, "Keep this")
            second(.partial("New partial"))
            await drainMainQueue()
            XCTAssertTrue(voice.listening)
            XCTAssertEqual(draft, "New partial")
            second(.final("New final"))
            XCTAssertEqual(draft, "New final")
            XCTAssertFalse(voice.listening)
        }
    }

    @diagnose(DeprecatedDeclaration, as: ignored, reason: "The app still listens for this notification")
    func testInterruptedDictationKeepsPartialAndIgnoresLateFinal() async throws {
        for (name, key, value) in Self.stopEvents {
            let voice = Voice()
            var draft = ""
            var starts = 0
            var outcomes: [Bool] = []
            var handler: Voice.TranscriptHandler?
            await voice.listen("en-US", permission: { true }, speechPermission: { .authorized }, start: { _, handle in
                starts += 1
                handler = handle
            }, ended: { outcomes.append($0) }) { draft = $0 }
            let receive = try XCTUnwrap(handler)
            receive(.partial("Partial draft"))
            XCTAssertEqual(draft, "Partial draft")
            XCTAssertTrue(voice.listening)
            XCTAssertFalse(voice.requesting)

            let center = NotificationCenter.default
            let session = AVAudioSession.sharedInstance()
            center.post(name: name, object: session, userInfo: [key: value])
            receive(.final("Already queued"))
            XCTAssertEqual(draft, "Partial draft")
            await drainMainQueue()
            XCTAssertFalse(voice.listening)
            XCTAssertFalse(voice.requesting)
            XCTAssertEqual(draft, "Partial draft")
            XCTAssertNil(voice.warning)

            receive(.final("Late final"))
            XCTAssertEqual(draft, "Partial draft")
            if name == AVAudioSession.interruptionNotification {
                center.post(name: name, object: session, userInfo: [
                    key: AVAudioSession.InterruptionType.ended.rawValue,
                    AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
                ])
            } else {
                center.post(name: name, object: session, userInfo: [key: AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue])
            }
            center.post(name: UIApplication.willEnterForegroundNotification, object: UIApplication.shared)
            center.post(name: UIApplication.didBecomeActiveNotification, object: UIApplication.shared)
            await drainMainQueue()
            XCTAssertEqual(starts, 1)
            XCTAssertEqual(outcomes, [false])
            XCTAssertFalse(voice.listening)
            XCTAssertFalse(voice.requesting)
            XCTAssertEqual(draft, "Partial draft")
            XCTAssertNil(voice.warning)
        }
    }

    func testBothModesMixAndPermitStereoOutput() throws {
        let session = AVAudioSession.sharedInstance()
        let category = session.category
        let mode = session.mode
        let options = session.categoryOptions
        defer { try? session.setCategory(category, mode: mode, options: options) }
        for recording in [false, true] {
            try Voice.configure(session, recording: recording)
            XCTAssertEqual(session.category, recording ? .playAndRecord : .playback)
            XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))
            XCTAssertFalse(session.categoryOptions.contains(.defaultToSpeaker))
            XCTAssertFalse(session.categoryOptions.contains(.duckOthers))
            XCTAssertFalse(session.categoryOptions.contains(.interruptSpokenAudioAndMixWithOthers))
            if recording {
                XCTAssertTrue(session.categoryOptions.contains(.allowBluetoothA2DP))
            }
        }
    }
}
