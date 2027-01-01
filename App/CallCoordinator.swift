import Foundation

@MainActor
final class CallCoordinator {
    enum Failure: Error {
        case invalidState, unsupportedRoute
    }

    private let transport: any CallTransport
    private let routeAdapter: any ControlRouteAdapter
    private var session = CallSessionReducer()
    private var routeID: UUID?
    private var releasing: Task<Void, Never>?
    private var cancelStep: (() -> Void)?
    private var attemptedSteps = Set<UUID>()
    private(set) var controlStopped = false
    private(set) var history = SkydiveHistory()
    private(set) var historySnapshot = SkydiveHistorySnapshot.empty
    private(set) var isForeground = false
    private(set) var isUnlocked = false

    var state: CallSessionState { session.state }
    var connectionID: Int? { session.connectionID }
    var isPCAgentCall: Bool {
        switch state {
        case .connecting(let request): request.route == .agentDesk
        case .live(let live), .reconnecting(let live, _): live.request.route == .agentDesk
        case .idle, .ended: false
        }
    }

    var canControl: Bool {
        guard case .live(let call) = state else { return false }
        return call.request.computerVideoSize != nil && isUnlocked && !controlStopped
    }

    var controlState: ControlConsentGuard.State {
        guard let routeID, canControl else { return .disarmed }
        return .armed(grantID: routeID, summary: "", expiresAt: ControlConsentGuard.noDeadline, routeRequired: true)
    }

    init(transport: any CallTransport, routeAdapter: any ControlRouteAdapter) {
        self.transport = transport
        self.routeAdapter = routeAdapter
    }

    func startCall(
        route: CallRoute, baseRules: String, profile: CallProfile, memories: [CallInstructionAssembler.MemoryNote],
        computerVideoSize: (width: Int, height: Int)? = nil, agents: Bool = false
    ) async throws {
        let packet = try CallContextLoader.load(baseRules: baseRules, profile: profile, memories: memories,
                                                computerVideoSize: computerVideoSize, route: route, agents: agents)
        let request = CallStartRequest(route: route, packet: packet, computerVideoSize: computerVideoSize)
        if case .live(let live) = state, live.request.route == .skydive, live.request.computerVideoSize == nil,
           route == .skydive, computerVideoSize != nil {
            await tearDown(.enableComputer(request))
            try Task.checkCancellation()
            try await connect(.ownerResume)
        } else if case .reconnecting(let live, _) = state, live.request.route == .skydive,
                  live.request.computerVideoSize == nil, route == .skydive, computerVideoSize != nil {
            await tearDown(.ownerStop)
            try Task.checkCancellation()
            try await connect(.start(request))
        } else {
            try await connect(.start(request))
        }
    }

    func startCall(
        route: CallRoute, baseRules: String, profileStore: CallProfileStore, memories: [CallInstructionAssembler.MemoryNote]
    ) async throws {
        let packet = try CallContextLoader.load(baseRules: baseRules, profileStore: profileStore, memories: memories, route: route)
        try await connect(.start(.init(route: route, packet: packet)))
    }

    func ownerResume() async throws {
        try await connect(.ownerResume)
    }

    private func connect(_ event: CallSessionEvent) async throws {
        if case .start(let request) = event, request.route == .agentDesk, request.computerVideoSize != nil {
            throw Failure.unsupportedRoute
        }
        guard case .connect(let request, let id)? = session.reduce(event).first else { throw Failure.invalidState }
        if case .start = event {
            attemptedSteps.removeAll()
            controlStopped = false
        }
        historySnapshot = request.route == .skydive ? history.snapshot() : .empty
        let outbound = event == .ownerResume ? request.forReconnect() : request
        do {
            try await transport.connect(request: outbound, connectionID: id)
        } catch {
            guard connectionID == id else { return }
            await connectionFailed(connectionID: id)
            throw error
        }
        connected(connectionID: id)
    }

    func connected(connectionID: Int) {
        _ = session.reduce(.connected(connectionID: connectionID))
    }

    func acceptsResponse(connectionID: Int, turn: Int) -> Bool {
        guard self.connectionID == connectionID, case .live(let live) = state else { return false }
        return live.turn == turn
    }

    func turnCompleted(connectionID: Int, turn: Int) {
        guard acceptsResponse(connectionID: connectionID, turn: turn) else { return }
        _ = session.reduce(.turnCompleted(connectionID: connectionID, turn: turn))
    }

    func bargeIn() {
        _ = session.reduce(.bargeIn)
    }

    @discardableResult
    func ingestHistory(_ event: Data, connectionID: Int) -> SkydiveHistoryIngestResult {
        guard self.connectionID == connectionID, case .live(let live) = state,
              live.request.route == .skydive else { return .rejected }
        return history.ingest(event)
    }

    func connectionFailed(connectionID: Int) async {
        await tearDown(.connectionFailed(connectionID: connectionID))
    }

    func remoteEnded(connectionID: Int) async {
        await tearDown(.remoteEnded(connectionID: connectionID))
    }

    func audioInterrupted() async {
        await tearDown(.audioInterrupted)
    }

    func voiceRouteLost() async {
        await tearDown(.routeLost)
    }

    func ownerStop() async {
        await tearDown(.ownerStop)
    }

    func reconnectFailed() async {
        await tearDown(.reconnectFailed)
    }

    func scopeChanged() async {
        await tearDown(.ownerStop)
    }

    private func tearDown(_ event: CallSessionEvent) async {
        let id = connectionID
        let effects = session.reduce(event)
        guard effects.contains(.releaseControl) else { return }
        cancelStep?()
        cancelStep = nil
        if case .ended = state {
            history.clearOnScopeChange()
            historySnapshot = .empty
        }
        let release = releaseRoute()
        if let id { await transport.disconnect(connectionID: id) }
        await release?.value
    }

    func enteredForeground() { isForeground = true }
    func enteredBackground() { isForeground = false }
    func screenUnlocked() { isUnlocked = true }

    func screenLocked() async {
        isUnlocked = false
        if case .idle = state { return }
        if !isPCAgentCall { await ownerStop() }
    }

    func cancelCurrentControl() {
        cancelStep?()
    }

    func stopControl() async {
        controlStopped = true
        cancelStep?()
        await releaseRoute()?.value
    }

    func adoptPrewarmedRoute(_ id: UUID) {
        guard canControl, routeID == nil else { return }
        routeID = id
    }

    func prepareRoute() async throws -> UUID {
        let connection = connectionID
        await releasing?.value
        guard canControl, connection == connectionID, !Task.isCancelled else { throw CancellationError() }
        if let routeID { return routeID }
        let id = UUID()
        routeID = id
        do {
            try await routeAdapter.prepare(grantID: id)
            guard routeID == id, canControl, !Task.isCancelled else { throw CancellationError() }
            return id
        } catch {
            if routeID == id { await releaseRoute()?.value }
            throw error
        }
    }

    func resetRoute(_ id: UUID) async {
        if routeID == id { await releaseRoute()?.value }
    }

    private func releaseRoute() -> Task<Void, Never>? {
        guard let id = routeID else { return releasing }
        routeID = nil
        let task = Task { [routeAdapter] in await routeAdapter.release(grantID: id) }
        releasing = task
        return task
    }

    func startStep(_ id: UUID, cancel: @escaping () -> Void) -> Bool {
        guard attemptedSteps.insert(id).inserted else { return false }
        cancelStep = cancel
        return true
    }

    func finishStep(_ id: UUID, sent: Bool, connection: Int) {
        guard connection == connectionID else { return }
        if !sent { attemptedSteps.remove(id) }
        cancelStep = nil
    }
}
