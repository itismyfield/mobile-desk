import AVFoundation
import XCTest
@testable import MobileDesk

final class AudioSinkTests: XCTestCase {
    private let sampleRate = 16_000.0
    private let frames = 640

    private func buffer(stereo: Bool = false, sample: (Int) -> Float) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                                 channels: stereo ? 2 : 1, interleaved: stereo))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        pcm.frameLength = pcm.frameCapacity
        let samples = try XCTUnwrap(pcm.floatChannelData)[0]
        for frame in 0..<frames {
            let index = frame * pcm.stride
            samples[index] = sample(frame)
            if stereo { samples[index + 1] = 1 }
        }
        return pcm
    }

    func testEmptyBufferHasNoLevelAndSilenceHasFiniteFloor() throws {
        let pcm = try buffer { _ in 0 }
        XCTAssertEqual(try XCTUnwrap(AudioSink.levelDB(pcm)), -100, accuracy: 0.001)
        pcm.frameLength = 0
        XCTAssertNil(AudioSink.levelDB(pcm))
    }

    func testLevelUsesRMSOfValidFrames() throws {
        let cycle: [Float] = [0, 0.5, 0, -0.5]
        let pcm = try buffer { frame in
            if frame >= frames / 2 { return 1 }
            return cycle[frame % cycle.count]
        }
        pcm.frameLength /= 2
        XCTAssertEqual(try XCTUnwrap(AudioSink.levelDB(pcm)), -9.0309, accuracy: 0.001)
    }

    func testInterleavedStereoMeasuresOnlyFirstChannel() throws {
        let pcm = try buffer(stereo: true) { _ in 0.1 }
        XCTAssertEqual(try XCTUnwrap(AudioSink.levelDB(pcm)), -20, accuracy: 0.001)
    }

    @MainActor
    func testSinkSignalsOncePerPauseAndRechecksSpeechAndPartials() throws {
        let sink = AudioSink(autoFinishLanguage: "en-US")
        let speech = try buffer { $0.isMultiple(of: 2) ? 0.1 : -0.1 }
        let silence = try buffer { _ in 0 }
        var tick = 0
        var time: TimeInterval { Double(tick * frames) / sampleRate }
        var pauses = [Int]()

        func feed(_ pcm: AVAudioPCMBuffer, _ count: Int) {
            for _ in 0..<count {
                tick += 1
                sink.observe(pcm, at: time) { pauses.append(tick) }
            }
        }

        feed(speech, 10)
        sink.transcript("Ready", at: time)
        feed(silence, 100)
        XCTAssertEqual(pauses, [38])
        XCTAssertTrue(sink.ready(at: time))
        sink.transcript(" Ready\n", at: time)
        feed(silence, 25)
        XCTAssertEqual(pauses, [38])

        sink.transcript("Ready now", at: time)
        XCTAssertFalse(sink.ready(at: time))
        let revision = tick
        feed(silence, 50)
        XCTAssertEqual(pauses, [38, revision + 13])

        feed(speech, 10)
        XCTAssertFalse(sink.ready(at: time))
        feed(silence, 100)
        XCTAssertEqual(pauses.count, 3)
        XCTAssertTrue(sink.ready(at: time))

        sink.transcript(" \n\t", at: time)
        XCTAssertFalse(sink.ready(at: time))
        feed(silence, 100)
        XCTAssertEqual(pauses.count, 3)
        XCTAssertFalse(sink.ready(at: time))
    }

    func testRisingRoadNoiseAndCorrectionFinishOnlyAfterLastWord() throws {
        var endpoint = DictationEndpoint(language: "ko-KR")
        var noiseSeed: UInt32 = 1
        var position = 0
        var time: TimeInterval { Double(position) / sampleRate }
        var firstFinish: TimeInterval?

        func feed(_ count: Int, voice: Double = 0) throws {
            for _ in 0..<count {
                let pcm = try buffer { frame in
                    let t = Double(position + frame) / sampleRate
                    let phase = 2 * Double.pi * t
                    noiseSeed = 1_664_525 &* noiseSeed &+ 1_013_904_223
                    let hiss = Double(noiseSeed) / Double(UInt32.max) - 0.5
                    let road = (0.006 + 0.007 * min(t, 2)) * (sin(100 * phase) + hiss)
                    let speech = voice * (sin(225 * phase) + 0.4 * sin(450 * phase))
                    return Float(road + speech)
                }
                position += Int(pcm.frameLength)
                endpoint.observe(levelDB: try XCTUnwrap(AudioSink.levelDB(pcm)), at: time)
                if endpoint.shouldFinish(at: time), firstFinish == nil { firstFinish = time }
            }
        }

        try feed(50)
        try feed(25, voice: 0.12)
        endpoint.transcript("내일 오전에 아니", at: time)
        try feed(45)
        try feed(12, voice: 0.10)
        endpoint.transcript("내일 오후에", at: time)
        try feed(10)
        try feed(10, voice: 0.065)
        endpoint.transcript("내일 오후에 만나요", at: time)
        let lastWordEnd = time
        try feed(40)

        let delay = try XCTUnwrap(firstFinish) - lastWordEnd
        XCTAssertGreaterThanOrEqual(delay, 1.2)
        XCTAssertLessThanOrEqual(delay, 1.4)
    }
}
