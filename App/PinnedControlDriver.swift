import Foundation

actor PinnedControlDriver: ControlActionDriver {
    private let transport: any ControlWireTransport
    private var attempted = Set<UUID>()

    init(transport: any ControlWireTransport) {
        self.transport = transport
    }

    func execute(
        _ step: ControlStep, stepID: UUID, screenRevision: Int, deadline: ContinuousClock.Instant
    ) async -> ControlStepDelivery {
        func reject(_ reason: ControlBlockReason) -> ControlStepDelivery {
            .init(stepID: stepID, outcome: .notSent, reason: reason)
        }
        guard !attempted.contains(stepID) else { return reject(.duplicateStep) }
        guard step.isValid, screenRevision >= 0 else { return reject(.invalidRequest) }
        if case .wait = step { return reject(.invalidRequest) }
        if let target = step.destination, target.bundleID?.isEmpty != false { return reject(.unsupported) }
        guard let source = try? transport.boundSourceIP, source == "10.7.0.2" else { return reject(.routeLost) }
        guard !Task.isCancelled else { return reject(.cancelled) }
        guard ContinuousClock.now.duration(to: deadline) > step.duration else { return reject(.expired) }
        attempted.insert(stepID)
        let delivery = await transport.send(
            step: step, stepID: stepID, screenRevision: screenRevision, boundSourceIP: source, deadline: deadline
        )
        return delivery.validated(for: stepID)
    }
}
