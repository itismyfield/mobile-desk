import Foundation

@MainActor
enum CallCoordinatorCheck {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    @MainActor
    private final class Pause {
        private var arrival: CheckedContinuation<Void, Never>?
        private var blocked: CheckedContinuation<Void, Never>?

        func suspend() async {
            await withCheckedContinuation {
                blocked = $0
                arrival?.resume()
                arrival = nil
            }
        }

        func waitForArrival() async {
            if blocked == nil { await withCheckedContinuation { arrival = $0 } }
        }

        func resume() {
            blocked?.resume()
            blocked = nil
        }
    }

    @MainActor
    private final class MockCallTransport: CallTransport {
        var connections: [(request: CallStartRequest, id: Int)] = []
        var disconnections: [Int] = []
        var connecting: Pause?
        var disconnecting: Pause?
        var fail = false

        func connect(request: CallStartRequest, connectionID: Int) async throws {
            connections.append((request, connectionID))
            await connecting?.suspend()
            if fail { throw Failure("connect") }
        }

        func disconnect(connectionID: Int) async {
            disconnections.append(connectionID)
            await disconnecting?.suspend()
        }
    }

    @MainActor
    private final class MockControlRouteAdapter: ControlRouteAdapter {
        var preparations: [UUID] = []
        var releases: [UUID] = []
        var preparing: Pause?
        var releasing: Pause?
        var fail = false

        func prepare(grantID: UUID) async throws {
            preparations.append(grantID)
            await preparing?.suspend()
            if fail { throw Failure("prepare") }
        }

        func release(grantID: UUID) async {
            releases.append(grantID)
            await releasing?.suspend()
        }
    }

    @MainActor
    private final class Fixture {
        let transport = MockCallTransport()
        let adapter = MockControlRouteAdapter()
        lazy var call = CallCoordinator(transport: transport, routeAdapter: adapter)

        func enterForegroundUnlocked() {
            call.enteredForeground()
            call.screenUnlocked()
        }

        @discardableResult
        func start() async throws -> Int {
            enterForegroundUnlocked()
            try await call.startCall(route: .skydive, baseRules: "", profile: CallProfile(), memories: [], computerVideoSize: (400, 800))
            return try require(call.connectionID)
        }

    }

    private static var checks = 0
    private static let update = Data("""
    {"type":"memory.update","update":{"update_id":"u1","base_revision":0,"upsert_items":[{"id":"t1"}]}}
    """.utf8)

    private static func require<T>(_ value: T?, line: Int = #line) throws -> T {
        guard let value else { throw Failure("missing value at line \(line)") }
        return value
    }

    private static func expect(_ condition: Bool, _ name: String) throws {
        guard condition else { throw Failure(name) }
        checks += 1
    }

    static func run() async throws {
        checks = 0
        try await voicePacket()
        try await otherProviders()
        try await profileStorage()
        try await newScope()
        try await byteBudget()
        try await routeLifecycle()
        try await interruptedPreparation()
        try await staleCallbacks()
        try await connectionFailures()
        print("CallCoordinatorCheck passed \(checks) checks")
    }

    private static func voicePacket() async throws {
        let f = Fixture()
        let profile = CallProfile(systemPrompt: "한국어\n<설정>", skills: [
            .init(title: "first", steps: "a", enabled: true),
            .init(title: "disabled", steps: String(repeating: "x", count: 13000), enabled: false),
            .init(title: "second", steps: "b", enabled: true)
        ])
        let memories: [CallInstructionAssembler.MemoryNote] = [
            .init(text: "서울", approved: true), .init(text: "private", approved: false),
            .init(text: "quoted \"text\"", approved: true)
        ]
        let expected = try CallInstructionAssembler.assemble(
            baseRules: "base", ownerPrompt: profile.systemPrompt,
            enabledSkills: [.init(title: "first", steps: "a", enabled: true),
                            .init(title: "second", steps: "b", enabled: true)],
            memoryNotes: [memories[0], memories[2]]
        )
        try await f.call.startCall(route: .skydive, baseRules: "base", profile: profile, memories: memories)
        try expect(f.transport.connections.count == 1 && f.adapter.preparations.isEmpty, "voice only")
        let connection = f.transport.connections[0]
        let body = try SkydiveRequestBuilder.encode(request: connection.request, sdpOffer: "offer")
        let object = try require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let session = try require(object["session"] as? [String: Any])
        let context = try require(session["context"] as? String)
        try expect(Set(session.keys) == ["type", "context", "computer"], "session envelope with computer")
        try expect(context.utf8.elementsEqual(expected.instructions.utf8), "exact filtered context bytes")
        try expect(context.contains("[[mobiledesk:remember:주제|내용]]"), "audio call includes remember rule")
        try expect(!f.call.canControl, "audio only")
        await f.call.ownerStop()
        try expect(f.adapter.releases.isEmpty, "no adapter lifecycle for voice")
    }

    private static func otherProviders() async throws {
        let f = Fixture()
        for route in [CallRoute.direct, .openRouter] {
            try await f.call.startCall(route: route, baseRules: "base", profile: CallProfile(), memories: [])
            let current = try require(f.transport.connections.last)
            try expect(current.request.route == route && f.call.ingestHistory(update, connectionID: current.id) == .rejected,
                       "provider isolated from Skydive history")
            await f.call.ownerStop()
        }
        let given = f.transport.connections.map(\.request.packet.instructions)
        try expect(given[0].contains("remember(topic,content)") && !given[0].contains("[[mobiledesk:remember"),
                   "screen control gets actions as JSON commands")
        try expect(!given[1].contains("remember"), "a provider that cannot run actions is not offered any")
        f.enterForegroundUnlocked()
        do {
            try await f.call.startCall(route: .agentDesk, baseRules: "base", profile: CallProfile(),
                                       memories: [], computerVideoSize: (400, 800))
            throw Failure("agentDesk accepted screen sharing")
        } catch CallCoordinator.Failure.unsupportedRoute {}
        try await f.call.startCall(route: .agentDesk, baseRules: "base", profile: CallProfile(), memories: [])
        let agentConn = try require(f.transport.connections.last)
        try expect(!agentConn.request.packet.instructions.contains("remember"),
                   "the Mac gets the actions apart from the packet, so a bridge that cannot run them offers none")
        try expect(agentConn.request.route == .agentDesk && !f.call.canControl &&
                   f.call.ingestHistory(update, connectionID: agentConn.id) == .rejected,
                   "agentDesk route connects cleanly without Skydive history or device control")
        await f.call.screenLocked()
        try expect(f.call.connectionID == agentConn.id && !f.call.canControl, "agentDesk voice call stays alive when screen locks")
        await f.call.ownerStop()
        try expect(f.transport.connections.count == 3 && f.adapter.preparations.isEmpty, "voice provider boundary")
    }

    private static func profileStorage() async throws {
        let f = Fixture()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = CallProfileStore(file: file)
        try Data("invalid".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try await f.call.startCall(route: .skydive, baseRules: "", profileStore: store, memories: [])
            throw Failure("corrupt store accepted")
        } catch CallProfileError.storage {}
        let g = Fixture()
        let invalid = CallProfile(skills: [.init(title: " ", steps: "a", enabled: true)])
        do {
            try await g.call.startCall(route: .skydive, baseRules: "", profile: invalid, memories: [])
            throw Failure("invalid profile accepted")
        } catch CallProfileError.invalidSkill {}
        try expect(g.transport.connections.isEmpty && g.call.state == .idle, "no fallback after profile failure")
    }

    private static func newScope() async throws {
        let f = Fixture()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = CallProfileStore(file: file)
        let note = CallInstructionAssembler.MemoryNote(text: "first scope", approved: true)
        try await f.call.startCall(route: .skydive, baseRules: "", profileStore: store, memories: [note])
        let empty = try CallContextLoader.load(baseRules: "", profile: CallProfile(), memories: [note])
        try expect(f.transport.connections.first?.request.packet == empty, "missing profile is empty")
        await f.call.scopeChanged()
        let profile = CallProfile(systemPrompt: "second scope")
        try store.save(profile)
        try await f.call.startCall(route: .skydive, baseRules: "", profileStore: store, memories: [])
        let fresh = try CallContextLoader.load(baseRules: "", profile: profile, memories: [])
        try expect(fresh != empty && f.transport.connections.last?.request.packet == fresh,
                   "reload profile and omit withdrawn memory")
    }

    private static func byteBudget() async throws {
        let f = Fixture()
        let notes: [CallInstructionAssembler.MemoryNote] = [.init(text: "\"\n한", approved: true)]
        var profile = CallProfile(systemPrompt: "한<", skills: [.init(title: "s", steps: "x", enabled: true)])
        profile.systemPrompt += String(repeating: "x", count: 16_000)
        try profile.validate()
        let packet = try CallContextLoader.load(baseRules: "base", profile: profile, memories: notes)
        let bytes = packet.instructions.utf8.count
        try expect(bytes > 12_288, "instructions over 12 KiB allowed")
        try await f.call.startCall(route: .skydive, baseRules: "base", profile: profile, memories: notes)
        try expect(f.transport.connections.first?.request.packet.instructions.utf8.count == bytes, "large instructions dial")
    }

    private static func routeLifecycle() async throws {
        let f = Fixture()
        let connection = try await f.start()
        try expect(f.call.canControl && f.adapter.preparations.isEmpty, "immediate control, lazy tunnel")
        f.call.enteredBackground()
        f.adapter.fail = true
        do {
            _ = try await f.call.prepareRoute()
            throw Failure("missing route failure")
        } catch let error as Failure where error.description == "prepare" {}
        f.adapter.fail = false
        let route = try await f.call.prepareRoute()
        f.call.turnCompleted(connectionID: connection, turn: 1)
        f.call.bargeIn()
        try expect(try await f.call.prepareRoute() == route && f.adapter.preparations.count == 2, "reuse across turns")
        await f.call.stopControl()
        try expect(!f.call.canControl && f.adapter.releases == f.adapter.preparations, "stop releases tunnel")
        await f.call.audioInterrupted()
        try await f.call.ownerResume()
        try expect(!f.call.canControl, "stop persists on reconnect")
        await f.call.ownerStop()
        try await f.start()
        try expect(f.call.canControl, "new sharing call")
        await f.call.screenLocked()
        try expect(!f.call.canControl, "lock")
    }

    private static func interruptedPreparation() async throws {
        let f = Fixture()
        try await f.start()
        let pause = Pause()
        f.adapter.preparing = pause
        let task = Task { try await f.call.prepareRoute() }
        await pause.waitForArrival()
        await f.call.stopControl()
        pause.resume()
        do {
            _ = try await task.value
            throw Failure("late route succeeded")
        } catch is CancellationError {}
        try expect(f.adapter.releases == f.adapter.preparations && !f.call.canControl, "stop during route setup")
    }

    private static func staleCallbacks() async throws {
        let f = Fixture()
        let first = Pause()
        f.transport.connecting = first
        let starting = Task { try await f.start() }
        await first.waitForArrival()
        let old = try require(f.call.connectionID)
        try expect(!f.call.canControl, "no control while connecting")
        await f.call.scopeChanged()
        let second = Pause()
        f.transport.connecting = second
        let restarting = Task {
            try await f.call.startCall(route: .skydive, baseRules: "", profile: CallProfile(), memories: [])
        }
        await second.waitForArrival()
        let locked = try require(f.call.connectionID)
        let connecting = f.call.state
        first.resume()
        _ = try await starting.value
        try expect(locked != old && f.call.state == connecting && !f.call.canControl, "late connection success")
        await f.call.screenLocked()
        second.resume()
        try await restarting.value
        try expect(!f.call.canControl && f.call.state == .ended(.ownerStop), "lock cancels connection")
        f.transport.connecting = nil
        let current = try await f.start()
        f.call.connected(connectionID: old)
        f.call.connected(connectionID: current)
        f.call.turnCompleted(connectionID: old, turn: 1)
        await f.call.remoteEnded(connectionID: old)
        await f.call.connectionFailed(connectionID: old)
        try expect(f.call.ingestHistory(update, connectionID: old) == .rejected, "stale memory ignored")
        try expect(!f.call.acceptsResponse(connectionID: old, turn: 1) &&
                   f.call.acceptsResponse(connectionID: current, turn: 1), "old callbacks ignored")
        try expect(f.call.canControl, "ignore late or duplicate connection")
        f.call.turnCompleted(connectionID: current, turn: 1)
        f.call.turnCompleted(connectionID: current, turn: 1)
        try expect(!f.call.acceptsResponse(connectionID: current, turn: 1) &&
                   f.call.acceptsResponse(connectionID: current, turn: 2), "duplicate turn ignored")
        f.call.bargeIn()
        try expect(!f.call.acceptsResponse(connectionID: current, turn: 2), "interrupted response ignored")
        await f.call.remoteEnded(connectionID: current)
        try expect(f.call.state == .ended(.remoteEnded) && f.transport.disconnections == [old, locked, current],
                   "current remote end")
    }

    private static func connectionFailures() async throws {
        let f = Fixture()
        f.transport.fail = true
        do {
            try await f.start()
            throw Failure("missing connect error")
        } catch let failure as Failure where failure.description == "connect" {}
        try expect(f.call.state == .ended(.connectionFailed) && f.transport.disconnections.count == 1,
                   "initial failure tears down")
        f.transport.fail = false
        let id = try await f.start()
        await f.call.voiceRouteLost()
        try expect(f.call.connectionID == nil && f.transport.disconnections.last == id, "voice route loss")
        f.transport.fail = true
        do {
            try await f.call.ownerResume()
            throw Failure("missing reconnect error")
        } catch let failure as Failure where failure.description == "connect" {}
        guard case .reconnecting(_, attempt: 1) = f.call.state else { throw Failure("retry state") }
        try expect(f.call.connectionID == nil && f.transport.connections.count == 3, "failed retry waits for owner")
        await f.call.ownerStop()
        try expect(f.call.state == .ended(.ownerStop), "stop while waiting to reconnect")
    }
}

#if CALL_COORDINATOR_CHECK
@main
private enum CallCoordinatorCheckMain {
    static func main() async throws {
        try await CallCoordinatorCheck.run()
    }
}
#endif
