import Foundation
import Observation

enum ControlEnrollmentIssue: Error, Equatable, Sendable {
    case unsupported, backgroundUnavailable, expired, cancelled, rejected, storageFailed, busy
}

enum ControlEnrollmentState: Equatable, Sendable {
    case idle(enrolled: Bool)
    case preparing
    case awaitingSettings(startedAt: Date)
    case completed
    case failed(ControlEnrollmentIssue)

    var inProgress: Bool {
        switch self {
        case .preparing, .awaitingSettings: true
        default: false
        }
    }
}

@MainActor
protocol ControlEnrollmentStore {
    func load() throws -> ControlTrustRecord
    func save(_ bytes: Data, m2Verified: Bool) throws
    func delete() throws
}

extension ControlTrustStore: ControlEnrollmentStore {}

@MainActor
protocol EnrollmentRunner {
    func run(until deadline: ContinuousClock.Instant,
             ready: @escaping @MainActor @Sendable () -> Void,
             interrupt: @escaping @MainActor @Sendable (ControlEnrollmentIssue) -> Void,
             save: (Data) throws -> Void) async throws
}

@MainActor
@Observable
final class ControlEnrollmentController {
    static var onEnrollmentDeleted: (@MainActor @Sendable () async -> Void)?
    private(set) var state: ControlEnrollmentState = .idle(enrolled: false)
    private let store: any ControlEnrollmentStore
    private let runner: any EnrollmentRunner
    private let onDelete: (@MainActor @Sendable () async -> Void)?
    private var task: Task<Void, Never>?
    @ObservationIgnored private var attempt: UUID?

    var busy: Bool { task != nil }

    init(store: any ControlEnrollmentStore = ControlTrustStore.default,
         runner: any EnrollmentRunner = DeviceEnrollmentRunner(),
         onDelete: (@MainActor @Sendable () async -> Void)? = nil) {
        self.store = store
        self.runner = runner
        self.onDelete = onDelete
    }

    func refreshStatus() {
        guard !busy else { return }
        do {
            _ = try store.load()
            state = .idle(enrolled: true)
        } catch ControlTrustError.missing {
            state = .idle(enrolled: false)
        } catch {
            state = .failed(.storageFailed)
        }
    }

    @discardableResult
    func startEnrollment() -> ControlEnrollmentIssue? {
        guard !busy else { return .busy }
        let id = UUID()
        let deadline = ContinuousClock.now + .seconds(240)
        attempt = id
        state = .preparing
        task = Task { [weak self] in
            guard let self else { return }
            let timeout = Task { [weak self] in
                try await Task.sleep(until: deadline, clock: .continuous)
                self?.interrupt(.expired, id: id)
            }
            defer {
                timeout.cancel()
                task = nil
                attempt = nil
            }
            do {
                try Task.checkCancellation()
                var stored = false
                try await runner.run(until: deadline) { [weak self] in
                    guard let self, attempt == id, state == .preparing else { return }
                    state = .awaitingSettings(startedAt: Date())
                } interrupt: { [weak self] issue in
                    self?.interrupt(issue, id: id)
                } save: { bytes in
                    try Task.checkCancellation()
                    guard attempt == id else { throw ControlEnrollmentIssue.cancelled }
                    guard ContinuousClock.now < deadline else { throw ControlEnrollmentIssue.expired }
                    do {
                        try store.save(bytes, m2Verified: false)
                        stored = try store.load() == ControlTrustRecord(bytes: bytes, m2Verified: false)
                    } catch {
                        throw ControlEnrollmentIssue.storageFailed
                    }
                    guard stored else { throw ControlEnrollmentIssue.storageFailed }
                }
                try Task.checkCancellation()
                state = stored ? .completed : .failed(.storageFailed)
            } catch {
                guard attempt == id else { return }
                let issue = error as? ControlEnrollmentIssue
                state = .failed(issue ?? (error is CancellationError ? .cancelled : .rejected))
            }
        }
        return nil
    }

    private func interrupt(_ issue: ControlEnrollmentIssue, id: UUID) {
        guard attempt == id else { return }
        attempt = nil
        task?.cancel()
        state = .failed(issue)
    }

    func cancelEnrollment() {
        guard let attempt else { return }
        interrupt(.cancelled, id: attempt)
    }

    func waitForCompletion() async {
        await task?.value
    }

    func deleteEnrollment() {
        guard !busy else { return }
        do {
            try store.delete()
            refreshStatus()
            if state == .idle(enrolled: true) {
                state = .failed(.storageFailed)
            } else if let handler = onDelete ?? Self.onEnrollmentDeleted {
                Task { await handler() }
            }
        } catch {
            state = .failed(.storageFailed)
        }
    }
}

private struct DeviceEnrollmentRunner: EnrollmentRunner {
    func run(until deadline: ContinuousClock.Instant,
             ready: @escaping @MainActor @Sendable () -> Void,
             interrupt: @escaping @MainActor @Sendable (ControlEnrollmentIssue) -> Void,
             save: (Data) throws -> Void) async throws {
        #if MOBILE_DESK_CONTROL_ENGINE && os(iOS)
        guard #available(iOS 27.0, *) else { throw ControlEnrollmentIssue.unsupported }
        do {
            try await enroll(until: deadline, ready: ready, interrupt: interrupt, save: save)
        } catch let status as ControlEngineBridge.Status {
            switch status {
            case .unsupported: throw ControlEnrollmentIssue.unsupported
            case .expired: throw ControlEnrollmentIssue.expired
            case .cancelled: throw ControlEnrollmentIssue.cancelled
            default: throw ControlEnrollmentIssue.rejected
            }
        }
        #else
        throw ControlEnrollmentIssue.unsupported
        #endif
    }
}

#if MOBILE_DESK_CONTROL_ENGINE && os(iOS)
import BackgroundTasks
import Darwin
import Network
import UIKit

private struct EnrollmentOffer {
    static let host = "Mobile Desk"
    static let model = "iPad"
    let id = UUID()
    let name: String
    let txt: Data
    let input: Data

    init(deadline: ContinuousClock.Instant) throws {
        guard ControlEngineBridge.linked.supported else { throw ControlEngineBridge.Status.unsupported }
        var operation = md_control_uuid(bytes: id.uuid)
        var instance = md_control_owned_bytes()
        var record = md_control_owned_bytes()
        defer {
            md_control_free_bytes(instance)
            md_control_free_bytes(record)
        }
        let status = md_control_prepare_enrollment(&operation, Self.host, Self.model, try pairingTimeRemaining(deadline),
                                                   &instance, &record)
        guard status == MD_CONTROL_OK else { throw ControlEngineBridge.Status(rawValue: status) ?? .internalError }
        guard (1...63).contains(instance.length), let bytes = instance.data,
              let name = String(bytes: UnsafeBufferPointer(start: bytes, count: instance.length), encoding: .utf8),
              !name.utf8.contains(0), (1...65535).contains(record.length), let data = record.data
        else { throw ControlEngineBridge.Status.protocolError }
        self.name = name
        txt = Data(bytes: data, count: record.length)
        input = try JSONSerialization.data(withJSONObject: ["name": Self.host, "model": Self.model])
    }
}

@available(iOS 27.0, *)
private final class EnrollmentBackgroundTask: @unchecked Sendable {
    private let lock = NSLock()
    private var bgTask: BGContinuedProcessingTask?
    private var finished = false
    private var expired = false
    private var terminalError: Error?
    private var continuation: CheckedContinuation<Void, Error>?

    private init() {}

    var isExpired: Bool {
        lock.withLock { expired }
    }

    static func begin(
        identifier: String,
        title: String,
        subtitle: String,
        until deadline: ContinuousClock.Instant,
        onExpire: @escaping @Sendable () -> Void
    ) async throws -> EnrollmentBackgroundTask {
        _ = try pairingTimeRemaining(deadline)
        let holder = EnrollmentBackgroundTask()
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { [weak holder] task in
            guard let holder else {
                task.setTaskCompleted(success: false)
                return
            }
            guard let continued = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                holder.terminate(error: ControlEnrollmentIssue.backgroundUnavailable)
                return
            }
            continued.progress.totalUnitCount = 240
            continued.expirationHandler = {
                holder.markExpired()
                onExpire()
            }
            holder.attach(continued)
        }
        guard registered else { throw ControlEnrollmentIssue.backgroundUnavailable }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
        request.strategy = .fail
        let startDeadline = min(deadline, .now + .seconds(5))
        let watchdog = Task {
            let left = ContinuousClock.now.duration(to: startDeadline)
            if left > .zero {
                try? await Task.sleep(for: left)
            }
            guard !Task.isCancelled else { return }
            if holder.terminateIfNotStarted(error: ControlEnrollmentIssue.backgroundUnavailable) {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            }
        }
        defer { watchdog.cancel() }
        Task.detached {
            do {
                try await BGTaskScheduler.shared.submitTaskRequest(request)
                if holder.isTerminatedBeforeStart {
                    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
                }
            } catch {
                holder.terminate(error: ControlEnrollmentIssue.backgroundUnavailable)
            }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                holder.waitStart(cont)
            }
        } onCancel: {
            if holder.terminateIfNotStarted(error: CancellationError()) {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            }
        }
        return holder
    }

    private var isTerminatedBeforeStart: Bool {
        lock.withLock { finished && bgTask == nil }
    }

    private func markExpired() {
        let cont: CheckedContinuation<Void, Error>? = lock.withLock {
            expired = true
            guard bgTask == nil, !finished else { return nil }
            finished = true
            terminalError = ControlEnrollmentIssue.expired
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume(throwing: ControlEnrollmentIssue.expired)
    }

    private func attach(_ task: BGContinuedProcessingTask) {
        let cont: CheckedContinuation<Void, Error>? = lock.withLock {
            if finished {
                task.setTaskCompleted(success: false)
                return nil
            }
            bgTask = task
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume()
    }

    private func waitStart(_ cont: CheckedContinuation<Void, Error>) {
        let immediate: Result<Void, Error>? = lock.withLock {
            if let error = terminalError { return .failure(error) }
            if finished { return .failure(ControlEnrollmentIssue.backgroundUnavailable) }
            if bgTask != nil { return .success(()) }
            continuation = cont
            return nil
        }
        if let immediate { cont.resume(with: immediate) }
    }

    private func terminate(error: Error) {
        let state: (CheckedContinuation<Void, Error>?, BGContinuedProcessingTask?) = lock.withLock {
            guard !finished else { return (nil, nil) }
            finished = true
            terminalError = error
            let c = continuation
            continuation = nil
            let current = bgTask
            bgTask = nil
            return (c, current)
        }
        state.0?.resume(throwing: error)
        state.1?.setTaskCompleted(success: false)
    }

    private func terminateIfNotStarted(error: Error) -> Bool {
        let state: (CheckedContinuation<Void, Error>?, Bool) = lock.withLock {
            guard !finished, bgTask == nil else { return (nil, false) }
            finished = true
            terminalError = error
            let c = continuation
            continuation = nil
            return (c, true)
        }
        state.0?.resume(throwing: error)
        return state.1
    }

    func update(completed: Int64, title: String, subtitle: String) {
        let task = lock.withLock { finished ? nil : bgTask }
        task?.progress.completedUnitCount = completed
        task?.updateTitle(title, subtitle: subtitle)
    }

    func finish(success: Bool) {
        let task: BGContinuedProcessingTask? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            let current = bgTask
            bgTask = nil
            return current
        }
        task?.setTaskCompleted(success: success && !isExpired)
    }
}

private struct EnrollmentIP: Equatable {
    let bytes: Data
    let scope: UInt32

    init?(_ raw: Data, interface: UInt32) {
        let mapped = raw.count == 16 && raw.prefix(10).allSatisfy { $0 == 0 } && raw[10] == 255 && raw[11] == 255
        bytes = mapped ? Data(raw.suffix(4)) : raw
        guard !bytes.allSatisfy({ $0 == 0 }) else { return nil }
        if bytes.count == 16 && bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 {
            guard interface != 0 else { return nil }
            scope = interface
        } else {
            scope = 0
        }
    }

    init?(_ endpoint: NWEndpoint?) {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let ip): self.init(ip.rawValue, interface: 0)
        case .ipv6(let ip): self.init(ip.rawValue, interface: UInt32(ip.interface?.index ?? 0))
        default: return nil
        }
    }

    init?(_ address: UnsafePointer<sockaddr>, interface: UnsafePointer<CChar>) {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            guard address.pointee.sa_len == MemoryLayout<sockaddr_in>.size else { return nil }
            let value = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            self.init(withUnsafeBytes(of: value) { Data($0) }, interface: 0)
        case AF_INET6:
            guard address.pointee.sa_len == MemoryLayout<sockaddr_in6>.size else { return nil }
            let value = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            let index = if_nametoindex(interface)
            guard value.sin6_scope_id == 0 || value.sin6_scope_id == index else { return nil }
            self.init(withUnsafeBytes(of: value.sin6_addr) { Data($0) }, interface: index)
        default: return nil
        }
    }

    static func bothLocal(_ path: NWPath?) -> Bool {
        guard let local = Self(path?.localEndpoint), let peer = Self(path?.remoteEndpoint) else { return false }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return false }
        defer { freeifaddrs(list) }
        var foundLocal = false
        var foundPeer = false
        var node: UnsafeMutablePointer<ifaddrs>? = list
        while let item = node?.pointee {
            node = item.ifa_next
            guard item.ifa_flags & UInt32(IFF_UP) != 0, let address = item.ifa_addr, let name = item.ifa_name,
                  let ip = Self(address, interface: name) else { continue }
            if ip == local { foundLocal = true }
            if ip == peer { foundPeer = true }
            if foundLocal && foundPeer { return true }
        }
        return false
    }
}

@MainActor
private final class EnrollmentRegistration {
    private var pending: [ObjectIdentifier: NWConnection] = [:]
    private var accepted: NWConnection?
    private var advertised = false
    private var failed = false
    private var stopped = false

    private func consider(_ connection: NWConnection) {
        guard !stopped, advertised, accepted == nil else { return connection.cancel() }
        let key = ObjectIdentifier(connection)
        pending[key] = connection
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, let candidate = self.pending[key] else { return }
                switch state {
                case .ready:
                    self.pending[key] = nil
                    candidate.stateUpdateHandler = nil
                    let app = UIApplication.shared
                    guard self.accepted == nil, self.advertised, app.applicationState != .active,
                          app.isProtectedDataAvailable, EnrollmentIP.bothLocal(candidate.currentPath) else {
                        return candidate.cancel()
                    }
                    self.accepted = candidate
                case .failed, .cancelled, .waiting:
                    self.pending[key] = nil
                    candidate.cancel()
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    func receive(_ offer: EnrollmentOffer, until deadline: ContinuousClock.Instant,
                 ready: () -> Void, tick: (Int) -> Void) async throws -> NWConnection {
        let listener = try NWListener(using: .tcp)
        var service = NWListener.Service(name: offer.name, type: "_remotepairing-pairable-host._tcp.",
                                         domain: "local.", txtRecord: offer.txt)
        service.noAutoRename = true
        listener.service = service
        listener.serviceRegistrationUpdateHandler = { [weak self] change in
            MainActor.assumeIsolated {
                switch change {
                case .add: self?.advertised = true
                default: break
                }
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed:
                MainActor.assumeIsolated { self?.failed = true }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self else { return connection.cancel() }
                self.consider(connection)
            }
        }
        listener.start(queue: .main)
        defer {
            stopped = true
            listener.cancel()
            for connection in pending.values { connection.cancel() }
            accepted?.cancel()
        }
        var previous: Int?
        while true {
            let remaining = try pairingTimeRemaining(deadline)
            guard !failed else { throw ControlEnrollmentIssue.rejected }
            if advertised {
                if previous == nil { ready() }
                let seconds = Int((remaining + 999_999_999) / 1_000_000_000)
                if previous != seconds {
                    previous = seconds
                    tick(seconds)
                }
                if let accepted {
                    self.accepted = nil
                    return accepted
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

@available(iOS 27.0, *)
private extension DeviceEnrollmentRunner {
    func enroll(until deadline: ContinuousClock.Instant,
                ready: @escaping @MainActor @Sendable () -> Void,
                interrupt: @escaping @MainActor @Sendable (ControlEnrollmentIssue) -> Void,
                save: (Data) throws -> Void) async throws {
        let app = UIApplication.shared
        guard ControlEngineBridge.linked.supported else { throw ControlEnrollmentIssue.unsupported }
        guard app.isProtectedDataAvailable else {
            throw ControlEnrollmentIssue.storageFailed
        }
        let center = NotificationCenter.default
        let observer = center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
                                          object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { interrupt(.cancelled) }
        }
        defer { center.removeObserver(observer) }
        let wifi = NWPathMonitor(requiredInterfaceType: .wifi)
        let (paths, sink) = AsyncStream<Bool>.makeStream()
        wifi.pathUpdateHandler = { path in
            sink.yield(path.status == .satisfied)
        }
        wifi.start(queue: .main)
        var iterator = paths.makeAsyncIterator()
        let wifiReady = await iterator.next() == true
        sink.finish()
        wifi.cancel()
        guard wifiReady else { throw ControlEnrollmentIssue.rejected }
        guard app.applicationState == .active, let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else {
            throw ControlEnrollmentIssue.backgroundUnavailable
        }
        let offer = try EnrollmentOffer(deadline: deadline)
        let continued = try? await EnrollmentBackgroundTask.begin(
            identifier: "\(bundleID).control.enroll.\(offer.id.uuidString)",
            title: EnrollmentOffer.host,
            subtitle: String(localized: "enrollmentPreparing"),
            until: deadline
        ) {
            Task { @MainActor in interrupt(.expired) }
        }
        let fallbackTaskID: UIBackgroundTaskIdentifier
        if continued == nil {
            fallbackTaskID = app.beginBackgroundTask(withName: "MobileDeskEnrollment") {
                MainActor.assumeIsolated { interrupt(.expired) }
            }
        } else {
            fallbackTaskID = .invalid
        }
        var succeeded = false
        defer {
            continued?.finish(success: succeeded)
            if fallbackTaskID != .invalid { app.endBackgroundTask(fallbackTaskID) }
        }
        let connection = try await EnrollmentRegistration().receive(offer, until: deadline, ready: ready) { left in
            continued?.update(completed: Int64(min(235, max(1, 240 - left))), title: EnrollmentOffer.host,
                              subtitle: String(format: String(localized: "enrollmentSeconds"), left))
        }
        defer { connection.cancel() }
        guard continued?.isExpired != true else { throw ControlEnrollmentIssue.expired }
        let exchangeTicker = Task {
            while !Task.isCancelled {
                let left = Int((max(0, ContinuousClock.now.duration(to: deadline).components.seconds)))
                let completed = Int64(min(238, max(1, 240 - left)))
                continued?.update(completed: completed, title: EnrollmentOffer.host,
                                  subtitle: String(localized: "enrollmentVerifying"))
                try? await Task.sleep(for: .seconds(1))
            }
        }
        defer { exchangeTicker.cancel() }
        let bytes = try await ControlPairingOperation().enroll(connection, deadline: deadline,
                                                              offer: (offer.id, offer.input))
        exchangeTicker.cancel()
        _ = try pairingTimeRemaining(deadline)
        guard continued?.isExpired != true else { throw ControlEnrollmentIssue.expired }
        guard app.isProtectedDataAvailable else { throw ControlEnrollmentIssue.cancelled }
        continued?.update(completed: 239, title: EnrollmentOffer.host, subtitle: String(localized: "enrollmentSaving"))
        try save(bytes)
        succeeded = true
        continued?.update(completed: 240, title: EnrollmentOffer.host, subtitle: String(localized: "enrollmentEnrolled"))
    }
}
#endif
