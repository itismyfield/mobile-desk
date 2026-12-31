import Foundation

struct Reflection: Sendable {
    let grant: TunnelGrant
    private var reflector: LocalPacketReflector

    init(grant: TunnelGrant, purpose: TunnelPurpose = .singleCheck) {
        self.grant = grant
        reflector = LocalPacketReflector(ports: grant.ports, purpose: purpose)
    }

    var nextExpiry: ContinuousClock.Instant {
        min(grant.expiresAt, reflector.discoveryExpiry ?? grant.expiresAt)
    }

    mutating func expireDiscovery(now: ContinuousClock.Instant) {
        reflector.expireDiscovery(now: now)
    }

    mutating func apply(_ action: TunnelReflectionAction, now: ContinuousClock.Instant) -> TunnelReflectionOutcome {
        guard now < grant.expiresAt else { return .rejected(.expired) }
        reflector.expireDiscovery(now: now)
        func result(_ error: TunnelRejection?, _ ports: TunnelPorts? = nil) -> TunnelReflectionOutcome {
            if let error { return .rejected(error) }
            return .applied(purpose: .deviceControl, ports: ports)
        }
        switch action {
        case .beginDiscovery(let id, let deadline):
            return result(reflector.beginDiscovery(discoveryID: id, deadline: deadline, now: now))
        case .registerCandidate(let id, let ports):
            return result(reflector.registerCandidate(discoveryID: id, ports: ports, now: now), ports)
        case .retireCandidate(let id, let ports):
            return result(reflector.unregisterCandidate(discoveryID: id, ports: ports), ports)
        case .endDiscovery(let id):
            return result(reflector.endDiscovery(discoveryID: id))
        case .selectPrimary(let ports):
            return result(reflector.selectPrimary(ports: ports), ports)
        case .addPrimaryPair(let ports):
            return result(reflector.addPrimaryPair(ports: ports), ports)
        case .selectFollowUp(let primary, let authentication, let ports):
            let error = reflector.registerFollowUp(primaryService: primary,
                                                   authenticationGeneration: authentication, ports: ports)
            return result(error, ports)
        case .addFollowUpPair(let authentication, let ports):
            return result(reflector.addFollowUpPair(authenticationGeneration: authentication, ports: ports), ports)
        case .open, .release:
            return .rejected(.invalidGrant)
        }
    }

    static func isLocal(_ packet: Data) -> Bool {
        packet.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard bytes.count >= 16, bytes[0] >> 4 == 4 else { return false }
            func matches(_ offset: Int) -> Bool {
                let address = bytes.ipv4(at: offset)
                return address == LocalPacketReflector.clientAddress || address == LocalPacketReflector.serviceAddress
            }
            return matches(12) || (bytes.count >= 20 && matches(16))
        }
    }

    enum Route {
        case local, remote, drop
    }

    static func route(_ packet: Data, family: Int32) -> Route {
        guard let first = packet.first else { return .drop }
        switch (family, first >> 4) {
        case (AF_INET, 4) where packet.count >= 20:
            return isLocal(packet) ? .local : .remote
        case (AF_INET6, 6) where packet.count >= 40:
            return .remote
        default:
            return .drop
        }
    }

    func prepare(_ packet: Data, now: ContinuousClock.Instant) -> LocalPacketReflector.Prepared? {
        guard now < grant.expiresAt else { return nil }
        return reflector.prepare(packet, now: now)
    }

    mutating func commit(_ packet: LocalPacketReflector.Prepared, now: ContinuousClock.Instant,
                         write: (Data) -> Bool) -> Bool {
        guard now < grant.expiresAt else { return false }
        return reflector.commit(packet, now: now, write: write)
    }

    mutating func forward(_ packet: Data, write: (Data) -> Bool) -> Bool {
        guard let prepared = prepare(packet, now: .now) else { return false }
        return commit(prepared, now: .now, write: write)
    }
}

struct ReflectionSession: Sendable {
    let capabilities = TunnelCapabilities(version: 2, generation: UUID(), purposes: [.singleCheck, .deviceControl],
                                          supportsDiscovery: true, supportsFollowUp: true)

    private(set) var reflection: Reflection?

    mutating func invalidate() {
        reflection = nil
    }

    mutating func expire(now: ContinuousClock.Instant) {
        guard let grant = reflection?.grant else { return }
        if now >= grant.expiresAt {
            invalidate()
        } else {
            reflection?.expireDiscovery(now: now)
        }
    }

    mutating func commit(_ packet: LocalPacketReflector.Prepared, now: ContinuousClock.Instant,
                         write: (Data) -> Bool) -> Bool {
        reflection?.commit(packet, now: now, write: write) == true
    }

    private mutating func open(_ grant: TunnelGrant, purpose: TunnelPurpose, now: ContinuousClock.Instant,
                               routeError: TunnelRejection?) -> TunnelRejection? {
        guard grant.ports.isValid else { return .invalidGrant }
        guard now < grant.expiresAt else { return .expired }
        if let routeError { return routeError }
        reflection = Reflection(grant: grant, purpose: purpose)
        return nil
    }

    mutating func handle(_ request: TunnelReflectionRequest, now: ContinuousClock.Instant,
                         routeError: TunnelRejection?) -> TunnelReflectionReceipt {
        expire(now: now)
        func receipt(_ outcome: TunnelReflectionOutcome) -> TunnelReflectionReceipt {
            .init(version: 2, generation: request.generation, grantID: request.grantID,
                  requestID: request.requestID, sequence: request.sequence, outcome: outcome)
        }
        guard request.version == capabilities.version else { return receipt(.rejected(.unsupportedVersion)) }
        let outcome = apply(request, now: now, routeError: routeError)
        return receipt(outcome)
    }

    private mutating func apply(_ request: TunnelReflectionRequest, now: ContinuousClock.Instant,
                                routeError: TunnelRejection?) -> TunnelReflectionOutcome {
        if request.action == .release {
            if reflection?.grant.grantID == request.grantID { invalidate() }
            return .released
        }
        if case .open(let purpose, let ports) = request.action {
            guard now < request.expiresAt else { return .rejected(.expired) }
            let grant = TunnelGrant(grantID: request.grantID, expiresAt: request.expiresAt, ports: ports)
            if let error = open(grant, purpose: purpose, now: now, routeError: routeError) {
                return .rejected(error)
            }
            return .applied(purpose: purpose, ports: ports)
        }
        guard now < request.expiresAt else { return .rejected(.expired) }
        switch request.action {
        case .retireCandidate, .endDiscovery:
            break
        default:
            if let routeError { return .rejected(routeError) }
        }
        if reflection == nil {
            let seed = TunnelGrant(grantID: request.grantID, expiresAt: request.expiresAt,
                                   ports: TunnelPorts(client: 1, service: 2))
            reflection = Reflection(grant: seed, purpose: .deviceControl)
        }
        return reflection?.apply(request.action, now: now) ?? .rejected(.invalidGrant)
    }
}
