#if os(iOS) && canImport(XCTest)
import Darwin
import Foundation
import Network
import UIKit
import XCTest

private struct RunnerTrialConfig: Sendable {
    let macHost: String
    let macPort: UInt16
    let sharedKeyHex: String
    let targetBundleID: String
    let maxSeconds: TimeInterval?

    static func load(bundle: Bundle) -> RunnerTrialConfig {
        let info = bundle.infoDictionary ?? [:]
        let env = ProcessInfo.processInfo.environment
        func pick(_ envKey: String, _ infoKey: String, fallback: String = "") -> String {
            if let val = env[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                return val
            }
            if let val = (info[infoKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                return val
            }
            return fallback
        }
        let host = pick("RUNNER_MAC_HOST", "RunnerMacHost")
        let portStr = pick("RUNNER_MAC_PORT", "RunnerMacPort", fallback: "49210")
        let port = UInt16(portStr) ?? 49210
        let keyHex = pick("RUNNER_SHARED_KEY_HEX", "RunnerSharedKeyHex")
        let target = pick("RUNNER_TARGET_BUNDLE_ID", "RunnerTargetBundleID", fallback: "com.apple.calculator")
        let maxSecs = Double(pick("RUNNER_MAX_SECONDS", "RunnerMaxSeconds"))
        return RunnerTrialConfig(
            macHost: host,
            macPort: port,
            sharedKeyHex: keyHex,
            targetBundleID: target,
            maxSeconds: maxSecs.flatMap { $0 > 0 ? $0 : nil }
        )
    }
}

private enum RunnerSystemInfo {
    static func bootTimestamp() -> Int64 {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        if sysctl(&mib, 2, &tv, &size, nil, 0) == 0 {
            return Int64(tv.tv_sec)
        }
        return 0
    }

    static func memoryFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return info.phys_footprint
    }

    static func classifyPath(_ path: NWPath) -> String {
        guard path.status == .satisfied else { return "offline" }
        if path.usesInterfaceType(.wifi) { return "wifi" }
        if path.usesInterfaceType(.cellular) { return "cellular" }
        return "other"
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ value: T) {
        storage = value
    }

    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }
}

private final class RunnerRuntimeState: @unchecked Sendable {
    private let lock = NSLock()
    let startedAt: Date
    let bootTs: Int64
    let iosVersion: String
    let deviceModel: String
    let logStore: RunnerLogStore
    private var currentNetwork = "other"
    private var currentLocked = false
    private var lastConnectError: String?
    private var calculatorResult: RunnerCalculatorResult?
    private var previousRuns: [RunnerRunSummary]
    private var stopRequested = false
    private var endMarkerWritten = false

    init(
        startedAt: Date,
        bootTs: Int64,
        iosVersion: String,
        deviceModel: String,
        logStore: RunnerLogStore,
        previousRuns: [RunnerRunSummary],
        initialLocked: Bool
    ) {
        self.startedAt = startedAt
        self.bootTs = bootTs
        self.iosVersion = iosVersion
        self.deviceModel = deviceModel
        self.logStore = logStore
        self.previousRuns = previousRuns
        self.currentLocked = initialLocked
    }

    func setNetwork(_ value: String) {
        lock.withLock { currentNetwork = value }
    }

    func setLocked(_ value: Bool) {
        lock.withLock { currentLocked = value }
    }

    func isLocked() -> Bool {
        lock.withLock { currentLocked }
    }

    func writeEndMarkerIfNeeded(event: String, detail: String?, locked: Bool) {
        let shouldWrite = lock.withLock { () -> Bool in
            guard !endMarkerWritten else { return false }
            endMarkerWritten = true
            return true
        }
        guard shouldWrite else { return }
        writeLog(event: event, detail: detail, locked: locked)
    }

    func startMonitors() -> (NWPathMonitor, DispatchSourceSignal, DispatchSourceTimer) {
        let pathQueue = DispatchQueue(label: "mobile-desk.runner.path")
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.setNetwork(RunnerSystemInfo.classifyPath(path))
        }
        monitor.start(queue: pathQueue)

        let sigQueue = DispatchQueue(label: "mobile-desk.runner.signal")
        signal(SIGTERM, SIG_IGN)
        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: sigQueue)
        termSource.setEventHandler { [weak self] in
            guard let self else { return }
            self.writeEndMarkerIfNeeded(event: "terminated", detail: nil, locked: self.isLocked())
            self.requestStop()
        }
        termSource.resume()

        let heartbeatQueue = DispatchQueue(label: "mobile-desk.runner.heartbeat")
        let heartbeat = DispatchSource.makeTimerSource(queue: heartbeatQueue)
        heartbeat.schedule(deadline: .now() + .seconds(5), repeating: .seconds(5))
        heartbeat.setEventHandler { [weak self] in
            guard let self else { return }
            self.writeLog(event: "heartbeat", detail: nil, locked: self.isLocked())
        }
        heartbeat.resume()

        return (monitor, termSource, heartbeat)
    }

    func setLastConnectError(_ value: String?) {
        lock.withLock { lastConnectError = value }
    }

    func setCalculatorResult(_ value: RunnerCalculatorResult) {
        lock.withLock { calculatorResult = value }
    }

    func requestStop() {
        lock.withLock { stopRequested = true }
    }

    func shouldStop(deadline: Date?) -> Bool {
        if lock.withLock({ stopRequested }) {
            return true
        }
        if let deadline, Date() >= deadline {
            return true
        }
        return false
    }

    func snapshot() -> (network: String, connectError: String?, calc: RunnerCalculatorResult?, previousRuns: [RunnerRunSummary]) {
        lock.withLock { (currentNetwork, lastConnectError, calculatorResult, previousRuns) }
    }

    func writeLog(event: String, detail: String?, locked: Bool) {
        let net = lock.withLock { currentNetwork }
        let entry = RunnerLogEntry(
            ts: Int64(Date().timeIntervalSince1970),
            pid: getpid(),
            bootTs: bootTs,
            locked: locked,
            memoryBytes: RunnerSystemInfo.memoryFootprintBytes(),
            network: net,
            event: event,
            detail: detail
        )
        logStore.append(entry)
    }
}

@MainActor
private enum RunnerUIActions {
    static func isDeviceLocked() -> Bool {
        !UIApplication.shared.isProtectedDataAvailable
    }

    static func runLocalSelfCheck(bundleID: String) -> RunnerCalculatorResult {
        let start = Date()
        let lhs = Int.random(in: 12...31)
        let rhs = Int.random(in: 12...31)
        let expected = lhs * rhs

        let app = XCUIApplication(bundleIdentifier: bundleID)
        app.activate()
        let launched = app.wait(for: .runningForeground, timeout: 10)
        guard launched else {
            return failCalc(bundleID, lhs, rhs, expected, start, "launch_failed")
        }

        if bundleID != "com.apple.calculator" {
            let elements = collectElements(from: app, limit: 40)
            let sample = elements.prefix(5).map(\.label).joined(separator: " | ")
            return RunnerCalculatorResult(
                passed: !elements.isEmpty,
                bundleID: bundleID,
                lhs: lhs,
                rhs: rhs,
                expected: expected,
                observedText: sample,
                elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
                error: elements.isEmpty ? "empty_hierarchy" : nil
            )
        }

        tapAnyButton(in: app, names: ["All Clear", "Clear", "모두 지우기", "지우기", "AC", "C"])
        tapAnyButton(in: app, names: ["All Clear", "Clear", "모두 지우기", "지우기", "AC", "C"])

        for ch in String(lhs) {
            guard tapAnyButton(in: app, names: [String(ch)]) else {
                return failCalc(bundleID, lhs, rhs, expected, start, "missing_digit")
            }
        }
        guard tapAnyButton(in: app, names: ["Multiply", "곱하기", "×", "*"]) else {
            return failCalc(bundleID, lhs, rhs, expected, start, "missing_multiply")
        }
        for ch in String(rhs) {
            guard tapAnyButton(in: app, names: [String(ch)]) else {
                return failCalc(bundleID, lhs, rhs, expected, start, "missing_digit")
            }
        }
        guard tapAnyButton(in: app, names: ["Equals", "같음", "="]) else {
            return failCalc(bundleID, lhs, rhs, expected, start, "missing_equals")
        }

        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        let elements = collectElements(from: app, limit: 60)
        let targetDigits = String(expected)
        var observed = ""
        var matched = false
        for el in elements {
            for candidate in [el.value, el.label] {
                let digits = candidate.filter(\.isNumber)
                if !digits.isEmpty && digits == targetDigits {
                    matched = true
                    observed = candidate
                    break
                }
            }
            if matched { break }
        }
        if !matched {
            observed = elements.prefix(6).map { $0.value.isEmpty ? $0.label : $0.value }.joined(separator: " | ")
        }
        return RunnerCalculatorResult(
            passed: matched,
            bundleID: bundleID,
            lhs: lhs,
            rhs: rhs,
            expected: expected,
            observedText: observed,
            elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
            error: matched ? nil : "result_mismatch"
        )
    }

    private static func failCalc(
        _ bundleID: String,
        _ lhs: Int,
        _ rhs: Int,
        _ expected: Int,
        _ start: Date,
        _ error: String
    ) -> RunnerCalculatorResult {
        RunnerCalculatorResult(
            passed: false,
            bundleID: bundleID,
            lhs: lhs,
            rhs: rhs,
            expected: expected,
            observedText: "",
            elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
            error: error
        )
    }

    @discardableResult
    private static func tapAnyButton(in app: XCUIApplication, names: [String]) -> Bool {
        for name in names {
            let btn = app.buttons[name]
            if btn.exists && btn.isHittable {
                btn.tap()
                return true
            }
        }
        return false
    }

    static func collectElements(from app: XCUIApplication, limit: Int) -> [RunnerElement] {
        var result: [RunnerElement] = []
        let query = app.descendants(matching: .any)
        let count = min(query.count, limit * 3)
        for idx in 0..<count {
            if result.count >= limit { break }
            let el = query.element(boundBy: idx)
            guard el.exists else { continue }
            let label = el.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = (el.value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !label.isEmpty || !value.isEmpty else { continue }
            let frame = el.frame
            result.append(RunnerElement(
                label: label,
                value: value,
                x: Int(frame.midX.rounded()),
                y: Int(frame.midY.rounded()),
                width: Int(frame.width.rounded()),
                height: Int(frame.height.rounded())
            ))
        }
        return result
    }

    static func executeCommand(
        _ command: RunnerCommand,
        seq: UInt64,
        state: RunnerRuntimeState,
        currentBundleID: String,
        setTargetBundleID: (String) -> Void
    ) -> RunnerReply {
        let start = Date()
        func elapsed() -> Int { Int(Date().timeIntervalSince(start) * 1000) }
        switch command.cmd {
        case .status:
            let snap = state.snapshot()
            let payload = RunnerStatusPayload(
                pid: getpid(),
                uptimeSecs: UInt64(max(0, Date().timeIntervalSince(state.startedAt))),
                locked: isDeviceLocked(),
                memoryBytes: RunnerSystemInfo.memoryFootprintBytes(),
                network: snap.network,
                iosVersion: state.iosVersion,
                lastConnectError: snap.connectError,
                calculatorCheck: snap.calc,
                previousRuns: snap.previousRuns
            )
            return RunnerReply(seq: seq, ok: true, status: payload, elapsedMs: elapsed())

        case .open:
            let target = command.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved = (target?.isEmpty == false) ? target! : currentBundleID
            setTargetBundleID(resolved)
            let app = XCUIApplication(bundleIdentifier: resolved)
            app.activate()
            let launched = app.wait(for: .runningForeground, timeout: 10)
            return RunnerReply(seq: seq, ok: launched, error: launched ? nil : "launch_failed", elapsedMs: elapsed())

        case .read:
            let target = command.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved = (target?.isEmpty == false) ? target! : currentBundleID
            let app = XCUIApplication(bundleIdentifier: resolved)
            let elements = collectElements(from: app, limit: 80)
            return RunnerReply(seq: seq, ok: true, elements: elements, elapsedMs: elapsed())

        case .tap:
            var tapped = false
            var tapError: String?
            if let label = command.label, !label.isEmpty {
                let app = XCUIApplication(bundleIdentifier: currentBundleID)
                let candidates: [XCUIElement] = [
                    app.buttons[label],
                    app.cells[label],
                    app.staticTexts[label],
                    app.descendants(matching: .any)[label]
                ]
                if let hit = candidates.first(where: { $0.exists }) {
                    hit.tap()
                    tapped = true
                } else {
                    tapError = "not_found"
                }
            } else if let x = command.x, let y = command.y {
                let app = XCUIApplication(bundleIdentifier: currentBundleID)
                let frame = app.frame
                let nx: CGFloat
                let ny: CGFloat
                if x >= 0, x <= 1, y >= 0, y <= 1 {
                    nx = CGFloat(x)
                    ny = CGFloat(y)
                } else if frame.width > 0, frame.height > 0 {
                    nx = CGFloat(x) / frame.width
                    ny = CGFloat(y) / frame.height
                } else {
                    nx = 0.5
                    ny = 0.5
                }
                app.coordinate(withNormalizedOffset: CGVector(dx: nx, dy: ny)).tap()
                tapped = true
            } else {
                tapError = "missing_target"
            }
            return RunnerReply(seq: seq, ok: tapped, error: tapError, elapsedMs: elapsed())

        case .screenshot:
            let png = XCUIScreen.main.screenshot().pngRepresentation
            if !png.isEmpty {
                return RunnerReply(seq: seq, ok: true, pngBase64: png.base64EncodedString(), elapsedMs: elapsed())
            }
            return RunnerReply(seq: seq, ok: false, error: "screenshot_failed", elapsedMs: elapsed())
        }
    }
}

private final class MainActorExecutor: RunnerCommandExecuting, @unchecked Sendable {
    private let state: RunnerRuntimeState
    private let bundleBox: LockedBox<String>

    init(state: RunnerRuntimeState, initialBundleID: String) {
        self.state = state
        self.bundleBox = LockedBox(initialBundleID)
    }

    func execute(_ command: RunnerCommand, seq: UInt64) -> RunnerReply {
        let current = bundleBox.withLock { $0 }
        let updated = LockedBox(current)
        let reply = DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                RunnerUIActions.executeCommand(
                    command,
                    seq: seq,
                    state: state,
                    currentBundleID: current,
                    setTargetBundleID: { next in updated.withLock { $0 = next } }
                )
            }
        }
        bundleBox.withLock { $0 = updated.withLock { $0 } }
        return reply
    }
}

private enum RunnerMacClient {
    static func launchInBackground(
        state: RunnerRuntimeState,
        host: String,
        port: UInt16,
        key: Data,
        defaultBundleID: String,
        deadline: Date?
    ) -> LockedBox<Bool> {
        let clientDone = LockedBox(false)
        DispatchQueue.global(qos: .userInitiated).async {
            runLoop(
                state: state,
                host: host,
                port: port,
                key: key,
                defaultBundleID: defaultBundleID,
                deadline: deadline
            )
            clientDone.withLock { $0 = true }
        }
        return clientDone
    }

    static func runLoop(
        state: RunnerRuntimeState,
        host: String,
        port: UInt16,
        key: Data,
        defaultBundleID: String,
        deadline: Date?
    ) {
        while !state.shouldStop(deadline: deadline) {
            runSingleConnection(
                state: state,
                host: host,
                port: port,
                key: key,
                defaultBundleID: defaultBundleID,
                deadline: deadline
            )
            if state.shouldStop(deadline: deadline) {
                break
            }
            let until = Date().addingTimeInterval(5)
            while Date() < until && !state.shouldStop(deadline: deadline) {
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
    }

    private static func readLockedOnMain() -> Bool {
        DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                RunnerUIActions.isDeviceLocked()
            }
        }
    }

    private static func runSingleConnection(
        state: RunnerRuntimeState,
        host: String,
        port: UInt16,
        key: Data,
        defaultBundleID: String,
        deadline: Date?
    ) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let netQueue = DispatchQueue(label: "mobile-desk.runner.net")
        let readySem = DispatchSemaphore(value: 0)
        let outcomeBox = LockedBox<Result<Void, RunnerConnectFailure>?>(nil)

        conn.stateUpdateHandler = { connState in
            switch connState {
            case .ready:
                let shouldSignal = outcomeBox.withLock { val -> Bool in
                    guard val == nil else { return false }
                    val = .success(())
                    return true
                }
                if shouldSignal { readySem.signal() }
            case .waiting(let err), .failed(let err):
                let failure: RunnerConnectFailure
                if case .posix(let code) = err {
                    failure = RunnerConnectFailure.classify(posixCode: code.rawValue)
                } else {
                    failure = .noRoute
                }
                let shouldSignal = outcomeBox.withLock { val -> Bool in
                    guard val == nil else { return false }
                    val = .failure(failure)
                    return true
                }
                if shouldSignal { readySem.signal() }
            case .cancelled:
                let shouldSignal = outcomeBox.withLock { val -> Bool in
                    guard val == nil else { return false }
                    val = .failure(.noRoute)
                    return true
                }
                if shouldSignal { readySem.signal() }
            default:
                break
            }
        }
        conn.start(queue: netQueue)
        defer { conn.cancel() }

        let waitResult = readySem.wait(timeout: .now() + .seconds(10))
        if waitResult == .timedOut {
            state.setLastConnectError(RunnerConnectFailure.timeout.rawValue)
            state.writeLog(event: "connect_failed", detail: RunnerConnectFailure.timeout.rawValue, locked: readLockedOnMain())
            return
        }
        if case .failure(let failure) = outcomeBox.withLock({ $0 }) {
            state.setLastConnectError(failure.rawValue)
            state.writeLog(event: "connect_failed", detail: failure.rawValue, locked: readLockedOnMain())
            return
        }
        state.setLastConnectError(nil)

        let nonce = RunnerSigning.randomNonceHex()
        var session = RunnerSession(key: key, nonce: nonce)
        let snap = state.snapshot()
        let hello = RunnerHello(
            protocolVersion: 1,
            nonce: nonce,
            pid: getpid(),
            bootTime: state.bootTs,
            iosVersion: state.iosVersion,
            deviceModel: state.deviceModel,
            calculatorCheck: snap.calc,
            previousRuns: snap.previousRuns
        )
        guard sendJSONLine(hello, on: conn) else { return }

        var buffer = Data()
        let executor = MainActorExecutor(state: state, initialBundleID: defaultBundleID)

        while !state.shouldStop(deadline: deadline) {
            guard let line = readLine(from: conn, buffer: &buffer) else {
                return
            }
            if line.isEmpty { continue }
            let locked = readLockedOnMain()
            switch session.handleLine(line, isLocked: locked, executor: executor) {
            case .failure:
                return
            case .success(let reply):
                guard sendJSONLine(reply, on: conn) else { return }
            }
        }
    }

    private static func sendJSONLine<T: Encodable>(_ value: T, on conn: NWConnection) -> Bool {
        guard var data = try? JSONEncoder().encode(value) else { return false }
        data.append(0x0a)
        let sem = DispatchSemaphore(value: 0)
        let okBox = LockedBox(false)
        conn.send(content: data, completion: .contentProcessed { err in
            okBox.withLock { $0 = (err == nil) }
            sem.signal()
        })
        return sem.wait(timeout: .now() + .seconds(10)) == .success && okBox.withLock { $0 }
    }

    private static func readLine(from conn: NWConnection, buffer: inout Data) -> Data? {
        while true {
            if let nl = buffer.firstIndex(of: 0x0a) {
                let line = Data(buffer[..<nl])
                buffer.removeSubrange(...nl)
                return line
            }
            if buffer.count > 65536 {
                return nil
            }
            let sem = DispatchSemaphore(value: 0)
            let resultBox = LockedBox<(chunk: Data?, closed: Bool)>((nil, false))
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, error in
                resultBox.withLock { state in
                    if let data, !data.isEmpty {
                        state.chunk = data
                    }
                    if isComplete || error != nil {
                        state.closed = true
                    }
                }
                sem.signal()
            }
            if sem.wait(timeout: .now() + .seconds(30)) == .timedOut {
                return nil
            }
            let result = resultBox.withLock { $0 }
            if let chunk = result.chunk {
                buffer.append(chunk)
            } else if result.closed {
                return nil
            }
        }
    }
}

final class MobileDeskRunnerTrial: XCTestCase {
    private let activeState = LockedBox<RunnerRuntimeState?>(nil)

    override func setUp() {
        super.setUp()
        continueAfterFailure = true
    }

    override func record(_ issue: XCTIssue) {
        let detail: String
        switch issue.type {
        case .assertionFailure:
            detail = "assertion"
        case .performanceRegression, .system:
            detail = "unexpected"
        default:
            detail = "unexpected"
        }
        if let state = activeState.withLock({ $0 }) {
            state.writeEndMarkerIfNeeded(event: "test_failed", detail: detail, locked: state.isLocked())
        }
        super.record(issue)
    }

    @MainActor
    func testRunTrial() {
        let config = RunnerTrialConfig.load(bundle: Bundle(for: Self.self))
        let startedAt = Date()
        let bootTs = RunnerSystemInfo.bootTimestamp()
        let pid = getpid()

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let store = RunnerLogStore(url: docs.appendingPathComponent("runner-trial.jsonl"))
        let priorSummaries = RunnerLogAnalyzer.summarize(
            entries: store.loadAll(),
            currentPID: pid,
            currentBootTs: bootTs
        )

        let state = RunnerRuntimeState(
            startedAt: startedAt,
            bootTs: bootTs,
            iosVersion: UIDevice.current.systemVersion,
            deviceModel: UIDevice.current.model,
            logStore: store,
            previousRuns: priorSummaries,
            initialLocked: RunnerUIActions.isDeviceLocked()
        )
        activeState.withLock { $0 = state }
        defer {
            state.writeEndMarkerIfNeeded(event: "completed", detail: nil, locked: state.isLocked())
            activeState.withLock { $0 = nil }
        }

        let center = NotificationCenter.default
        let lockObs = center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { _ in
            state.setLocked(true)
        }
        let unlockObs = center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { _ in
            state.setLocked(false)
        }
        defer {
            center.removeObserver(lockObs)
            center.removeObserver(unlockObs)
        }

        let (monitor, termSource, heartbeat) = state.startMonitors()
        defer {
            monitor.cancel()
            termSource.cancel()
            heartbeat.cancel()
        }

        state.writeLog(event: "start", detail: nil, locked: state.isLocked())

        let checkResult = RunnerUIActions.runLocalSelfCheck(bundleID: config.targetBundleID)
        state.setCalculatorResult(checkResult)
        state.writeLog(
            event: "calculator_check",
            detail: checkResult.passed ? "passed" : (checkResult.error ?? "failed"),
            locked: state.isLocked()
        )

        let deadline = config.maxSeconds.map { Date().addingTimeInterval($0) }
        if !config.macHost.isEmpty,
           let key = RunnerSigning.decodeKey(hex: config.sharedKeyHex) {
            let clientDone = RunnerMacClient.launchInBackground(
                state: state,
                host: config.macHost,
                port: config.macPort,
                key: key,
                defaultBundleID: config.targetBundleID,
                deadline: deadline
            )
            while !clientDone.withLock({ $0 }) && !state.shouldStop(deadline: deadline) {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.2))
            }
        } else {
            while !state.shouldStop(deadline: deadline) {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.5))
            }
        }
    }
}
#endif
