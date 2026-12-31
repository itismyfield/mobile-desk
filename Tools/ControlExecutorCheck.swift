import Foundation

@MainActor
enum ControlExecutorCheck {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    @MainActor
    private final class MockControlDriver: ControlActionDriver {
        var steps: [ControlStep] = []
        var ids: [UUID] = []
        var outcomes: [Int: ControlDeliveryOutcome] = [:]
        var afterInput: ((Int) async -> Void)?

        func execute(_ step: ControlStep, stepID: UUID, screenRevision: Int, deadline: ContinuousClock.Instant) async -> ControlStepDelivery {
            steps.append(step)
            ids.append(stepID)
            await afterInput?(steps.count)
            return .init(stepID: stepID, outcome: outcomes[steps.count] ?? .accepted, reason: nil)
        }
    }

    @MainActor
    private final class MockConnection: CallTransport, ControlRouteAdapter {
        var releases: [UUID] = []
        func connect(request: CallStartRequest, connectionID: Int) async throws {}
        func disconnect(connectionID: Int) async {}
        func prepare(grantID: UUID) async throws {}
        func release(grantID: UUID) async { releases.append(grantID) }
    }

    @MainActor
    private final class Fixture {
        let driver = MockControlDriver()
        let connection = MockConnection()
        lazy var call = CallCoordinator(transport: connection, routeAdapter: connection)
        lazy var executor = ControlExecutor(coordinator: call, driver: driver)

        func start() async throws {
            call.enteredForeground()
            call.screenUnlocked()
            try await call.startCall(route: .skydive, baseRules: "", profile: CallProfile(), memories: [], computerVideoSize: (400, 800))
        }

        func expect(_ result: ControlExecutionResult, _ reason: ControlBlockReason?, accepted: Int, calls: Int, _ name: String) throws {
            let report: ControlExecutionReport
            switch result {
            case .completed(let value) where reason == nil: report = value
            case .blocked(let actual, let value) where actual == reason: report = value
            default: throw Failure("\(name) returned \(result)")
            }
            guard report.executedSteps == accepted, report.lastDelivery?.stepID == driver.ids.last else {
                throw Failure("\(name) delivery")
            }
            guard driver.steps == Array(steps.prefix(calls)), driver.ids.count == calls,
                  Set(driver.ids).count == calls else { throw Failure("\(name) driver calls or IDs") }
            scenarios += 1
        }
    }

    private static let steps: [ControlStep] = [
        .tap(x: 0.1, y: 0.2), .swipe(fromX: 0.1, fromY: 0.2, toX: 0.3, toY: 0.4, durationMilliseconds: 200),
        .typeText(text: "test", field: "Note")
    ]
    private static var scenarios = 0

    static func run() async throws {
        let f = Fixture()
        try await f.start()
        f.call.enteredBackground()
        try f.expect(await f.executor.execute(steps), nil, accepted: 3, calls: 3, "direct")
        let text = String(repeating: "한", count: 1365) + "!"
        let full = ControlStep.typeText(text: text, field: "focused")
        guard case .completed = await f.executor.execute([.home, full, full, .home]),
              case .blocked(.invalidRequest, _) = await f.executor.execute([.typeText(text: text + "!", field: "f")]),
              case .blocked(.invalidRequest, _) = await f.executor.execute([.tap(x: -1, y: 0)]) else {
            throw Failure("step validation and per-step byte count")
        }
        let step = ControlStepEnvelope(id: UUID(), step: .home)
        guard case .completed = await f.executor.execute([step]),
              case .blocked(.duplicateStep, _) = await f.executor.execute([step]) else { throw Failure("duplicate") }
        for outcome in [ControlDeliveryOutcome.failed, .uncertain, .notSent] {
            let g = Fixture()
            try await g.start()
            g.driver.outcomes[1] = outcome
            let result = await g.executor.execute(steps)
            try g.expect(result, outcome == .uncertain ? .deliveryUncertain : .driverFailed,
                         accepted: 0, calls: 1, "single failure")
            guard case .completed = await g.executor.execute([.home]) else { throw Failure("recovery") }
        }
        for action in 0...2 {
            let g = Fixture()
            try await g.start()
            g.driver.afterInput = { [call = g.call] _ in
                switch action {
                case 0: await call.stopControl()
                case 1: await call.screenLocked()
                default: await call.ownerStop()
                }
                guard Task.isCancelled else { preconditionFailure("input not cancelled") }
            }
            try g.expect(await g.executor.execute(steps), .cancelled, accepted: 1, calls: 1, "stop during input")
        }
        print("ControlExecutorCheck passed \(scenarios) scenarios")
    }
}

#if CONTROL_EXECUTOR_CHECK
@main
private enum ControlExecutorCheckMain {
    static func main() async throws {
        try await ControlExecutorCheck.run()
    }
}
#endif
