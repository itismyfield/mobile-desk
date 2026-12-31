import Foundation

@main
@MainActor
private enum DictationBackendCheck {
    private struct Failure: Error { let line: Int }

    private static func check(_ passed: Bool, line: Int = #line) throws {
        if !passed { throw Failure(line: line) }
    }

    private final class MockSession: DictationBackendSession, @unchecked Sendable {
        var finished = false
        var cancelled = false
        func finish() { finished = true }
        func cancel() { cancelled = true }
    }

    private struct MockBackend: DictationBackend {
        let kind: DictationBackendKind = .custom
        let session = MockSession()

        @MainActor
        func start(
            configuration: DictationBackendConfiguration,
            onEvent: @escaping @MainActor (DictationEvent) -> Void,
            onAutoFinish: @escaping @MainActor () -> Void
        ) -> any DictationBackendSession {
            onEvent(.partial(configuration.language))
            if configuration.autoFinish { onAutoFinish() }
            onEvent(.final(configuration.language + ":done"))
            return session
        }
    }

    static func main() throws {
        try check(DictationBackendSelector.preferredKind(supportsSpeechTranscriber: true) == .appleSpeechTranscriber)
        try check(DictationBackendSelector.preferredKind(supportsSpeechTranscriber: false) == .appleLegacySpeech)

        var buffer = ProgressiveTranscriptBuffer()
        try check(buffer.currentText == "")
        try check(buffer.apply(segment: "서울", isFinal: false) == "서울")
        try check(buffer.apply(segment: "서울 날씨 ", isFinal: true) == "서울 날씨")
        try check(buffer.apply(segment: "알려", isFinal: false) == "서울 날씨 알려")
        try check(buffer.apply(segment: "알려 줘", isFinal: true) == "서울 날씨 알려 줘")
        var ja = ProgressiveTranscriptBuffer()
        try check(ja.apply(segment: "東京の", isFinal: true) == "東京の")
        try check(ja.apply(segment: "天気", isFinal: true) == "東京の天気")

        let backend = MockBackend()
        var events: [DictationEvent] = []
        var autoFinished = false
        let session = backend.start(
            configuration: .init(language: "ko-KR", autoFinish: true),
            onEvent: { events.append($0) },
            onAutoFinish: { autoFinished = true }
        )
        session.finish()
        session.cancel()
        try check(backend.kind == .custom && autoFinished)
        try check(events == [.partial("ko-KR"), .final("ko-KR:done")])
        try check(backend.session.finished && backend.session.cancelled)
        print("DictationBackendCheck passed")
    }
}
