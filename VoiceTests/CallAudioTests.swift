import AVFoundation
import ObjectiveC
import UIKit
import XCTest
@testable import MobileDesk

private final class AudioSessionLog: @unchecked Sendable {
    enum Event: Equatable {
        case category(AVAudioSession.Category, mixes: Bool), input, output, on
        case off(notifies: Bool)
    }

    private let lock = NSLock()
    private var log: [Event] = []
    private var failures = 0
    private var originals: [(Method, IMP)] = []

    var events: [Event] { lock.withLock { log } }
    var isOn: Bool { events.last { $0 == .on || $0 == .off(notifies: true) || $0 == .off(notifies: false) } == .on }
    func clear() { lock.withLock { log = [] } }
    func failNextStop() { lock.withLock { failures += 1 } }

    private func add(_ event: Event) { lock.withLock { log.append(event) } }

    private func setActive(_ value: Bool, _ options: UInt) -> Bool {
        lock.withLock {
            log.append(value ? .on : .off(notifies: options & AVAudioSession.SetActiveOptions.notifyOthersOnDeactivation.rawValue != 0))
            guard !value, failures > 0 else { return true }
            failures -= 1
            return false
        }
    }

    private func replace(_ name: String, with block: Any) throws {
        let method = try XCTUnwrap(class_getInstanceMethod(type(of: AVAudioSession.sharedInstance()), NSSelectorFromString(name)))
        originals.append((method, method_setImplementation(method, imp_implementationWithBlock(block))))
    }

    func install() throws {
        let active: @convention(block) (AnyObject, Bool, UnsafeMutableRawPointer?) -> Bool = { [self] _, value, _ in setActive(value, 0) }
        let activeOptions: @convention(block) (AnyObject, Bool, UInt, UnsafeMutableRawPointer?) -> Bool = { [self] _, value, options, error in
            if setActive(value, options) { return true }
            error?.assumingMemoryBound(to: Unmanaged<NSError>?.self).pointee = .passRetained(NSError(domain: NSOSStatusErrorDomain, code: 1)).autorelease()
            return false
        }
        let category: @convention(block) (AnyObject, NSString, NSString, UInt, UnsafeMutableRawPointer?) -> Bool = { [self] _, name, _, options, _ in
            add(.category(.init(rawValue: name as String), mixes: AVAudioSession.CategoryOptions(rawValue: options).contains(.mixWithOthers)))
            return true
        }
        let input: @convention(block) (AnyObject, AnyObject?, UnsafeMutableRawPointer?) -> Bool = { [self] _, _, _ in add(.input); return true }
        let output: @convention(block) (AnyObject, UInt, UnsafeMutableRawPointer?) -> Bool = { [self] _, _, _ in add(.output); return true }
        try replace("setActive:error:", with: active)
        try replace("setActive:withOptions:error:", with: activeOptions)
        try replace("setCategory:mode:options:error:", with: category)
        try replace("setPreferredInput:error:", with: input)
        try replace("overrideOutputAudioPort:error:", with: output)
    }

    func uninstall() {
        for (method, original) in originals.reversed() { method_setImplementation(method, original) }
        originals = []
    }
}

private final class Keychain: SkydiveKeychainBox, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func read(account: String) throws -> Data? { lock.withLock { data } }
    func save(_ data: Data, account: String) { lock.withLock { self.data = data } }
    func delete(account: String) { lock.withLock { data = nil } }
}

private struct Peer: SkydivePeerConnection {
    func createAudioOnlyOffer() async throws -> String { "v=0\r\ns=offer\r\n" }
    func applyRemoteAnswer(_ sdp: String) async throws {}
    func sendDataChannelMessage(_ data: Data) async throws {}
    func setMicrophoneIsolated(_ isolated: Bool) async {}
    func microphoneLevel() async -> Double? { nil }
    func receivedPacketCount() async -> Int? { nil }
    func close() async {}
}

private actor MacAgent: BridgeCallSessionProtocol {
    private let stream = AsyncStream<BridgeCallEvent>.makeStream()
    func start(agentID: String, controlAddresses: [String], callInstructionPacket: String?, model: String?,
               effort: String?) async throws -> BridgeCallStartResult {
        .init(callID: "call", agentID: agentID, status: "live")
    }
    func events() async -> AsyncStream<BridgeCallEvent> { stream.stream }
    func sendUtterance(_ text: String, originID: String) async throws -> BridgeCallTurnReceipt { throw CancellationError() }
    func stopCurrentTurn(spoken: String?) async throws {}
    func close() async -> BridgeError? {
        stream.continuation.finish()
        return nil
    }
}

@MainActor
private final class Dictation: DictationBackend {
    final class Session: DictationBackendSession {
        func finish() {}
        func cancel() {}
    }
    nonisolated let kind = DictationBackendKind.custom
    private(set) var send: (@MainActor (DictationEvent) -> Void)?

    func start(configuration: DictationBackendConfiguration,
               onEvent: @escaping @MainActor (DictationEvent) -> Void,
               onAutoFinish: @escaping @MainActor () -> Void) -> any DictationBackendSession {
        send = onEvent
        return Session()
    }
}

private enum CallKind: CaseIterable {
    case chatGPT, chatGPTSharingScreen, screenControl, macAgent
}

@MainActor
private final class Call {
    private let kind: CallKind
    private let runtime: CallRuntime
    private let audio = SystemCallAudio()
    private var id: Int?

    init(_ kind: CallKind) async throws {
        self.kind = kind
        let box = Keychain()
        box.save(try JSONEncoder().encode(SkydiveAuthSession(accessToken: "test", expiresAt: .distantFuture)), account: "session")
        let auth = SkydiveAuthStore(keychain: box, refresh: { $0 })
        let account = SkydiveAccountClient(tokenProvider: auth) { request in
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                                                         httpVersion: nil, headerFields: nil))
            return (Data(#"{"transport":{"sdp":"v=0\r\ns=answer\r\n"}}"#.utf8), response)
        }
        runtime = CallRuntime(
            authStore: auth, media: .init(account: account, audio: audio) { _, _, _ in Peer() }, keychain: box,
            isLiveCallSupported: true, loadContext: { (CallProfile(), []) },
            bridgeCallSessionFactory: { MacAgent() }, dictationBackend: Dictation(),
            bridgeAudioActivator: audio, onBridgeSpeak: { _ in }
        )
        try await runtime.restoreAccount()
        runtime.enteredForeground()
        runtime.screenUnlocked()
    }

    func start() async throws {
        switch kind {
        case .chatGPT:
            try await runtime.startCall()
        case .chatGPTSharingScreen:
            try await runtime.startCall()
            try ScreenShareCapture.startAudio()
        case .screenControl:
            try ScreenShareCapture.startAudio()
            try await audio.activate(policy: CallAudioPolicy())
            return
        case .macAgent:
            try await runtime.startPCAgentCall(agentID: "agent", model: "model", effort: "high")
        }
        id = try XCTUnwrap(runtime.connectionID)
        checkStillLive()
    }

    func checkStillLive(line: UInt = #line) {
        guard kind != .screenControl else { return }
        guard case .live = runtime.state, runtime.connectionID == id else {
            XCTFail("\(kind) ended", line: line)
            return
        }
    }

    func stop() async {
        switch kind {
        case .chatGPT, .macAgent:
            await runtime.stop()
        case .chatGPTSharingScreen:
            ScreenShareCapture.stopAudio()
            await runtime.stop()
        case .screenControl:
            ScreenShareCapture.stopAudio()
            await audio.deactivate(policy: CallAudioPolicy())
        }
    }
}

@MainActor
private func eventually(_ message: String, _ condition: () -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(10)
    while !condition() {
        guard ContinuousClock.now < end else {
            XCTFail(message)
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
final class CallAudioTests: XCTestCase {
    private enum Chat: CaseIterable { case reading, dictation }

    private let audio = AudioSessionLog()
    private let dictation = Dictation()
    private var ends: [Bool] = []
    private var draft = ""

    override func setUp() async throws {
        try await eventually("The app is not active") { UIApplication.shared.applicationState == .active }
        try audio.install()
    }

    override func tearDown() async throws {
        audio.uninstall()
    }

    private func begin(_ chat: Chat, _ voice: Voice) async throws {
        ends = []
        switch chat {
        case .reading:
            try XCTSkipIf(SpeechVoice.chatUtterance(for: "A short reply.") == nil, "No system voice")
            voice.play("A short reply.") { self.ends.append($0) }
        case .dictation:
            await voice.listen("ko-KR", permission: { true }, ended: { self.ends.append($0) }) { self.draft = $0 }
            XCTAssertTrue(voice.listening)
        }
        XCTAssertNil(voice.warning)
        XCTAssertEqual(ends, [])
        XCTAssertTrue(audio.isOn)
    }

    private func end(_ chat: Chat, _ voice: Voice) throws {
        switch chat {
        case .reading:
            voice.stop()
            XCTAssertEqual(ends, [false])
        case .dictation:
            try XCTUnwrap(dictation.send)(.final("Draft"))
            XCTAssertEqual(ends, [true])
            XCTAssertEqual(draft, "Draft")
        }
        XCTAssertNil(voice.warning)
    }

    private func assertCallAudioUntouched(_ message: String, line: UInt = #line) {
        XCTAssertEqual(audio.events.filter { $0 != .on }, [], message, line: line)
    }

    func testChatDuringACallLeavesCallAudioAlone() async throws {
        for kind in CallKind.allCases {
            for chat in Chat.allCases {
                let call = try await Call(kind)
                try await call.start()
                XCTAssertTrue(audio.isOn, "\(kind)")
                audio.clear()
                let voice = Voice(dictationBackend: dictation)
                try await begin(chat, voice)
                try end(chat, voice)
                assertCallAudioUntouched("\(kind) \(chat)")
                call.checkStillLive()
                audio.clear()
                await call.stop()
                XCTAssertEqual(audio.events, [.off(notifies: true)], "\(kind) \(chat)")
                audio.clear()
            }
        }
    }

    func testDictationThatEndsLateOrFailsLeavesCallAudioAlone() async throws {
        for kind in CallKind.allCases {
            let call = try await Call(kind)
            try await call.start()
            audio.clear()
            let voice = Voice(dictationBackend: dictation)

            try await begin(.dictation, voice)
            voice.finish()
            try end(.dictation, voice)
            try XCTUnwrap(dictation.send)(.final("Late"))
            XCTAssertEqual(draft, "Draft")

            try await begin(.dictation, voice)
            try XCTUnwrap(dictation.send)(.failure)
            XCTAssertEqual(ends, [false])
            XCTAssertEqual(voice.warning, "audioError")

            try await begin(.dictation, voice)
            let old = try XCTUnwrap(dictation.send)
            voice.stop()
            old(.final("Late"))
            XCTAssertEqual(ends, [false])
            XCTAssertEqual(draft, "Draft")

            assertCallAudioUntouched("\(kind)")
            call.checkStillLive()
            await call.stop()
            audio.clear()
        }
    }

    func testCallThatStartsDuringChatKeepsItsAudio() async throws {
        for kind in CallKind.allCases {
            for chat in Chat.allCases {
                let voice = Voice(dictationBackend: dictation)
                try await begin(chat, voice)
                audio.clear()
                let call = try await Call(kind)
                try await call.start()
                XCTAssertTrue(audio.events.contains(.category(.playAndRecord, mixes: true)), "\(kind) \(chat)")
                audio.clear()
                try end(chat, voice)
                assertCallAudioUntouched("\(kind) \(chat)")
                call.checkStillLive()
                await call.stop()
                XCTAssertEqual(audio.events, [.off(notifies: true)], "\(kind) \(chat)")
                audio.clear()
            }
        }
    }

    func testCallThatEndsDuringChatLeavesChatRunning() async throws {
        for kind in CallKind.allCases {
            for chat in Chat.allCases {
                let call = try await Call(kind)
                try await call.start()
                let voice = Voice(dictationBackend: dictation)
                try await begin(chat, voice)
                audio.clear()
                await call.stop()
                XCTAssertEqual(audio.events, [], "\(kind) \(chat)")
                XCTAssertEqual(ends, [], "\(kind) \(chat)")
                try end(chat, voice)
                XCTAssertEqual(audio.events, [.off(notifies: true)], "\(kind) \(chat)")
                audio.clear()
            }
        }
    }

    func testChatWithoutACallGivesAudioBack() async throws {
        for chat in Chat.allCases {
            audio.clear()
            let voice = Voice(dictationBackend: dictation)
            try await begin(chat, voice)
            XCTAssertEqual(audio.events.first, .category(chat == .reading ? .playback : .playAndRecord, mixes: true))
            try end(chat, voice)
            XCTAssertEqual(audio.events.last, .off(notifies: true))
            XCTAssertEqual(audio.events.filter { $0 == .off(notifies: true) }.count, 1)
        }
    }

    func testReadingLeavesDictationOnAnotherScreenAlone() async throws {
        let first = Voice(dictationBackend: dictation)
        try await begin(.dictation, first)
        audio.clear()
        let second = Voice()
        try await begin(.reading, second)
        try end(.reading, second)
        XCTAssertTrue(first.listening)
        assertCallAudioUntouched("reading")
        ends = []
        try end(.dictation, first)
        XCTAssertEqual(audio.events.last, .off(notifies: true))
    }

    func testFailureToGiveAudioBackIsReportedAndRetried() async throws {
        let voice = Voice(dictationBackend: dictation)
        try await begin(.dictation, voice)
        audio.failNextStop()
        try XCTUnwrap(dictation.send)(.final("Draft"))
        XCTAssertEqual(ends, [false])
        XCTAssertEqual(voice.warning, "audioError")
        audio.clear()
        voice.stop()
        XCTAssertEqual(audio.events, [.off(notifies: true)])
        audio.clear()
        voice.stop()
        XCTAssertEqual(audio.events, [])
    }
}
