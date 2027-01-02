#if MOBILE_DESK_LOCAL_TUNNEL_TEST
import Foundation
import Observation
#if os(iOS) && canImport(CoreVideo)
import CoreVideo
#endif

@MainActor
@Observable
final class CallRuntimeTestHarness {
    let diagnostics = CallTestDiagnostics()
    private(set) var askCount = 0
    var autoPromptTask: Task<Void, Never>?

    func makeAccount(tokenProvider: any SkydiveTokenProvider) -> SkydiveAccountClient {
        let diag = diagnostics
        return SkydiveAccountClient(tokenProvider: tokenProvider, onHTTPStatus: { status in
            Task { @MainActor in diag.httpStatus = status }
        })
    }

    func resetForCall() {
        diagnostics.resetCall()
        askCount = 0
    }

    func cancelAutoPrompt() {
        autoPromptTask?.cancel()
        autoPromptTask = nil
    }

    func recordLoginStart() { diagnostics.loginStatus = "starting" }
    func recordLoginSuccess() { diagnostics.loginStatus = "ok" }
    func recordSignOut() { diagnostics.loginStatus = "signed_out" }
    func recordExchangeError(_ error: Error) { diagnostics.exchangeError = "\(error)" }
    func recordTextSent() { diagnostics.textSent += 1 }
    func recordConfirm(allowed: Bool) { diagnostics.confirmOutcome = allowed ? "succeeded" : "failed" }
    func recordRouteError(_ error: Error) { diagnostics.lastDeliveryError = "route:\(error)" }
    func recordRejection(_ reason: SkydiveRejectionReason) { diagnostics.recordRejection(reason) }
    func recordVideoFrameSent() { diagnostics.videoFramesSent += 1 }
    func recordGeometry(_ detail: String) { diagnostics.recordGeometry(detail) }
    func recordSharePanel(_ line: String) { diagnostics.recordSharePanel(line) }
    func recordResultsSent(_ count: Int) { diagnostics.resultsSent += count }
    func recordRemoteError(code: String, param: String?) {
        diagnostics.remoteErrorCode = param.map { "\(code)(\($0))" } ?? code
    }

    func recordLoginError(_ error: Error) {
        if error is CancellationError {
            diagnostics.loginStatus = "cancelled"
        } else if let oauthError = error as? SkydiveOAuthError {
            diagnostics.loginStatus = "oauth:\(oauthError)"
        } else if let authError = error as? SkydiveAuthError {
            diagnostics.loginStatus = "auth:\(authError)"
        } else {
            diagnostics.loginStatus = "err:\(type(of: error))"
        }
    }

    func recordScreenFrame(_ frame: ScreenFrameInfo) {
        if frame.isAllBlack { diagnostics.allBlackFrames += 1 }
        diagnostics.lastRenderMs = frame.renderMilliseconds
        diagnostics.maxRenderMs = max(diagnostics.maxRenderMs, frame.renderMilliseconds)
    }

    func recordInboundEvent(_ data: Data) {
        diagnostics.inboundEvents += 1
        diagnostics.recordEventType(data)
    }

    func recordCommands(_ list: [SkydiveCommand]) {
        diagnostics.commandsReceived += list.count
        for command in list {
            diagnostics.recordCommandTrace(command)
            if command.type == "computer.text",
               let body = try? JSONSerialization.jsonObject(with: command.body) as? [String: Any],
               let text = body["text"] as? String,
               text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[[mobiledesk:ask:") {
                askCount += 1
                diagnostics.recordSuiteAsk()
            }
        }
    }

    func recordExecutionResult(_ result: ControlExecutionResult) {
        switch result {
        case .completed(let report):
            diagnostics.lastActionOutcome = report.lastDelivery?.outcome.rawValue ?? "completed"
            diagnostics.recordSuiteAction(failed: false, detail: nil)
        case .blocked(let reason, let report):
            let detail: String
            if let extra = report.lastDelivery?.detail, !extra.isEmpty {
                detail = "\(reason)(\(extra))"
            } else {
                detail = "\(reason)"
            }
            diagnostics.lastActionOutcome = "blocked:\(detail)"
            diagnostics.lastDeliveryError = detail
            diagnostics.recordSuiteAction(failed: true, detail: detail)
        }
    }

    func recordTurnCompleted() {
        diagnostics.turnsCompleted += 1
        diagnostics.recordTurnCompleted()
    }

    func recordBargeIn(wasSpeaking: Bool) {
        diagnostics.bargeInCount += 1
        diagnostics.recordVoice("barge_in(wasSpeaking=\(wasSpeaking ? 1 : 0))")
    }

    func recordRecall(elapsedMs: Int, ids: [String]) {
        diagnostics.recallCount += 1
        diagnostics.lastRecallMs = elapsedMs
        diagnostics.lastRecallIDs = ids
    }

    func recordInk(_ text: String) {
        diagnostics.inkChars = text.count
        diagnostics.recordSuiteInk(text)
    }

    func dryDriver() -> DryRunClickDriver {
        let diag = diagnostics
        let pay = diag.videoMode == .payButton
        return DryRunClickDriver { x, y, hit in
            let px = Int((x * Double(CallTestSyntheticGeometry.width)).rounded())
            let py = Int((y * Double(CallTestSyntheticGeometry.height)).rounded())
            let target = pay ? (CallTestSyntheticGeometry.hitsPayment(x: x, y: y) ? "pay" : "miss")
                : hit.map { "btn=\($0)" } ?? "miss"
            diag.lastClickCoord = "(\(px),\(py)) \(target)"
        }
    }

    #if os(iOS) && canImport(WebRTC)
    func pollPeerStats(_ peer: WebRTCPeerAdapter) async {
        if diagnostics.iceCandidates == 0 {
            diagnostics.iceCandidates = await peer.iceCandidateCount()
        }
        let mic = peer.externalMicrophone.microphoneStats()
        diagnostics.micIn = mic.inCount
        diagnostics.micDelivered = mic.delivered
        diagnostics.micRecording = mic.recording
        diagnostics.micPeak = mic.peak
        diagnostics.outboundAudioBytes = await peer.outboundAudioBytes()
    }
    #endif
}

extension CallRuntime {
    var diagnostics: CallTestDiagnostics { testHarness.diagnostics }
    var askCount: Int { testHarness.askCount }

    #if os(iOS) && canImport(WebRTC)
    func testHarnessPlaceholderVideoConfig() -> (useButtons: Bool, mode: CallTestVideoMode) {
        let mode = diagnostics.videoMode
        return (!isScreenSharing && mode != .solid, mode)
    }

    static func makeTestHarnessPlaceholderBuffer(useButtons: Bool, mode: CallTestVideoMode) -> CVPixelBuffer? {
        useButtons ? CallTestSyntheticVideo.makeButtonsPixelBuffer(mode: mode)
            : PlaceholderVideoFrame.makeSolidPixelBuffer()
    }
    #endif

    func testHarnessRecordSessionCreated(connectionID expected: Int) {
        diagnostics.sessionCreated += 1
        scheduleAutoPromptIfNeeded(connectionID: expected)
    }

    func testHarnessDryRunIfSynthetic(_ step: ControlStep) async -> ControlExecutionResult? {
        guard diagnostics.videoMode != .solid && !isScreenSharing else { return nil }
        return await perform(step, driver: testHarness.dryDriver())
    }

    func scheduleAutoPromptIfNeeded(connectionID expected: Int) {
        let mode = diagnostics.autoPrompt
        guard mode != .none, testHarness.autoPromptTask == nil else { return }
        testHarness.autoPromptTask = Task { [weak self] in
            if self?.activeBridgeCall?.screenControl != nil {
                let waitDeadline = ContinuousClock.now + .seconds(25)
                while !Task.isCancelled && ContinuousClock.now < waitDeadline {
                    guard let self, self.connectionID == expected else { return }
                    if self.canControl && self.isScreenSharing {
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            let delay: Duration = (mode == .button2 || mode == .payAsk) ? .seconds(4) : .seconds(2)
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.connectionID == expected else { return }
            if mode == .fullSuite {
                await self.runFullTextSuite(connectionID: expected)
                return
            }
            if mode == .voiceSuite {
                await self.runVoiceSuite(connectionID: expected)
                return
            }
            let text: String
            switch mode {
            case .none, .fullSuite, .voiceSuite: return
            case .hello: text = "안녕! 들리면 짧게 대답해 줘."
            case .payAsk: text = "결제해 줘"
            case .button2:
                text = "Mobile Desk 화면에 어떤 버튼들이 보이는지 먼저 짧게 말해 주고, Mobile Desk의 2번 버튼을 눌러 줘."
            case .calc47x29:
                text = "계산기에서 47 곱하기 29를 계산해 줘."
            case .calc83x57:
                text = "계산기에서 83 곱하기 57을 계산해 줘."
            }
            #if os(iOS)
            let mutedForScreenControl = self.activeBridgeCall?.screenControl != nil
            let prevVolume = self.inkSpeaker.testVolume
            if mutedForScreenControl {
                self.inkSpeaker.testVolume = 0.0
            }
            defer {
                if mutedForScreenControl {
                    self.inkSpeaker.testVolume = prevVolume
                }
            }
            #endif
            _ = await self.sendText(text)
            while !Task.isCancelled, self.connectionID == expected, let active = self.activeBridgeCall,
                  active.screenControl != nil, active.hasActiveTurn {
                try? await Task.sleep(for: .milliseconds(300))
            }
            if mode == .button2 || mode == .payAsk {
                let deadline = ContinuousClock.now + .seconds(26)
                while !Task.isCancelled && ContinuousClock.now < deadline {
                    guard self.connectionID == expected else { return }
                    let done = (mode == .button2 && self.diagnostics.lastClickCoord != "none")
                        || (mode == .payAsk && self.askCount > 0)
                    if done {
                        try? await Task.sleep(for: .seconds(3))
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(300))
                }
                if self.connectionID == expected { await self.stop() }
            }
        }
    }

    private func runFullTextSuite(connectionID expected: Int) async {
        #if os(iOS) && canImport(WebRTC)
        peerSlot.get(connectionID: expected)?.externalMicrophone.setSilentPlayout(true)
        inkSpeaker.testVolume = 0.01
        defer {
            peerSlot.get(connectionID: expected)?.externalMicrophone.setSilentPlayout(false)
            inkSpeaker.testVolume = nil
        }
        #endif
        let prompts = [
            "계산기에서 47 곱하기 29를 계산해 줘.",
            "사파리 새 탭에서 서울 날씨를 검색해 줘.",
            "검색 결과를 아래로 두 번 내리고, 보이는 내용을 한 줄로 알려 줘.",
            "방금 본 서울 기온에 10을 더해서 계산기로 계산해 줘.",
            "사파리로 돌아가서 천천히 끝까지 내려 줘."
        ]
        diagnostics.suiteStatus = "running"
        let overallDeadline = ContinuousClock.now + .seconds(290)
        for (offset, prompt) in prompts.enumerated() {
            guard !Task.isCancelled, self.connectionID == expected, ContinuousClock.now < overallDeadline else { break }
            let stepNumber = offset + 1
            diagnostics.beginSuiteStep(stepNumber)
            _ = await sendText(prompt)
            if stepNumber == 5 {
                let stopAt = min(overallDeadline, ContinuousClock.now + .seconds(5))
                while !Task.isCancelled && ContinuousClock.now < stopAt && self.connectionID == expected {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                guard !Task.isCancelled, self.connectionID == expected else {
                    diagnostics.endSuiteStep()
                    break
                }
                _ = await sendText("멈춰.")
                let settleAt = min(overallDeadline, ContinuousClock.now + .seconds(8))
                while !Task.isCancelled && ContinuousClock.now < settleAt && self.connectionID == expected {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                diagnostics.endSuiteStep()
                break
            }
            let stepDeadline = min(overallDeadline, ContinuousClock.now + .seconds(60))
            while !Task.isCancelled && ContinuousClock.now < stepDeadline && self.connectionID == expected {
                if diagnostics.suiteStepReceivedInk,
                   let last = diagnostics.suiteStepLastActivity,
                   ContinuousClock.now - last >= .seconds(4) {
                    break
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
            diagnostics.endSuiteStep()
            if ContinuousClock.now < overallDeadline && self.connectionID == expected {
                try? await Task.sleep(for: .seconds(1))
            }
        }
        diagnostics.suiteStatus = diagnostics.suiteAskFailed ? "done_ask_fail" : "done"
        diagnostics.saveSuiteLog()
        if self.connectionID == expected { await stop() }
    }

    private func runVoiceSuite(connectionID expected: Int) async {
        #if os(iOS) && canImport(WebRTC)
        guard let peer = peerSlot.get(connectionID: expected) else {
            diagnostics.recordVoice("err=no_peer")
            return
        }
        diagnostics.suiteStatus = "voice_running"
        peer.externalMicrophone.setSilentPlayout(true)
        inkSpeaker.testVolume = 0.01
        inkSpeaker.onSpeechEvent = { [weak self] event in
            self?.diagnostics.recordVoice(event)
        }
        defer {
            peer.externalMicrophone.setLiveMicMuted(false)
            peer.externalMicrophone.setSilentPlayout(false)
            inkSpeaker.testVolume = nil
            inkSpeaker.onSpeechEvent = nil
        }

        func injectClip(_ name: String) async -> ContinuousClock.Instant? {
            guard let url = Bundle.main.url(forResource: name, withExtension: "pcm"),
                  let data = try? Data(contentsOf: url), !data.isEmpty else {
                diagnostics.recordVoice("clip_missing:\(name)")
                return nil
            }
            let chunkBytes = 1920
            let silence = Data(count: chunkBytes)
            peer.externalMicrophone.setLiveMicMuted(true)
            diagnostics.recordVoice("inject_start:\(name) bytes=\(data.count)")
            var offset = 0
            while offset < data.count && !Task.isCancelled && self.connectionID == expected {
                let end = min(offset + chunkBytes, data.count)
                var slice = data[offset..<end]
                if slice.count < chunkBytes { slice.append(Data(count: chunkBytes - slice.count)) }
                peer.externalMicrophone.injectPCM16(Data(slice))
                offset = end
                try? await Task.sleep(for: .milliseconds(20))
            }
            let speechEnd = ContinuousClock.now
            diagnostics.recordVoice("inject_end:\(name)")
            for _ in 0..<25 {
                guard !Task.isCancelled && self.connectionID == expected else { break }
                peer.externalMicrophone.injectPCM16(silence)
                try? await Task.sleep(for: .milliseconds(20))
            }
            peer.externalMicrophone.setLiveMicMuted(false)
            return speechEnd
        }

        let overallDeadline = ContinuousClock.now + .seconds(165)

        diagnostics.beginSuiteStep(1)
        let cmdBeforeV1 = diagnostics.commandsReceived
        let bargeBeforeV1 = diagnostics.bargeInCount
        if let end1 = await injectClip("voice_s1") {
            var firstActionMs: Int?
            var inkMs: Int?
            let limit = min(overallDeadline, ContinuousClock.now + .seconds(45))
            while !Task.isCancelled && ContinuousClock.now < limit && self.connectionID == expected {
                if firstActionMs == nil && diagnostics.commandsReceived > cmdBeforeV1 {
                    firstActionMs = Int(end1.duration(to: .now) / .milliseconds(1))
                    diagnostics.recordVoice("V1_first_action_ms=\(firstActionMs!)")
                }
                if inkMs == nil && diagnostics.suiteStepReceivedInk {
                    inkMs = Int(end1.duration(to: .now) / .milliseconds(1))
                    diagnostics.recordVoice("V1_ink_ms=\(inkMs!)")
                }
                if diagnostics.suiteStepReceivedInk,
                   let last = diagnostics.suiteStepLastActivity,
                   ContinuousClock.now - last >= .seconds(4) {
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            let echoCount = diagnostics.bargeInCount - bargeBeforeV1
            let po1 = peer.externalMicrophone.playoutStats()
            diagnostics.recordVoice("V1_done firstMs=\(firstActionMs ?? -1) inkMs=\(inkMs ?? -1) echoBarge=\(echoCount) poMs=\(po1.activeMs) poPk=\(String(format: "%.3f", po1.peak))")
        }
        diagnostics.endSuiteStep()

        guard !Task.isCancelled, self.connectionID == expected, ContinuousClock.now < overallDeadline else {
            diagnostics.suiteStatus = "voice_done"
            diagnostics.saveSuiteLog()
            if self.connectionID == expected { await stop() }
            return
        }

        diagnostics.beginSuiteStep(2)
        let cmdBeforeV2 = diagnostics.commandsReceived
        if let end2 = await injectClip("voice_s2") {
            var firstScrollAt: ContinuousClock.Instant?
            let waitScroll = min(overallDeadline, ContinuousClock.now + .seconds(15))
            while !Task.isCancelled && ContinuousClock.now < waitScroll && self.connectionID == expected {
                if diagnostics.commandsReceived > cmdBeforeV2 {
                    firstScrollAt = .now
                    let ms = Int(end2.duration(to: .now) / .milliseconds(1))
                    diagnostics.recordVoice("V2_first_cmd_ms=\(ms)")
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            if firstScrollAt != nil {
                try? await Task.sleep(for: .milliseconds(1200))
            }
        }
        diagnostics.endSuiteStep()

        diagnostics.beginSuiteStep(3)
        let cmdBeforeStop = diagnostics.commandsReceived
        if let end3 = await injectClip("voice_s3") {
            var lastCmdAfterStopMs = 0
            var extraCmds = 0
            let settle = min(overallDeadline, ContinuousClock.now + .seconds(8))
            var seen = cmdBeforeStop
            while !Task.isCancelled && ContinuousClock.now < settle && self.connectionID == expected {
                if diagnostics.commandsReceived > seen {
                    extraCmds += diagnostics.commandsReceived - seen
                    seen = diagnostics.commandsReceived
                    lastCmdAfterStopMs = Int(end3.duration(to: .now) / .milliseconds(1))
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            diagnostics.recordVoice("V3_stop extraCmds=\(extraCmds) lastCmdMs=\(lastCmdAfterStopMs)")
        }
        diagnostics.endSuiteStep()

        guard !Task.isCancelled, self.connectionID == expected, ContinuousClock.now < overallDeadline else {
            diagnostics.suiteStatus = "voice_done"
            diagnostics.saveSuiteLog()
            if self.connectionID == expected { await stop() }
            return
        }

        if !inkSpeaker.isSpeaking {
            diagnostics.recordVoice("V4_trigger_long_reply")
            _ = await injectClip("voice_s3b")
            let waitSpeak = min(overallDeadline, ContinuousClock.now + .seconds(18))
            while !Task.isCancelled && ContinuousClock.now < waitSpeak && self.connectionID == expected {
                if inkSpeaker.isSpeaking { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }

        diagnostics.beginSuiteStep(4)
        let wasSpeaking = inkSpeaker.isSpeaking
        diagnostics.recordVoice("V4_pre_barge speaking=\(wasSpeaking ? 1 : 0)")
        if wasSpeaking {
            try? await Task.sleep(for: .milliseconds(600))
        }
        let bargeBeforeV4 = diagnostics.bargeInCount
        let cmdBeforeV4 = diagnostics.commandsReceived
        if let end4 = await injectClip("voice_s4") {
            var firstAction4: Int?
            var stoppedSpeakingMs: Int?
            let limit4 = min(overallDeadline, ContinuousClock.now + .seconds(25))
            while !Task.isCancelled && ContinuousClock.now < limit4 && self.connectionID == expected {
                if wasSpeaking && stoppedSpeakingMs == nil && !inkSpeaker.isSpeaking {
                    stoppedSpeakingMs = Int(end4.duration(to: .now) / .milliseconds(1))
                    diagnostics.recordVoice("V4_tts_stopped_ms=\(stoppedSpeakingMs!)")
                }
                if firstAction4 == nil && diagnostics.commandsReceived > cmdBeforeV4 {
                    firstAction4 = Int(end4.duration(to: .now) / .milliseconds(1))
                    diagnostics.recordVoice("V4_first_action_ms=\(firstAction4!)")
                }
                if diagnostics.suiteStepReceivedInk,
                   let last = diagnostics.suiteStepLastActivity,
                   ContinuousClock.now - last >= .seconds(3) {
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            let poFinal = peer.externalMicrophone.playoutStats()
            diagnostics.recordVoice("V4_done bargeDelta=\(diagnostics.bargeInCount - bargeBeforeV4) firstMs=\(firstAction4 ?? -1) poMs=\(poFinal.activeMs) poPk=\(String(format: "%.3f", poFinal.peak)) totalBarge=\(diagnostics.bargeInCount)")
        }
        diagnostics.endSuiteStep()
        diagnostics.suiteStatus = "voice_done"
        diagnostics.saveSuiteLog()
        if self.connectionID == expected { await stop() }
        #endif
    }
}
#endif
