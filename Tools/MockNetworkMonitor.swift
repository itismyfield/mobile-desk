import Foundation

final class MockNetworkMonitor: NetworkPathObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var path: NetworkPathKind
    private var streams: [UUID: AsyncStream<NetworkPathKind>.Continuation] = [:]

    init(initial: NetworkPathKind) {
        self.path = initial
    }

    var isObserved: Bool { lock.withLock { !streams.isEmpty } }

    func set(_ next: NetworkPathKind) {
        let targets = lock.withLock { () -> [AsyncStream<NetworkPathKind>.Continuation] in
            path = next
            return Array(streams.values)
        }
        for stream in targets { stream.yield(next) }
    }

    func currentPath() async -> NetworkPathKind {
        lock.withLock { path }
    }

    func updates() -> AsyncStream<NetworkPathKind> {
        let id = UUID()
        return AsyncStream { continuation in
            let current = self.lock.withLock { () -> NetworkPathKind in
                self.streams[id] = continuation
                return self.path
            }
            continuation.yield(current)
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock {
                    _ = self?.streams.removeValue(forKey: id)
                }
            }
        }
    }
}
