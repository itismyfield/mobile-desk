import Foundation

struct LocalPacketReflector: Sendable {
    static let clientAddress: UInt32 = 0x0a07_0002
    static let serviceAddress: UInt32 = 0x0a07_0001

    fileprivate struct PairKey: Hashable, Sendable {
        let low: UInt16
        let high: UInt16

        init(_ first: UInt16, _ second: UInt16) {
            low = min(first, second)
            high = max(first, second)
        }
    }

    private enum Role {
        case check, candidate, primary, followUp
    }

    private struct Flow: Sendable {
        let id = UUID()
        let ports: TunnelPorts
        let role: Role
        var isOpen = false
    }

    private struct Discovery: Sendable {
        let id: UUID
        let deadline: ContinuousClock.Instant
        let forcedEnd: ContinuousClock.Instant
    }

    struct Prepared: Sendable {
        fileprivate let key: PairKey
        fileprivate let flowID: UUID
        fileprivate let opens: Bool
        let output: Data
    }

    let purpose: TunnelPurpose
    private var flows: [PairKey: Flow] = [:]
    private var discovery: Discovery?

    var discoveryExpiry: ContinuousClock.Instant? { discovery?.forcedEnd }

    init(ports: TunnelPorts) {
        self.init(ports: ports, purpose: .singleCheck)
    }

    init(ports: TunnelPorts, purpose: TunnelPurpose) {
        self.purpose = purpose
        if ports.isValid {
            flows[PairKey(ports.client, ports.service)] = Flow(ports: ports, role: .check)
        }
    }

    private mutating func register(_ ports: TunnelPorts, role: Role) -> TunnelRejection? {
        guard ports.isValid else { return .invalidGrant }
        let key = PairKey(ports.client, ports.service)
        if let existing = flows[key], existing.role == role, existing.ports == ports {
            return nil
        }
        flows[key] = Flow(ports: ports, role: role)
        return nil
    }

    private mutating func clearDiscovery() {
        guard discovery != nil else { return }
        discovery = nil
        flows = flows.filter { $0.value.role != .candidate }
    }

    mutating func expireDiscovery(now: ContinuousClock.Instant) {
        if let discovery, now >= discovery.forcedEnd { clearDiscovery() }
    }

    mutating func beginDiscovery(discoveryID: UUID, deadline: ContinuousClock.Instant,
                                 now: ContinuousClock.Instant) -> TunnelRejection? {
        guard deadline > now else { return .expired }
        clearDiscovery()
        flows = flows.filter { $0.value.role != .check }
        discovery = Discovery(id: discoveryID, deadline: deadline, forcedEnd: deadline + .seconds(10))
        return nil
    }

    mutating func registerCandidate(discoveryID: UUID, ports: TunnelPorts,
                                    now: ContinuousClock.Instant) -> TunnelRejection? {
        guard let discovery, discovery.id == discoveryID else { return .invalidGrant }
        guard now < discovery.deadline else { return .expired }
        return register(ports, role: .candidate)
    }

    mutating func unregisterCandidate(discoveryID: UUID, ports: TunnelPorts) -> TunnelRejection? {
        let key = PairKey(ports.client, ports.service)
        flows.removeValue(forKey: key)
        return nil
    }

    mutating func endDiscovery(discoveryID: UUID) -> TunnelRejection? {
        clearDiscovery()
        return nil
    }

    mutating func selectPrimary(ports: TunnelPorts) -> TunnelRejection? {
        guard ports.isValid else { return .invalidGrant }
        discovery = nil
        flows.removeAll()
        flows[PairKey(ports.client, ports.service)] = Flow(ports: ports, role: .primary)
        return nil
    }

    mutating func addPrimaryPair(ports: TunnelPorts) -> TunnelRejection? {
        return register(ports, role: .primary)
    }

    mutating func registerFollowUp(primaryService: UInt16, authenticationGeneration: UUID,
                                   ports: TunnelPorts) -> TunnelRejection? {
        return register(ports, role: .followUp)
    }

    mutating func addFollowUpPair(authenticationGeneration: UUID, ports: TunnelPorts) -> TunnelRejection? {
        return register(ports, role: .followUp)
    }

    mutating func reflect(_ packet: Data) -> Data? {
        reflect(packet, write: { _ in true })
    }

    mutating func reflect(_ packet: Data, write: (Data) -> Bool) -> Data? {
        guard let prepared = prepare(packet, now: .now), commit(prepared, now: .now, write: write) else {
            return nil
        }
        return prepared.output
    }

    private func active(_ key: PairKey, at now: ContinuousClock.Instant) -> Flow? {
        guard let flow = flows[key] else { return nil }
        if flow.role == .candidate {
            guard let discovery, now < discovery.deadline, now < discovery.forcedEnd else { return nil }
        }
        return flow
    }

    func prepare(_ packet: Data, now: ContinuousClock.Instant) -> Prepared? {
        guard (40...1280).contains(packet.count) else { return nil }
        return packet.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Prepared? in
            guard bytes[0] == 0x45, Int(bytes.word(at: 2)) == bytes.count,
                  bytes.word(at: 6) & 0xbfff == 0, bytes[8] > 0, bytes[9] == 6,
                  bytes.ipv4(at: 12) == Self.clientAddress,
                  bytes.ipv4(at: 16) == Self.serviceAddress else { return nil }

            let dataOffset = Int(bytes[32] >> 4)
            let headerLength = 20 + dataOffset * 4
            guard (5...15).contains(dataOffset), headerLength <= bytes.count else { return nil }

            let source = bytes.word(at: 20)
            let key = PairKey(source, bytes.word(at: 22))
            guard let flow = active(key, at: now) else { return nil }
            let flags = bytes[33]
            let fin = flags & 0x01 != 0
            let syn = flags & 0x02 != 0
            let rst = flags & 0x04 != 0
            let ack = flags & 0x10 != 0
            guard syn || ack || rst, !(syn && fin), !(syn && rst), !(rst && fin),
                  bytes.ipChecksum == 0, bytes.tcpChecksum == 0 else { return nil }

            let opens = source == flow.ports.client && syn && !ack && headerLength == bytes.count
            return Prepared(key: key, flowID: flow.id, opens: opens,
                            output: Self.swappingAddresses(packet))
        }
    }

    mutating func commit(_ packet: Prepared, now: ContinuousClock.Instant, write: (Data) -> Bool) -> Bool {
        guard let flow = active(packet.key, at: now), flow.id == packet.flowID,
              flow.isOpen || packet.opens, write(packet.output) else { return false }
        if !flow.isOpen { flows[packet.key]?.isOpen = true }
        return true
    }

    private static func swappingAddresses(_ packet: Data) -> Data {
        var output = packet
        output.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for index in 12..<16 {
                let source = bytes[index]
                bytes[index] = bytes[index + 4]
                bytes[index + 4] = source
            }
            bytes.storeWord(0, at: 10)
            bytes.storeWord(0, at: 36)
            let header = UnsafeRawBufferPointer(bytes)
            bytes.storeWord(header.ipChecksum, at: 10)
            bytes.storeWord(header.tcpChecksum, at: 36)
        }
        return output
    }
}

private extension UnsafeMutableRawBufferPointer {
    func storeWord(_ word: UInt16, at offset: Int) {
        self[offset] = UInt8(word >> 8)
        self[offset + 1] = UInt8(truncatingIfNeeded: word)
    }
}

extension UnsafeRawBufferPointer {
    func ipv4(at offset: Int) -> UInt32 {
        UInt32(bigEndian: loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }
}

private extension UnsafeRawBufferPointer {
    func word(at offset: Int) -> UInt16 {
        UInt16(bigEndian: loadUnaligned(fromByteOffset: offset, as: UInt16.self))
    }

    var ipChecksum: UInt16 {
        checksum(0..<20)
    }

    var tcpChecksum: UInt16 {
        let protocolAndLength = UInt32(self[9]) + UInt32(count - 20)
        return checksum(12..<count, initialSum: protocolAndLength)
    }

    func checksum(_ range: Range<Int>, initialSum: UInt32 = 0) -> UInt16 {
        var sum = initialSum
        var index = range.lowerBound
        while index + 1 < range.upperBound {
            sum += UInt32(word(at: index))
            index += 2
        }
        if index < range.upperBound {
            sum += UInt32(self[index]) << 8
        }
        while sum > 0xffff {
            sum = (sum & 0xffff) + (sum >> 16)
        }
        return ~UInt16(sum)
    }
}
