import Foundation

enum ControlRouteError: Error, Equatable {
    case tunnelUnavailable, vpnConflict, subnetConflict, expired, invalidGrant, routeBusy
}

protocol TunnelControlMessenger: Sendable {
    func arm(grantID: UUID, expiresAt: ContinuousClock.Instant) async throws
    func disarm(grantID: UUID) async
}

@MainActor
final class CombinedTunnelControlAdapter: ControlRouteAdapter {
    enum Status {
        case ready, unavailable, vpnConflict, subnetConflict
    }

    private let messenger: any TunnelControlMessenger
    private let consent: @MainActor () -> ControlConsentGuard.State
    private let status: @MainActor () -> Status
    private let now: @MainActor () -> ContinuousClock.Instant
    private var activeGrantID: UUID?

    init(
        messenger: any TunnelControlMessenger,
        consent: @escaping @MainActor () -> ControlConsentGuard.State,
        status: @escaping @MainActor () -> Status,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }
    ) {
        self.messenger = messenger
        self.consent = consent
        self.status = status
        self.now = now
    }

    private func validatedDeadline(for grantID: UUID) throws -> ContinuousClock.Instant {
        try Task.checkCancellation()
        guard case .armed(grantID, _, let expiresAt, true) = consent() else {
            throw ControlRouteError.invalidGrant
        }
        switch status() {
        case .ready: break
        case .unavailable: throw ControlRouteError.tunnelUnavailable
        case .vpnConflict: throw ControlRouteError.vpnConflict
        case .subnetConflict: throw ControlRouteError.subnetConflict
        }
        guard now() < expiresAt else { throw ControlRouteError.expired }
        return expiresAt
    }

    func prepare(grantID: UUID) async throws {
        guard activeGrantID == nil else { throw ControlRouteError.routeBusy }
        let expiresAt = try validatedDeadline(for: grantID)
        activeGrantID = grantID
        do {
            try await messenger.arm(grantID: grantID, expiresAt: expiresAt)
            guard activeGrantID == grantID, try validatedDeadline(for: grantID) == expiresAt else {
                throw ControlRouteError.invalidGrant
            }
        } catch {
            if activeGrantID == grantID { activeGrantID = nil }
            await messenger.disarm(grantID: grantID)
            throw error
        }
    }

    func adoptPrewarmed(grantID: UUID) {
        guard activeGrantID == nil else { return }
        activeGrantID = grantID
    }

    func release(grantID: UUID) async {
        guard activeGrantID == grantID else { return }
        activeGrantID = nil
        await messenger.disarm(grantID: grantID)
    }
}
