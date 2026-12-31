import Foundation

enum CallAIBackend: String, CaseIterable, Identifiable, Sendable, Hashable {
    case chatgptDirect = "chatgpt_direct"
    case pcAgent = "pc_agent"

    var id: String { rawValue }

    func title(locale: Locale) -> String {
        let isKorean = locale.language.languageCode?.identifier == "ko"
        switch self {
        case .chatgptDirect:
            return "ChatGPT"
        case .pcAgent:
            return isKorean ? "PC 에이전트" : "PC Agent"
        }
    }

    func summary(locale: Locale) -> String {
        let isKorean = locale.language.languageCode?.identifier == "ko"
        switch self {
        case .chatgptDirect:
            return isKorean
                ? "빠른 응답 · 폰만으로 동작 · 구독 사용량"
                : "Fast replies · phone only · ChatGPT plan"
        case .pcAgent:
            return isKorean
                ? "긴 작업·에이전트 도구 연동 · Mac 켜짐 필요 · Claude 구독"
                : "Runs agent tasks on your Mac · Mac awake · Claude plan"
        }
    }
}

enum CallPCModelPreset: String, CaseIterable, Identifiable, Sendable, Hashable {
    case sonnetLow = "claude-sonnet-5-6"
    case opusHigh = "claude-opus-5-6"

    var id: String { rawValue }

    var modelID: String { rawValue }

    var effort: String {
        switch self {
        case .sonnetLow: "low"
        case .opusHigh: "high"
        }
    }

    func title(locale: Locale) -> String {
        let isKorean = locale.language.languageCode?.identifier == "ko"
        switch self {
        case .sonnetLow:
            return isKorean ? "Sonnet 5.6 · 빠름" : "Sonnet 5.6 · Fast"
        case .opusHigh:
            return isKorean ? "Opus 5.6 · 깊게" : "Opus 5.6 · Deep"
        }
    }
}

enum CallPCBridgeStatus: Sendable, Equatable {
    case reachable(agents: [BridgeAgent])
    case unreachable
    case checking

    var isReachable: Bool {
        if case .reachable = self { return true }
        return false
    }

    var agents: [BridgeAgent] {
        if case .reachable(let agents) = self { return agents }
        return []
    }
}

enum ChatGPTCallMode: String, CaseIterable, Sendable {
    case skydive, screenControl

    func name(locale: Locale) -> String {
        switch self {
        case .skydive: "Skydive"
        case .screenControl: locale.language.languageCode?.identifier == "ko" ? "화면 조작" : "Screen control"
        }
    }
}

struct CallAISelection: Sendable, Equatable {
    var chatGPTMode: ChatGPTCallMode
    var usesScreenControl: Bool { backend == .chatgptDirect && unknownBackendRawValue == nil && chatGPTMode == .screenControl }
    var backend: CallAIBackend
    var pcAgentID: String?
    var pcModel: String
    var pcEffort: String
    var unknownBackendRawValue: String?

    init(
        backend: CallAIBackend = .chatgptDirect,
        chatGPTMode: ChatGPTCallMode = .skydive,
        pcAgentID: String? = nil,
        pcModel: String = CallPCModelPreset.sonnetLow.modelID,
        pcEffort: String = CallPCModelPreset.sonnetLow.effort,
        unknownBackendRawValue: String? = nil
    ) {
        self.chatGPTMode = chatGPTMode
        self.backend = backend
        let trimmed = pcAgentID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.pcAgentID = (trimmed?.isEmpty == false) ? trimmed : nil
        let cleanModel = pcModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.pcModel = cleanModel.isEmpty ? CallPCModelPreset.sonnetLow.modelID : cleanModel
        let cleanEffort = pcEffort.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanEffort.isEmpty {
            self.pcEffort = cleanEffort
        } else {
            self.pcEffort = self.pcModel == CallPCModelPreset.opusHigh.modelID
                ? CallPCModelPreset.opusHigh.effort
                : CallPCModelPreset.sonnetLow.effort
        }
        let cleanUnknown = unknownBackendRawValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanUnknown, !cleanUnknown.isEmpty, CallAIBackend(rawValue: cleanUnknown) == nil {
            self.unknownBackendRawValue = cleanUnknown
        } else {
            self.unknownBackendRawValue = nil
        }
    }

    static let defaultSelection = CallAISelection()

    var persistedBackendRawValue: String {
        unknownBackendRawValue ?? backend.rawValue
    }

    var pcModelPreset: CallPCModelPreset {
        get {
            pcModel == CallPCModelPreset.opusHigh.modelID ? .opusHigh : .sonnetLow
        }
        set {
            pcModel = newValue.modelID
            pcEffort = newValue.effort
        }
    }

    func pillLabel(locale: Locale, agentName: String?) -> String {
        if let unknownBackendRawValue {
            let isKorean = locale.language.languageCode?.identifier == "ko"
            return isKorean ? "지원되지 않는 AI · \(unknownBackendRawValue)" : "Unsupported AI · \(unknownBackendRawValue)"
        }
        switch backend {
        case .chatgptDirect:
            return "ChatGPT · \(chatGPTMode.name(locale: locale))"
        case .pcAgent:
            let base = backend.title(locale: locale)
            return agentName.map { "\(base) · \($0)" } ?? base
        }
    }

    func agentName(in agents: [BridgeAgent], locale: Locale) -> String? {
        agents.first { $0.id == pcAgentID }?.title(locale)
    }

    static func saveTitle(agentName: String?, locale: Locale) -> String {
        let isKorean = locale.language.languageCode?.identifier == "ko"
        guard let agentName else {
            return isKorean ? "PC 에이전트로 저장" : "Save PC Agent"
        }
        return isKorean
            ? "\(agentName)\(koreanWithParticle(after: agentName)) 통화하기로 저장"
            : "Save call with \(agentName)"
    }

    private static func koreanWithParticle(after word: String) -> String {
        guard let last = word.precomposedStringWithCanonicalMapping.unicodeScalars
            .last(where: CharacterSet.alphanumerics.contains) else { return "와" }
        if (0xAC00...0xD7A3).contains(last.value) {
            return (last.value - 0xAC00) % 28 == 0 ? "와" : "과"
        }
        return "013678lmnrLMNR".unicodeScalars.contains(last) ? "과" : "와"
    }
}

enum CallAIStartGate: Sendable, Equatable {
    case allowChatGPTDirect
    case allowPCAgent(agentID: String, model: String, effort: String)
    case blockedPCBridgeUnreachable
    case blockedPCAgentNotSelected
    case blockedUnsupportedBackend(String)
}

enum CallAISelectionStore {
    static let modeKey = "selectedChatGPTMode"
    static let selectedBackendKey = "selectedBackend"
    static let selectedPCAgentIDKey = "selectedPCAgentID"
    static let selectedPCModelKey = "selectedPCModel"
    static let selectedPCEffortKey = "selectedPCEffort"

    static func load(from defaults: UserDefaults?) -> CallAISelection {
        guard let defaults else { return .defaultSelection }
        let rawBackend = defaults.string(forKey: selectedBackendKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let backend: CallAIBackend
        let unknownBackendRawValue: String?
        if let rawBackend, !rawBackend.isEmpty {
            if let known = CallAIBackend(rawValue: rawBackend) {
                backend = known
                unknownBackendRawValue = nil
            } else {
                backend = .chatgptDirect
                unknownBackendRawValue = rawBackend
            }
        } else {
            backend = .chatgptDirect
            unknownBackendRawValue = nil
        }
        let agentID = defaults.string(forKey: selectedPCAgentIDKey)
        let model = defaults.string(forKey: selectedPCModelKey) ?? CallPCModelPreset.sonnetLow.modelID
        let defaultEffort = model == CallPCModelPreset.opusHigh.modelID
            ? CallPCModelPreset.opusHigh.effort
            : CallPCModelPreset.sonnetLow.effort
        let effort = defaults.string(forKey: selectedPCEffortKey) ?? defaultEffort
        return CallAISelection(
            backend: backend,
            chatGPTMode: defaults.string(forKey: modeKey).flatMap(ChatGPTCallMode.init(rawValue:)) ?? .skydive,
            pcAgentID: agentID,
            pcModel: model,
            pcEffort: effort,
            unknownBackendRawValue: unknownBackendRawValue
        )
    }

    static func save(_ selection: CallAISelection, to defaults: UserDefaults?) {
        guard let defaults else { return }
        defaults.set(selection.chatGPTMode.rawValue, forKey: modeKey)
        defaults.set(selection.persistedBackendRawValue, forKey: selectedBackendKey)
        if let agentID = selection.pcAgentID, !agentID.isEmpty {
            defaults.set(agentID, forKey: selectedPCAgentIDKey)
        } else {
            defaults.removeObject(forKey: selectedPCAgentIDKey)
        }
        defaults.set(selection.pcModel, forKey: selectedPCModelKey)
        defaults.set(selection.pcEffort, forKey: selectedPCEffortKey)
    }

    static func evaluateStart(
        selection: CallAISelection,
        bridgeStatus: CallPCBridgeStatus
    ) -> CallAIStartGate {
        if let unknown = selection.unknownBackendRawValue {
            return .blockedUnsupportedBackend(unknown)
        }
        switch selection.backend {
        case .chatgptDirect:
            return .allowChatGPTDirect
        case .pcAgent:
            guard case .reachable(let agents) = bridgeStatus else {
                return .blockedPCBridgeUnreachable
            }
            guard let agentID = selection.pcAgentID, !agentID.isEmpty else {
                return .blockedPCAgentNotSelected
            }
            if !agents.isEmpty && !agents.contains(where: { $0.id == agentID }) {
                return .blockedPCAgentNotSelected
            }
            return .allowPCAgent(agentID: agentID, model: selection.pcModel, effort: selection.pcEffort)
        }
    }
}

#if DEBUG
enum CallAISelectorDemoMode: String, Sendable, Equatable {
    case chatgpt = "chatgpt"
    case pcReachable = "pc-reachable"
    case pcUnreachable = "pc-unreachable"

    static let demoAgents: [BridgeAgent] = [
        BridgeAgent(id: "alpha", name: "Alpha Assistant", nameKo: "알파 비서"),
        BridgeAgent(id: "assistant", name: "Assistant", nameKo: "개인 비서"),
        BridgeAgent(id: "beta", name: "Beta Assistant", nameKo: "베타 비서")
    ]

    static func fromProcessArguments(_ arguments: [String] = ProcessInfo.processInfo.arguments) -> CallAISelectorDemoMode? {
        for index in arguments.indices {
            let arg = arguments[index]
            if arg == "-model-sheet-demo" {
                let nextIndex = arguments.index(after: index)
                if nextIndex < arguments.endIndex,
                   let mode = CallAISelectorDemoMode(rawValue: arguments[nextIndex]) {
                    return mode
                }
                return .chatgpt
            }
            if arg.hasPrefix("-model-sheet-demo=") {
                let value = String(arg.dropFirst("-model-sheet-demo=".count))
                return CallAISelectorDemoMode(rawValue: value) ?? .chatgpt
            }
        }
        return nil
    }
}
#endif
