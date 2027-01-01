import SwiftUI

@MainActor
struct CallAISelectorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let runtime: CallRuntime

    @State private var draft: CallAISelection
    @State private var retryingBridge = false

    init(runtime: CallRuntime) {
        self.runtime = runtime
        _draft = State(initialValue: runtime.callAISelection)
    }

    private var isKorean: Bool {
        locale.language.languageCode?.identifier == "ko"
    }

    private var selectedKnownBackend: CallAIBackend? {
        draft.unknownBackendRawValue == nil ? draft.backend : nil
    }

    private var isConfirmDisabled: Bool {
        guard draft.unknownBackendRawValue == nil,
              draft.backend == .pcAgent,
              case .reachable(let agents) = runtime.pcBridgeStatus,
              !agents.isEmpty else {
            return false
        }
        guard let selectedID = draft.pcAgentID, !selectedID.isEmpty else {
            return true
        }
        return !agents.contains(where: { $0.id == selectedID })
    }

    var body: some View {
        NavigationStack {
            List {
                backendSection
                if let unknown = draft.unknownBackendRawValue {
                    unknownBackendSection(rawValue: unknown)
                } else if draft.backend == .pcAgent {
                    pcAgentDetailSections
                } else {
                    Section {
                        ForEach(ChatGPTCallMode.allCases, id: \.self) { mode in
                            Button {
                                draft.chatGPTMode = mode
                                AppHaptics.shared.selectionChanged()
                            } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(mode == .skydive ? LocalizedStringKey("callModeSkydive") : LocalizedStringKey("callModeScreenControl"))
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Text(mode == .skydive ? LocalizedStringKey("callModeHintSkydive") : LocalizedStringKey("callModeHintScreenControl"))
                                            .font(.footnote)
                                            .foregroundStyle(.secondaryText)
                                    }
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    if draft.chatGPTMode == mode {
                                        Image(systemName: "checkmark")
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(Color.accentText)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(draft.chatGPTMode == mode ? .isSelected : [])
                        }
                    } header: {
                        Text("callChatGPTMode").foregroundStyle(.secondaryText)
                    }
                }
                if dynamicTypeSize.isAccessibilitySize {
                    Section {
                        confirmButton
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(text("통화할 AI 고르기", "Choose Call AI"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(text("닫기", "Close")) {
                        dismiss()
                    }
                    .tint(.primary)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !dynamicTypeSize.isAccessibilitySize {
                    confirmBar
                }
            }
        }
        .presentationDragIndicator(.visible)
        .animation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion), value: runtime.pcBridgeStatus)
        .animation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion), value: draft.backend)
        .animation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion), value: draft.unknownBackendRawValue)
        .task {
            reconcilePCAgentSelection()
            await runtime.refreshPCBridgeStatusIfNeeded()
            reconcilePCAgentSelection()
        }
        .onChange(of: runtime.pcBridgeStatus) { _, _ in
            reconcilePCAgentSelection()
        }
    }

    private var backendSection: some View {
        Section {
            ForEach(CallAIBackend.allCases) { backend in
                backendRow(backend)
            }
        } footer: {
            Text(verbatim: text(
                "고른 AI는 다음 통화와 제어 센터 버튼에 그대로 적용됩니다.",
                "Applies to your next call and the Control Center button."
            ))
            .foregroundStyle(.secondaryText)
        }
    }

    private func backendRow(_ backend: CallAIBackend) -> some View {
        let isSelected = selectedKnownBackend == backend

        return Button {
            selectBackend(backend)
        } label: {
            HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 12) {
                Image(systemName: iconName(for: backend))
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(isSelected ? Color.accentText : .secondaryText)
                    .frame(width: 28, alignment: .center)
                    .padding(.top, dynamicTypeSize.isAccessibilitySize ? 4 : 0)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: backend.title(locale: locale))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: backend.summary(locale: locale))
                        .font(.footnote)
                        .foregroundStyle(.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.accentText)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("callAIBackendOption.\(backend.rawValue)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func unknownBackendSection(rawValue: String) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    text(
                        "이 버전에서 지원하지 않는 AI 설정 (\(rawValue))",
                        "Unsupported AI setting (\(rawValue))"
                    ),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.warningText)
                .accessibilityAddTraits(.isHeader)

                Text(verbatim: text(
                    "위 목록에서 ChatGPT나 PC 에이전트를 다시 고르세요.",
                    "Choose ChatGPT or PC Agent from the list above."
                ))
                .font(.footnote)
                .foregroundStyle(.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)
            .accessibilityIdentifier("unknownBackendNoticeCard")
        }
    }

    @ViewBuilder
    private var pcAgentDetailSections: some View {
        switch runtime.pcBridgeStatus {
        case .checking:
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(verbatim: text(
                        "Mac 연결을 확인하고 있습니다",
                        "Checking Mac connection"
                    ))
                    .font(.subheadline)
                    .foregroundStyle(.secondaryText)
                }
                .frame(minHeight: 44)
            }
        case .unreachable:
            pcUnreachableSection
        case .reachable(let agents):
            pcAgentListSection(agents: agents)
            pcModelPresetSection
        }
    }

    private var pcUnreachableSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Label(
                    text("Mac에 연결되지 않습니다", "Cannot reach your Mac"),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.warningText)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("pcUnreachableTitle")
                .fixedSize(horizontal: false, vertical: true)

                Text(verbatim: text(
                    "Mac에 연결하지 못했습니다. Mac이 켜져 있는지 확인하거나 ChatGPT로 통화하세요.",
                    "Couldn’t reach your Mac. Check that it’s awake, or call with ChatGPT."
                ))
                .font(.footnote)
                .foregroundStyle(.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(spacing: 8) {
                        unreachableActionButtons
                    }
                } else {
                    HStack(spacing: 10) {
                        unreachableActionButtons
                    }
                }
            }
            .padding(.vertical, 4)
            .accessibilityIdentifier("pcUnreachableCard")
        }
    }

    @ViewBuilder
    private var unreachableActionButtons: some View {
        Button {
            AppHaptics.shared.replySent()
            runtime.switchToChatGPTDirect()
            dismiss()
        } label: {
            Text(verbatim: text("ChatGPT로 전환", "Switch to ChatGPT"))
                .frame(maxWidth: .infinity, minHeight: 36)
        }
        .buttonStyle(.borderedProminent)
        .tint(.accentFill)
        .accessibilityIdentifier("switchToChatGPTDirectButton")

        if runtime.hasPCBridgeProbe {
            Button {
                guard !retryingBridge else { return }
                retryingBridge = true
                AppHaptics.shared.gestureModeChanged()
                Task {
                    defer { retryingBridge = false }
                    await runtime.refreshPCBridgeStatus()
                    AppHaptics.shared.finished(runtime.pcBridgeStatus.isReachable)
                    reconcilePCAgentSelection()
                }
            } label: {
                Text(verbatim: text("다시 확인", "Check Again"))
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(TintedButtonStyle())
            .disabled(retryingBridge)
            .accessibilityIdentifier("retryPCBridgeButton")
        }
    }

    private func pcAgentListSection(agents: [BridgeAgent]) -> some View {
        Section {
            if agents.isEmpty {
                Label(
                    text(
                        "허용된 에이전트가 없습니다. 대화 탭에서 Mac 연결을 먼저 확인하세요.",
                        "No granted agents found. Check your Mac connection in the Chat tab first."
                    ),
                    systemImage: "desktopcomputer"
                )
                .font(.footnote)
                .foregroundStyle(.secondaryText)
                .padding(.vertical, 4)
            } else {
                ForEach(agents) { agent in
                    agentRow(agent)
                }
            }
        } header: {
            agentListHeader
        }
        .accessibilityIdentifier("pcAgentListCard")
    }

    @ViewBuilder
    private var agentListHeader: some View {
        let title = Text(verbatim: text("통화할 에이전트", "Agent for Calls")).foregroundStyle(.secondaryText)
        let badge = HStack(spacing: 5) {
            Circle()
                .fill(Color.green)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(verbatim: text("Mac 연결됨", "Mac connected"))
                .foregroundStyle(.successText)
        }

        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                title
                badge
            }
        } else {
            HStack {
                title
                Spacer()
                badge
            }
        }
    }

    private func agentRow(_ agent: BridgeAgent) -> some View {
        let isSelected = draft.pcAgentID == agent.id

        return Button {
            draft.pcAgentID = agent.id
            AppHaptics.shared.selectionChanged()
        } label: {
            HStack(spacing: 12) {
                AgentBotAvatarView(agentID: agent.id, status: nil, size: 32)

                Text(verbatim: agent.title(locale))
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.accentText)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pcAgentRow.\(agent.id)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var pcModelPresetSection: some View {
        Section {
            SegmentedChoice(
                title: Text(verbatim: text("기본 모델", "Default Model")),
                selection: Binding(
                    get: { draft.pcModelPreset },
                    set: { next in
                        draft.pcModelPreset = next
                        AppHaptics.shared.selectionChanged()
                    }
                ),
                options: CallPCModelPreset.allCases.map { ($0, Text(verbatim: $0.title(locale: locale))) }
            )
            .accessibilityIdentifier("pcModelPresetPicker")
        } header: {
            Text(verbatim: text("기본 모델", "Default Model"))
                .foregroundStyle(.secondaryText)
        } footer: {
            Text(verbatim: "\(draft.pcModel) · \(draft.pcEffort)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var confirmBar: some View {
        VStack(spacing: 0) {
            Divider()
            confirmButton
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
        .background(.bar)
    }

    @ViewBuilder
    private var confirmButton: some View {
        Group {
            if confirmButtonIsMuted {
                Button {
                    commitSelection()
                } label: {
                    Text(verbatim: confirmButtonTitle)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(TintedButtonStyle())
                .controlSize(.large)
            } else {
                Button {
                    commitSelection()
                } label: {
                    Text(verbatim: confirmButtonTitle)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.accentFill)
                .controlSize(.large)
            }
        }
        .disabled(isConfirmDisabled)
        .accessibilityIdentifier("callAISelectorConfirmButton")
    }

    private func commitSelection() {
        runtime.updateCallAISelection(draft)
        AppHaptics.shared.replySent()
        dismiss()
    }

    private var confirmButtonTitle: String {
        if draft.unknownBackendRawValue != nil {
            return text("현재 설정 유지", "Keep Current Setting")
        }
        switch draft.backend {
        case .chatgptDirect:
            let label = draft.pillLabel(locale: locale, agentName: nil)
            return text("\(label) 저장", "Save \(label)")
        case .pcAgent:
            if runtime.pcBridgeStatus == .unreachable {
                return text("PC 에이전트 선택 유지", "Keep PC Agent Selection")
            }
            return CallAISelection.saveTitle(
                agentName: draft.agentName(in: runtime.pcBridgeStatus.agents + runtime.savedPCAgents, locale: locale),
                locale: locale
            )
        }
    }

    private var confirmButtonIsMuted: Bool {
        draft.unknownBackendRawValue != nil ||
            (draft.backend == .pcAgent && runtime.pcBridgeStatus == .unreachable)
    }

    private func selectBackend(_ backend: CallAIBackend) {
        let apply = {
            draft.backend = backend
            draft.unknownBackendRawValue = nil
            reconcilePCAgentSelection()
        }
        withAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion), apply)
        AppHaptics.shared.selectionChanged()
    }

    private func reconcilePCAgentSelection() {
        guard draft.unknownBackendRawValue == nil, draft.backend == .pcAgent else { return }
        switch runtime.pcBridgeStatus {
        case .reachable(let agents):
            guard !agents.isEmpty else { return }
            if let current = draft.pcAgentID, agents.contains(where: { $0.id == current }) {
                return
            }
            draft.pcAgentID = agents.first?.id
        case .checking, .unreachable:
            if draft.pcAgentID == nil {
                draft.pcAgentID = runtime.savedPCAgents.first?.id
            }
        }
    }

    private func iconName(for backend: CallAIBackend) -> String {
        switch backend {
        case .chatgptDirect: "sparkles"
        case .pcAgent: "desktopcomputer"
        }
    }

    private func text(_ ko: String, _ en: String) -> String {
        isKorean ? ko : en
    }
}
