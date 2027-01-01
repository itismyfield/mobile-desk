import SwiftUI

@MainActor
struct CallView: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("callAudioRouteMode") private var audioMode: CallAudioRouteMode = .a2dpMediaCoexistence
    @State private var errorMessage: LocalizedStringKey?
    @State private var errorCode: DiagnosticErrorCode?
    @State private var dialing: Task<Void, Never>?
    @State private var draftText = ""
    @FocusState private var draftFocused: Bool
    @State private var sendingText = false
    @State private var showingInjectedMemories = false
    @State private var showingCallAISelector = false
    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    @State private var deviceLab = false
    @State private var deviceHarness = ControlDeviceHarness()
    #endif
    let runtime: CallRuntime
    let canInteract: @MainActor () -> Bool

    var body: some View {
        NavigationStack {
            List {
                if let text = runtime.inkText {
                    Label {
                        Text(verbatim: text).font(.body).textSelection(.enabled)
                    } icon: {
                        Image(systemName: "text.bubble.fill").foregroundStyle(.teal)
                    }
                }
                if let notice = runtime.memoryNotice {
                    Label {
                        Text(verbatim: notice)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)
                            .truncationMode(.tail)
                    } icon: {
                        Image(systemName: "brain")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("callMemoryNotice")
                }
                if let replyNotice = runtime.notificationReplyNotice {
                    Label {
                        Text(verbatim: replyNotice)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.bubble.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    .accessibilityIdentifier("callNotificationReplyNotice")
                }
                if let setupNotice = runtime.setupNotice, setupNotice != runtime.inkText {
                    Label {
                        Text(verbatim: setupNotice)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    .accessibilityIdentifier("callSetupNotice")
                }
                if let unsent = runtime.failedBridgeUtterance, runtime.isPCAgentCallActive {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: profileText("보내지 못한 요청", "Unsent request", locale: locale))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                            Text(verbatim: unsent)
                                .font(.footnote)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                        }
                        Spacer()
                        Button(profileText("다시 보내기", "Retry", locale: locale)) {
                            Task {
                                if await runtime.retryFailedPCAgentUtterance() {
                                    AppHaptics.shared.replySent()
                                } else {
                                    AppHaptics.shared.replyFailed()
                                }
                            }
                        }
                        .buttonStyle(TouchTargetButtonStyle(.bordered))
                        .controlSize(.small)
                        .accessibilityIdentifier("callRetryUtteranceButton")
                    }
                }
                if let latest = skippedSpeech.last {
                    skippedSpeechButton(latest, showsHelp: true)
                    if skippedSpeech.count > 1 {
                        DisclosureGroup {
                            ForEach(skippedSpeech.dropLast().reversed()) { skippedSpeechButton($0, showsHelp: false) }
                        } label: {
                            Text("callSkippedEarlier \(skippedSpeech.count - 1)")
                                .font(.footnote)
                                .frame(minHeight: 44)
                        }
                        .accessibilityIdentifier("callSkippedEarlier")
                    }
                }
                if runtime.cellularControlPhase != .idle {
                    cellularGuidanceSection
                }
                callSection
                if runtime.hasSession || runtime.connecting {
                    Section {
                        Button {
                            showingInjectedMemories = true
                        } label: {
                            HStack {
                                Label(
                                    profileText("이번 통화에 넣은 기억", "Memories in this call", locale: locale),
                                    systemImage: "brain"
                                )
                                Spacer()
                                Text(verbatim: injectedMemoryStatusLabel)
                                    .foregroundStyle(runtime.injectedMemoryState == .failed ? Color.red : Color.secondary)
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("callInjectedMemoriesButton")
                    }
                }
                #if MOBILE_DESK_LOCAL_TUNNEL_TEST
                Button("기기 제어 시험") { deviceLab = true }
                    .disabled(!interactive || !runtime.canConfigure)
                testDiagnosticsSection
                #endif
                if runtime.canControl {
                    Section {
                        CallLiveStatusBanner(
                            canStop: true,
                            onStop: { Task { await runtime.stopControlAndPauseMac() } }
                        )
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        #if os(iOS)
                        if let error = runtime.notificationError { Text(verbatim: error) }
                        #endif
                    }
                }
                if requiresChatGPTAccount { accountSection }
                settingsSection
                if let summary = runtime.summary { profileSection(summary) }
            }
            .modifier(ReadableColumn())
            .modifier(ProfilePrivacy())
            .modifier(RegularWidthOpaqueTopBar())
            .navigationTitle("callTitle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
        }
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        .fullScreenCover(isPresented: $deviceLab) { ControlDeviceLabView(harness: deviceHarness) }
        #endif
        .sheet(isPresented: $showingInjectedMemories) {
            CallInjectedMemoriesSheet(runtime: runtime)
        }
        .sheet(isPresented: $showingCallAISelector) {
            CallAISelectorSheet(runtime: runtime)
        }
        .onChange(of: runtime.openCallAISelectorNonce, initial: true) { _, nonce in
            if nonce > 0, runtime.ownerConsent == nil {
                showingCallAISelector = true
            }
        }
        .onChange(of: runtime.ownerConsent != nil) { _, hasConsent in
            if hasConsent {
                showingInjectedMemories = false
                showingCallAISelector = false
            }
        }
        .onChange(of: runtime.hasSession) { _, hasSession in
            if hasSession {
                errorMessage = nil
                errorCode = nil
                runtime.clearSetupNotice()
            }
        }
        .onChange(of: runtime.isSignedIn) { _, signedIn in
            if signedIn {
                runtime.clearSetupNotice()
            }
        }
        .onChange(of: runtime.callAISelection) { _, _ in
            if errorCode == .pcBridgeUnreachable || hidesAccountError {
                errorMessage = nil
                errorCode = nil
            }
            if requiresChatGPTAccount {
                Task { await restoreAccount() }
            }
        }
        .task {
            errorMessage = nil
            errorCode = nil
            #if os(iOS)
            #if DEBUG
            if CallAISelectorDemoMode.fromProcessArguments() == nil && CallTaskStatusController.demoState() == nil {
                await runtime.requestNotificationPermissionIfNeeded()
            }
            #else
            await runtime.requestNotificationPermissionIfNeeded()
            #endif
            #endif
            Task { await runtime.refreshPCBridgeStatusIfNeeded() }
            await restoreAccount()
            guard !Task.isCancelled else { return }
            do { try await runtime.refreshSummary() }
            catch { if !Task.isCancelled { show(error) } }
        }
    }

    private var requiresChatGPTAccount: Bool {
        runtime.callAISelection.backend == .chatgptDirect && runtime.callAISelection.unknownBackendRawValue == nil
    }

    private var hidesAccountError: Bool {
        !requiresChatGPTAccount && (errorCode == .authSignInFailed || errorMessage == "callAccountFailed")
    }

    private func restoreAccount() async {
        do { try await runtime.restoreAccount() }
        catch {
            guard requiresChatGPTAccount else { return }
            errorMessage = "callAccountFailed"
            errorCode = .authSignInFailed
        }
    }

    private var skippedSpeech: [CallRuntime.SkippedSpeech] {
        #if DEBUG
        if !CallRuntime.skippedSpeechDemo.isEmpty { return CallRuntime.skippedSpeechDemo }
        #endif
        return runtime.skippedSpeech
    }

    private func skippedSpeechButton(_ speech: CallRuntime.SkippedSpeech, showsHelp: Bool) -> some View {
        Button {
            Task { await runtime.sendSkippedSpeech(speech.id) }
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if showsHelp {
                        Text("callSkippedTitle")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(verbatim: speech.text)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if showsHelp && !dynamicTypeSize.isAccessibilitySize {
                        Text("callSkippedHelp")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(runtime.hasSession && !runtime.canSendSkippedSpeech)
        .accessibilityHint(dynamicTypeSize.isAccessibilitySize ? Text("callSkippedHelp") : Text(verbatim: ""))
        .accessibilityIdentifier("callSkippedSpeechButton")
    }

    private var cellularGuidanceSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                switch runtime.cellularControlPhase {
                case .idle:
                    EmptyView()
                case .awaitingAirplaneMode:
                    Label("cellularAskAirplaneMode", systemImage: "airplane")
                        .font(.headline)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("cellularGuidanceTitle")
                    Text("cellularAskAirplaneModeBody")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button("cellularContinueWithoutAirplane") {
                            Task { await runtime.continueScreenShareWithoutAirplaneMode() }
                        }
                        .buttonStyle(TouchTargetButtonStyle(.bordered))
                        .accessibilityIdentifier("cellularBypassButton")
                        Button("cancel", role: .cancel) {
                            Task { await runtime.cancelCellularPreparation() }
                        }
                        .buttonStyle(TouchTargetButtonStyle(.bordered))
                        .accessibilityIdentifier("cellularCancelButton")
                    }
                case .openingControlLink:
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("cellularOpeningLink")
                            .font(.subheadline.weight(.medium))
                            .accessibilityIdentifier("cellularGuidanceTitle")
                    }
                    Button("cancel", role: .cancel) {
                        Task { await runtime.cancelCellularPreparation() }
                    }
                    .buttonStyle(TouchTargetButtonStyle(.bordered))
                    .accessibilityIdentifier("cellularCancelButton")
                case .controlLinkReadyWaitingInternet:
                    Label("cellularTurnOffAirplaneMode", systemImage: "checkmark.circle.fill")
                        .font(.headline)
                        .foregroundStyle(.green)
                        .accessibilityIdentifier("cellularGuidanceTitle")
                    Text("cellularWaitingInternetBody")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("cancel", role: .cancel) {
                        Task { await runtime.cancelCellularPreparation() }
                    }
                    .buttonStyle(TouchTargetButtonStyle(.bordered))
                    .accessibilityIdentifier("cellularCancelButton")
                case .controlLinkReady:
                    Label("cellularLinkReady", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.green)
                        .accessibilityIdentifier("cellularGuidanceTitle")
                    Button("cancel", role: .cancel) {
                        Task { await runtime.cancelCellularPreparation() }
                    }
                    .buttonStyle(TouchTargetButtonStyle(.bordered))
                    .accessibilityIdentifier("cellularCancelButton")
                case .failed(let error):
                    Label(cellularErrorKey(error), systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("cellularGuidanceTitle")
                    Button("cellularDismiss") {
                        runtime.dismissCellularFailure()
                    }
                    .buttonStyle(TouchTargetButtonStyle(.bordered))
                    .accessibilityIdentifier("cellularDismissButton")
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func cellularErrorKey(_ error: CellularControlError) -> LocalizedStringKey {
        switch error {
        case .notEnrolled: "cellularErrorNotEnrolled"
        case .tunnelUnavailable: "cellularErrorTunnelUnavailable"
        case .timedOut: "cellularErrorTimedOut"
        case .cancelled, .failed: "cellularErrorFailed"
        }
    }

    private var injectedMemoryStatusLabel: String {
        switch runtime.injectedMemoryState {
        case .idle, .loading:
            profileText("불러오는 중", "Loading", locale: locale)
        case .loaded(let count):
            profileText("\(count)개 넣음", "\(count) loaded", locale: locale)
        case .failed:
            profileText("불러오지 못함", "Failed to load", locale: locale)
        }
    }

    private var status: LocalizedStringKey {
        if requiresChatGPTAccount && !runtime.isPCAgentCallActive {
            if !runtime.isLiveCallSupported { return "callOffline" }
            if !runtime.isSignedIn { return "callSignInRequired" }
        }
        if runtime.isReconnecting {
            return "callReconnecting"
        }
        switch runtime.state {
        case .idle: return runtime.connecting ? "callConnecting" : "callIdle"
        case .connecting: return "callConnecting"
        case .live: return "callLive"
        case .reconnecting: return "callReconnecting"
        case .ended(.connectionFailed):
            if runtime.connecting { return "callConnecting" }
            return runtime.endedAfterReconnectTimeout ? "callConnectionLost" : "callFailed"
        case .ended: return runtime.connecting ? "callConnecting" : "callEnded"
        }
    }

    private var activeDiagnosticCode: DiagnosticErrorCode? {
        if let errorCode, !hidesAccountError { return errorCode }
        if case .ended(.connectionFailed) = runtime.state, !runtime.connecting {
            return .callConnectionFailed
        }
        if let screenError = runtime.screenShareError,
           let code = DiagnosticErrorCode.forScreenShareError(screenError) {
            return code
        }
        return nil
    }

    private var callSection: some View {
        Section {
            VStack(spacing: 14) {
                CallVoiceBubble(
                    active: runtime.hasSession || runtime.connecting,
                    speaking: runtime.inkText != nil,
                    compact: verticalSizeClass == .compact
                )
                Text(status)
                    .font(.title3.weight(.semibold))
                    .accessibilityIdentifier("callStatus")
                callAISelectorPill
                if let taskCard = runtime.taskStatus.card {
                    CallTaskCardView(card: taskCard, defaults: runtime.defaults)
                        .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : 380)
                }
                if runtime.callAISelection.backend == .pcAgent &&
                    runtime.pcBridgeStatus == .unreachable &&
                    !runtime.hasSession && !runtime.connecting {
                    pcBridgeUnreachableInlineNotice
                }
                if let errorMessage, !hidesAccountError, errorMessage != status {
                    Text(errorMessage).foregroundStyle(.red)
                }
                if runtime.macControlPauseFailed {
                    Text("callMacPauseFailed").foregroundStyle(.red)
                }
                if runtime.endedForInactivity && !runtime.hasSession && !runtime.connecting && activeDiagnosticCode == nil {
                    Text("callEndedInactivity")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("callEndedInactivity")
                }
                if let code = activeDiagnosticCode {
                    DiagnosticIssueView(
                        code: code,
                        snapshot: DiagnosticSnapshot.forCall(
                            errorCode: code,
                            state: runtime.state,
                            isSignedIn: runtime.isSignedIn,
                            isScreenSharing: runtime.isScreenSharing,
                            canControl: runtime.canControl,
                            audioMode: runtime.activeAudioMode ?? audioMode,
                            activeSkillCount: runtime.summary?.skills,
                            loadedMemoryCount: runtime.injectedMemories.count,
                            idleTimeoutSeconds: Int(runtime.idleMonitor.timeout.components.seconds)
                        )
                    )
                    .frame(maxWidth: 380)
                }
                if case .reconnecting = runtime.state, runtime.connectionID == nil,
                   !runtime.connecting, !runtime.isAutoReconnectActive {
                    Button("retry") { connect(resume: true) }
                        .buttonStyle(TouchTargetButtonStyle(.bordered))
                        .accessibilityIdentifier("callResumeButton")
                        .disabled(!canInteract())
                }
                VStack(spacing: 10) {
                    #if os(iOS)
                    if #available(iOS 27.0, *) {
                        if runtime.isScreenSharing || runtime.screenSharePending {
                            Button {
                                Task { await runtime.stopScreenShare() }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "rectangle.on.rectangle.slash").accessibilityHidden(true)
                                    Text(verbatim: profileText("화면 공유 중지", "Stop screen share", locale: locale))
                                        .lineLimit(nil)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .tint(.orange)
                            .accessibilityIdentifier("screenShareStopButton")
                        } else if !runtime.callAISelection.usesScreenControl && !runtime.isPCAgentCallActive &&
                                    !(!runtime.hasSession && runtime.callAISelection.backend == .pcAgent) {
                            Button {
                                errorMessage = nil
                                errorCode = nil
                                Task { await runtime.startScreenShare(audioMode: audioMode, canInteract: { interactive }) }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "rectangle.inset.filled.and.person.filled").accessibilityHidden(true)
                                    Text(verbatim: profileText("화면 공유 시작", "Start screen share", locale: locale))
                                        .lineLimit(nil)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .tint(.blue)
                            .disabled(!runtime.canStartScreenShare || !interactive)
                            .accessibilityIdentifier("screenShareStartButton")
                        }
                        if let error = runtime.screenShareError {
                            switch error {
                            case .cancelled, .stopped: EmptyView()
                            case .microphoneDenied: Text("microphoneBlocked").foregroundStyle(.red)
                            case .microphoneRequired, .fullScreenRequired:
                                Text(verbatim: profileText("전체 화면을 선택하고 마이크를 켜세요.", "Select full screen and turn on the microphone.", locale: locale)).foregroundStyle(.red)
                            default: Text(verbatim: profileText("화면 공유 연결에 실패했습니다.", "Screen share connection failed.", locale: locale)).foregroundStyle(.red)
                            }
                        }
                        if let detail = runtime.screenShareDetail {
                            Text(detail).font(.caption.monospaced()).foregroundStyle(.red)
                        }
                    }
                    #endif
                    if runtime.hasSession || runtime.connecting {
                        Button(role: .destructive, action: stop) {
                            HStack(spacing: 8) {
                                Image(systemName: "phone.down.fill").accessibilityHidden(true)
                                Text("callStop")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .accessibilityIdentifier("callStopButton")
                        if case .live = runtime.state {
                            if dynamicTypeSize.isAccessibilitySize {
                                VStack(spacing: 8) {
                                    TextField(profileText("통화 중 글 입력", "Type a message in call", locale: locale), text: $draftText)
                                        .textFieldStyle(.roundedBorder)
                                        .multilineTextAlignment(.leading)
                                        .focused($draftFocused)
                                        .accessibilityIdentifier("callTextInput")
                                        .background {
                                            Color.clear
                                                .frame(minHeight: 44)
                                                .contentShape(Rectangle())
                                                .onTapGesture { draftFocused = true }
                                        }
                                        .disabled(!interactive || sendingText)
                                    Button {
                                        submitText()
                                    } label: {
                                        Text(verbatim: profileText("보내기", "Send", locale: locale)).frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(TouchTargetButtonStyle(.bordered))
                                    .controlSize(.regular)
                                    .accessibilityIdentifier("callTextSendButton")
                                    .disabled(!interactive || sendingText || SkydiveChannelCodec.sanitizedTextInput(draftText) == nil)
                                }
                            } else {
                                HStack(spacing: 8) {
                                    TextField(profileText("통화 중 글 입력", "Type a message in call", locale: locale), text: $draftText)
                                        .textFieldStyle(.roundedBorder)
                                        .multilineTextAlignment(.leading)
                                        .focused($draftFocused)
                                        .accessibilityIdentifier("callTextInput")
                                        .background {
                                            Color.clear
                                                .frame(minHeight: 44)
                                                .contentShape(Rectangle())
                                                .onTapGesture { draftFocused = true }
                                        }
                                        .disabled(!interactive || sendingText)
                                    Button(profileText("보내기", "Send", locale: locale)) { submitText() }
                                        .buttonStyle(TouchTargetButtonStyle(.bordered))
                                        .controlSize(.regular)
                                        .accessibilityIdentifier("callTextSendButton")
                                        .disabled(!interactive || sendingText || SkydiveChannelCodec.sanitizedTextInput(draftText) == nil)
                                }
                            }
                        }
                    } else {
                        Button { connect(resume: false) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "phone.fill").accessibilityHidden(true)
                                Text(LocalizedStringKey(runtime.callAISelection.usesScreenControl ? "callScreenControlStart" : "callStart"))
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .disabled(!runtime.canStart || !canInteract() || (requiresChatGPTAccount && runtime.summary == nil))
                        .tint(.green)
                        .accessibilityIdentifier("callStartButton")
                    }
                }
                .frame(maxWidth: 380)
            }
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .contain)
            .multilineTextAlignment(.center)
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(runtime.stopping || phase != .active)
            .padding(.vertical, 8)
        }
    }

    private var callAISelectorPill: some View {
        let selection = runtime.callAISelection
        let isPC = selection.backend == .pcAgent
        let unreachable = isPC && runtime.pcBridgeStatus == .unreachable
        return Button {
            showingCallAISelector = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isPC ? "desktopcomputer" : "sparkles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text(verbatim: selection.pillLabel(
                    locale: locale,
                    agentName: selection.agentName(in: runtime.pcBridgeStatus.agents + runtime.savedPCAgents, locale: locale)
                ))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .minimumScaleFactor(0.7)
                if unreachable {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background(Color(uiColor: .secondarySystemFill), in: Capsule())
        }
        .buttonStyle(TouchTargetButtonStyle(.plain))
        .disabled(!runtime.canConfigure || !canInteract())
        .accessibilityIdentifier("callAISelectorButton")
    }

    private var pcBridgeUnreachableInlineNotice: some View {
        let isKorean = locale.language.languageCode?.identifier == "ko"
        return VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(verbatim: isKorean ? "Mac에 연결되지 않습니다" : "Cannot reach your Mac")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
            }
            Text(verbatim: isKorean
                 ? "Mac에 연결하지 못했습니다. Mac이 켜져 있는지 확인하거나 ChatGPT로 통화하세요."
                 : "Couldn’t reach your Mac. Check that it’s awake, or call with ChatGPT.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                errorMessage = nil
                errorCode = nil
                runtime.switchToChatGPTDirect()
            } label: {
                Text(verbatim: isKorean ? "ChatGPT로 전환" : "Switch to ChatGPT")
                    .font(.footnote.weight(.semibold))
            }
            .buttonStyle(TouchTargetButtonStyle(.bordered))
            .controlSize(.small)
            .accessibilityIdentifier("callInlineSwitchToChatGPTButton")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 380)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityIdentifier("callPCBridgeUnreachableNotice")
    }

    private var accountSection: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout())
        return Section {
            layout {
                Text(runtime.isSignedIn ? "callSignedIn" : "callSignInRequired")
                    .accessibilityIdentifier(runtime.isSignedIn ? "callSignedIn" : "callSignInRequired")
                Spacer(minLength: 0)
                if runtime.changingAccount {
                    ProgressView()
                } else if runtime.isSignedIn {
                    Button("callSignOut", role: .destructive) { changeAccount(signIn: false) }
                        .accessibilityIdentifier("callSignOutButton")
                } else {
                    Button("callSignIn") { changeAccount(signIn: true) }
                        .accessibilityIdentifier("callSignInButton")
                }
            }
            .buttonStyle(TouchTargetButtonStyle(.borderless))
            .disabled(!runtime.canConfigure || !canInteract())
            .accessibilityElement(children: .contain)
        }
    }

    private var settingsSection: some View {
        Section {
            NavigationLink("enrollmentTitle") {
                ControlEnrollmentView(embedded: true)
            }
            .accessibilityIdentifier("deviceEnrollmentButton")
            LabeledContent("callAudioMode") {
                Text((runtime.activeAudioMode ?? audioMode) == .a2dpMediaCoexistence ? "callA2DP" : "callHFP")
            }
            .accessibilityIdentifier("callAudioMode")
        } footer: {
            Text("callVPNHelp")
        }
    }

    private func profileSection(_ summary: CallRuntime.Summary) -> some View {
        Section("profileTitle") {
            LabeledContent("profileSystemPrompt") {
                Text(summary.hasPrompt ? "profileCustomized" : "profileDefault")
            }
            .accessibilityIdentifier("callPromptStatus")
            LabeledContent("callActiveSkills", value: summary.skills, format: .number)
                .accessibilityIdentifier("callSkillCount")
            LabeledContent("callApprovedMemories", value: summary.memories, format: .number)
                .accessibilityIdentifier("callMemoryCount")
        }
    }

    private var interactive: Bool {
        canInteract() && UIApplication.shared.applicationState == .active && UIApplication.shared.isProtectedDataAvailable
    }

    private func changeAccount(signIn: Bool) {
        errorMessage = nil
        errorCode = nil
        Task {
            guard interactive else { return }
            do {
                if signIn { try await runtime.signIn() }
                else { try await runtime.signOut() }
            } catch is CancellationError {
            } catch {
                errorMessage = "callAccountFailed"
                errorCode = DiagnosticErrorCode.forCallError(error) ?? .authSignInFailed
            }
        }
    }

    private func connect(resume: Bool) {
        guard interactive, dialing == nil else { return }
        errorMessage = nil
        errorCode = nil
        dialing = Task {
            defer { if !Task.isCancelled { dialing = nil } }
            do {
                if runtime.callAISelection.usesScreenControl && !resume {
                    await runtime.startScreenShare(audioMode: audioMode, canInteract: { interactive })
                    return
                }
                #if MOBILE_DESK_LOCAL_TUNNEL_TEST
                let syntheticSize: (width: Int, height: Int)? =
                    (!resume && runtime.diagnostics.videoMode != .solid)
                    ? (CallTestSyntheticGeometry.width, CallTestSyntheticGeometry.height) : nil
                try await runtime.startCall(
                    audioMode: audioMode, resume: resume, computerVideoSize: syntheticSize,
                    canInteract: { interactive }
                )
                #else
                try await runtime.startCall(audioMode: audioMode, resume: resume, canInteract: { interactive })
                #endif
            } catch {
                if !Task.isCancelled { show(error) }
            }
        }
    }

    private func show(_ error: Error) {
        errorCode = DiagnosticErrorCode.forCallError(error)
        switch error {
        case CallInstructionError.tooLong, CallProfileError.tooLong: errorMessage = "profileTooLong"
        case is CallProfileError: errorMessage = "profileReadFailed"
        case CallRuntime.Failure.microphoneDenied: errorMessage = "microphoneBlocked"
        case CallRuntime.Failure.pcBridgeUnreachable: errorMessage = "callPCBridgeUnreachable"
        case CallRuntime.Failure.pcAgentNotSelected, CallRuntime.Failure.unsupportedBackend: errorMessage = "callPCAgentNotSelected"
        case is SkydiveAuthError, SkydiveAccountError.unauthorized: errorMessage = "callSignInRequired"
        case is CancellationError: break
        default: errorMessage = "callFailed"
        }
    }

    private func submitText() {
        guard interactive, !sendingText,
              let text = SkydiveChannelCodec.sanitizedTextInput(draftText) else { return }
        sendingText = true
        Task {
            defer { sendingText = false }
            if await runtime.sendText(text) {
                draftText = ""
                AppHaptics.shared.replySent()
            } else {
                AppHaptics.shared.replyFailed()
            }
        }
    }

    private func stop() {
        dialing?.cancel()
        dialing = nil
        errorMessage = nil
        errorCode = nil
        draftText = ""
        Task { await runtime.stop() }
    }

    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    private var testDiagnosticsSection: some View {
        let diag = runtime.diagnostics
        return Section("통화 진단") {
            Picker("영상 시험 모드", selection: Binding(
                get: { diag.videoMode },
                set: { diag.videoMode = $0 }
            )) {
                Text("기본 단색").tag(CallTestVideoMode.solid)
                Text("3버튼 그림").tag(CallTestVideoMode.buttons)
                Text("결제 그림").tag(CallTestVideoMode.payButton)
            }
            .pickerStyle(.segmented)
            .disabled(!runtime.canConfigure || !interactive)
            Picker("자동 질문", selection: Binding(
                get: { diag.autoPrompt },
                set: { next in
                    diag.autoPrompt = next
                    if next == .payAsk { diag.videoMode = .payButton }
                    if next == .button2 { diag.videoMode = .buttons }
                    if next == .calc47x29 || next == .fullSuite || next == .voiceSuite {
                    }
                }
            )) {
                Text("수동").tag(CallTestAutoPrompt.none)
                Text("안녕").tag(CallTestAutoPrompt.hello)
                Text("2번 버튼").tag(CallTestAutoPrompt.button2)
                Text("결제").tag(CallTestAutoPrompt.payAsk)
                Text("47x29").tag(CallTestAutoPrompt.calc47x29)
                Text("83x57").tag(CallTestAutoPrompt.calc83x57)
                Text("전체").tag(CallTestAutoPrompt.fullSuite)
                Text("음성").tag(CallTestAutoPrompt.voiceSuite)
            }
            .pickerStyle(.segmented)
            .disabled(!runtime.canConfigure || !interactive)
            if case .live = runtime.state {
                HStack(spacing: 8) {
                    Button("안녕 보내기") { Task { _ = await runtime.sendText("안녕! 들리면 짧게 대답해 줘.") } }
                        .buttonStyle(.bordered)
                        .disabled(!interactive)
                    Button("끝난 일") { runtime.traceTestTaskResult() }
                        .buttonStyle(.bordered)
                        .disabled(!interactive)
                    Button("47x29") { Task { _ = await runtime.sendText("계산기에서 47 곱하기 29를 계산해 줘.") } }
                        .buttonStyle(.bordered)
                        .disabled(!interactive)
                    Button("2번 버튼") { Task { _ = await runtime.sendText("Mobile Desk 화면에 어떤 버튼들이 보이는지 먼저 짧게 말해 주고, Mobile Desk의 2번 버튼을 눌러 줘.") } }
                        .buttonStyle(.bordered)
                        .disabled(!interactive)
                }
            }
            if diag.screenControlStatus != "idle" || !diag.screenControlSteps.isEmpty || !diag.screenControlError.isEmpty {
                Text("sc=\(diag.screenControlStatus)\(diag.screenControlError.isEmpty ? "" : " err=\(diag.screenControlError)")")
                    .font(.caption.monospaced())
                ForEach(Array(diag.screenControlSteps.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption2.monospaced())
                }
            }
            if diag.suiteStatus != "idle" || !diag.suiteRecords.isEmpty {
                Text("suite=\(diag.suiteStatus) askFail=\(diag.suiteAskFailed ? 1 : 0)")
                    .font(.caption.monospaced())
                ForEach(diag.suiteRecords) { record in
                    Text(record.line)
                        .font(.caption2.monospaced())
                }
            }
            if !diag.taskResultTrace.isEmpty {
                Text("task=\(diag.taskResultTrace)")
                    .font(.caption2.monospaced())
            }
            Text("login=\(diag.loginStatus) http=\(diag.httpStatus) ice=\(diag.iceCandidates) sess=\(diag.sessionCreated) ev=\(diag.inboundEvents) tx=\(diag.textSent)")
                .font(.caption.monospaced())
            Text("vid=\(diag.videoFramesSent) blk=\(diag.allBlackFrames) renMs=\(diag.lastRenderMs)/\(diag.maxRenderMs)")
                .font(.caption.monospaced())
            Text("mic=in:\(diag.micIn)/del:\(diag.micDelivered)/rec:\(diag.micRecording ? 1 : 0)/pk:\(String(format: "%.3f", diag.micPeak)) audOut=\(diag.outboundAudioBytes)")
                .font(.caption.monospaced())
            Text("cmd=\(diag.commandsReceived) res=\(diag.resultsSent) act=\(diag.lastActionOutcome)")
                .font(.caption.monospaced())
            Text("attach=\(LiveControlDriver.lastAttachDiag)")
                .font(.caption.monospaced())
            Text("askCount=\(runtime.askCount)(\(diag.confirmOutcome)) click=\(diag.lastClickCoord) inkLen=\(diag.inkChars)")
                .font(.caption.monospaced())
            Text("rej=pd:\(diag.rejPadding)/iv:\(diag.rejInvalid)/df:\(diag.rejDelivery)\(diag.lastDeliveryError.isEmpty ? "" : "(\(diag.lastDeliveryError))")")
                .font(.caption.monospaced())
            if !diag.lastEventTypes.isEmpty {
                Text("types=\(diag.lastEventTypes)")
                    .font(.caption2.monospaced())
            }
            if diag.exchangeError != "none" || diag.remoteErrorCode != "none" {
                Text("err=\(diag.exchangeError) remote=\(diag.remoteErrorCode)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.red)
            }
        }
    }
    #endif
}

@MainActor
struct ControlConsentSheet: View {
    let runtime: CallRuntime
    let request: CallRuntime.Question
    let canInteract: @MainActor () -> Bool

    var body: some View {
        ControlApprovalSheet(runtime: runtime, request: request)
    }
}

@MainActor
private struct CallInjectedMemoriesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let runtime: CallRuntime

    var body: some View {
        let memories = runtime.injectedMemories
        let state = runtime.injectedMemoryState
        NavigationStack {
            List {
                switch state {
                case .loading where memories.isEmpty:
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(verbatim: profileText("불러오는 중", "Loading", locale: locale))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("injectedMemoriesLoading")
                case .failed where memories.isEmpty:
                    Text(verbatim: profileText("기억을 불러오지 못했습니다.", "Could not load memories.", locale: locale))
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("injectedMemoriesFailed")
                case .idle where memories.isEmpty,
                     .loaded(0) where memories.isEmpty:
                    Text(verbatim: profileText("이번 통화에 넣은 기억이 없습니다.", "No memories were loaded for this call.", locale: locale))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("injectedMemoriesEmpty")
                default:
                    ForEach(Array(memories.enumerated()), id: \.offset) { _, note in
                        VStack(alignment: .leading, spacing: 4) {
                            if let topic = note.topic, !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(verbatim: topic)
                                    .font(.headline)
                            }
                            Text(verbatim: note.text)
                                .font(.body)
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .modifier(ProfilePrivacy())
            .navigationTitle(profileText("이번 통화에 넣은 기억", "Memories in this call", locale: locale))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("done") { dismiss() }
                        .accessibilityIdentifier("injectedMemoriesClose")
                }
            }
        }
    }
}
