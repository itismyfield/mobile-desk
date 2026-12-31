import Foundation

protocol ControlWireTransport: Sendable {
    var boundSourceIP: String { get throws }
    func send(
        step: ControlStep, stepID: UUID, screenRevision: Int, boundSourceIP: String,
        deadline: ContinuousClock.Instant
    ) async -> ControlStepDelivery
}

protocol ControlActionDriver: Sendable {
    func execute(
        _ step: ControlStep, stepID: UUID, screenRevision: Int, deadline: ContinuousClock.Instant
    ) async -> ControlStepDelivery
}

extension ControlStepDelivery {
    func validated(for id: UUID) -> Self {
        guard stepID == id, (outcome != .accepted && outcome != .submitted) || reason == nil else {
            return Self(stepID: id, outcome: .uncertain, reason: .deliveryUncertain)
        }
        return self
    }
}

@MainActor
final class ControlExecutor {
    private let coordinator: CallCoordinator
    private let driver: any ControlActionDriver
    init(coordinator: CallCoordinator, driver: any ControlActionDriver) {
        self.coordinator = coordinator
        self.driver = driver
    }

    func execute(_ steps: [ControlStep], screenRevision: Int = 0) async -> ControlExecutionResult {
        await execute(steps.map { ControlStepEnvelope(id: UUID(), step: $0) }, screenRevision: screenRevision)
    }

    func execute(_ steps: [ControlStepEnvelope], screenRevision: Int = 0) async -> ControlExecutionResult {
        guard let connection = coordinator.connectionID, coordinator.canControl else { return .rejected(.cancelled) }
        guard screenRevision >= 0, ControlStep.validRequest(steps.map(\.step)),
              Set(steps.map(\.id)).count == steps.count else { return .rejected(.invalidRequest) }
        func active() -> Bool {
            !Task.isCancelled && coordinator.connectionID == connection && coordinator.canControl
        }

        var accepted = 0
        var delivery: ControlStepDelivery?
        func report(stopped: UUID? = nil) -> ControlExecutionReport {
            .init(executedSteps: accepted, stoppedStepID: stopped, lastDelivery: delivery,
                  effect: delivery == nil || delivery?.outcome == .notSent ? .notChecked : .unconfirmed,
                  screenRevision: screenRevision)
        }

        for envelope in steps {
            let step = envelope.step
            let id = envelope.id
            guard active() else { return .blocked(reason: .cancelled, report: report(stopped: id)) }
            let task = Task { @MainActor [driver] () -> ControlStepDelivery? in
                guard active() else { return .init(stepID: id, outcome: .notSent, reason: .cancelled) }
                if case .wait(let ms) = step {
                    do { try await Task.sleep(for: .milliseconds(ms)) }
                    catch { return .init(stepID: id, outcome: .notSent, reason: .cancelled) }
                    return nil
                }
                return await driver.execute(step, stepID: id, screenRevision: screenRevision,
                                            deadline: ControlConsentGuard.noDeadline)
            }
            guard coordinator.startStep(id, cancel: { task.cancel() }) else {
                task.cancel()
                return .blocked(reason: .duplicateStep, report: report(stopped: id))
            }
            let result = await withTaskCancellationHandler {
                await task.value?.validated(for: id)
            } onCancel: { task.cancel() }
            coordinator.finishStep(id, sent: result?.outcome != .notSent, connection: connection)
            if let result {
                delivery = result
                switch result.outcome {
                case .accepted: accepted += 1
                case .submitted: break
                case .uncertain: return .blocked(reason: .deliveryUncertain, report: report(stopped: id))
                case .notSent, .failed:
                    return .blocked(reason: result.reason ?? .driverFailed, report: report(stopped: id))
                }
            }
            guard active() else { return .blocked(reason: .cancelled, report: report(stopped: id)) }
        }
        return .completed(report())
    }
}
