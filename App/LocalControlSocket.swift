import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum LocalControlSocketError: Error, Equatable {
    case invalidAddress, bindFailed, sourceMismatch, connectFailed, timeout, closed
}

struct ControlRouteEndpoint: Sendable, Equatable {
    let sourceIP: String
    let destinationIP: String
    let port: UInt16

    static func isServicePort(_ port: UInt16) -> Bool {
        port >= 49152 && port != 62078
    }

    fileprivate static func validate(source: String, destination: String) throws {
        if destination == "10.7.0.1" && source == "10.7.0.2" { return }
        var address = in_addr()
        guard destination == "127.0.0.1", !source.utf8.contains(0),
              inet_pton(AF_INET, source, &address) == 1, address.s_addr != 0 else {
            throw LocalControlSocketError.invalidAddress
        }
    }

    init(sourceIP: String = "10.7.0.2", destinationIP: String = "10.7.0.1", port: UInt16) throws {
        try Self.validate(source: sourceIP, destination: destinationIP)
        guard Self.isServicePort(port) else { throw LocalControlSocketError.invalidAddress }
        self.sourceIP = sourceIP
        self.destinationIP = destinationIP
        self.port = port
    }
}

private struct SocketDeadline {
    private let start = ContinuousClock.now
    private let timeout: TimeInterval

    init(_ timeout: TimeInterval, maximum: TimeInterval = .infinity) throws {
        guard timeout.isFinite, timeout > 0 else { throw LocalControlSocketError.timeout }
        self.timeout = min(timeout, maximum)
    }

    private func remaining() throws -> TimeInterval {
        try Task.checkCancellation()
        let elapsed = start.duration(to: ContinuousClock.now).components
        let seconds = timeout - Double(elapsed.seconds) - Double(elapsed.attoseconds) / 1e18
        guard seconds > 0 else { throw LocalControlSocketError.timeout }
        return seconds
    }

    func check() throws {
        _ = try remaining()
    }

    func wait(_ fd: Int32, for events: Int16) throws -> Int16 {
        while true {
            let milliseconds = Int32(min(try remaining() * 1000, 50).rounded(.up))
            var item = pollfd(fd: fd, events: events, revents: 0)
            let count = poll(&item, 1, milliseconds)
            let failure = errno
            try check()
            if count == 0 || (count < 0 && failure == EINTR) { continue }
            guard count > 0, item.revents & Int16(POLLNVAL) == 0 else {
                throw LocalControlSocketError.connectFailed
            }
            return item.revents
        }
    }
}

private struct SocketAddress: Equatable {
    let ip: UInt32
    let port: UInt16

    init(_ ip: String, port: UInt16) {
        self.ip = ip.withCString(inet_addr)
        self.port = port
    }

    init(descriptor: Int32, peer: Bool = false) throws {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                if peer { return getpeername(descriptor, $0, &length) }
                return getsockname(descriptor, $0, &length)
            }
        }
        guard status == 0, length == socklen_t(MemoryLayout<sockaddr_in>.size),
              address.sin_family == sa_family_t(AF_INET), address.sin_port != 0 else {
            throw LocalControlSocketError.sourceMismatch
        }
        ip = address.sin_addr.s_addr
        port = UInt16(bigEndian: address.sin_port)
    }

    func withAddress(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_in()
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        #if canImport(Darwin)
        address.sin_len = UInt8(length)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = ip
        address.sin_port = port.bigEndian
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
        }
    }
}

private final class TCPDescriptor {
    let fd: Int32

    private init(_ fd: Int32) {
        self.fd = fd
    }

    deinit {
        _ = close(fd)
    }

    func borrow<T>(_ body: (Int32) throws -> T) rethrows -> T {
        try withExtendedLifetime(self) { try body(fd) }
    }

    static func configured(_ fd: Int32) throws -> TCPDescriptor {
        guard fd >= 0 else { throw LocalControlSocketError.connectFailed }
        let descriptor = TCPDescriptor(fd)
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw LocalControlSocketError.connectFailed
        }
        #if canImport(Darwin)
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw LocalControlSocketError.connectFailed
        }
        #endif
        return descriptor
    }

    static func bound(
        to source: String, excluding destinationPort: UInt16? = nil, deadline: SocketDeadline
    ) throws -> (TCPDescriptor, SocketAddress) {
        let requested = SocketAddress(source, port: 0)
        while true {
            try deadline.check()
            #if canImport(Darwin)
            let descriptor = try configured(socket(AF_INET, SOCK_STREAM, 0))
            #else
            let descriptor = try configured(socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0))
            #endif
            let status = requested.withAddress { bind(descriptor.fd, $0, $1) }
            guard status == 0 else { throw LocalControlSocketError.bindFailed }
            let local = try SocketAddress(descriptor: descriptor.fd)
            guard local.ip == requested.ip, local.port != destinationPort else {
                throw LocalControlSocketError.sourceMismatch
            }
            if ControlRouteEndpoint.isServicePort(local.port) { return (descriptor, local) }
        }
    }

    func establish(to remote: SocketAddress, from local: SocketAddress, deadline: SocketDeadline) throws {
        try deadline.check()
        let status = remote.withAddress { connect(fd, $0, $1) }
        if status != 0 {
            let failure = errno
            if failure == ETIMEDOUT { throw LocalControlSocketError.timeout }
            guard failure == EINPROGRESS || failure == EALREADY || failure == EINTR || failure == EWOULDBLOCK else {
                throw LocalControlSocketError.connectFailed
            }
        }

        let events = try deadline.wait(fd, for: Int16(POLLOUT))
        var failure: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length) == 0,
              length == socklen_t(MemoryLayout<Int32>.size) else { throw LocalControlSocketError.connectFailed }
        if failure == ETIMEDOUT { throw LocalControlSocketError.timeout }
        guard failure == 0, events & Int16(POLLOUT) != 0, events & Int16(POLLERR | POLLHUP) == 0 else {
            throw LocalControlSocketError.connectFailed
        }
        guard try SocketAddress(descriptor: fd) == local else { throw LocalControlSocketError.sourceMismatch }
        try deadline.check()
    }
}

final class LocalControlSocket: @unchecked Sendable {
    let localPort: UInt16
    private let sourceIP: String
    private let lock = NSRecursiveLock()
    private var descriptor: TCPDescriptor?

    private init(descriptor: TCPDescriptor, sourceIP: String, localPort: UInt16) {
        self.descriptor = descriptor
        self.sourceIP = sourceIP
        self.localPort = localPort
    }

    deinit {
        close()
    }

    var boundSourceIP: String {
        get throws {
            try withFileDescriptor { _ in sourceIP }
        }
    }

    func withFileDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let descriptor else { throw LocalControlSocketError.closed }
        return try descriptor.borrow { fd in
            guard (try? SocketAddress(descriptor: fd)) == SocketAddress(sourceIP, port: localPort) else {
                self.descriptor = nil
                throw LocalControlSocketError.sourceMismatch
            }
            return try body(fd)
        }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        descriptor = nil
    }

    static func dial(
        destination: String = "10.7.0.1", port: UInt16, source: String = "10.7.0.2", timeout: TimeInterval = 3.0
    ) throws -> LocalControlSocket {
        let endpoint = try ControlRouteEndpoint(sourceIP: source, destinationIP: destination, port: port)
        return try dial(endpoint, deadline: SocketDeadline(timeout))
    }

    fileprivate static func dial(_ endpoint: ControlRouteEndpoint, deadline: SocketDeadline) throws -> LocalControlSocket {
        let (descriptor, local) = try TCPDescriptor.bound(
            to: endpoint.sourceIP, excluding: endpoint.port, deadline: deadline
        )
        let remote = SocketAddress(endpoint.destinationIP, port: endpoint.port)
        try descriptor.establish(to: remote, from: local, deadline: deadline)
        return LocalControlSocket(descriptor: descriptor, sourceIP: endpoint.sourceIP, localPort: local.port)
    }

    static func knock(
        destination: String = "10.7.0.1", ports: [UInt16], source: String = "10.7.0.2", timeout: TimeInterval = 1.0
    ) throws -> UInt16 {
        try ControlRouteEndpoint.validate(source: source, destination: destination)
        guard timeout.isFinite, timeout > 0 else { throw LocalControlSocketError.timeout }
        var lastFailure = LocalControlSocketError.connectFailed
        for port in ports where ControlRouteEndpoint.isServicePort(port) {
            do {
                let socket = try dial(destination: destination, port: port, source: source, timeout: timeout)
                socket.close()
                return port
            } catch let error as LocalControlSocketError where error == .connectFailed || error == .timeout {
                lastFailure = error
            }
        }
        throw lastFailure
    }
}

enum LoopbackRouteProbe {
    static func verify(
        source: String = "10.7.0.2", destination: String = "10.7.0.1", timeout: TimeInterval = 1.0
    ) throws -> Bool {
        try ControlRouteEndpoint.validate(source: source, destination: destination)
        let deadline = try SocketDeadline(timeout, maximum: 1.0)
        let (listener, service) = try TCPDescriptor.bound(to: source, deadline: deadline)
        guard listen(listener.fd, 1) == 0 else { throw LocalControlSocketError.connectFailed }

        let endpoint = try ControlRouteEndpoint(sourceIP: source, destinationIP: destination, port: service.port)
        let client = try LocalControlSocket.dial(endpoint, deadline: deadline)
        defer { client.close() }
        let accepted = try listener.borrow { try acceptConnection(on: $0, deadline: deadline) }
        return try accepted.borrow { receiver in
            try client.withFileDescriptor { sender in
                guard try SocketAddress(descriptor: receiver) == service,
                      try SocketAddress(descriptor: receiver, peer: true) == SocketAddress(destination, port: client.localPort),
                      try SocketAddress(descriptor: sender, peer: true) == SocketAddress(destination, port: service.port)
                else { return false }

                let token = UInt64.random(in: .min ... .max)
                guard let received = try transfer(token, from: sender, to: receiver, deadline: deadline),
                      received == token else { return false }
                let echo = try transfer(received, from: receiver, to: sender, deadline: deadline)
                try deadline.check()
                return echo == token
            }
        }
    }

    private static func acceptConnection(on listener: Int32, deadline: SocketDeadline) throws -> TCPDescriptor {
        while true {
            let events = try deadline.wait(listener, for: Int16(POLLIN))
            guard events & Int16(POLLIN) != 0 else { throw LocalControlSocketError.connectFailed }
            let fd = accept(listener, nil, nil)
            if fd >= 0 { return try TCPDescriptor.configured(fd) }
            let failure = errno
            guard failure == EINTR || failure == EAGAIN || failure == EWOULDBLOCK else {
                throw LocalControlSocketError.connectFailed
            }
        }
    }

    private static func transfer(
        _ token: UInt64, from sender: Int32, to receiver: Int32, deadline: SocketDeadline
    ) throws -> UInt64? {
        #if canImport(Darwin)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        let sent = try withUnsafeBytes(of: token) { bytes in
            guard let start = bytes.baseAddress else { return false }
            return try complete(on: sender, event: Int16(POLLOUT), deadline: deadline) { offset, length in
                send(sender, start.advanced(by: offset), length, flags)
            }
        }
        guard sent else { return nil }

        var value: UInt64 = 0
        let received = try withUnsafeMutableBytes(of: &value) { bytes in
            guard let start = bytes.baseAddress else { return false }
            return try complete(on: receiver, event: Int16(POLLIN), deadline: deadline) { offset, length in
                recv(receiver, start.advanced(by: offset), length, 0)
            }
        }
        return received ? value : nil
    }

    private static func complete(
        on fd: Int32, event: Int16, deadline: SocketDeadline, operation: (Int, Int) -> Int
    ) throws -> Bool {
        var offset = 0
        let size = MemoryLayout<UInt64>.size
        while offset < size {
            try deadline.check()
            let count = operation(offset, size - offset)
            if count > 0 {
                offset += count
            } else if count == 0 {
                return false
            } else {
                let failure = errno
                if failure == EINTR { continue }
                guard failure == EAGAIN || failure == EWOULDBLOCK else {
                    throw LocalControlSocketError.connectFailed
                }
                let events = try deadline.wait(fd, for: event)
                guard events & event != 0 else { return false }
            }
        }
        try deadline.check()
        return true
    }
}
