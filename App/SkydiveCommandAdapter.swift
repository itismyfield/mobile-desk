import Foundation

@MainActor
final class InstalledAppFeedback {
    @TaskLocal static var current: InstalledAppFeedback?
    var message: String?
}

enum SkydiveRejectionReason: String, Sendable, Equatable {
    case padding, invalid, deliveryFailed
    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    case noGrant, mismatch
    #endif
}

@MainActor
protocol SkydiveCommandHost: AnyObject {
    func confirm(_ question: String) async -> Bool
    func cancelConfirmation()
    func stopControl() async
    func cancelCurrentControl() async
    func execute(_ step: ControlStep) async -> ControlExecutionResult
    func showInk(_ text: String?) async
    func clearAnnotations()
    func recordRejection(_ reason: SkydiveRejectionReason)
    func rememberMemory(topic: String, content: String) async -> String?
    func rememberMemoryAuto(topic: String, content: String) -> Bool
    func recallMemory(query: String) -> Bool
    func updateGoal(_ goal: String)
    func reportTaskFailure(_ reason: String)
}

extension SkydiveCommandHost {
    func cancelCurrentControl() async {
        await stopControl()
    }

    func rememberMemory(topic: String, content: String) async -> String? {
        nil
    }

    func rememberMemoryAuto(topic: String, content: String) -> Bool {
        true
    }

    func recallMemory(query: String) -> Bool {
        true
    }

    func updateGoal(_ goal: String) {}

    func reportTaskFailure(_ reason: String) {}
}

@MainActor
final class SkydiveCommandAdapter {
    typealias Instant = ContinuousClock.Instant
    private typealias Object = [String: Any]
    private struct Point: Equatable {
        let x: Double
        let y: Double
    }
    private struct Gesture {
        let point: Point
        let start: Instant
    }

    private weak var host: (any SkydiveCommandHost)?
    private let now: () -> Instant
    private let rememberTimeout: Duration
    private var layout: ScreenVideoLayout?
    private var ledger = [String: SkydiveCommandResult]()
    private let onLedgerUpdate: ((String, SkydiveCommandResult) -> Void)?
    private var batchTail: Task<[SkydiveCommandResult], Never>?
    private var stopped = false
    private var cursor: Point?
    private var movedDuringGesture = false
    private var gesture: Gesture?
    private var heldModifiers = Set<String>()
    private var waiting: Task<Void, Error>?
    private var cancelRemember: (() -> Void)?
    private var pendingQuestionID: String?
    private var input: Task<ControlExecutionResult, Never>?
    private var closed = false
    private var generation = 0
    private(set) var startedAt: Instant?
    private(set) var hangupID: String?

    init(
        host: any SkydiveCommandHost, layout: ScreenVideoLayout?,
        now: @escaping () -> Instant = { .now },
        rememberTimeout: Duration = .seconds(5),
        initialLedger: [String: SkydiveCommandResult] = [:],
        onLedgerUpdate: ((String, SkydiveCommandResult) -> Void)? = nil
    ) {
        self.host = host
        self.layout = layout
        self.now = now
        self.rememberTimeout = rememberTimeout
        self.ledger = initialLedger
        self.onLedgerUpdate = onLedgerUpdate
    }

    func frameSent(layout next: ScreenVideoLayout, capturedAt: Instant, ntpMilliseconds: Int64) {
        _ = ntpMilliseconds
        guard let layout, next.videoWidth == layout.videoWidth, next.videoHeight == layout.videoHeight,
              !next.contentRect.isEmpty, capturedAt <= now() else { return }
        if next != layout {
            resetPointer()
        }
        self.layout = next
    }

    func endQuestion() -> SkydiveCommandResult? {
        guard let id = pendingQuestionID else { return nil }
        let result = makeResult(id, succeeded: false)
        close()
        return result
    }

    func close() {
        closed = true
        batchTail = nil
        let cancel = cancelRemember
        cancelRemember = nil
        cancel?()
        revoke()
    }

    func cancelPending() {
        generation += 1
        if pendingQuestionID != nil { host?.cancelConfirmation() }
        input?.cancel()
        waiting?.cancel()
        heldModifiers.removeAll()
        resetPointer()
    }

    func revoke() {
        stopped = true
        cancelPending()
    }

    private func resetPointer() {
        cursor = nil
        discardGesture()
    }

    private func discardGesture() {
        gesture = nil
        movedDuringGesture = false
    }

    typealias Respond = @MainActor ([SkydiveCommandResult]) async -> Void

    @discardableResult
    func receive(_ event: SkydiveInboundEvent, respond: @escaping Respond = { _ in }) -> Task<[SkydiveCommandResult], Never>? {
        guard !closed else { return nil }
        switch event {
        case .sessionCreated:
            if startedAt == nil { startedAt = now() }
        case .commands(let commands):
            if startedAt == nil { startedAt = now() }
            for command in commands where ledger[command.id] == nil {
                switch command.type {
                case "computer.stop": cancelPending()
                case "computer.hangup": revoke()
                case "computer.confirm.cancel" where pendingQuestionID != nil: host?.cancelConfirmation()
                default: break
                }
            }
            let revision = generation
            let previous = batchTail
            let task = Task {
                _ = await previous?.value
                return await self.run(commands, revision: revision, respond: respond)
            }
            batchTail = task
            return task
        default: break
        }
        return nil
    }

    private func run(
        _ commands: [SkydiveCommand], revision: Int, respond: Respond
    ) async -> [SkydiveCommandResult] {
        var batchFailed = false
        var sent = 0
        var results = [SkydiveCommandResult]()
        for command in commands {
            let body = try? JSONSerialization.jsonObject(with: command.body) as? Object
            let rawText = command.type == "computer.text"
                ? (body?["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            let ask = command.type == "computer.confirm" || rawText?.hasPrefix(Self.askPrefix) == true
            let result: SkydiveCommandResult
            if let prior = ledger[command.id] {
                result = prior
            } else {
                var success = false
                let stop = command.type == "computer.stop" || command.type == "computer.hangup"
                if !closed, hangupID == nil, !Task.isCancelled, !batchFailed || stop, let body {
                    let pending = makeResult(command.id, succeeded: false)
                    ledger[command.id] = pending
                    onLedgerUpdate?(command.id, pending)
                    success = await perform(command, body: body, ask: ask, revision: revision)
                }
                result = makeResult(command.id, succeeded: success)
                ledger[command.id] = result
                onLedgerUpdate?(command.id, result)
            }
            if !result.succeeded {
                batchFailed = true
                discardGesture()
                heldModifiers.removeAll()
            }
            results.append(result)
            if results.count - sent == 16 || command.type == "computer.ink" || ask {
                await respond(Array(results[sent...]))
                sent = results.count
            }
        }
        if sent < results.count { await respond(Array(results[sent...])) }
        return results
    }

    private func makeResult(_ id: String, succeeded: Bool) -> SkydiveCommandResult {
        let end = now()
        let elapsed = (end - (startedAt ?? end)).components
        return .init(commandID: id, succeeded: succeeded,
                     timestamp: elapsed.seconds * 1_000_000 + elapsed.attoseconds / 1_000_000_000_000)
    }

    private static let askPrefix = "[[mobiledesk:ask:"
    private static let rememberPrefix = "[[mobiledesk:remember:"
    private static let rememberAutoPrefix = "[[mobiledesk:remember_auto:"
    private static let recallPrefix = "[[mobiledesk:recall:"
    private static let openSettingPrefix = "[[mobiledesk:open_setting:"
    private static let goalPrefix = "[[mobiledesk:goal:"
    private static let failedPrefix = "[[mobiledesk:failed:"

    private static func parseShortText(_ raw: String, prefix: String) -> String? {
        guard raw.hasSuffix("]]") else { return nil }
        let payload = String(raw.dropFirst(prefix.count).dropLast(2))
        guard !payload.contains("]]") else { return nil }
        let flattened = payload
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !flattened.isEmpty,
              !CallInstructionAssembler.containsSensitiveData(payload),
              !CallInstructionAssembler.containsSensitiveData(flattened) else {
            return nil
        }
        return flattened
    }

    private static func parseRecallQuery(_ raw: String) -> String? {
        guard raw.hasSuffix("]]") else { return nil }
        let payload = String(raw.dropFirst(Self.recallPrefix.count).dropLast(2))
        guard !payload.contains("]]") else { return nil }
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func parseRememberPayload(_ raw: String, prefix: String) -> (topic: String, content: String)? {
        guard raw.hasSuffix("]]") else { return nil }
        let payload = String(raw.dropFirst(prefix.count).dropLast(2))
        guard !payload.contains("]]") else { return nil }
        let parts = payload.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        let topic: String
        let content: String
        if parts.count == 2 {
            topic = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            content = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            topic = ""
            content = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !content.isEmpty,
              !CallInstructionAssembler.containsSensitiveData(topic + "\n" + content) else {
            return nil
        }
        return (topic, content)
    }

    private func perform(_ command: SkydiveCommand, body: Object, ask: Bool, revision: Int) async -> Bool {
        guard let host else { return false }
        func fail(_ reason: SkydiveRejectionReason) -> Bool {
            host.recordRejection(reason)
            return false
        }
        switch command.type {
        case "computer.confirm.cancel": return true
        case "computer.stop":
            await host.cancelCurrentControl()
            return true
        case "computer.hangup":
            hangupID = command.id
            await host.stopControl()
            return true
        case "computer.ink":
            await host.showInk(body["text"] as? String)
            return true
        case "computer.annotations.clear":
            host.clearAnnotations()
            return true
        case "computer.inspect": return true
        default: break
        }
        if command.type == "computer.text",
           let raw = (body["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if raw.hasPrefix(Self.goalPrefix) {
                guard !closed, !stopped, revision == generation else { return false }
                if let goal = Self.parseShortText(raw, prefix: Self.goalPrefix) {
                    host.updateGoal(goal)
                }
                return true
            }
            if raw.hasPrefix(Self.failedPrefix) {
                guard !closed, !stopped, revision == generation else { return false }
                if let reason = Self.parseShortText(raw, prefix: Self.failedPrefix) {
                    host.reportTaskFailure(reason)
                }
                return true
            }
            if raw.hasPrefix(Self.recallPrefix) {
                guard !closed else { return false }
                guard let query = Self.parseRecallQuery(raw) else {
                    return fail(.invalid)
                }
                guard host.recallMemory(query: query) else {
                    return fail(.invalid)
                }
                return true
            }
            if raw.hasPrefix(Self.rememberAutoPrefix) {
                guard !closed else { return false }
                guard let parsed = Self.parseRememberPayload(raw, prefix: Self.rememberAutoPrefix) else {
                    return fail(.invalid)
                }
                guard host.rememberMemoryAuto(topic: parsed.topic, content: parsed.content) else {
                    return fail(.invalid)
                }
                return true
            }
            if raw.hasPrefix(Self.rememberPrefix) {
                guard !closed else { return false }
                guard let parsed = Self.parseRememberPayload(raw, prefix: Self.rememberPrefix) else {
                    return fail(.invalid)
                }
                let reason = await runRemember(host: host, topic: parsed.topic, content: parsed.content)
                guard reason == nil, !closed else { return fail(.deliveryFailed) }
                return true
            }
        }
        guard !stopped, revision == generation else { return false }
        if ask {
            let question: String?
            if command.type == "computer.confirm" {
                question = body["question"] as? String ?? body["prompt"] as? String
                    ?? body["summary"] as? String ?? body["text"] as? String
            } else if let raw = (body["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      raw.hasSuffix("]]") {
                question = String(raw.dropFirst(Self.askPrefix.count).dropLast(2))
            } else {
                question = nil
            }
            guard let question, question.contains(where: { !$0.isWhitespace }) else {
                generation += 1
                heldModifiers.removeAll()
                return fail(.invalid)
            }
            pendingQuestionID = command.id
            discardGesture()
            let allowed = await host.confirm(question)
            pendingQuestionID = nil
            if !allowed {
                generation += 1
                heldModifiers.removeAll()
            }
            return allowed && !stopped
        }
        if command.type == "computer.sleep" || command.type == "computer.wait" {
            guard let duration = Self.delay(body) else { return fail(.invalid) }
            let sleep = Task { try await Task.sleep(for: duration) }
            waiting = sleep
            defer { waiting = nil }
            do {
                try await withTaskCancellationHandler { try await sleep.value } onCancel: { sleep.cancel() }
                return !stopped
            } catch { return fail(.deliveryFailed) }
        }
        guard layout != nil else { return fail(.invalid) }
        if command.type == "computer.move" {
            guard let raw = rawPoint(body) else { return fail(.invalid) }
            guard normalized(raw) != nil else { return fail(.padding) }
            cursor = raw
            if gesture != nil { movedDuringGesture = true }
            return true
        }
        let step: ControlStep
        var repetitions = 1
        switch command.type {
        case "computer.click", "computer.long_press":
            guard let count = Self.number(body["count"] ?? body["clicks"] ?? 1),
                  let times = Int(exactly: count), times > 0,
                  ["count", "clicks"].allSatisfy({ body[$0] == nil || Self.number(body[$0]) == count }),
                  let p = rawPoint(body, fallback: cursor) else { return fail(.invalid) }
            guard let n = normalized(p) else { return fail(.padding) }
            repetitions = times
            guard body["button"] == nil || body["button"] is String,
                  body["modifiers"] == nil || body["modifiers"] is [String] else { return fail(.invalid) }
            let right = (body["button"] as? String)?.lowercased() == "right"
            step = right || command.type == "computer.long_press"
                ? .longPress(x: n.x, y: n.y, durationMilliseconds: 600) : .tap(x: n.x, y: n.y)
        case "computer.scroll":
            guard let p = rawPoint(body, fallback: cursor),
                  let dx = Self.scroll(body["dx"] ?? body["delta_x"]), let dy = Self.scroll(body["dy"] ?? body["delta_y"]),
                  dx != 0 || dy != 0 else { return fail(.invalid) }
            guard let n = normalized(p) else { return fail(.padding) }
            let x = Self.scrollSegment(start: n.x, delta: dx)
            let y = Self.scrollSegment(start: n.y, delta: dy)
            step = .swipe(fromX: x.start, fromY: y.start, toX: x.end, toY: y.end, durationMilliseconds: 300)
        case "computer.drag", "computer.hold", "computer.swipe":
            if command.type == "computer.hold", let mods = Self.modifierKeys(body) {
                guard !mods.isEmpty, mods.allSatisfy({ $0 == "command" }) else { return fail(.invalid) }
                heldModifiers.formUnion(mods)
                return true
            }
            let cursorStart = command.type != "computer.hold" && body["from"] == nil && body["to"] != nil
            guard gesture == nil, let start = body["from"] as? Object ?? (body["from"] == nil ? body : nil),
                  let p = cursorStart ? cursor : rawPoint(start, fallback: body["from"] == nil ? cursor : nil) else {
                return fail(.invalid)
            }
            guard let from = normalized(p) else { return fail(.padding) }
            if body["to"] == nil {
                guard command.type != "computer.swipe" else { return fail(.invalid) }
                gesture = Gesture(point: p, start: now())
                return true
            }
            guard let end = body["to"] as? Object, let q = rawPoint(end) else { return fail(.invalid) }
            guard let to = normalized(q) else { return fail(.padding) }
            step = command.type == "computer.swipe"
                ? .swipe(fromX: from.x, fromY: from.y, toX: to.x, toY: to.y, durationMilliseconds: 300)
                : .drag(fromX: from.x, fromY: from.y, toX: to.x, toY: to.y, durationMilliseconds: 500)
        case "computer.release":
            if let mods = Self.modifierKeys(body) {
                guard !mods.isEmpty, mods.allSatisfy({ $0 == "command" }) else { return fail(.invalid) }
                heldModifiers.subtract(mods)
                return true
            }
            guard let gesture, let target = body["to"] as? Object ?? (body["to"] == nil ? body : nil),
                  let end = rawPoint(target, fallback: movedDuringGesture ? cursor : gesture.point) else {
                return fail(.invalid)
            }
            guard let from = normalized(gesture.point), let to = normalized(end) else { return fail(.padding) }
            discardGesture()
            let elapsed = now() - gesture.start
            guard elapsed >= .zero else { return fail(.invalid) }
            let ms = max(1, Int(elapsed / .milliseconds(1)))
            step = from == to ? .longPress(x: from.x, y: from.y, durationMilliseconds: ms)
                : .drag(fromX: from.x, fromY: from.y, toX: to.x, toY: to.y, durationMilliseconds: ms)
        case "computer.text":
            guard let text = body["text"] as? String else { return fail(.invalid) }
            guard let action = Self.textStep(text) else {
                if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(Self.openSettingPrefix) {
                    await showFeedback("바로 열 수 없는 설정 화면입니다. 열 수 있는 이름: " + ControlSettingsScreen.supportedNames, host: host)
                }
                return fail(.invalid)
            }
            step = action
        case "computer.press", "computer.hotkey":
            if (body["key"] as? String ?? body["name"] as? String) == "long_press" {
                guard let p = rawPoint(body, fallback: cursor) else { return fail(.invalid) }
                guard let n = normalized(p) else { return fail(.padding) }
                step = .longPress(x: n.x, y: n.y, durationMilliseconds: 600)
                break
            }
            guard let key = Self.keyStep(body, hotkey: command.type == "computer.hotkey",
                                         heldModifiers: Array(heldModifiers))
            else { return fail(.invalid) }
            step = key
        default: return fail(.invalid)
        }
        guard gesture == nil, step.isValid else { return fail(.invalid) }
        let feedback = InstalledAppFeedback()
        let task = Task { @MainActor in
            await InstalledAppFeedback.$current.withValue(feedback) {
                var result = ControlExecutionResult.rejected(.cancelled)
                for _ in 0..<repetitions {
                    guard !Task.isCancelled, !stopped, revision == generation else { return ControlExecutionResult.rejected(.cancelled) }
                    result = await host.execute(step)
                    if !Self.delivered(result) { break }
                }
                return result
            }
        }
        input = task
        defer { input = nil }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if let message = feedback.message, !message.isEmpty {
            await showFeedback(message, host: host)
        }
        guard Self.delivered(result) else { return fail(.deliveryFailed) }
        return true
    }

    private func showFeedback(_ message: String, host: any SkydiveCommandHost) async {
        let feedback = InstalledAppFeedback()
        feedback.message = message
        await InstalledAppFeedback.$current.withValue(feedback) {
            await host.showInk(message)
        }
    }

    private static func delivered(_ result: ControlExecutionResult) -> Bool {
        guard case .completed(let report) = result else { return false }
        return report.lastDelivery?.outcome == .accepted || report.lastDelivery?.outcome == .submitted
    }

    private func runRemember(host: any SkydiveCommandHost, topic: String, content: String) async -> String? {
        let timeout = rememberTimeout
        let task = Task<String?, Never> { await host.rememberMemory(topic: topic, content: content) }
        return await withCheckedContinuation { continuation in
            var resumed = false
            var timer: Task<Void, Never>?
            var waiter: Task<Void, Never>?
            @MainActor func finish(_ value: String?) {
                guard !resumed else { return }
                resumed = true
                self.cancelRemember = nil
                timer?.cancel()
                waiter?.cancel()
                continuation.resume(returning: value)
            }
            cancelRemember = {
                task.cancel()
                finish("cancelled")
            }
            waiter = Task { @MainActor in
                let result = await task.value
                finish(task.isCancelled ? "cancelled" : result)
            }
            timer = Task { @MainActor in
                do {
                    try await Task.sleep(for: timeout)
                    task.cancel()
                    finish("timeout")
                } catch {}
            }
        }
    }

    private static func number(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber, String(cString: number.objCType) != "c", number.doubleValue.isFinite
        else { return nil }
        return number.doubleValue
    }

    private func rawPoint(_ body: Object, fallback: Point? = nil) -> Point? {
        if body["x"] == nil && body["y"] == nil { return fallback }
        func axis(_ raw: Any?, _ previous: Double?) -> Double? {
            if let number = Self.number(raw) { return number }
            guard let values = raw as? Object, values.count == 1 else { return nil }
            if let delta = Self.number(values["relative"]), let previous { return previous + delta }
            return Self.number(values["absolute"])
        }
        guard let x = axis(body["x"], cursor?.x), let y = axis(body["y"], cursor?.y) else { return nil }
        return Point(x: x, y: y)
    }

    private func normalized(_ p: Point) -> Point? {
        guard let n = layout?.normalize(videoX: p.x, videoY: p.y) else { return nil }
        return Point(x: n.x, y: n.y)
    }

    private static func scrollSegment(start: Double, delta: Double) -> (start: Double, end: Double) {
        let end = start + delta
        if min(start, end) < 0.05 {
            return (0.05 - min(delta, 0), 0.05 + max(delta, 0))
        }
        if max(start, end) > 0.95 {
            return (0.95 - max(delta, 0), 0.95 + min(delta, 0))
        }
        return (start, end)
    }

    private static func scroll(_ raw: Any?) -> Double? {
        guard let raw else { return 0 }
        guard let value = number(raw) else { return nil }
        let amount = abs(value)
        if amount == 0 { return 0 }
        return (value < 0 ? -1 : 1) * (amount <= 2 ? 0.12 : amount <= 5 ? 0.25 : 0.5)
    }

    private static func delay(_ body: Object) -> Duration? {
        let keys = ["ms", "seconds", "duration"].filter { body[$0] != nil }
        if keys.isEmpty { return .milliseconds(250) }
        guard keys.count == 1, let key = keys.first, let value = number(body[key]), value >= 0 else { return nil }
        let seconds = key == "ms" ? value / 1000 : value
        guard seconds < Double(Int64.max) else { return nil }
        return .seconds(seconds)
    }

    private static func textStep(_ text: String) -> ControlStep? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.hasPrefix("[[mobiledesk:") else { return .typeText(text: text, field: "focused") }
        guard raw.hasSuffix("]]") else { return nil }
        let inner = String(raw.dropFirst("[[mobiledesk:".count).dropLast(2))
        if inner == "app_switcher" { return .key(.appSwitcher) }
        let parts = inner.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, !parts[1].contains("]]") else { return nil }
        let value = String(parts[1])
        switch parts[0] {
        case "open_app": return .openApp(name: value, bundleID: ControlAppCatalog().bundleID(for: value))
        case "open_url": return .openURL(url: value, receiverName: "Safari", receiverBundleID: "com.apple.mobilesafari")
        case "open_setting": return ControlSettingsScreen(rawValue: value).map(ControlStep.openSetting)
        default: return nil
        }
    }

    var activeHeldModifiers: [String] { heldModifiers.sorted() }

    private nonisolated static func normalizeModifier(_ raw: String) -> String? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "cmd", "meta", "command", "super": return "command"
        case "ctrl", "control": return "control"
        case "alt", "opt", "option": return "option"
        case "shift": return "shift"
        default: return nil
        }
    }

    private static func modifierKeys(_ body: Object) -> [String]? {
        guard body["x"] == nil, body["y"] == nil, body["from"] == nil, body["to"] == nil else { return nil }
        let rawList: [String]
        if let single = body["key"] as? String ?? body["name"] as? String ?? body["modifier"] as? String {
            rawList = single.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        } else if let list = body["keys"] as? [String] ?? body["modifiers"] as? [String], !list.isEmpty {
            rawList = list.flatMap { $0.split(separator: "+", omittingEmptySubsequences: false).map(String.init) }
        } else {
            return nil
        }
        var result = [String]()
        for item in rawList {
            guard let mod = normalizeModifier(item) else { return nil }
            if !result.contains(mod) { result.append(mod) }
        }
        return result.isEmpty ? nil : result
    }

    nonisolated static func keyStep(_ body: [String: Any], hotkey: Bool, heldModifiers: [String] = []) -> ControlStep? {
        func tokens(_ value: Any?) -> [String]? {
            guard let values = (value as? [String]) ?? (value as? String).map({ [$0] }) else { return nil }
            return values.flatMap { value -> [String] in
                if value.count == 1 { return [value] }
                return value.lowercased().split(separator: "+", omittingEmptySubsequences: false).map {
                    let name = $0.trimmingCharacters(in: .whitespaces)
                    return normalizeModifier(name) ?? name
                }
            }
        }
        let fields = ["name", "key", "keys", "character"].filter { body[$0] != nil }
        guard fields.count == 1, let key = fields.first, let keys = tokens(body[key]),
              let modifiers = tokens(body["modifiers"] ?? [String]()) else { return nil }
        var modSet = Set<String>(heldModifiers)
        var nonMods = [String]()
        for token in modifiers + keys {
            if let mod = normalizeModifier(token) {
                modSet.insert(mod)
            } else {
                nonMods.append(token)
            }
        }
        guard nonMods.count == 1, let name = nonMods.first else { return nil }
        switch (modSet, name) {
        case (_, "spotlight"), (["command"], "space"), (["command"], " "): return .key(.spotlight)
        case (_, "app_switcher"): return .key(.appSwitcher)
        case (_, "show_desktop") where hotkey: return .home
        default: break
        }
        let command = modSet == ["command"]
        guard modSet.isEmpty || command else { return nil }
        if !command, name.count == 1, !name.utf8.allSatisfy({ $0 < 128 }) {
            return .typeText(text: name, field: "focused")
        }
        if name.count == 1 || name == "space" || name == "tab" {
            return .key(.init(rawValue: command ? "command+" + name : name))
        }
        let canonical = name.hasPrefix("arrow") ? String(name.dropFirst(5)) : name
        if command, ["escape", "esc", "left", "right", "up", "down", "return", "enter", "backspace", "delete"].contains(canonical) {
            return .key(.init(rawValue: "command+" + canonical))
        }
        switch name {
        case "home": return .home
        case "return", "enter": return .enter(field: "focused")
        case "delete", "backspace": return .delete(count: 1, field: "focused")
        case "esc", "escape": return .key(.escape)
        case "arrowleft", "left": return .key(.left)
        case "arrowright", "right": return .key(.right)
        case "arrowup", "up": return .key(.up)
        case "arrowdown", "down": return .key(.down)
        default: return nil
        }
    }
}
