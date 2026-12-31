#if CONTROL_SOCKET_CHECK
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@main
private enum ControlSocketCheck {
    private static let loopback = "127.0.0.1"
    private static let size = socklen_t(MemoryLayout<sockaddr_in>.size)

    private enum Failure: Error {
        case fixture, address, unexpectedSuccess, dial, knock, probe, delivery, duplicate, mismatch
    }

    private static func callWithSockaddr(
        _ addr: inout sockaddr_in, _ fn: (UnsafeMutablePointer<sockaddr>) -> Int32
    ) -> Int32 {
        withUnsafeMutableBytes(of: &addr) { raw in
            fn(raw.baseAddress!.assumingMemoryBound(to: sockaddr.self))
        }
    }

    private static func reservePort() throws -> (fd: Int32, port: UInt16) {
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(size)
        let stream = SOCK_STREAM
        #else
        let stream = Int32(SOCK_STREAM.rawValue)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        guard inet_pton(AF_INET, loopback, &address.sin_addr) == 1 else { throw Failure.address }
        for _ in 0..<64 {
            let fd = socket(AF_INET, stream, 0)
            guard fd >= 0 else { throw Failure.fixture }
            var local = sockaddr_in()
            var length = size
            guard callWithSockaddr(&address, { bind(fd, $0, size) }) == 0,
                  callWithSockaddr(&local, { getsockname(fd, $0, &length) }) == 0,
                  local.sin_addr.s_addr == address.sin_addr.s_addr else {
                _ = close(fd)
                throw Failure.fixture
            }
            let port = UInt16(bigEndian: local.sin_port)
            if ControlRouteEndpoint.isServicePort(port) { return (fd, port) }
            _ = close(fd)
        }
        throw Failure.fixture
    }

    private static func checkPeer(_ server: Int32, port: UInt16? = nil) throws {
        var item = pollfd(fd: server, events: Int16(POLLIN), revents: 0)
        guard poll(&item, 1, 1000) == 1, item.revents & Int16(POLLIN) != 0 else { throw Failure.dial }
        var peer = sockaddr_in()
        var length = size
        let fd = callWithSockaddr(&peer) { accept(server, $0, &length) }
        guard fd >= 0 else { throw Failure.dial }
        defer { _ = close(fd) }
        guard peer.sin_addr.s_addr == UInt32(0x7f000001).bigEndian,
              port == nil || port == UInt16(bigEndian: peer.sin_port) else { throw Failure.address }
    }

    private static func expect(_ expected: LocalControlSocketError, _ body: () throws -> Void) throws {
        do {
            try body()
            throw Failure.unexpectedSuccess
        } catch let error as LocalControlSocketError where error == expected {}
    }

    @MainActor
    private static func checkSockets() async throws {
        let endpoint = try ControlRouteEndpoint(port: 49152)
        guard endpoint.sourceIP == "10.7.0.2", endpoint.destinationIP == "10.7.0.1" else { throw Failure.address }
        _ = try ControlRouteEndpoint(port: 65535)
        for port: UInt16 in [0, 49151, 62078] {
            try expect(.invalidAddress) { _ = try ControlRouteEndpoint(port: port) }
        }
        for ip in ["localhost", "127.0.0.1\0x", "0.0.0.0", "256.0.0.1", "::1"] {
            try expect(.invalidAddress) { _ = try ControlRouteEndpoint(sourceIP: ip, port: 49152) }
            try expect(.invalidAddress) { _ = try ControlRouteEndpoint(destinationIP: ip, port: 49152) }
        }

        let server = try reservePort()
        defer { _ = close(server.fd) }
        let refused = try reservePort()
        _ = close(refused.fd)
        guard listen(server.fd, 2) == 0 else { throw Failure.fixture }
        try expect(.invalidAddress) {
            _ = try LocalControlSocket.dial(destination: loopback, port: server.port, source: "127.0.0.1\0x")
        }
        try expect(.bindFailed) {
            _ = try LocalControlSocket.dial(destination: loopback, port: server.port, source: "192.0.2.1")
        }
        try expect(.bindFailed) {
            _ = try LocalControlSocket.knock(destination: loopback, ports: [server.port], source: "192.0.2.1")
        }
        try expect(.bindFailed) {
            _ = try LoopbackRouteProbe.verify(source: "192.0.2.1", destination: loopback)
        }
        try expect(.timeout) {
            _ = try LocalControlSocket.dial(destination: loopback, port: server.port, source: loopback, timeout: 0)
        }
        try expect(.connectFailed) {
            _ = try LocalControlSocket.dial(destination: loopback, port: refused.port, source: loopback)
        }

        let client = try LocalControlSocket.dial(destination: loopback, port: server.port, source: loopback)
        guard try client.boundSourceIP == loopback else { throw Failure.dial }
        try client.withFileDescriptor { fd in
            var local = sockaddr_in()
            var length = size
            let flags = fcntl(fd, F_GETFL, 0)
            guard flags >= 0, flags & O_NONBLOCK != 0,
                  callWithSockaddr(&local, { getsockname(fd, $0, &length) }) == 0,
                  local.sin_addr.s_addr == UInt32(0x7f000001).bigEndian,
                  UInt16(bigEndian: local.sin_port) == client.localPort else { throw Failure.dial }
        }
        try checkPeer(server.fd, port: client.localPort)
        let wire = Wire { try client.boundSourceIP }
        let driver = PinnedControlDriver(transport: wire)
        for closed in [false, true] {
            if closed {
                client.close()
                client.close()
                try expect(.closed) { _ = try client.boundSourceIP }
            }
            let result = await driver.execute(.tap(x: 0, y: 1), stepID: UUID(), screenRevision: 1, deadline: .now + .seconds(5))
            guard result.reason == .routeLost, result.outcome == .notSent, wire.sources.isEmpty else { throw Failure.delivery }
        }

        let found = try LocalControlSocket.knock(
            destination: loopback, ports: [62078, refused.port, server.port], source: loopback
        )
        guard found == server.port else { throw Failure.knock }
        try checkPeer(server.fd)
        guard try LoopbackRouteProbe.verify(source: loopback, destination: loopback) else { throw Failure.probe }
    }

    @MainActor
    private final class Session: CallTransport, ControlRouteAdapter {
        func connect(request: CallStartRequest, connectionID: Int) async throws {}
        func disconnect(connectionID: Int) async {}
        func prepare(grantID: UUID) async throws {}
        func release(grantID: UUID) async {}
    }

    @MainActor
    private final class Wire: ControlWireTransport {
        private nonisolated let readSource: @Sendable () throws -> String
        nonisolated var boundSourceIP: String { get throws { try readSource() } }
        var steps: [ControlStep] = []
        var ids: [UUID] = []
        var sources: [String] = []
        var fail = false

        init(_ readSource: @escaping @Sendable () throws -> String) {
            self.readSource = readSource
        }

        func send(step: ControlStep, stepID: UUID, screenRevision: Int, boundSourceIP: String,
                  deadline: ContinuousClock.Instant) async -> ControlStepDelivery {
            steps.append(step)
            ids.append(stepID)
            sources.append(boundSourceIP)
            return .init(stepID: stepID, outcome: fail ? .uncertain : .accepted, reason: nil)
        }
    }

    @MainActor
    private static func checkDriver() async throws {
        let session = Session()
        let call = CallCoordinator(transport: session, routeAdapter: session)
        call.enteredForeground()
        call.screenUnlocked()
        try await call.startCall(route: .skydive, baseRules: "", profile: CallProfile(), memories: [], computerVideoSize: (400, 800))
        let steps: [ControlStep] = [
            .tap(x: 0.1, y: 0.2), .swipe(fromX: 0.1, fromY: 0.2, toX: 0.3, toY: 0.4, durationMilliseconds: 100),
            .typeText(text: "Text", field: "Note")
        ]
        let deadline = ContinuousClock.now + .seconds(30)
        let wire = Wire { "10.7.0.2" }
        let driver = PinnedControlDriver(transport: wire)
        let executor = ControlExecutor(coordinator: call, driver: driver)
        let result = await executor.execute(steps)
        guard case .completed(let report) = result, report.executedSteps == 3, wire.steps == steps, Set(wire.ids).count == 3,
              wire.sources == Array(repeating: "10.7.0.2", count: 3) else { throw Failure.delivery }
        func submit(_ step: ControlStep, _ id: UUID) async -> ControlStepDelivery {
            await driver.execute(step, stepID: id, screenRevision: 1, deadline: deadline)
        }
        guard await submit(steps[0], wire.ids[0]).reason == .duplicateStep, wire.ids.count == 3,
              await submit(.openApp(name: "Notes", bundleID: nil), UUID()).outcome == .accepted,
              await submit(.wait(milliseconds: 1), UUID()).outcome == .notSent else { throw Failure.duplicate }
        let wrong = Wire { "100.64.250.2" }
        let blocked = PinnedControlDriver(transport: wrong)
        let rejection = await blocked.execute(steps[0], stepID: UUID(), screenRevision: 1, deadline: deadline)
        guard rejection.reason == .routeLost, wrong.ids.isEmpty else { throw Failure.mismatch }
        let uncertain = UUID()
        wire.fail = true
        guard await submit(steps[2], uncertain).outcome == .uncertain,
              await submit(steps[2], uncertain).reason == .duplicateStep,
              wire.ids.count == 5, wire.ids.last == uncertain else { throw Failure.duplicate }
        await call.ownerStop()
    }

    static func main() async throws {
        try await checkSockets()
        try await checkDriver()
        print("ControlSocketCheck passed")
    }
}
#endif
