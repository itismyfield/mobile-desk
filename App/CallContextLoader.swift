import Foundation

enum CallContextLoader {
    typealias Context = (profile: CallProfile, memories: [CallInstructionAssembler.MemoryNote])

    struct LoadOutcome: Sendable, Equatable {
        let profile: CallProfile
        let memories: [CallInstructionAssembler.MemoryNote]
        let memoryError: String?
    }

    static func loadWithMemories() async -> Context {
        let outcome = await loadOutcome()
        return (outcome.profile, outcome.memories)
    }

    static func loadContextForCall() async -> Context {
        await loadWithMemories()
    }

    static func loadLocalProfile() -> CallProfile {
        (try? CallProfileStore.application().load()) ?? CallProfile()
    }

    static func loadOutcome() async -> LoadOutcome {
        let profile = loadLocalProfile()
        let settings: MementoSettings
        do {
            settings = try MementoSettings.load()
        } catch {
            return LoadOutcome(profile: profile, memories: [], memoryError: describe(error))
        }
        return await loadOutcome(profile: profile, settings: settings)
    }

    static func loadContextForCall(
        profileStore: CallProfileStore?, settings: MementoSettings?,
        transport: @escaping MementoClient.Transport = MementoClient.sendRequest
    ) async -> Context {
        let profile = (try? profileStore?.load()) ?? CallProfile()
        let outcome = await loadOutcome(profile: profile, settings: settings, transport: transport)
        return (outcome.profile, outcome.memories)
    }

    static func loadOutcome(
        profile: CallProfile, settings: MementoSettings?,
        transport: @escaping MementoClient.Transport = MementoClient.sendRequest
    ) async -> LoadOutcome {
        guard let settings, !settings.endpoint.isEmpty else {
            return LoadOutcome(profile: profile, memories: [], memoryError: nil)
        }
        do {
            let notes = try await settings.client(transport: transport).recallForCall()
            return LoadOutcome(
                profile: profile,
                memories: notes.map { .init(text: $0.content, approved: true, topic: $0.topic) },
                memoryError: nil
            )
        } catch {
            return LoadOutcome(profile: profile, memories: [], memoryError: describe(error))
        }
    }

    private static func describe(_ error: Error) -> String {
        switch error as? MementoError {
        case .unauthorized: "Memento 인증 실패(토큰을 확인하세요)"
        case .serverRejected(let detail): "Memento 오류: \(detail)"
        case .storage: "Memento 설정 읽기 실패"
        case .invalidEndpoint: "Memento 주소 오류"
        case .invalidResponse: "Memento 응답 형식 오류"
        default: "Memento 연결 실패"
        }
    }

    static func load(
        baseRules: String, profileStore: CallProfileStore, memories: [CallInstructionAssembler.MemoryNote],
        route: CallRoute = .skydive
    ) throws -> CallInstructionPacket {
        try load(baseRules: baseRules, profile: profileStore.load(), memories: memories, route: route)
    }

    static func load(
        baseRules: String, profile: CallProfile, memories: [CallInstructionAssembler.MemoryNote],
        computerVideoSize: (width: Int, height: Int)? = nil, route: CallRoute = .skydive, agents: Bool = false
    ) throws -> CallInstructionPacket {
        try profile.validate()
        do {
            return try CallInstructionAssembler.assemble(
                baseRules: baseRules, ownerPrompt: profile.systemPrompt,
                enabledSkills: profile.skills.map {
                    .init(title: $0.title, steps: $0.steps, enabled: $0.enabled)
                },
                memoryNotes: memories, computerVideoSize: computerVideoSize, route: route, agents: agents
            )
        } catch CallInstructionError.tooLong {
            let template = try CallInstructionAssembler.assemble(
                baseRules: "", ownerPrompt: "", enabledSkills: [], memoryNotes: [],
                computerVideoSize: computerVideoSize, route: route, agents: agents
            )
            return try CallInstructionPacket(template: template, baseRules: baseRules, profile: profile, memories: memories)
        }
    }

    static func remainingBudgetBytes(
        baseRules: String, profile: CallProfile, memories: [CallInstructionAssembler.MemoryNote],
        computerVideoSize: (width: Int, height: Int)? = nil
    ) throws -> Int {
        let packet = try load(baseRules: baseRules, profile: profile, memories: memories, computerVideoSize: computerVideoSize)
        return max(0, CallInstructionAssembler.byteLimit - packet.instructions.utf8.count)
    }
}

private extension CallInstructionPacket {
    init(template: Self, baseRules: String, profile: CallProfile, memories: [CallInstructionAssembler.MemoryNote]) throws {
        let text = template.instructions
        guard let start = text.lastIndex(of: "\n").map({ text.index(after: $0) }),
              var context = try JSONSerialization.jsonObject(with: Data(text[start...].utf8)) as? [String: Any],
              let rules = context["baseRules"] as? String else { throw CocoaError(.coderInvalidValue) }
        context["baseRules"] = baseRules + rules
        context["ownerPrompt"] = profile.systemPrompt
        context["enabledSkills"] = profile.skills.filter(\.enabled).map { skill -> [String: Any] in
            ["title": skill.title, "steps": skill.steps, "enabled": skill.enabled]
        }
        context["memoryNotes"] = memories.filter(\.approved).map(\.text)
        let data = try JSONSerialization.data(withJSONObject: context, options: [.sortedKeys, .withoutEscapingSlashes])
        let json = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "<", with: "\\u003c", options: .literal)
            .replacingOccurrences(of: ">", with: "\\u003e", options: .literal)
            .replacingOccurrences(of: "\u{85}", with: "\\u0085", options: .literal)
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028", options: .literal)
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029", options: .literal)
        instructions = String(text[..<start]) + json
    }
}
