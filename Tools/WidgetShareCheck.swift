import Foundation
import UniformTypeIdentifiers

@main
enum WidgetShareCheck {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    @MainActor
    static func main() async throws {
        var checks = 0
        func check(_ passed: Bool, _ name: String) throws {
            guard passed else { throw Failure(description: name) }
            checks += 1
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-share-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharedWidgetStore(directory: root, isShared: true)

        try check(store.loadSnapshot() == nil, "missing snapshot is empty")
        try check(store.controlAgent() == nil, "no agent is using the phone")
        store.saveControlAgent(.init(name: "비서", turn: "a1"))
        try check(store.controlAgent() == .init(name: "비서", turn: "a1"), "agent using the phone")
        store.saveControlAgent(nil)
        try check(store.controlAgent() == nil, "agent name is removed")
        try check(store.pendingHandoffs().isEmpty, "missing queue is empty")

        let updatedAt = Date(timeIntervalSince1970: 1_798_706_681)
        let items = (1...5).map {
            SharedStatusItem(id: "\($0)", agentID: "agent-a", channelID: "c1", agentName: "에이전트",
                             title: "  배포할까요?\n확인  ", state: .waiting)
        }
        let snapshot = SharedAgentStatusSnapshot(
            grantVersion: "grant-1",
            agents: [SharedAgentEntry(id: "agent-a", name: "에이전트", channelID: "c1")],
            unreadCount: 7, pendingDecisionCount: 5, workingCount: 2, updatedAt: updatedAt, items: items
        )
        try store.saveSnapshot(snapshot)
        try check(store.loadSnapshot() == snapshot, "snapshot round trip")
        try check(snapshot.updatedAtKST == "2026-12-31T17:44:41+09:00", "timestamp stored in KST")
        try check(snapshot.updatedAt == updatedAt, "timestamp decodes to the same instant")
        try check(snapshot.topItems.map(\.id) == ["1", "2", "3"], "top items limited in order")
        try check(snapshot.topItems[0].title == "배포할까요? 확인", "title flattened")
        try check(snapshot.updatedLabel(at: updatedAt.addingTimeInterval(60)) == "17:44", "same-day label")
        try check(snapshot.updatedLabel(at: updatedAt.addingTimeInterval(86_400)) == "12/31 17:44", "older label")
        try check(!snapshot.isStale(at: snapshot.staleDate.addingTimeInterval(-1)), "fresh before the limit")
        try check(snapshot.isStale(at: snapshot.staleDate), "stale at the limit")

        let emptySnapshot = SharedAgentStatusSnapshot(
            grantVersion: "grant-1", agents: [], unreadCount: 0, pendingDecisionCount: 0, workingCount: 0, updatedAt: updatedAt, items: []
        )
        try store.saveSnapshot(emptySnapshot)
        try check(store.loadSnapshot() == emptySnapshot, "newer snapshot replaces the previous one")
        try Data("broken".utf8).write(to: root.appendingPathComponent("status.json"))
        try check(store.loadSnapshot() == nil, "corrupt snapshot is empty")

        func item(_ id: String, age: TimeInterval, delivery: SharedHandoffItem.Delivery = .draft,
                  attachments: [SharedAttachment] = []) -> SharedHandoffItem {
            SharedHandoffItem(
                id: id, grantVersion: "grant-1", createdAt: updatedAt.addingTimeInterval(-age), agentID: "agent-a", channelID: "c1",
                agentName: "에이전트", text: "본문", url: "https://example.org/a", note: " 요약해 줘 ",
                attachments: attachments, delivery: delivery
            )
        }

        let attachment = SharedAttachment(filename: "report.pdf", storedName: "file-0", mimeType: "application/pdf")
        let staged = try store.makeStagingDirectory(id: "newer")
        try Data("pdf".utf8).write(to: staged.appendingPathComponent(attachment.storedName))
        try check(store.pendingHandoffs().isEmpty, "staged files stay out of the queue")
        let newer = item("newer", age: 0, delivery: .sendOnOpen, attachments: [attachment])
        let older = item("older", age: 60)
        try store.enqueue(newer)
        try store.enqueue(older)
        try check(store.pendingHandoffs() == [older, newer], "queue round trip in creation order")
        try check(try Data(contentsOf: store.attachmentURL(attachment, in: newer)) == Data("pdf".utf8), "attachment kept")
        try store.removeHandoff(id: older.id)
        try check(store.pendingHandoffs() == [newer], "consumed item leaves the rest")
        try store.removeHandoff(id: newer.id)
        try check(store.pendingHandoffs().isEmpty, "queue drained")
        try check(!FileManager.default.fileExists(atPath: store.attachmentURL(attachment, in: newer).path), "attachment removed")

        let abandoned = try store.makeStagingDirectory(id: "abandoned")
        store.discardStaging(olderThan: .distantPast)
        try check(FileManager.default.fileExists(atPath: abandoned.path), "recent staging kept")
        store.discardStaging(olderThan: .distantFuture)
        try check(!FileManager.default.fileExists(atPath: abandoned.path), "old staging removed")

        try check(older.messageText == "요약해 줘\n\n본문\n\nhttps://example.org/a", "note, text and link combined")
        let linkInText = SharedHandoffItem(
            id: "link", grantVersion: "grant-1", createdAt: updatedAt, agentID: "a", channelID: nil, agentName: "a",
            text: "보기 https://example.org/a", url: "https://example.org/a", note: nil, attachments: [], delivery: .draft
        )
        try check(linkInText.messageText == "보기 https://example.org/a", "link not repeated")
        try check(SharedHandoffItem.mergedDraft(existing: "쓰던 글", adding: "공유") == "쓰던 글\n\n공유", "unsent text kept")
        try check(SharedHandoffItem.mergedDraft(existing: " \n", adding: "공유") == "공유", "blank draft replaced")
        try check(SharedHandoffItem.mergedDraft(existing: "쓰던 글", adding: "") == "쓰던 글", "empty share ignored")

        for link in [SharedWidgetLink.catchUp, .agent(id: "a&b=1", channelID: "채널"), .agent(id: "a", channelID: nil)] {
            try check(SharedWidgetLink(url: link.url) == link, "link round trip")
        }
        for raw in ["https://agent?id=a", "mobiledesk://agent", "mobiledesk://other"] {
            try check(SharedWidgetLink(url: URL(string: raw)!) == nil, "unknown link rejected")
        }
        try checkUnchangedSnapshot(root: root.appendingPathComponent("unchanged"), check: check)
        try await checkBackgroundRefresh(root: root.appendingPathComponent("background"), check: check)
        try await checkSessionCleanup(root: root.appendingPathComponent("session"), check: check)
        try await checkDelivery(root: root.appendingPathComponent("delivery"), check: check)
        try await checkShareCancellation(root: root.appendingPathComponent("share"), check: check)
        try checkWidgetPrivacy(check: check)
        try checkNotificationUpdates(root: root.appendingPathComponent("notification", isDirectory: true), check: check)
        print("build/widget-share-check passed (\(checks) checks)")
    }

    @MainActor
    private final class Composer {
        var text = "쓰던 글"
        var saves = false
    }

    private typealias Check = (Bool, String) throws -> Void

    private static func handoff(
        _ id: String, grant: String = "grant-1", agentID: String = "alpha", channelID: String? = "c1",
        text: String = "공유", order: TimeInterval = 0, delivery: SharedHandoffItem.Delivery = .draft
    ) -> SharedHandoffItem {
        SharedHandoffItem(
            id: id, grantVersion: grant, createdAt: Date(timeIntervalSince1970: order), agentID: agentID,
            channelID: channelID, agentName: "알파", text: text, url: nil, note: nil, attachments: [], delivery: delivery
        )
    }

    private static func pair(_ bridge: BridgeLocalStore, grant: String, channels: [String] = ["c1", "c2"]) async throws {
        try await bridge.update { state in
            state.bridgeURL = "https://mac.example.ts.net:8446"
            state.grantVersion = grant
            state.agents = [BridgeAgent(id: "alpha", name: "Alpha", channels: channels.map {
                BridgeAgentChannel(id: $0, name: "channel-\($0)", provider: "claude")
            })]
        }
    }

    private static func offlineClient(_ bridge: BridgeLocalStore) -> BridgeClient {
        BridgeClient(store: bridge, keyStore: InMemoryBridgeKeyStore(), transport: { _ in throw URLError(.notConnectedToInternet) })
    }

    private static func checkUnchangedSnapshot(root: URL, check: Check) throws {
        let store = SharedWidgetStore(directory: root, isShared: true)
        let start = Date(timeIntervalSince1970: 1_798_706_681)
        func status(pending: Int = 1, grant: String = "grant-1", after: TimeInterval) -> SharedAgentStatusSnapshot {
            SharedAgentStatusSnapshot(
                grantVersion: grant, agents: [SharedAgentEntry(id: "alpha", name: "알파", channelID: "c1")],
                unreadCount: 0, pendingDecisionCount: pending, workingCount: 0,
                updatedAt: start.addingTimeInterval(after), items: []
            )
        }
        let window = SharedAgentStatusSnapshot.staleInterval / 2
        try check(store.saveSnapshot(status(after: 0)), "first status is written")
        try check(try !store.saveSnapshot(status(after: 0)), "identical status is not written again")
        try check(try !store.saveSnapshot(status(after: window - 1)), "same values soon after are not written again")
        try check(store.loadSnapshot()?.updatedAt == start, "skipped write keeps the stored time")
        try check(store.saveSnapshot(status(pending: 2, after: 60)), "changed count is written at once")
        try check(store.saveSnapshot(status(pending: 2, grant: "grant-2", after: 61)), "another pairing is written at once")
        try check(store.saveSnapshot(status(pending: 2, grant: "grant-2", after: 61 + window)),
                  "same values move the time forward before it looks out of date")
    }

    private actor RequestLog {
        private(set) var paths: [String] = []
        func add(_ path: String) { paths.append(path) }
    }

    @MainActor
    private static func checkBackgroundRefresh(root: URL, check: Check) async throws {
        let bridge = BridgeLocalStore(directory: root.appendingPathComponent("bridge"))
        try await pair(bridge, grant: "grant-1")
        let paired = await bridge.current()
        do {
            _ = try await offlineClient(bridge).fetchCatchUp()
            throw Failure(description: "offline refresh must fail")
        } catch let error as BridgeError {
            try check(error.isTransportOffline, "unreachable Mac is recognised")
        }
        try check(await bridge.current() == paired, "unreachable Mac leaves the saved values alone")

        let log = RequestLog()
        let revoked = BridgeClient(store: bridge, keyStore: InMemoryBridgeKeyStore(), transport: { request in
            await log.add(request.url!.path)
            return (Data(#"{"error":"unauthorized"}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        })
        for _ in 1...2 {
            _ = try? await revoked.fetchCatchUp()
        }
        try check(await log.paths == ["/api/mobile/v1/catchup"], "nothing is asked after access is revoked")
        let cleared = await bridge.current()
        try check(cleared.grantVersion == nil && cleared.agents.isEmpty, "revoked access clears the saved agents")
    }

    @MainActor
    private static func checkSessionCleanup(root: URL, check: Check) async throws {
        let store = SharedWidgetStore(directory: root.appendingPathComponent("shared"), isShared: true)
        let bridge = BridgeLocalStore(directory: root.appendingPathComponent("bridge"))
        let client = offlineClient(bridge)
        let inbox = SharedHandoffInbox(store: store)
        let router = ChatNavigationRouter()
        let synced = Date(timeIntervalSince1970: 1_798_706_681)
        let fresh = synced.addingTimeInterval(60)

        try check(store.syncDate(latest: nil, grantVersion: "grant-1") == nil, "never synced has no timestamp")
        try store.saveSnapshot(SharedAgentStatusSnapshot(
            grantVersion: "grant-1", agents: [], unreadCount: 0, pendingDecisionCount: 0, workingCount: 0,
            updatedAt: synced, items: []
        ))
        try check(store.syncDate(latest: nil, grantVersion: "grant-1") == synced, "failed refresh keeps the last sync")
        try check(store.syncDate(latest: fresh, grantVersion: "grant-1") == fresh, "successful refresh advances the sync")
        try check(store.syncDate(latest: nil, grantVersion: "grant-2") == nil, "another pairing's sync is not reused")

        try await pair(bridge, grant: "grant-1")
        try store.enqueue(handoff("queued"))
        _ = try store.makeStagingDirectory(id: "staged")
        let (cleared, continuation) = AsyncStream.makeStream(of: Void.self)
        let observer = NotificationCenter.default.addObserver(forName: .bridgeGrantCleared, object: nil, queue: nil) { _ in
            continuation.yield()
            continuation.finish()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        await client.clearLocalSession()
        for await _ in cleared { inbox.clear() }
        try check(!FileManager.default.fileExists(atPath: store.directory.path), "revocation clears every shared file")

        try await pair(bridge, grant: "grant-2")
        try store.enqueue(handoff("old", grant: "grant-1"))
        try store.enqueue(handoff("current", grant: "grant-2", text: "새 공유", order: 1))
        await inbox.consume(client: client, router: router)
        try check(await client.draft(agentID: "alpha", channelID: "c1") == "새 공유", "only the active pairing is delivered")
        try check(store.pendingHandoffs().isEmpty, "old pairing's item is discarded")
    }

    @MainActor
    private static func checkDelivery(root: URL, check: Check) async throws {
        let store = SharedWidgetStore(directory: root.appendingPathComponent("shared"), isShared: true)
        let bridgeDirectory = root.appendingPathComponent("bridge")
        let bridge = BridgeLocalStore(directory: bridgeDirectory)
        let client = offlineClient(bridge)
        let inbox = SharedHandoffInbox(store: store)
        let router = ChatNavigationRouter()
        try await pair(bridge, grant: "grant-1")

        for delivery in [SharedHandoffItem.Delivery.draft, .sendOnOpen] {
            try store.enqueue(handoff("gone", channelID: "removed", delivery: delivery))
            await inbox.consume(client: client, router: router)
            try check(inbox.presentedFailure?.channels.map(\.id) == ["c1", "c2"], "missing channel offers the remaining ones")
            try check(store.pendingHandoffs().map(\.id) == ["gone"], "item is held")
            try check(await client.draft(agentID: "alpha", channelID: "c1").isEmpty && router.pendingTarget == nil, "no fallback delivery")
            guard let failure = inbox.presentedFailure else { throw Failure(description: "missing failure") }
            if delivery == .sendOnOpen {
                inbox.delete(failure)
            } else {
                inbox.redirect(failure, to: "c2")
                await inbox.consume(client: client, router: router)
                try check(await client.draft(agentID: "alpha", channelID: "c2") == "공유", "chosen channel receives the item")
                try check(router.consume()?.channelID == "c2", "chosen channel opens")
            }
            try check(store.pendingHandoffs().isEmpty && inbox.presentedFailure == nil, "choice resolves the item")
        }

        try store.enqueue(handoff("disk", text: "보존"))
        try FileManager.default.removeItem(at: bridgeDirectory)
        try Data().write(to: bridgeDirectory)
        try check(await client.setDraft("쓰던 글", agentID: "alpha", channelID: "c1") == false, "failed write is reported")
        await inbox.consume(client: client, router: router)
        try check(store.pendingHandoffs().map(\.id) == ["disk"], "failed write keeps the item")
        try check(inbox.presentedFailure?.id == "disk", "failed write is shown")
        try FileManager.default.removeItem(at: bridgeDirectory)
        inbox.dismissFailure()
        inbox.retryDeferredOnNextOpen()
        await inbox.consume(client: client, router: router)
        try check(store.pendingHandoffs().isEmpty, "durable write releases the item")
        let reloaded = await BridgeLocalStore(directory: bridgeDirectory).current()
        try check(reloaded.draftsByConversation["c1"] == "쓰던 글\n\n보존", "retry is on disk exactly once")

        await client.setDraft("보낸 글", agentID: "alpha", channelID: "c1")
        try store.enqueue(handoff("concurrent", text: "나중 글"))
        await inbox.consume(client: client, router: router)
        await client.updateDraft(agentID: "alpha", channelID: "c1") { BridgeClient.draftAfterSending("보낸 글", from: $0) }
        try check(await client.draft(agentID: "alpha", channelID: "c1") == "나중 글", "finished send keeps the shared text")
        try check(BridgeClient.draftAfterSending("보낸 글", from: " 보낸 글\n") == "", "exact sent text is cleared")
        try check(BridgeClient.draftAfterSending("보낸 글", from: "다른 글") == "다른 글", "unrelated draft is kept")
        try check(BridgeClient.draftAfterSending("", from: "나중 글") == "나중 글", "attachment-only send keeps text")

        let composer = Composer()
        router.appendToDraft = { addition, _ in
            composer.text = SharedHandoffItem.mergedDraft(existing: composer.text, adding: addition)
            return composer.saves
        }
        try store.enqueue(handoff("composer", text: "공유 글"))
        await inbox.consume(client: client, router: router)
        try check(store.pendingHandoffs().count == 1, "unsaved composer keeps the item")
        composer.saves = true
        inbox.dismissFailure()
        inbox.retryDeferredOnNextOpen()
        await inbox.consume(client: client, router: router)
        try check(composer.text == "쓰던 글\n\n공유 글" && store.pendingHandoffs().isEmpty, "open composer owns the merge")

        for index in 1...3 {
            try store.enqueue(handoff("failed-\(index)", agentID: "missing", order: TimeInterval(index)))
        }
        await inbox.consume(client: client, router: router)
        inbox.retryDeferredOnNextOpen()
        await inbox.consume(client: client, router: router)
        var shown: [String] = []
        while let failure = inbox.presentedFailure {
            shown.append(failure.id)
            if failure.id == "failed-2" { inbox.dismissFailure() } else { inbox.delete(failure) }
            inbox.presentNextFailure()
        }
        try check(shown == ["failed-1", "failed-2", "failed-3"], "every failure is shown once in order")
        try check(store.pendingHandoffs().map(\.id) == ["failed-2"], "each choice applies to its own item")
    }

    @MainActor
    private static func checkShareCancellation(root: URL, check: Check) async throws {
        let store = SharedWidgetStore(directory: root, isShared: true)
        try store.saveSnapshot(SharedAgentStatusSnapshot(
            grantVersion: "grant-1", agents: [SharedAgentEntry(id: "alpha", name: "알파", channelID: "c1")],
            unreadCount: 0, pendingDecisionCount: 0, workingCount: 0, updatedAt: Date(), items: []
        ))
        func provider(_ onLoad: @escaping @Sendable () async -> Void) -> NSItemProvider {
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
                Task {
                    await onLoad()
                    completion(Data("png".utf8), nil)
                }
                return nil
            }
            return provider
        }
        func stagedCount() -> Int {
            let staging = root.appendingPathComponent("staging")
            return (try? FileManager.default.contentsOfDirectory(atPath: staging.path).count) ?? 0
        }

        let model = ShareModel(store: store)
        var cancelled = false
        model.onCancel = { cancelled = true }
        let shared = NSExtensionItem()
        shared.attachments = [
            provider {},
            provider { await MainActor.run { model.cancel() } },
            provider {}
        ]
        await model.start([shared]).value
        try check(cancelled && model.phase == .loading, "cancel stops loading")
        try check(model.attachments.count + model.skippedCount <= 2, "later attachments are not loaded")
        try check(stagedCount() == 0, "cancel leaves no staged files")

        let saved = ShareModel(store: store)
        let single = NSExtensionItem()
        single.attachments = [provider {}]
        await saved.start([single]).value
        try check(saved.phase == .ready && saved.attachments.count == 1 && stagedCount() == 1, "uncancelled share still loads")
        saved.save(.sendOnOpen)
        try check(store.pendingHandoffs().map(\.grantVersion) == ["grant-1"], "share is tagged with its pairing")

        let bigFile = root.appendingPathComponent("share-11mb.bin")
        let bigChunk = Data(repeating: 0x33, count: 1024 * 1024)
        FileManager.default.createFile(atPath: bigFile.path, contents: nil)
        let handle = try FileHandle(forWritingTo: bigFile)
        for _ in 0..<11 {
            try handle.write(contentsOf: bigChunk)
        }
        try handle.close()
        let bigProvider = NSItemProvider()
        bigProvider.registerFileRepresentation(forTypeIdentifier: UTType.data.identifier, fileOptions: [], visibility: .all) { completion in
            completion(bigFile, false, nil)
            return nil
        }
        let manyModel = ShareModel(store: store)
        let manyItem = NSExtensionItem()
        manyItem.attachments = [bigProvider] + (0..<6).map { _ in provider {} }
        await manyModel.start([manyItem]).value
        try check(
            manyModel.phase == .ready && manyModel.attachments.count == 7 && manyModel.skippedCount == 0,
            "share accepts >5 files and >10MB file without skipping"
        )
        manyModel.cancel()
        try await checkDirectShareDelivery(root: root.appendingPathComponent("direct", isDirectory: true), check: check)
    }

    private final class MockShareDirectSender: ShareDirectSending, @unchecked Sendable {
        private let lock = NSLock()
        private var responses: [ShareDirectSendResult]
        private(set) var sentItemIDs: [String] = []
        private(set) var sentBridgeURLs: [String] = []
        private(set) var sentAttachmentCounts: [Int] = []

        init(_ responses: [ShareDirectSendResult]) {
            self.responses = responses
        }

        func send(
            item: SharedHandoffItem,
            bridgeURL: String,
            attachmentURLs: [String: URL]
        ) async -> ShareDirectSendResult {
            lock.withLock {
                sentItemIDs.append(item.id)
                sentBridgeURLs.append(bridgeURL)
                sentAttachmentCounts.append(attachmentURLs.count)
                return responses.isEmpty ? .delivered : responses.removeFirst()
            }
        }
    }

    private static func checkNotificationUpdates(root: URL, check: Check) throws {
        let store = SharedWidgetStore(directory: root, isShared: true)
        func notify(_ id: String, _ kind: String, agent: String = "alpha", title: String = "Alpha: 배포할까요?") -> Bool {
            store.recordNotification(id: id, kind: kind, agentID: agent, title: title)
        }
        try check(!notify("decision:1", "decision"), "no widget data before the app saved a status")

        let updatedAt = Date(timeIntervalSince1970: 1_798_706_681)
        func status(unread: Int = 2, waiting: Int = 1, knownIDs: [String]?, after: TimeInterval = 0) -> SharedAgentStatusSnapshot {
            SharedAgentStatusSnapshot(
                grantVersion: "grant-1", agents: [SharedAgentEntry(id: "alpha", name: "Alpha", channelID: "c1")],
                unreadCount: unread, pendingDecisionCount: waiting, workingCount: 1, updatedAt: updatedAt.addingTimeInterval(after),
                items: [
                    SharedStatusItem(id: "decision:0", agentID: "alpha", channelID: "c1", agentName: "Alpha", title: "이전 질문", state: .waiting),
                    SharedStatusItem(id: "working-alpha", agentID: "alpha", channelID: "c1", agentName: "Alpha", title: "", state: .working)
                ],
                knownIDs: knownIDs
            )
        }
        try store.saveSnapshot(status(knownIDs: nil))
        try check(!notify("decision:1", "decision"), "a status without card numbers is left alone")

        try check(!store.saveSnapshot(status(knownIDs: ["decision:0", "routine:0"], after: 60)), "card numbers alone do not redraw the widget")
        try check(store.loadSnapshot()?.updatedAt == updatedAt, "card numbers alone keep the shown time")
        try check(!notify("routine:0", "completed"), "a card that the app already has is not counted again")
        try check(!notify("decision:9", "decision", agent: "unknown") && !notify("file", "taildrop"), "other notifications do not change the widget")

        try check(notify("decision:1", "decision"), "a question updates the widget")
        try check(!notify("decision:1", "decision"), "a repeated notification is counted once")
        var saved = store.loadSnapshot()!
        try check(saved.unreadCount == 3 && saved.pendingDecisionCount == 2, "a question counts as new and waiting")
        try check(saved.topItems.map(\.id) == ["decision:1", "decision:0", "working-alpha"], "a new question comes first")
        try check(saved.topItems[0].title == "배포할까요?" && saved.topItems[0].channelID == "c1", "the agent name is not repeated in the title")
        try check(saved.updatedAt == updatedAt, "the time of the last full update stays")

        try check(notify("routine:1", "failed", title: "백업"), "a failure updates the widget")
        saved = store.loadSnapshot()!
        try check(saved.topItems.map(\.id) == ["decision:1", "decision:0", "routine:1"] && saved.topItems[2].state == .failed,
                  "a failure comes after questions")
        try check(notify("routine:2", "completed"), "a finished task updates the widget")
        saved = store.loadSnapshot()!
        try check(saved.unreadCount == 5 && saved.pendingDecisionCount == 2 && saved.topItems.count == 3, "a finished task only counts as new")

        try check(store.saveSnapshot(status(unread: 0, waiting: 0, knownIDs: ["decision:1"])), "the app replaces the counts")
        try check(store.loadSnapshot()?.unreadCount == 0, "the app has the last word")
    }

    @MainActor
    private static func checkDirectShareDelivery(root: URL, check: Check) async throws {
        let store = SharedWidgetStore(directory: root, isShared: true)
        let snapshot = SharedAgentStatusSnapshot(
            grantVersion: "grant-direct",
            bridgeURL: "https://bridge.example:8446",
            agents: [SharedAgentEntry(id: "alpha", name: "Alpha", channelID: "c1")],
            unreadCount: 0,
            pendingDecisionCount: 0,
            workingCount: 0,
            updatedAt: Date(),
            items: []
        )
        try store.saveSnapshot(snapshot)

        func makeItem(_ text: String) -> NSExtensionItem {
            let item = NSExtensionItem()
            item.attributedContentText = NSAttributedString(string: text)
            let p = NSItemProvider()
            p.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { cb in
                cb(Data("img".utf8), nil)
                return nil
            }
            item.attachments = [p]
            return item
        }

        let okSender = MockShareDirectSender([.delivered])
        let okModel = ShareModel(store: store, directSender: okSender)
        var finished = false
        okModel.onFinish = { finished = true }
        await okModel.start([makeItem("hello direct")]).value
        try check(okSender.sentItemIDs.isEmpty, "nothing sent before tapping Send")
        await okModel.sendNow()?.value
        try check(finished && okSender.sentItemIDs.count == 1 && okSender.sentAttachmentCounts == [1], "direct send delivers text and attachment")
        try check(store.pendingHandoffs().isEmpty, "direct send does not queue handoff")

        let offlineSender = MockShareDirectSender([.offlineFallback])
        let offlineModel = ShareModel(store: store, directSender: offlineSender)
        var offlineFinished = false
        offlineModel.onFinish = { offlineFinished = true }
        await offlineModel.start([makeItem("hello offline")]).value
        await offlineModel.sendNow()?.value
        try check(offlineModel.phase == .queuedOffline && !offlineFinished, "offline fallback explains queuing before closing")
        let queued = store.pendingHandoffs()
        try check(queued.count == 1 && queued[0].id == offlineSender.sentItemIDs.first, "offline queue reuses exact origin id")
        offlineModel.dismissAfterQueue()
        try check(offlineFinished, "dismissing queuedOffline calls onFinish")
        try store.removeHandoff(id: queued[0].id)

        let retrySender = MockShareDirectSender([.failed, .delivered])
        let retryModel = ShareModel(store: store, directSender: retrySender)
        var retryFinished = false
        retryModel.onFinish = { retryFinished = true }
        await retryModel.start([makeItem("hello retry")]).value
        await retryModel.sendNow()?.value
        try check(retryModel.sendFailed && !retryFinished, "transient failure keeps sheet open for retry")
        await retryModel.sendNow()?.value
        try check(retryFinished && retrySender.sentItemIDs.count == 2 && retrySender.sentItemIDs[0] == retrySender.sentItemIDs[1], "retry reuses exact same originID to avoid duplicates")

        let revokedSender = MockShareDirectSender([.revoked])
        let revokedModel = ShareModel(store: store, directSender: revokedSender)
        var revokedFinished = false
        revokedModel.onFinish = { revokedFinished = true }
        await revokedModel.start([makeItem("hello revoked")]).value
        await revokedModel.sendNow()?.value
        try check(revokedModel.phase == .revoked && !revokedFinished, "revoked explains why and never reports success")
        try check(store.loadSnapshot() == nil && store.pendingHandoffs().isEmpty, "revoked clears stale shared data")

        let newerSnapshot = SharedAgentStatusSnapshot(
            grantVersion: "grant-newer",
            bridgeURL: "https://bridge.example:8446",
            agents: [SharedAgentEntry(id: "alpha", name: "Alpha", channelID: "c1")],
            unreadCount: 0,
            pendingDecisionCount: 0,
            workingCount: 0,
            updatedAt: Date(),
            items: []
        )
        try store.saveSnapshot(newerSnapshot)
        store.clear(matchingGrantVersion: "grant-direct")
        try check(store.loadSnapshot()?.grantVersion == "grant-newer", "revoking an older grant must not wipe a newer pairing")
    }

    private static func checkWidgetPrivacy(check: Check) throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Widgets/AgentStatusWidget.swift"),
            encoding: .utf8
        )
        try check(source.contains("showsTopItem: renderingMode != .vibrant"),
                  "the small widget on the iPad Lock Screen must hide agent names")
        guard let first = source.range(of: "private var circular: some View"),
              let last = source.range(of: "private struct StatusSummaryColumn") else {
            throw Failure(description: "missing accessory views")
        }
        try check(!source[first.upperBound..<last.lowerBound].contains("topItems"),
                  "Lock Screen accessories must not render agent names or message titles")
        let rows = source.components(separatedBy: "item.stateText").dropFirst()
        try check(rows.count == 2, "both Home Screen agent rows are covered")
        for row in rows {
            let lines = row.components(separatedBy: "} else {")[0].components(separatedBy: ".accessibilityElement")[0]
            try check(lines.contains(".privacySensitive()"), "agent row is privacy sensitive")
        }
    }
}
