import Foundation

actor BridgeReads {
    struct Key: Hashable, Sendable {
        let base: URL
        let path: String
        let queryItems: [URLQueryItem]
        let grantVersion: String?
        let timeoutInterval: TimeInterval
        let retries: Int
    }

    typealias Response = (Data, Int)

    private struct Read {
        let task: Task<Response, Error>
        var waiters: Int
    }

    private var reads: [UUID: Read] = [:]
    private var joinable: [Key: UUID] = [:]

    func response(for key: Key, load: @escaping @Sendable () async throws -> Response) async throws -> Response {
        try Task.checkCancellation()
        let id: UUID
        let task: Task<Response, Error>
        if let running = joinable[key], let read = reads[running] {
            (id, task) = (running, read.task)
            reads[running]?.waiters += 1
        } else {
            id = UUID()
            task = Task { try await load() }
            reads[id] = Read(task: task, waiters: 1)
            joinable[key] = id
        }
        defer { finish(id) }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            Task { await self.leave(id) }
        }
        try Task.checkCancellation()
        return try result.get()
    }

    func startOver() {
        joinable.removeAll()
    }

    private func leave(_ id: UUID) {
        reads[id]?.waiters -= 1
        guard let read = reads[id], read.waiters == 0 else { return }
        read.task.cancel()
        finish(id)
    }

    private func finish(_ id: UUID) {
        reads[id] = nil
        joinable = joinable.filter { $0.value != id }
    }
}
