import Foundation

enum ControlActivitySource: String, Codable, Hashable, Sendable {
    case voiceCall
    case homeAgent

    var displayTitle: String {
        switch self {
        case .voiceCall: "Mobile Desk"
        case .homeAgent: "집 에이전트"
        }
    }

    var symbolName: String {
        switch self {
        case .voiceCall: "hand.tap.fill"
        case .homeAgent: "house.fill"
        }
    }
}

enum ControlLiveActivityFormatting {
    static let maxGoalBytes = 2048
    static let defaultGoalText = "화면 조작 중"

    static func flatten(_ raw: String) -> String {
        raw.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func boundedUTF8(_ text: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard text.utf8.count > limit else { return text }
        var end = text.startIndex
        var bytes = 0
        for ch in text {
            let size = String(ch).utf8.count
            if bytes + size > limit { break }
            bytes += size
            end = text.index(after: end)
        }
        return String(text[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizeGoal(_ raw: String) -> String {
        boundedUTF8(flatten(raw), limit: maxGoalBytes)
    }

    static func makeCompactGoal(from raw: String) -> String {
        normalizeGoal(raw)
    }
}

struct ControlLiveActivitySnapshot: Codable, Hashable, Sendable {
    let active: Bool
    let goalText: String
    let compactGoal: String
    let source: ControlActivitySource

    private enum CodingKeys: String, CodingKey {
        case active
        case goalText
        case compactGoal
        case source
        case statusText
    }

    init(
        active: Bool,
        goalText: String,
        compactGoal: String? = nil,
        source: ControlActivitySource = .voiceCall
    ) {
        let normalized = ControlLiveActivityFormatting.normalizeGoal(goalText)
        let finalGoal = normalized.isEmpty ? ControlLiveActivityFormatting.defaultGoalText : normalized
        self.active = active
        self.goalText = finalGoal
        if let compactGoal {
            let trimmedCompact = ControlLiveActivityFormatting.makeCompactGoal(from: compactGoal)
            self.compactGoal = trimmedCompact.isEmpty
                ? ControlLiveActivityFormatting.makeCompactGoal(from: finalGoal)
                : trimmedCompact
        } else {
            self.compactGoal = ControlLiveActivityFormatting.makeCompactGoal(from: finalGoal)
        }
        self.source = source
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let active = try container.decode(Bool.self, forKey: .active)
        let rawGoal: String
        if let goalText = try container.decodeIfPresent(String.self, forKey: .goalText) {
            rawGoal = goalText
        } else {
            rawGoal = try container.decode(String.self, forKey: .statusText)
        }
        let compactGoal = try container.decodeIfPresent(String.self, forKey: .compactGoal)
        let source = try container.decodeIfPresent(ControlActivitySource.self, forKey: .source) ?? .voiceCall
        self.init(active: active, goalText: rawGoal, compactGoal: compactGoal, source: source)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(active, forKey: .active)
        try container.encode(goalText, forKey: .goalText)
        try container.encode(compactGoal, forKey: .compactGoal)
        try container.encode(source, forKey: .source)
    }
}

@MainActor
final class ControlLiveActivityCoalescer {
    typealias Deliver = @MainActor (ControlLiveActivitySnapshot) async -> Void

    private let deliver: Deliver
    private var lastSubmitted: ControlLiveActivitySnapshot?
    private var pending: ControlLiveActivitySnapshot?
    private var inFlight: Task<Void, Never>?
    private var generation = 0

    init(deliver: @escaping Deliver) {
        self.deliver = deliver
    }

    var isUpdating: Bool { inFlight != nil }

    func seed(_ snapshot: ControlLiveActivitySnapshot) {
        generation += 1
        inFlight?.cancel()
        inFlight = nil
        pending = nil
        lastSubmitted = snapshot
    }

    @discardableResult
    func enqueue(_ snapshot: ControlLiveActivitySnapshot) -> Bool {
        if let pending {
            guard pending != snapshot else { return false }
            self.pending = snapshot
            return true
        }
        if lastSubmitted == snapshot {
            return false
        }
        if inFlight != nil {
            pending = snapshot
            return true
        }
        startDelivery(snapshot)
        return true
    }

    func reset() {
        generation += 1
        inFlight?.cancel()
        inFlight = nil
        pending = nil
        lastSubmitted = nil
    }

    private func startDelivery(_ initial: ControlLiveActivitySnapshot) {
        let runGeneration = generation
        lastSubmitted = initial
        inFlight = Task { @MainActor [weak self] in
            guard let self else { return }
            var current: ControlLiveActivitySnapshot? = initial
            while let next = current {
                guard self.generation == runGeneration else { return }
                await self.deliver(next)
                guard self.generation == runGeneration else { return }
                if let queued = self.pending {
                    self.pending = nil
                    if queued == self.lastSubmitted {
                        current = nil
                    } else {
                        self.lastSubmitted = queued
                        current = queued
                    }
                } else {
                    current = nil
                }
            }
            if self.generation == runGeneration {
                self.inFlight = nil
            }
        }
    }
}

#if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
import ActivityKit
import AppIntents

@available(iOS 17.0, *)
struct ControlActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, Sendable {
        let active: Bool
        let goalText: String
        let compactGoal: String
        let source: ControlActivitySource

        init(
            active: Bool,
            goalText: String,
            compactGoal: String? = nil,
            source: ControlActivitySource = .voiceCall
        ) {
            let snapshot = ControlLiveActivitySnapshot(
                active: active,
                goalText: goalText,
                compactGoal: compactGoal,
                source: source
            )
            self.active = snapshot.active
            self.goalText = snapshot.goalText
            self.compactGoal = snapshot.compactGoal
            self.source = snapshot.source
        }

        init(snapshot: ControlLiveActivitySnapshot) {
            self.active = snapshot.active
            self.goalText = snapshot.goalText
            self.compactGoal = snapshot.compactGoal
            self.source = snapshot.source
        }

        init(from decoder: any Decoder) throws {
            let snapshot = try ControlLiveActivitySnapshot(from: decoder)
            self.init(snapshot: snapshot)
        }
    }

    let title: String
}

@available(iOS 17.0, *)
final class ControlActivityStopBus: @unchecked Sendable {
    static let shared = ControlActivityStopBus()
    private let lock = NSLock()
    private var handler: (@MainActor @Sendable () async -> Void)?

    func register(_ handler: @escaping @MainActor @Sendable () async -> Void) {
        lock.withLock { self.handler = handler }
    }

    func requestStop() async {
        let callback = lock.withLock { handler }
        await callback?()
    }
}

@available(iOS 17.0, *)
struct StopControlLiveActivityIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "조작 멈추기"
    static let description = IntentDescription("진행 중인 화면 조작을 바로 멈춥니다.")

    init() {}

    func perform() async throws -> some IntentResult {
        await ControlActivityStopBus.shared.requestStop()
        return .result()
    }
}

@available(iOS 17.0, *)
@MainActor
final class ControlLiveActivityManager {
    private var activityID: String?
    private var desiredGoal: String?
    private var desiredSource: ControlActivitySource = .voiceCall
    private var coalescer: ControlLiveActivityCoalescer?

    var isActive: Bool { activityID != nil }

    func endAllStale() {
        activityID = nil
        desiredGoal = nil
        desiredSource = .voiceCall
        coalescer?.reset()
        coalescer = nil
        let ids = Activity<ControlActivityAttributes>.activities.map(\.id)
        guard !ids.isEmpty else { return }
        let content = ActivityContent(
            state: ControlActivityAttributes.ContentState(active: false, goalText: "중지됨", source: .voiceCall),
            staleDate: nil
        )
        Task {
            for item in Activity<ControlActivityAttributes>.activities where ids.contains(item.id) {
                await item.end(content, dismissalPolicy: .immediate)
            }
        }
    }

    @discardableResult
    func start(goalText: String, source: ControlActivitySource = .voiceCall) -> String? {
        desiredGoal = goalText
        desiredSource = source
        if activityID != nil {
            update(goalText: goalText, source: source)
            return nil
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            return "live_activity_disabled"
        }
        let snapshot = ControlLiveActivitySnapshot(active: true, goalText: goalText, source: source)
        let attributes = ControlActivityAttributes(title: source.displayTitle)
        let state = ControlActivityAttributes.ContentState(snapshot: snapshot)
        let content = ActivityContent(state: state, staleDate: nil)
        do {
            let created = try Activity<ControlActivityAttributes>.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            let createdID = created.id
            activityID = createdID
            let updater = ControlLiveActivityCoalescer { next in
                let nextContent = ActivityContent(
                    state: ControlActivityAttributes.ContentState(snapshot: next),
                    staleDate: nil
                )
                for item in Activity<ControlActivityAttributes>.activities where item.id == createdID {
                    await item.update(nextContent)
                }
            }
            updater.seed(snapshot)
            coalescer = updater
            return nil
        } catch {
            return "live_activity_err:\(error.localizedDescription)"
        }
    }

    @discardableResult
    func retryIfNeeded() -> String? {
        guard activityID == nil, let goal = desiredGoal else { return nil }
        return start(goalText: goal, source: desiredSource)
    }

    func update(goalText: String, source: ControlActivitySource? = nil) {
        let resolvedSource = source ?? desiredSource
        desiredGoal = goalText
        desiredSource = resolvedSource
        guard activityID != nil, let coalescer else { return }
        let snapshot = ControlLiveActivitySnapshot(active: true, goalText: goalText, source: resolvedSource)
        coalescer.enqueue(snapshot)
    }

    func end() {
        endAllStale()
    }
}
#endif
