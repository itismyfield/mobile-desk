import Foundation
import Observation
#if canImport(Network)
import Network
#endif

enum NetworkPathKind: String, Sendable, Equatable {
    case wifi
    case cellularOnly
    case offline
    case other

    var isWiFiConnected: Bool { self == .wifi }
    var hasInternet: Bool { self != .offline }
    var canOpenLocalControlLink: Bool { self != .cellularOnly }
    var needsAirplaneModeForControlLink: Bool { self == .cellularOnly }

    static func classify(isSatisfied: Bool, usesWiFi: Bool, usesCellular: Bool) -> NetworkPathKind {
        guard isSatisfied else { return .offline }
        if usesWiFi { return .wifi }
        if usesCellular { return .cellularOnly }
        return .other
    }
}

protocol NetworkPathObserving: Sendable {
    func currentPath() async -> NetworkPathKind
    func updates() -> AsyncStream<NetworkPathKind>
}

#if canImport(Network)
final class SystemNetworkPathMonitor: NetworkPathObserving, @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "mobileDesk.networkPath")
    private let lock = NSLock()
    private var started = false
    private var latest: NetworkPathKind?
    private var initialWaiters: [CheckedContinuation<NetworkPathKind, Never>] = []
    private var streams: [UUID: AsyncStream<NetworkPathKind>.Continuation] = [:]

    init() {}

    deinit {
        monitor.cancel()
        let pending = lock.withLock { () -> ([CheckedContinuation<NetworkPathKind, Never>], [AsyncStream<NetworkPathKind>.Continuation]) in
            let w = initialWaiters
            let s = Array(streams.values)
            initialWaiters.removeAll()
            streams.removeAll()
            return (w, s)
        }
        for waiter in pending.0 { waiter.resume(returning: .other) }
        for stream in pending.1 { stream.finish() }
    }

    static func classify(_ path: NWPath) -> NetworkPathKind {
        NetworkPathKind.classify(
            isSatisfied: path.status == .satisfied,
            usesWiFi: path.usesInterfaceType(.wifi),
            usesCellular: path.usesInterfaceType(.cellular)
        )
    }

    private func ensureStarted() {
        let shouldStart = lock.withLock { () -> Bool in
            guard !started else { return false }
            started = true
            return true
        }
        guard shouldStart else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let kind = Self.classify(path)
            let targets = self.lock.withLock { () -> ([CheckedContinuation<NetworkPathKind, Never>], [AsyncStream<NetworkPathKind>.Continuation]) in
                self.latest = kind
                let waiters = self.initialWaiters
                self.initialWaiters.removeAll()
                return (waiters, Array(self.streams.values))
            }
            for waiter in targets.0 { waiter.resume(returning: kind) }
            for stream in targets.1 { stream.yield(kind) }
        }
        monitor.start(queue: queue)
    }

    func currentPath() async -> NetworkPathKind {
        ensureStarted()
        if let existing = lock.withLock({ latest }) {
            return existing
        }
        return await withCheckedContinuation { continuation in
            let existing = lock.withLock { () -> NetworkPathKind? in
                if let latest { return latest }
                initialWaiters.append(continuation)
                return nil
            }
            if let existing {
                continuation.resume(returning: existing)
                return
            }
            queue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
                guard let self else { return }
                let fallback = self.lock.withLock { () -> (NetworkPathKind, [CheckedContinuation<NetworkPathKind, Never>]) in
                    let kind = self.latest ?? Self.classify(self.monitor.currentPath)
                    let waiters = self.initialWaiters
                    self.initialWaiters.removeAll()
                    return (kind, waiters)
                }
                for waiter in fallback.1 { waiter.resume(returning: fallback.0) }
            }
        }
    }

    func updates() -> AsyncStream<NetworkPathKind> {
        ensureStarted()
        let id = UUID()
        return AsyncStream { continuation in
            let initial = self.lock.withLock { () -> NetworkPathKind? in
                self.streams[id] = continuation
                return self.latest
            }
            if let initial {
                continuation.yield(initial)
            }
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock {
                    _ = self?.streams.removeValue(forKey: id)
                }
            }
        }
    }

    static func snapshot(timeout: Duration = .seconds(2)) async -> NetworkPathKind {
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "mobileDesk.networkSnapshot")
        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            private var continuation: CheckedContinuation<NetworkPathKind, Never>?

            func install(_ continuation: CheckedContinuation<NetworkPathKind, Never>) {
                lock.withLock { self.continuation = continuation }
            }

            func resolve(_ kind: NetworkPathKind) -> Bool {
                let target = lock.withLock { () -> CheckedContinuation<NetworkPathKind, Never>? in
                    guard !done else { return nil }
                    done = true
                    let current = continuation
                    continuation = nil
                    return current
                }
                target?.resume(returning: kind)
                return target != nil
            }
        }
        let gate = Gate()
        return await withCheckedContinuation { continuation in
            gate.install(continuation)
            monitor.pathUpdateHandler = { path in
                let kind = Self.classify(path)
                if gate.resolve(kind) {
                    monitor.cancel()
                }
            }
            monitor.start(queue: queue)
            let ns = timeout.components.seconds * 1_000_000_000 + timeout.components.attoseconds / 1_000_000_000
            let clamped = max(100_000_000, min(ns, 10_000_000_000))
            queue.asyncAfter(deadline: .now() + .nanoseconds(Int(clamped))) {
                let kind = Self.classify(monitor.currentPath)
                if gate.resolve(kind) {
                    monitor.cancel()
                }
            }
        }
    }
}
#endif

enum CellularControlError: Error, Sendable, Equatable {
    case notEnrolled
    case tunnelUnavailable
    case timedOut
    case imageMissing
    case imageMountFailed
    case cancelled
    case inUse
    case failed
}

enum CellularControlStartPhase: Sendable, Equatable {
    case idle
    case awaitingAirplaneMode
    case openingControlLink
    case controlLinkReadyWaitingInternet
    case controlLinkReady
    case failed(CellularControlError)

    var isActive: Bool {
        switch self {
        case .awaitingAirplaneMode, .openingControlLink, .controlLinkReadyWaitingInternet: true
        case .idle, .controlLinkReady, .failed: false
        }
    }

    var hasReadyControlLink: Bool {
        switch self {
        case .controlLinkReadyWaitingInternet, .controlLinkReady: true
        default: false
        }
    }
}

enum CellularControlNotification: Sendable, Equatable {
    case askAirplaneMode
    case controlLinkReadyTurnOffAirplaneMode
    case controlLinkReadyCanContinue
    case internetReturnedContinueCall
    case failed(CellularControlError)

    var message: String {
        switch self {
        case .askAirplaneMode:
            AppStrings.text("cellularAskAirplaneMode", defaultValue: "비행기 모드를 잠깐 켜세요")
        case .controlLinkReadyTurnOffAirplaneMode:
            AppStrings.text("cellularTurnOffAirplaneMode", defaultValue: "연결됐습니다. 비행기 모드를 꺼도 됩니다")
        case .controlLinkReadyCanContinue:
            AppStrings.text("cellularLinkReady", defaultValue: "기기 제어 연결이 준비됐습니다.")
        case .internetReturnedContinueCall:
            AppStrings.text("cellularInternetReturnedContinueCall", defaultValue: "인터넷이 돌아와 화면 공유 통화를 이어서 시작합니다.")
        case .failed(.notEnrolled):
            AppStrings.text("cellularErrorNotEnrolled", defaultValue: "기기 등록이 필요합니다. 비행기 모드를 끄고 설정에서 기기를 등록하세요.")
        case .failed(.tunnelUnavailable):
            AppStrings.text("cellularErrorTunnelUnavailable", defaultValue: "Mobile Desk VPN이 준비되지 않았습니다. 비행기 모드를 끄고 설정에서 VPN을 확인하세요.")
        case .failed(.timedOut):
            AppStrings.text("cellularErrorTimedOut", defaultValue: "연결 시간이 지났습니다. 비행기 모드를 끄고 다시 시도하세요.")
        case .failed(.inUse):
            AppStrings.text("cellularErrorInUse", defaultValue: "에이전트가 화면을 조작하고 있어 연결하지 못했습니다. 조작이 끝나면 다시 시도하세요.")
        case .failed(.imageMissing):
            AppStrings.text("cellularErrorImageMissing", defaultValue: "화면 조작에 필요한 개발자 지원 이미지가 이 기기에 없습니다. 비행기 모드를 끄고 기기를 Mac에 연결한 뒤 Xcode를 열어 준비가 끝나면 다시 시도하세요.")
        case .failed(.imageMountFailed):
            AppStrings.text("cellularErrorImageMountFailed", defaultValue: "화면 조작에 필요한 개발자 지원 이미지를 준비하지 못했습니다. 비행기 모드를 끄고 인터넷 연결을 확인한 뒤 다시 시도하세요. 계속 안 되면 기기를 Mac에 연결하고 Xcode를 여세요.")
        case .failed(.cancelled), .failed(.failed):
            AppStrings.text("cellularErrorFailed", defaultValue: "기기 제어를 연결하지 못했습니다. 비행기 모드를 끄고 기기 등록과 VPN을 확인하세요.")
        }
    }
}

@MainActor
@Observable
final class CellularControlStartMachine {
    private(set) var phase: CellularControlStartPhase = .idle
    private(set) var currentPath: NetworkPathKind = .other

    @ObservationIgnored private let openControlLink: @MainActor () async throws -> Void
    @ObservationIgnored private let closePrewarmedLink: @MainActor () async -> Void
    @ObservationIgnored private let onNotify: @MainActor (CellularControlNotification) -> Void
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var linkReadyWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    @ObservationIgnored private var internetWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    init(
        openControlLink: @escaping @MainActor () async throws -> Void,
        closePrewarmedLink: @escaping @MainActor () async -> Void = {},
        onNotify: @escaping @MainActor (CellularControlNotification) -> Void = { _ in }
    ) {
        self.openControlLink = openControlLink
        self.closePrewarmedLink = closePrewarmedLink
        self.onNotify = onNotify
    }

    func updatePath(_ next: NetworkPathKind) {
        currentPath = next
        if next.hasInternet {
            resumeInternetWaiters(true)
        }
        switch phase {
        case .awaitingAirplaneMode:
            if next.canOpenLocalControlLink {
                startOpeningControlLink()
            }
        case .controlLinkReadyWaitingInternet:
            if next.hasInternet {
                phase = .controlLinkReady
                resumeLinkReadyWaiters(true)
                onNotify(.internetReturnedContinueCall)
            }
        default:
            break
        }
    }

    func beginPreparation(currentPath path: NetworkPathKind) {
        currentPath = path
        if path.hasInternet {
            resumeInternetWaiters(true)
        }
        switch phase {
        case .controlLinkReady:
            resumeLinkReadyWaiters(true)
            return
        case .controlLinkReadyWaitingInternet:
            if path.hasInternet {
                phase = .controlLinkReady
                onNotify(.internetReturnedContinueCall)
            }
            resumeLinkReadyWaiters(true)
            return
        case .openingControlLink:
            return
        case .awaitingAirplaneMode:
            if path.canOpenLocalControlLink {
                startOpeningControlLink()
            }
            return
        case .idle, .failed:
            break
        }

        if path.needsAirplaneModeForControlLink {
            phase = .awaitingAirplaneMode
            onNotify(.askAirplaneMode)
        } else {
            startOpeningControlLink()
        }
    }

    func dismissFailure() {
        if case .failed = phase {
            phase = .idle
        }
    }

    func consumeReadyLink() {
        guard phase.hasReadyControlLink else { return }
        phase = .idle
    }

    func cancel() async {
        generation += 1
        openTask?.cancel()
        openTask = nil
        let shouldClose = phase.hasReadyControlLink || phase == .openingControlLink
        phase = .idle
        resumeLinkReadyWaiters(false)
        resumeInternetWaiters(false)
        if shouldClose {
            await closePrewarmedLink()
        }
    }

    func waitForControlLinkReady(timeout: Duration? = nil) async -> Bool {
        if phase.hasReadyControlLink { return true }
        if case .failed = phase { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if phase.hasReadyControlLink {
                    continuation.resume(returning: true)
                    return
                }
                if case .failed = phase {
                    continuation.resume(returning: false)
                    return
                }
                linkReadyWaiters[id] = continuation
                if let timeout {
                    Task { @MainActor [weak self] in
                        do { try await Task.sleep(for: timeout) } catch { return }
                        guard let self, let waiter = self.linkReadyWaiters.removeValue(forKey: id) else { return }
                        waiter.resume(returning: self.phase.hasReadyControlLink)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let waiter = self.linkReadyWaiters.removeValue(forKey: id) else { return }
                waiter.resume(returning: false)
            }
        }
    }

    func waitForInternet(timeout: Duration? = nil) async -> Bool {
        if currentPath.hasInternet { return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if currentPath.hasInternet {
                    continuation.resume(returning: true)
                    return
                }
                internetWaiters[id] = continuation
                if let timeout {
                    Task { @MainActor [weak self] in
                        do { try await Task.sleep(for: timeout) } catch { return }
                        guard let self, let waiter = self.internetWaiters.removeValue(forKey: id) else { return }
                        waiter.resume(returning: self.currentPath.hasInternet)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let waiter = self.internetWaiters.removeValue(forKey: id) else { return }
                waiter.resume(returning: false)
            }
        }
    }

    private func startOpeningControlLink() {
        openTask?.cancel()
        generation += 1
        let expected = generation
        phase = .openingControlLink
        openTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.generation == expected {
                    self.openTask = nil
                }
            }
            do {
                try await self.openControlLink()
                guard self.generation == expected, !Task.isCancelled else {
                    await self.closePrewarmedLink()
                    return
                }
                if self.currentPath.hasInternet {
                    self.phase = .controlLinkReady
                    self.resumeLinkReadyWaiters(true)
                    self.onNotify(.controlLinkReadyCanContinue)
                } else {
                    self.phase = .controlLinkReadyWaitingInternet
                    self.resumeLinkReadyWaiters(true)
                    self.onNotify(.controlLinkReadyTurnOffAirplaneMode)
                }
            } catch is CancellationError {
                guard self.generation == expected else { return }
                self.phase = .idle
                self.resumeLinkReadyWaiters(false)
            } catch let error as CellularControlError {
                guard self.generation == expected else { return }
                self.phase = .failed(error)
                self.resumeLinkReadyWaiters(false)
                self.onNotify(.failed(error))
            } catch {
                guard self.generation == expected else { return }
                self.phase = .failed(.failed)
                self.resumeLinkReadyWaiters(false)
                self.onNotify(.failed(.failed))
            }
        }
    }

    private func resumeLinkReadyWaiters(_ ready: Bool) {
        let pending = Array(linkReadyWaiters.values)
        linkReadyWaiters.removeAll()
        for waiter in pending { waiter.resume(returning: ready) }
    }

    private func resumeInternetWaiters(_ online: Bool) {
        let pending = Array(internetWaiters.values)
        internetWaiters.removeAll()
        for waiter in pending { waiter.resume(returning: online) }
    }
}
