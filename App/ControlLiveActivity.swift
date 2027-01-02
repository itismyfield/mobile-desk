import Foundation

enum ControlActivitySource: String, Codable, Hashable, Sendable {
    case voiceCall
    case homeAgent

    var displayTitle: String {
        switch self {
        case .voiceCall: "Mobile Desk"
        case .homeAgent: String(localized: "goalAgentTitle", defaultValue: "집 에이전트")
        }
    }

    func stopTarget(turn: String?) -> String {
        switch self {
        case .voiceCall: ""
        case .homeAgent: turn.flatMap { $0.isEmpty ? nil : $0 } ?? "unnamed"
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
    static var defaultGoalText: String { String(localized: "goalDefault", defaultValue: "화면 조작 중") }
    static var completedGoalText: String { String(localized: "done", defaultValue: "완료") }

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

enum LateGoalActivity {
    static func isLate(id: String, showBefore: Double?, seenID: String?, now: Date) -> Bool {
        guard let showBefore, id != seenID else { return false }
        return now.timeIntervalSince1970 >= showBefore
    }
}

#if DEBUG
enum GoalDemoMode: Sendable, Equatable {
    case start(String)
    case end

    static let shortGoal = "서울 날씨 확인"
    static let longGoal =
        "오늘 오후 서울과 부산 날씨 예보를 확인하고 강수 확률이 높은 시간대에 맞춰 외출 일정을 정리한 뒤, 내일 오전 회의 준비에 필요한 메모 항목과 출발 시각 알림을 캘린더에 차례대로 기록하고 있습니다. 잠시 확인 중."

    static func current(arguments: [String] = ProcessInfo.processInfo.arguments) -> GoalDemoMode? {
        for (index, arg) in arguments.enumerated() {
            if arg == "-goal-demo" {
                let nextIndex = index + 1
                guard nextIndex < arguments.count else { return .start(shortGoal) }
                let value = arguments[nextIndex]
                if value.hasPrefix("-") { return .start(shortGoal) }
                return parseValue(value)
            }
            if arg.hasPrefix("-goal-demo=") {
                return parseValue(String(arg.dropFirst("-goal-demo=".count)))
            }
        }
        return nil
    }

    private static func parseValue(_ raw: String) -> GoalDemoMode {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "", "short": return .start(shortGoal)
        case "long": return .start(longGoal)
        case "end", "clear": return .end
        default: return .start(ControlLiveActivityFormatting.normalizeGoal(trimmed))
        }
    }
}
#endif

enum ControlActivityUrgency: String, Codable, Hashable, Sendable {
    case normal
    case needsAnswer
}

struct ControlLiveActivitySnapshot: Codable, Hashable, Sendable {
    let active: Bool
    let goalText: String
    let compactGoal: String
    let source: ControlActivitySource
    let urgency: ControlActivityUrgency

    private enum CodingKeys: String, CodingKey {
        case active
        case goalText
        case compactGoal
        case source
        case urgency
        case statusText
    }

    init(
        active: Bool,
        goalText: String,
        compactGoal: String? = nil,
        source: ControlActivitySource = .voiceCall,
        urgency: ControlActivityUrgency = .normal
    ) {
        let normalized = ControlLiveActivityFormatting.normalizeGoal(goalText)
        let finalGoal: String
        if normalized.isEmpty {
            finalGoal = active
                ? ControlLiveActivityFormatting.defaultGoalText
                : ControlLiveActivityFormatting.completedGoalText
        } else {
            finalGoal = normalized
        }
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
        self.urgency = urgency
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
        let urgency = try container.decodeIfPresent(ControlActivityUrgency.self, forKey: .urgency) ?? .normal
        self.init(active: active, goalText: rawGoal, compactGoal: compactGoal, source: source, urgency: urgency)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(active, forKey: .active)
        try container.encode(goalText, forKey: .goalText)
        try container.encode(compactGoal, forKey: .compactGoal)
        try container.encode(source, forKey: .source)
        try container.encode(urgency, forKey: .urgency)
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

extension ControlLiveActivitySnapshot {
    func alertConfiguration(after previous: Self) -> AlertConfiguration? {
        let needsAnswer = urgency == .needsAnswer
        guard goalText != previous.goalText || (needsAnswer && previous.urgency != .needsAnswer) else {
            return nil
        }
        return AlertConfiguration(
            title: needsAnswer ? "callTaskNeedsAnswer" : "goalDefault",
            body: "\(goalText)",
            sound: .named("Silence.wav")
        )
    }
}

struct ControlActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, Sendable {
        let active: Bool
        let goalText: String
        let compactGoal: String
        let source: ControlActivitySource
        let urgency: ControlActivityUrgency

        init(
            active: Bool,
            goalText: String,
            compactGoal: String? = nil,
            source: ControlActivitySource = .voiceCall,
            urgency: ControlActivityUrgency = .normal
        ) {
            let snapshot = ControlLiveActivitySnapshot(
                active: active,
                goalText: goalText,
                compactGoal: compactGoal,
                source: source,
                urgency: urgency
            )
            self.active = snapshot.active
            self.goalText = snapshot.goalText
            self.compactGoal = snapshot.compactGoal
            self.source = snapshot.source
            self.urgency = snapshot.urgency
        }

        init(snapshot: ControlLiveActivitySnapshot) {
            self.active = snapshot.active
            self.goalText = snapshot.goalText
            self.compactGoal = snapshot.compactGoal
            self.source = snapshot.source
            self.urgency = snapshot.urgency
        }

        init(from decoder: any Decoder) throws {
            let snapshot = try ControlLiveActivitySnapshot(from: decoder)
            self.init(snapshot: snapshot)
        }
    }

    let title: String
    var showBefore: Double?
}

final class ControlActivityStopBus: @unchecked Sendable {
    static let shared = ControlActivityStopBus()
    private let lock = NSLock()
    private var handler: (@MainActor @Sendable (String) async -> Void)?
    private var fallbackHandler: (@MainActor @Sendable (String) async -> Void)?

    func register(_ handler: @escaping @MainActor @Sendable (String) async -> Void) {
        lock.withLock { self.handler = handler }
    }

    func registerFallback(_ handler: @escaping @MainActor @Sendable (String) async -> Void) {
        lock.withLock { self.fallbackHandler = handler }
    }

    func requestStop(turn: String) async {
        let callback = lock.withLock { handler ?? fallbackHandler }
        await callback?(turn)
    }
}

struct StopControlLiveActivityIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "goalStopTitle"
    static let description = IntentDescription("goalStopDescription")
    static let openAppWhenRun = false

    @Parameter(title: "goalStopTurn") var turn: String?

    init() {}

    init(turn: String?) {
        self.turn = turn
    }

    func perform() async throws -> some IntentResult {
        await ControlActivityStopBus.shared.requestStop(turn: turn ?? "")
        return .result()
    }
}

@MainActor
final class ControlLiveActivityManager {
    private var activityID: String?
    private var desiredGoal: String?
    private var desiredSource: ControlActivitySource = .voiceCall
    private var desiredUrgency: ControlActivityUrgency = .normal
    private var coalescer: ControlLiveActivityCoalescer?

    var isActive: Bool { activityID != nil }

    func endAllStale(onlyVoiceCall: Bool = false) {
        activityID = nil
        desiredGoal = nil
        desiredSource = .voiceCall
        desiredUrgency = .normal
        coalescer?.reset()
        coalescer = nil
        let ids = Activity<ControlActivityAttributes>.activities.compactMap { item -> String? in
            if onlyVoiceCall && item.content.state.source == .homeAgent {
                return nil
            }
            return item.id
        }
        guard !ids.isEmpty else { return }
        let content = ActivityContent(
            state: ControlActivityAttributes.ContentState(active: false, goalText: String(localized: "goalStopped", defaultValue: "중지됨"), source: .voiceCall),
            staleDate: nil
        )
        Task {
            for item in Activity<ControlActivityAttributes>.activities where ids.contains(item.id) {
                await item.end(content, dismissalPolicy: .immediate)
            }
        }
    }

    @discardableResult
    func start(
        goalText: String,
        source: ControlActivitySource = .voiceCall,
        urgency: ControlActivityUrgency = .normal
    ) -> String? {
        desiredGoal = goalText
        desiredSource = source
        desiredUrgency = urgency
        if activityID != nil {
            update(goalText: goalText, source: source, urgency: urgency)
            return nil
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            return "live_activity_disabled"
        }
        let snapshot = ControlLiveActivitySnapshot(active: true, goalText: goalText, source: source, urgency: urgency)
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
            var previous = snapshot
            let updater = ControlLiveActivityCoalescer { next in
                let nextContent = ActivityContent(
                    state: ControlActivityAttributes.ContentState(snapshot: next),
                    staleDate: nil
                )
                for item in Activity<ControlActivityAttributes>.activities where item.id == createdID {
                    await item.update(nextContent, alertConfiguration: next.alertConfiguration(after: previous))
                    previous = next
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
        return start(goalText: goal, source: desiredSource, urgency: desiredUrgency)
    }

    func update(
        goalText: String,
        source: ControlActivitySource? = nil,
        urgency: ControlActivityUrgency? = nil
    ) {
        let resolvedSource = source ?? desiredSource
        let resolvedUrgency = urgency ?? desiredUrgency
        desiredGoal = goalText
        desiredSource = resolvedSource
        desiredUrgency = resolvedUrgency
        guard activityID != nil, let coalescer else { return }
        let snapshot = ControlLiveActivitySnapshot(
            active: true,
            goalText: goalText,
            source: resolvedSource,
            urgency: resolvedUrgency
        )
        coalescer.enqueue(snapshot)
    }

    func end(onlyVoiceCall: Bool = false) {
        endAllStale(onlyVoiceCall: onlyVoiceCall)
    }

    func endAllHomeAgent() {
        Task {
            await Self.endAllHomeAgentImmediate()
        }
    }

    static func endAllHomeAgentImmediate() async {
        await endHomeAgentImmediate { _ in true }
    }

    static var homeAgentIDs: Set<String> {
        Set(Activity<ControlActivityAttributes>.activities.compactMap { item in
            item.content.state.source == .homeAgent ? item.id : nil
        })
    }

    static func endHomeAgentImmediate(where matches: (String) -> Bool) async {
        let ids = homeAgentIDs.filter(matches)
        guard !ids.isEmpty else { return }
        let content = ActivityContent(
            state: ControlActivityAttributes.ContentState(active: false, goalText: String(localized: "goalStopped", defaultValue: "중지됨"), source: .homeAgent),
            staleDate: nil
        )
        for item in Activity<ControlActivityAttributes>.activities where ids.contains(item.id) {
            await item.end(content, dismissalPolicy: .immediate)
        }
    }
}

#endif

struct ActivityPushTokenSnapshot: Equatable, Sendable, CustomStringConvertible {
    let environment: String
    let bundleID: String
    let pushToStartToken: String
    let activityPushToken: String
    let activityID: String

    var description: String { "ActivityPushTokenSnapshot(redacted)" }
}

@MainActor
final class ActivityPushTokenObserver {
    private var tokenTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    private let environment: String
    private let bundleID: String
    private var pushToStartToken = ""
    private var activityPushToken = ""
    private var activityID = ""
    private var lastEmitted: ActivityPushTokenSnapshot?
    private var delivery: Task<Void, Never>?
    private var onUpdate: (@MainActor (ActivityPushTokenSnapshot) async -> Void)?

    init(environment: String, bundleID: String, onUpdate: (@MainActor (ActivityPushTokenSnapshot) async -> Void)? = nil) {
        self.environment = environment
        self.bundleID = bundleID
        self.onUpdate = onUpdate
    }

    func pushCurrentIfAvailable(force: Bool = false) {
        guard let onUpdate, !bundleID.isEmpty,
              !pushToStartToken.isEmpty || !activityPushToken.isEmpty || lastEmitted != nil else { return }
        let snapshot = ActivityPushTokenSnapshot(
            environment: environment,
            bundleID: bundleID,
            pushToStartToken: pushToStartToken,
            activityPushToken: activityPushToken,
            activityID: activityID
        )
        guard force || snapshot != lastEmitted else { return }
        lastEmitted = snapshot
        delivery = Task { [delivery] in
            await delivery?.value
            await onUpdate(snapshot)
        }
    }

    @discardableResult
    func observeGoal(id: String, token: String) -> String? {
        let previous = activityID
        activityID = id
        activityPushToken = token
        pushCurrentIfAvailable()
        return previous.isEmpty || previous == id || id.isEmpty ? nil : previous
    }

    func updateToken(_ token: String, for id: String) {
        guard id == activityID else { return }
        observeGoal(id: id, token: token)
    }

    func endGoal(id: String) {
        guard id == activityID else { return }
        tokenTask?.cancel()
        stateTask?.cancel()
        observeGoal(id: "", token: "")
    }

    #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
    static let shared = ActivityPushTokenObserver(
        environment: detectedAPNsEnvironment(), bundleID: Bundle.main.bundleIdentifier ?? ""
    )
    private static let seenActivityKey = "goalActivitySeenID"

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func detectedAPNsEnvironment() -> String {
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let raw = try? Data(contentsOf: url),
           let text = String(data: raw, encoding: .isoLatin1),
           let start = text.range(of: "<?xml"),
           let end = text.range(of: "</plist>") {
            let plistString = String(text[start.lowerBound..<end.upperBound])
            if let plistData = plistString.data(using: .utf8),
               let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
               let entitlements = plist["Entitlements"] as? [String: Any],
               let env = entitlements["aps-environment"] as? String {
                return env == "production" ? "production" : "sandbox"
            }
        }
        #if DEBUG
        return "sandbox"
        #else
        return "production"
        #endif
    }

    func start(onUpdate: @escaping @MainActor (ActivityPushTokenSnapshot) async -> Void) {
        self.onUpdate = onUpdate
        typealias GoalActivity = Activity<ControlActivityAttributes>
        if let existing = GoalActivity.pushToStartToken {
            pushToStartToken = Self.hex(existing)
        }
        for existing in GoalActivity.activities {
            observe(activity: existing)
        }
        pushCurrentIfAvailable()
        Task {
            for await data in GoalActivity.pushToStartTokenUpdates {
                pushToStartToken = Self.hex(data)
                pushCurrentIfAvailable()
            }
        }
        Task {
            for await activity in GoalActivity.activityUpdates {
                observe(activity: activity, replacingPrevious: true)
            }
        }
    }

    private func observe(activity: Activity<ControlActivityAttributes>, replacingPrevious: Bool = false) {
        guard activity.content.state.source == .homeAgent else { return }
        let id = activity.id
        let states = activity.activityStateUpdates
        guard activity.activityState != .ended, activity.activityState != .dismissed else {
            endGoal(id: id)
            return
        }
        guard !LateGoalActivity.isLate(
            id: id,
            showBefore: activity.attributes.showBefore,
            seenID: UserDefaults.standard.string(forKey: Self.seenActivityKey),
            now: Date()
        ) else {
            Task { await ControlLiveActivityManager.endHomeAgentImmediate { $0 == id } }
            return
        }
        UserDefaults.standard.set(id, forKey: Self.seenActivityKey)
        guard id != activityID else { return }
        tokenTask?.cancel()
        stateTask?.cancel()
        let updates = activity.pushTokenUpdates
        let previous = observeGoal(id: id, token: activity.pushToken.map { Self.hex($0) } ?? "")
        if replacingPrevious, let previous {
            Task { await ControlLiveActivityManager.endHomeAgentImmediate { $0 == previous } }
        }
        tokenTask = Task {
            for await data in updates {
                guard !Task.isCancelled else { return }
                updateToken(Self.hex(data), for: id)
            }
        }
        stateTask = Task {
            for await state in states {
                guard !Task.isCancelled else { return }
                if state == .ended || state == .dismissed {
                    endGoal(id: id)
                    return
                }
            }
        }
    }
    #endif
}
