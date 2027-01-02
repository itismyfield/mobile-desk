import Foundation

final class CallMemoryPrefetch: @unchecked Sendable {
    enum Outcome: Sendable {
        case loaded([CallInstructionAssembler.MemoryNote])
        case failed
    }

    private let lock = NSLock()
    private var result: Outcome?
    private var waiters = [CheckedContinuation<Outcome?, Never>]()
    private var task: Task<Void, Never>?
    let revision: Int

    init(revision: Int, _ load: @escaping @Sendable () async -> [CallInstructionAssembler.MemoryNote]?) {
        self.revision = revision
        self.task = nil
        self.task = Task { [weak self] in
            let loaded = await load()
            self?.complete(loaded.map(Outcome.loaded) ?? .failed)
        }
    }

    var currentResult: Outcome? {
        lock.withLock { result }
    }

    func cancel() {
        let pending: [CheckedContinuation<Outcome?, Never>] = lock.withLock {
            let current = waiters
            waiters.removeAll()
            return current
        }
        task?.cancel()
        for waiter in pending { waiter.resume(returning: nil) }
    }

    func wait(until deadline: ContinuousClock.Instant) async -> Outcome? {
        if let existing = currentResult { return existing }
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero else { return currentResult }
        return await withCheckedContinuation { continuation in
            let immediate: Outcome? = lock.withLock {
                if let existing = result { return existing }
                waiters.append(continuation)
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
                return
            }
            Task { [weak self] in
                try? await Task.sleep(for: remaining)
                self?.timeoutWaiters()
            }
        }
    }

    func waitValue() async -> Outcome {
        if let existing = currentResult { return existing }
        await task?.value
        return currentResult ?? .failed
    }

    private func complete(_ loaded: Outcome) {
        let pending: [CheckedContinuation<Outcome?, Never>] = lock.withLock {
            result = loaded
            let current = waiters
            waiters.removeAll()
            return current
        }
        for waiter in pending { waiter.resume(returning: loaded) }
    }

    private func timeoutWaiters() {
        let pending: [CheckedContinuation<Outcome?, Never>] = lock.withLock {
            let current = waiters
            waiters.removeAll()
            return current
        }
        for waiter in pending { waiter.resume(returning: nil) }
    }
}

extension CallRuntime {
    nonisolated static func normalizedMemoryText(_ value: String) -> String {
        value
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    nonisolated static func normalizedMemoryKey(topic: String, content: String) -> String {
        normalizedMemoryText(topic) + "\u{0}" + normalizedMemoryText(content)
    }

    func clearKnownMemories() {
        knownMemoryKeys.removeAll()
        knownTopiclessMemoryKeys.removeAll()
    }

    func recordKnownMemories(_ memories: [CallInstructionAssembler.MemoryNote]) {
        for note in memories where note.approved {
            let contentKey = Self.normalizedMemoryText(note.text)
            guard !contentKey.isEmpty else { continue }
            if let topic = note.topic {
                let topicKey = Self.normalizedMemoryText(topic)
                if !topicKey.isEmpty {
                    knownMemoryKeys.insert(topicKey + "\u{0}" + contentKey)
                    continue
                }
            }
            knownTopiclessMemoryKeys.insert(contentKey)
        }
    }

    private func isKnownMemory(topic: String, content: String) -> Bool {
        let contentKey = Self.normalizedMemoryText(content)
        guard !contentKey.isEmpty else { return false }
        let topicKey = Self.normalizedMemoryText(topic)
        if !topicKey.isEmpty, knownMemoryKeys.contains(topicKey + "\u{0}" + contentKey) {
            return true
        }
        return knownTopiclessMemoryKeys.contains(contentKey)
    }

    private func recordSavedMemory(topic: String, content: String, key: String) {
        knownMemoryKeys.insert(key)
        if var cached = cachedMemories {
            let normalizedContent = Self.normalizedMemoryText(content)
            let normalizedTopic = Self.normalizedMemoryText(topic)
            let exists = cached.contains { note in
                guard note.approved, Self.normalizedMemoryText(note.text) == normalizedContent else { return false }
                if let noteTopic = note.topic {
                    let normalizedNoteTopic = Self.normalizedMemoryText(noteTopic)
                    if !normalizedNoteTopic.isEmpty {
                        return normalizedNoteTopic == normalizedTopic
                    }
                }
                return true
            }
            if !exists {
                cached.append(.init(text: content, approved: true, topic: topic))
                cachedMemories = cached
            }
        }
    }

    func showMemoryNotice(topic: String) {
        memoryNoticeTask?.cancel()
        let notice = AppStrings.format("memorySavedNoticeFormat", defaultValue: "기억했습니다 · %@", topic)
        memoryNotice = notice
        showTransientLiveActivityNotice(notice)
        let duration = memoryNoticeDuration
        memoryNoticeTask = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, self.memoryNotice == notice else { return }
            self.memoryNotice = nil
            self.memoryNoticeTask = nil
        }
    }

    func clearMemoryNotice() {
        memoryNoticeTask?.cancel()
        memoryNoticeTask = nil
        memoryNotice = nil
        transientNoticeTask?.cancel()
        transientNoticeTask = nil
    }

    func rememberMemory(topic: String, content: String, callID: Int?) async -> CallActionResult {
        func failed(_ text: String) -> CallActionResult { .init(succeeded: false, lines: [text]) }
        let cleanTopic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTopic = cleanTopic.isEmpty
            ? AppStrings.text("memoryDefaultTopic", defaultValue: "통화 기억")
            : cleanTopic
        guard !cleanContent.isEmpty else {
            return failed(AppStrings.text("memoryErrorEmpty", defaultValue: "기억할 내용이 비어 있습니다."))
        }
        guard !MementoClient.containsSensitiveData(finalTopic + "\n" + cleanContent) else {
            return failed(AppStrings.text("memoryErrorSensitive", defaultValue: "민감 정보는 저장할 수 없습니다."))
        }
        let contentKey = Self.normalizedMemoryText(cleanContent)
        guard !contentKey.isEmpty else {
            return failed(AppStrings.text("memoryErrorEmpty", defaultValue: "기억할 내용이 비어 있습니다."))
        }
        let note = MementoNote(type: .fact, topic: finalTopic, content: cleanContent)
        guard !note.tooLong else {
            return failed(AppStrings.text("memoryErrorTooLong", defaultValue: "기억 내용이 너무 깁니다."))
        }
        let dedupKey = Self.normalizedMemoryKey(topic: finalTopic, content: cleanContent)
        let saved = CallActionResult(succeeded: true, lines: [
            AppStrings.format("memorySavedNoticeFormat", defaultValue: "기억했습니다 · %@", finalTopic)
        ])
        if let inFlight = inFlightAutoRemember[dedupKey] {
            let succeeded = await inFlight.task.value
            if Task.isCancelled { return failed(AppStrings.text("memoryErrorSaveFailed", defaultValue: "기억을 저장하지 못했습니다.")) }
            if succeeded {
                if let callID, connectionID == callID {
                    showMemoryNotice(topic: finalTopic)
                }
                return saved
            }
        }
        do {
            try await saveMemory(note, "user_stated")
            recordSavedMemory(topic: finalTopic, content: cleanContent, key: dedupKey)
            if !Task.isCancelled, let callID, connectionID == callID {
                showMemoryNotice(topic: finalTopic)
            }
            return saved
        } catch MementoError.sensitiveContent {
            return failed(AppStrings.text("memoryErrorSensitive", defaultValue: "민감 정보는 저장할 수 없습니다."))
        } catch {
            return failed(AppStrings.text("memoryErrorSaveFailed", defaultValue: "기억을 저장하지 못했습니다."))
        }
    }

    func rememberMemoryAuto(topic: String, content: String, callID: Int?) -> CallActionResult {
        let refused = CallActionResult(succeeded: false, lines: [])
        let accepted = CallActionResult(succeeded: true, lines: [])
        let cleanTopic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTopic = cleanTopic.isEmpty
            ? AppStrings.text("memoryDefaultTopic", defaultValue: "통화 기억")
            : cleanTopic
        guard !cleanContent.isEmpty else { return refused }
        guard !MementoClient.containsSensitiveData(finalTopic + "\n" + cleanContent) else {
            return refused
        }
        let contentKey = Self.normalizedMemoryText(cleanContent)
        guard !contentKey.isEmpty else { return refused }
        let dedupKey = Self.normalizedMemoryKey(topic: finalTopic, content: cleanContent)
        let note = MementoNote(id: "auto:" + dedupKey, type: .fact, topic: finalTopic, content: cleanContent)
        guard !note.tooLong else { return refused }
        if isKnownMemory(topic: finalTopic, content: cleanContent) || inFlightAutoRemember[dedupKey] != nil {
            return accepted
        }
        let taskID = UUID()
        let saver = saveMemory
        let task = Task<Bool, Never> { [weak self] in
            defer {
                if let self {
                    self.autoRememberTasks.removeValue(forKey: taskID)
                    if self.inFlightAutoRemember[dedupKey]?.id == taskID {
                        self.inFlightAutoRemember.removeValue(forKey: dedupKey)
                    }
                }
            }
            do {
                try await saver(note, "agent_inferred")
            } catch {
                return false
            }
            guard let self else { return true }
            self.recordSavedMemory(topic: finalTopic, content: cleanContent, key: dedupKey)
            if let callID, self.connectionID == callID {
                self.showMemoryNotice(topic: finalTopic)
            }
            return true
        }
        autoRememberTasks[taskID] = task
        inFlightAutoRemember[dedupKey] = InFlightAutoRemember(id: taskID, task: task)
        return accepted
    }

    func clearRecallTasks() {
        let tasks = Array(recallTasks.values)
        recallTasks.removeAll()
        for task in tasks { task.cancel() }
    }

    nonisolated static func recallLines(_ notes: [MementoNote]) -> [String] {
        notes.filter { !MementoClient.containsSensitiveData($0.topic + "\n" + $0.content) }.compactMap { note in
            let topic = CallMarker.removed(from: note.topic).trimmingCharacters(in: .whitespacesAndNewlines)
            let content = CallMarker.removed(from: note.content).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { return nil }
            let label = topic.isEmpty ? "기억" : topic
            return "- [\(label)] \(content)"
        }
    }

    nonisolated static func resultMessages(_ result: CallActionResult, label: String, maxBytes: Int = 3_800) -> [String] {
        chunkedMemoryBatches(
            header: CallAction.resultHeader(label: label), items: result.lines.map { ($0, ()) }, maxBytes: maxBytes
        ).map(\.text)
    }

    func lookUpMemory(query: String, callID: Int?) async -> CallActionResult {
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        let startedAt = ContinuousClock.now
        func record(_ elapsedMs: Int, _ ids: [String]) {
            if let callID, connectionID == callID { testHarness.recordRecall(elapsedMs: elapsedMs, ids: ids) }
        }
        #endif
        do {
            let result = try await recallQuery(query)
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            record(result.elapsedMilliseconds, result.notes.map(\.id))
            #endif
            let lines = Self.recallLines(result.notes)
            return .init(succeeded: true, lines: lines.isEmpty
                ? [AppStrings.text("memoryRecallEmpty", defaultValue: "일치하는 기억이 없습니다.")] : lines)
        } catch {
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            record(max(0, Int(startedAt.duration(to: .now) / .milliseconds(1))), [])
            #endif
            return .init(succeeded: false, lines: [
                AppStrings.text("memoryRecallFailed", defaultValue: "기억을 조회하지 못했습니다.")
            ])
        }
    }

    func deliverResult(of request: CallActionRequest, label: String, callID: Int?) -> Bool {
        guard let callID, connectionID == callID else { return false }
        let taskID = UUID()
        let task = Task { [weak self] in
            defer { self?.recallTasks.removeValue(forKey: taskID) }
            guard let result = await self?.runAction(request, callID: callID),
                  !Task.isCancelled, let self,
                  self.connectionID == callID,
                  case .live = self.coordinator.state,
                  let transport = self.transport as? SkydiveTransport else { return }
            let responseToken = self.idleMonitor.markAwaitingResponse(connectionID: callID)
            var sentAny = false
            for message in Self.resultMessages(result, label: label) {
                guard !Task.isCancelled,
                      self.connectionID == callID,
                      case .live = self.coordinator.state else {
                    self.idleMonitor.turnCompleted(connectionID: callID, token: responseToken)
                    return
                }
                if await transport.sendText(message, connectionID: callID) {
                    sentAny = true
                }
            }
            if !sentAny {
                self.idleMonitor.turnCompleted(connectionID: callID, token: responseToken)
            }
        }
        recallTasks[taskID] = task
        return true
    }

    func runAction(_ request: CallActionRequest, callID: Int) async -> CallActionResult {
        guard !request.action.needsMac || agentActions?.isConnected == true else {
            return .init(succeeded: false, lines: [
                AppStrings.text("catchUpErrorPairingRequired", defaultValue: "Mac 연결이 필요합니다.")
            ])
        }
        let result = await request.run(on: self, callID: callID)
        let isUntold = connectionID != callID || Task.isCancelled
        if request.action.outlivesCall, isUntold, !result.succeeded || hasSession, let notice = result.lines.first {
            setupNotice = notice
            postBackgroundFailureNotice(notice)
        }
        return result
    }

    func clearMemoryInjection() {
        memoryTask?.cancel()
        memoryTask = nil
        pendingInjectedMemories = []
    }

    func startMemoryInjection(for expected: Int, prefetch: CallMemoryPrefetch) {
        clearMemoryInjection()
        memoryTask = Task { [weak self] in
            let outcome = await withTaskCancellationHandler {
                await prefetch.waitValue()
            } onCancel: {
                prefetch.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            guard case .loaded(let memories) = outcome else {
                if self.coordinator.connectionID == expected {
                    self.injectedMemoryState = .failed
                }
                return
            }
            self.cacheMemories(memories, from: prefetch)
            let approved = memories.filter(\.approved)
            guard self.coordinator.connectionID == expected else { return }
            if approved.isEmpty {
                self.injectedMemories = []
                self.injectedMemoryState = .loaded(0)
                return
            }
            self.recordKnownMemories(approved)
            if self.sessionStartedConnectionID == expected {
                await self.injectMemories(approved, connectionID: expected)
            } else {
                self.pendingInjectedMemories = approved
            }
        }
    }

    func flushPendingMemories(connectionID expected: Int) async {
        guard coordinator.connectionID == expected, !pendingInjectedMemories.isEmpty else { return }
        let queued = pendingInjectedMemories
        pendingInjectedMemories = []
        await injectMemories(queued, connectionID: expected)
    }

    private func injectMemories(_ memories: [CallInstructionAssembler.MemoryNote], connectionID expected: Int) async {
        guard coordinator.connectionID == expected else { return }
        let batches = Self.memoryInjectionBatches(memories)
        guard !batches.isEmpty else {
            injectedMemoryState = .loaded(injectedMemories.count)
            return
        }
        var deliveredAny = false
        for batch in batches {
            guard coordinator.connectionID == expected, !Task.isCancelled else { return }
            let sent: Bool
            if let loop = activeBridgeCall?.screenControl {
                sent = await loop.appendMemory(batch.text)
            } else {
                sent = await (transport as? SkydiveTransport)?.sendText(batch.text, connectionID: expected) ?? false
            }
            guard coordinator.connectionID == expected, !Task.isCancelled else { return }
            if sent {
                deliveredAny = true
                injectedMemories.append(contentsOf: batch.notes)
                injectedMemoryState = .loaded(injectedMemories.count)
            }
        }
        if !deliveredAny && injectedMemories.isEmpty {
            injectedMemoryState = .failed
        }
    }

    nonisolated static let lateMemoryPrefix = "[배경 기억 동기화 — 대답하지 말고 참고 사실로만 활용]\n"

    nonisolated static func memoryInjectionChunks(
        _ memories: [CallInstructionAssembler.MemoryNote], maxBytes: Int = 3_800
    ) -> [String] {
        memoryInjectionBatches(memories, maxBytes: maxBytes).map(\.text)
    }

    nonisolated static func memoryInjectionBatches(
        _ memories: [CallInstructionAssembler.MemoryNote], maxBytes: Int = 3_800
    ) -> [(text: String, notes: [CallInstructionAssembler.MemoryNote])] {
        let items: [(line: String, item: CallInstructionAssembler.MemoryNote)] = memories.filter(\.approved).compactMap { note in
            let trimmed = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return ("- " + trimmed, note)
        }
        return chunkedMemoryBatches(header: lateMemoryPrefix, items: items, maxBytes: maxBytes).map {
            (text: $0.text, notes: $0.items)
        }
    }

    nonisolated static func chunkedMemoryBatches<T>(
        header: String,
        items: [(line: String, item: T)],
        maxBytes: Int = 3_800
    ) -> [(text: String, items: [T])] {
        let headerBytes = header.utf8.count
        guard maxBytes > headerBytes, !items.isEmpty else { return [] }

        var batches = [(text: String, items: [T])]()
        var current = ""
        var currentItems = [T]()

        func flush() {
            if !current.isEmpty {
                batches.append((current, currentItems))
                current = ""
                currentItems = []
            }
        }

        for entry in items {
            if headerBytes + entry.line.utf8.count > maxBytes {
                flush()
                var pieces = [String]()
                var piece = header
                for character in entry.line {
                    let s = String(character)
                    if piece.utf8.count + s.utf8.count > maxBytes {
                        if piece != header {
                            pieces.append(piece)
                            piece = header
                        }
                    }
                    if piece.utf8.count + s.utf8.count <= maxBytes {
                        piece += s
                    }
                }
                if piece != header {
                    pieces.append(piece)
                }
                for (index, part) in pieces.enumerated() {
                    let delivered = index == pieces.count - 1 ? [entry.item] : []
                    batches.append((part, delivered))
                }
                continue
            }
            if current.isEmpty {
                current = header + entry.line
                currentItems = [entry.item]
            } else if current.utf8.count + 1 + entry.line.utf8.count <= maxBytes {
                current += "\n" + entry.line
                currentItems.append(entry.item)
            } else {
                flush()
                current = header + entry.line
                currentItems = [entry.item]
            }
        }
        flush()
        return batches
    }
}
