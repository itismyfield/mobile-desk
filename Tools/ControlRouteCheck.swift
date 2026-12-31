#if CONTROL_ROUTE_CHECK
import Foundation

@main
@MainActor
enum ControlRouteCheck {
    private struct Failure: Error {
        let check: String
    }

    private static func expect(_ passed: Bool, _ check: String) throws {
        guard passed else { throw Failure(check: check) }
    }

    private struct Transport: CallTransport {
        func connect(request: CallStartRequest, connectionID: Int) async throws {}
        func disconnect(connectionID: Int) async {}
    }

    @MainActor
    private final class Tunnel: TunnelControlMessenger {
        enum Message: Equatable {
            case arm(UUID, ContinuousClock.Instant)
            case disarm(UUID)
        }

        var messages: [Message] = []
        var duringArm: (() async throws -> Void)?

        func arm(grantID: UUID, expiresAt: ContinuousClock.Instant) async throws {
            messages.append(.arm(grantID, expiresAt))
            try await duringArm?()
        }

        func disarm(grantID: UUID) async {
            messages.append(.disarm(grantID))
        }
    }

    private actor Driver: ControlActionDriver {
        private(set) var inputs: [ControlStep] = []

        func execute(_ step: ControlStep, stepID: UUID, screenRevision: Int, deadline: ContinuousClock.Instant) async -> ControlStepDelivery {
            inputs.append(step)
            return .init(stepID: stepID, outcome: .submitted, reason: nil)
        }
    }

    static func main() async throws {
        try await combined()
        try await submittedBatch()
        print("ControlRouteCheck passed")
    }

    private static func start(_ call: CallCoordinator) async throws {
        call.enteredForeground()
        call.screenUnlocked()
        try await call.startCall(route: .skydive, baseRules: "", profile: CallProfile(), memories: [], computerVideoSize: (400, 800))
    }

    private static func expectRejection(
        _ route: any ControlRouteAdapter, _ id: UUID, _ expected: ControlRouteError
    ) async throws {
        do {
            try await route.prepare(grantID: id)
            throw Failure(check: "unexpected route approval")
        } catch let error as ControlRouteError {
            try expect(error == expected, "route rejection reason")
        }
    }

    private static func combined() async throws {
        let tunnel = Tunnel()
        let id = UUID()
        let deadline = ContinuousClock.now + .seconds(30)
        let readyTime = deadline - .nanoseconds(1)
        var time = readyTime
        var status = CombinedTunnelControlAdapter.Status.ready
        let route = CombinedTunnelControlAdapter(
            messenger: tunnel,
            consent: { .armed(grantID: id, summary: "Select item", expiresAt: deadline, routeRequired: true) },
            status: { status }, now: { time }
        )
        let pair: [Tunnel.Message] = [.arm(id, deadline), .disarm(id)]
        try await expectRejection(route, UUID(), .invalidGrant)
        time = deadline
        try await expectRejection(route, id, .expired)
        time = deadline + .seconds(1)
        try await expectRejection(route, id, .expired)
        time = readyTime
        let conflicts: [(CombinedTunnelControlAdapter.Status, ControlRouteError)] = [
            (.vpnConflict, .vpnConflict), (.subnetConflict, .subnetConflict), (.unavailable, .tunnelUnavailable)
        ]
        for (state, error) in conflicts {
            status = state
            try await expectRejection(route, id, error)
        }
        try expect(tunnel.messages.isEmpty, "rejected before arm")
        status = .ready
        try await route.prepare(grantID: id)
        await route.release(grantID: UUID())
        try await expectRejection(route, UUID(), .routeBusy)
        try expect(tunnel.messages == [.arm(id, deadline)], "unrelated release")
        await route.release(grantID: id)
        await route.release(grantID: id)
        try expect(tunnel.messages == pair, "matching release exactly once")
        for (state, error) in conflicts {
            tunnel.messages = []
            status = .ready
            tunnel.duringArm = { status = state }
            try await expectRejection(route, id, error)
            try expect(tunnel.messages == pair, "conflict rollback")
        }
        tunnel.messages = []
        status = .ready
        tunnel.duringArm = { time = deadline }
        try await expectRejection(route, id, .expired)
        try expect(tunnel.messages == pair, "expiry rollback")
        time = readyTime
        tunnel.messages = []
        tunnel.duringArm = { throw ControlRouteError.tunnelUnavailable }
        try await expectRejection(route, id, .tunnelUnavailable)
        try expect(tunnel.messages == pair, "uncertain arm rollback")
        tunnel.messages = []
        tunnel.duringArm = { [weak route] in await route?.release(grantID: id) }
        try await expectRejection(route, id, .invalidGrant)
        try expect(tunnel.messages == pair + [.disarm(id)], "release during arm and late reply")
        print("CombinedTunnel passed grant isolation, expiry, conflicts, failure and in-flight release")
    }

    private static func submittedBatch() async throws {
        let tunnel = Tunnel()
        weak var coordinator: CallCoordinator?
        let route = CombinedTunnelControlAdapter(
            messenger: tunnel, consent: { coordinator?.controlState ?? .disarmed }, status: { .ready }
        )
        let call = CallCoordinator(transport: Transport(), routeAdapter: route)
        coordinator = call
        try await start(call)
        let steps: [ControlStep] = [.tap(x: 0.1, y: 0.2), .typeText(text: "test", field: "Note"), .tap(x: 0.3, y: 0.4)]
        let routeID = try await call.prepareRoute()
        let driver = Driver()
        let executor = ControlExecutor(coordinator: call, driver: driver)
        guard case .completed(let report) = await executor.execute(steps),
              report.lastDelivery?.outcome == .submitted else { throw Failure(check: "submitted batch") }
        try expect(await driver.inputs == steps, "all inputs delivered in order")
        try expect(tunnel.messages == [.arm(routeID, ControlConsentGuard.noDeadline)], "keep route for next batch")
        guard case .live = call.state else { throw Failure(check: "voice interrupted") }
        await call.ownerStop()
    }
}
#endif
