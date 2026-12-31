import Foundation

@MainActor
private final class TestStore: ControlEnrollmentStore {
    var record: ControlTrustRecord?
    var deleteFails = false
    var ignoreWrite = false
    var readFails = false
    var writeFails = false
    var writes = 0

    func load() throws -> ControlTrustRecord {
        if readFails { throw ControlTrustError.corrupt }
        guard let record else { throw ControlTrustError.missing }
        return record
    }

    func save(_ bytes: Data, m2Verified: Bool) throws {
        if writeFails { throw ControlTrustError.locked }
        writes += 1
        if !ignoreWrite { record = ControlTrustRecord(bytes: bytes, m2Verified: m2Verified) }
    }

    func delete() throws {
        if deleteFails { throw ControlTrustError.unavailable }
        record = nil
    }
}

@MainActor
private final class TestRunner: EnrollmentRunner {
    private(set) var starts = 0
    private(set) var cleanups = 0
    private(set) var interrupt: (@MainActor @Sendable (ControlEnrollmentIssue) -> Void)?
    private var response: AsyncStream<Result<Data, ControlEnrollmentIssue>>.Continuation?
    var failure: ControlEnrollmentIssue?

    func run(until deadline: ContinuousClock.Instant,
             ready: @escaping @MainActor @Sendable () -> Void,
             interrupt: @escaping @MainActor @Sendable (ControlEnrollmentIssue) -> Void,
             save: (Data) throws -> Void) async throws {
        starts += 1
        defer {
            response?.finish()
            response = nil
            self.interrupt = nil
            cleanups += 1
        }
        let remaining = ContinuousClock.now.duration(to: deadline)
        precondition(remaining > .seconds(230) && remaining <= .seconds(240))
        if let failure { throw failure }
        let (stream, sink) = AsyncStream<Result<Data, ControlEnrollmentIssue>>.makeStream()
        response = sink
        self.interrupt = interrupt
        ready()
        for await result in stream {
            try save(result.get())
            return
        }
        try save(Data([99]))
    }

    func waitUntilReady() async {
        let deadline = ContinuousClock.now + .seconds(5)
        while response == nil {
            precondition(ContinuousClock.now < deadline, "Runner did not start")
            await Task.yield()
        }
    }

    func finish(_ result: Result<Data, ControlEnrollmentIssue>) {
        precondition(response != nil)
        response?.yield(result)
    }
}

@main
enum ControlEnrollmentCheck {
    @MainActor
    static func main() async {
        let store = TestStore()
        let runner = TestRunner()
        let controller = ControlEnrollmentController(store: store, runner: runner)
        let bytes = Data([1, 2, 3])
        controller.refreshStatus()
        precondition(controller.state == .idle(enrolled: false))
        precondition(controller.startEnrollment() == nil)
        precondition(controller.state == .preparing && controller.busy)
        precondition(controller.startEnrollment() == .busy)
        await runner.waitUntilReady()
        let waiting = controller.state
        guard case .awaitingSettings = waiting else { preconditionFailure() }
        precondition(controller.startEnrollment() == .busy)
        controller.refreshStatus()
        precondition(controller.state == waiting && runner.starts == 1)
        runner.finish(.success(bytes))
        await controller.waitForCompletion()
        precondition(controller.state == .completed && runner.cleanups == 1)
        precondition(store.record == ControlTrustRecord(bytes: bytes, m2Verified: false))
        controller.refreshStatus()
        precondition(controller.state == .idle(enrolled: true))
        controller.deleteEnrollment()
        precondition(controller.state == .idle(enrolled: false) && store.record == nil)

        controller.startEnrollment()
        controller.cancelEnrollment()
        await controller.waitForCompletion()
        precondition(controller.state == .failed(.cancelled) && runner.starts == 1)
        controller.startEnrollment()
        await runner.waitUntilReady()
        let stale = runner.interrupt
        controller.cancelEnrollment()
        precondition(controller.state == .failed(.cancelled))
        await controller.waitForCompletion()
        precondition(!controller.busy && runner.cleanups == 2 && store.writes == 1 && store.record == nil)

        controller.startEnrollment()
        await runner.waitUntilReady()
        stale?(.expired)
        guard case .awaitingSettings = controller.state else { preconditionFailure() }
        runner.interrupt?(.expired)
        await controller.waitForCompletion()
        precondition(controller.state == .failed(.expired) && runner.cleanups == 3)
        precondition(store.record == nil && store.writes == 1)

        for issue in [ControlEnrollmentIssue.backgroundUnavailable, .unsupported, .busy] {
            runner.failure = issue
            controller.startEnrollment()
            await controller.waitForCompletion()
            precondition(controller.state == .failed(issue))
        }
        runner.failure = nil
        controller.startEnrollment()
        await runner.waitUntilReady()
        runner.finish(.failure(.rejected))
        await controller.waitForCompletion()
        precondition(controller.state == .failed(.rejected) && store.record == nil)

        store.writeFails = true
        controller.startEnrollment()
        await runner.waitUntilReady()
        runner.finish(.success(bytes))
        await controller.waitForCompletion()
        precondition(controller.state == .failed(.storageFailed) && store.record == nil)
        store.writeFails = false
        let old = ControlTrustRecord(bytes: Data([4]), m2Verified: true)
        store.record = old
        store.ignoreWrite = true
        controller.startEnrollment()
        await runner.waitUntilReady()
        runner.finish(.success(bytes))
        await controller.waitForCompletion()
        precondition(controller.state == .failed(.storageFailed) && store.record == old)
        store.ignoreWrite = false

        var deleteCallbackCount = 0
        let reinstalled = ControlEnrollmentController(store: store, runner: runner) {
            deleteCallbackCount += 1
        }
        reinstalled.refreshStatus()
        precondition(reinstalled.state == .idle(enrolled: true))
        store.deleteFails = true
        reinstalled.deleteEnrollment()
        await Task.yield()
        precondition(reinstalled.state == .failed(.storageFailed) && store.record == old && deleteCallbackCount == 0)
        store.deleteFails = false
        reinstalled.deleteEnrollment()
        await Task.yield()
        precondition(reinstalled.state == .idle(enrolled: false) && store.record == nil && deleteCallbackCount == 1)
        reinstalled.startEnrollment()
        await runner.waitUntilReady()
        runner.finish(.success(bytes))
        await reinstalled.waitForCompletion()
        precondition(reinstalled.state == .completed && store.record?.bytes == bytes)
        precondition(runner.starts == runner.cleanups)
        store.readFails = true
        reinstalled.refreshStatus()
        precondition(reinstalled.state == .failed(.storageFailed))
        store.readFails = false

        #if os(Linux)
        let unsupported = ControlEnrollmentController(store: store)
        unsupported.refreshStatus()
        precondition(unsupported.state == .idle(enrolled: true))
        unsupported.startEnrollment()
        await unsupported.waitForCompletion()
        precondition(unsupported.state == .failed(.unsupported))
        unsupported.deleteEnrollment()
        precondition(unsupported.state == .idle(enrolled: false))
        #endif
        print("ControlEnrollmentCheck passed")
    }
}
