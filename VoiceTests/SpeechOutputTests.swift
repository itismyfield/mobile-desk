import AVFoundation
import XCTest
@testable import MobileDesk

@MainActor
final class SpeechOutputTests: XCTestCase {
    private static let systemVoiceReady = Task {
        await producesSignal(AVSpeechUtterance(string: "Ready"), within: .seconds(420))
    }

    override func setUp() async throws {
        guard await Self.systemVoiceReady.value else {
            throw SpeechNotReady()
        }
    }

    func testEnglish() async throws {
        try await check("Your message is ready for review.", language: "en")
    }

    func testKorean() async throws {
        try await check("음성으로 작성한 메시지를 확인해 주세요.", language: "ko")
    }

    func testKoreanWithEnglishNames() async throws {
        try await check("Tailscale VPN이 꺼져 있습니다.", language: "ko")
    }

    private func check(_ text: String, language: String) async throws {
        try XCTSkipUnless(AVSpeechSynthesisVoice.speechVoices().contains { $0.language.hasPrefix(language) },
                          "No system voice for \(language)")
        let utterance = try XCTUnwrap(SpeechVoice.chatUtterance(for: text))
        XCTAssertTrue(utterance.voice?.language.hasPrefix(language) == true)
        let spoke = await Self.producesSignal(utterance, within: .seconds(10))
        XCTAssertTrue(spoke, "No speech signal generated for \(language)")
    }

    private static func producesSignal(_ utterance: AVSpeechUtterance, within limit: Duration) async -> Bool {
        let synth = AVSpeechSynthesizer()
        let (signals, channel) = AsyncStream<Void>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: limit)
            channel.finish()
        }
        defer {
            timeout.cancel()
            synth.stopSpeaking(at: .immediate)
        }
        synth.write(utterance) { @Sendable buffer in
            guard let pcm = buffer as? AVAudioPCMBuffer else { return }
            let count = Int(pcm.frameLength)
            if count == 0 {
                channel.finish()
                return
            }
            if let samples = pcm.floatChannelData?[0] {
                guard (0..<count).contains(where: { abs(samples[$0]) > 0.0001 }) else { return }
            } else if let samples = pcm.int16ChannelData?[0] {
                guard (0..<count).contains(where: { samples[$0] != 0 }) else { return }
            } else if let samples = pcm.int32ChannelData?[0] {
                guard (0..<count).contains(where: { samples[$0] != 0 }) else { return }
            } else {
                return
            }
            channel.yield()
            channel.finish()
        }
        for await _ in signals { return true }
        return false
    }
}

private struct SpeechNotReady: LocalizedError {
    let errorDescription: String? = "The system voice made no sound within 7 minutes of starting the tests."
}
