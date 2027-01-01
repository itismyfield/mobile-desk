import SwiftUI

@MainActor
@Observable
final class Conversation {
    let agentID: String
    let channelID: String?
    @ObservationIgnored let conversations: Conversations

    var messages: [BridgeMessage] = []
    var nextBefore: String?
    var loading = false
    var loadingOlder = false
    var draft = ""
    var attachments: [BridgeAttachmentPayload] = []
    var sending = false
    var waitingForReply = false
    var stoppingReply = false
    var startingNewConversation = false
    var changingModel = false
    var settings: BridgeConversationSettings?
    var modelChoice: ModelChoice?
    var notice: LocalizedStringKey? {
        didSet {
            if !isClosed { conversations.notice = nil }
        }
    }
    @ObservationIgnored private(set) var isClosed = false
    @ObservationIgnored var endedTurns = 0
    @ObservationIgnored var awaitedTurn: BridgePendingTurn?
    @ObservationIgnored var sendTask: Task<Void, Never>?
    @ObservationIgnored var replyWait: Task<Void, Never>?
    @ObservationIgnored var settingsWork: Task<Void, Never>?
    @ObservationIgnored private var draftSave: Task<Void, Never>?
    @ObservationIgnored private var askedPages = 0
    @ObservationIgnored private var shownPage = 0

    init(agentID: String, channelID: String?, conversations: Conversations) {
        self.agentID = agentID
        self.channelID = channelID
        self.conversations = conversations
    }

    var client: BridgeClient { conversations.client }
    var key: String { BridgeClient.conversationKey(agentID: agentID, channelID: channelID) }
    var isBlank: Bool { agentID.isEmpty }
    var screens: [ChatModel] { conversations.screens(showing: self) }
    var isShown: Bool { !screens.isEmpty }

    var pendingTurns: [BridgePendingTurn] {
        conversations.cachedSnapshot.pendingTurns.filter { $0.conversationKey == key }
    }

    var isWorking: Bool {
        settings?.activeTurn == true || (waitingForReply && !pendingTurns.isEmpty)
    }

    var currentModel: String? {
        if let settings { return settings.model }
        return messages.last(where: { $0.role == "assistant" && !($0.model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) })?.model
    }

    var availableModels: [String] {
        if let settings, !settings.availableModels.isEmpty {
            return settings.availableModels
        }
        guard let current = currentModel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !current.isEmpty,
              current.caseInsensitiveCompare("default") != .orderedSame else {
            return ["default"]
        }
        return ["default", current]
    }

    func joinSavedMessages() {
        let saved = conversations.cachedSnapshot.messagesByAgent[key] ?? []
        if let first = saved.first {
            let start = messages.firstIndex { $0.id == first.id && $0.createdAt == first.createdAt }
            if start == nil { nextBefore = nil }
            apply(messages[..<(start ?? 0)] + saved)
        } else {
            apply(messages)
        }
        waitingForReply = !pendingTurns.isEmpty
    }

    func loadNewest(for screen: ChatModel?, keepsPosition: Bool = true) async throws {
        guard let page = try await newestPage() else { return }
        show(page, for: screen, keepsPosition: keepsPosition)
    }

    func newestPage() async throws -> BridgeMessagesPage? {
        askedPages += 1
        let number = askedPages
        let page = try await client.fetchMessages(agentID: agentID, channelID: channelID)
        guard number > shownPage else { return nil }
        shownPage = number
        return page
    }

    func show(_ page: BridgeMessagesPage, for screen: ChatModel? = nil, keepsPosition: Bool = true) {
        let reply = awaitedTurn?.reply(in: page.messages)
        let isNew = !messages.contains { $0.id == reply?.id }
        let start = messages.firstIndex {
            $0.id == page.messages.first?.id
                && (page.nextBefore == nil || $0.createdAt == page.messages.first?.createdAt)
        } ?? 0
        let older = messages[..<start]
        if older.isEmpty || nextBefore == nil || page.nextBefore == nil {
            nextBefore = page.nextBefore
        }
        apply(older + page.messages, movingToNewest: keepsPosition ? nil : screen)
        if let reply, isNew {
            screens.first { $0 !== screen }?.onEvent(.replyArrived(reply.text))
        }
    }

    func apply(_ loaded: [BridgeMessage], movingToNewest screen: ChatModel? = nil) {
        let updated = withPendingMessages(loaded)
        let wasEmpty = messages.isEmpty
        let keepsOldest = updated.contains { $0.id == messages.first?.id }
        let newest = updated.last { $0.role == "assistant" }?.id
        let hasNewReply = newest != nil && newest != messages.last { $0.role == "assistant" }?.id

        messages = updated

        if hasNewReply, settings?.activeTurn == true {
            settings = settings?.withoutActiveTurn
        }
        for shown in screens {
            shown.messagesChanged(
                hasNewReply: hasNewReply, wasEmpty: wasEmpty, keepsPosition: keepsOldest && shown !== screen
            )
        }
    }

    func withPendingMessages(_ loaded: [BridgeMessage]) -> [BridgeMessage] {
        var combined = loaded
        for pending in pendingTurns {
            let hasUser = combined.contains { msg in
                msg.role == "user" && (msg.id == pending.userMessage.id
                    || (pending.turnID != nil && msg.turnID == pending.turnID))
            }
            if !hasUser {
                combined.append(pending.userMessage)
            }
        }
        return combined
    }

    func refresh(for screen: ChatModel, keepsPosition: Bool = true) async {
        let grant = conversations.grantVersion
        loading = true
        notice = nil
        defer { loading = false }
        do {
            try await loadNewest(for: screen, keepsPosition: keepsPosition)
            conversations.offlineCache = false
        } catch BridgeError.unauthorized {
            await conversations.deny(since: grant)
        } catch BridgeError.forbidden, BridgeError.notFound {
            lose()
            conversations.offlineCache = false
        } catch where Self.isCancellation(error) {
        } catch {
            conversations.offlineCache = Self.isTransportOffline(error)
            if !conversations.offlineCache {
                notice = Self.noticeForHTTPError(error)
            }
        }
    }

    func loadOlder(for screen: ChatModel) -> Task<Void, Never>? {
        guard let cursor = nextBefore, !cursor.isEmpty, !loadingOlder, !conversations.offlineCache else { return nil }
        let first = messages.first?.id
        let grant = conversations.grantVersion
        loadingOlder = true
        return Task { [weak screen] in
            defer { loadingOlder = false }
            do {
                let page = try await client.fetchMessages(agentID: agentID, before: cursor, channelID: channelID)
                guard nextBefore == cursor else { return }
                let existingIDs = Set(messages.map(\.id))
                let olderIDs = Set(page.messages.map(\.id))
                nextBefore = page.nextBefore
                if !olderIDs.isSubset(of: existingIDs) {
                    let start = messages.firstIndex { olderIDs.contains($0.id) } ?? 0
                    messages = messages[..<start] + page.messages + messages[start...].filter { !olderIDs.contains($0.id) }
                    for shown in screens {
                        shown.olderMessagesAdded(above: shown === screen ? first : nil)
                    }
                }
                screen?.onEvent(.sent)
            } catch BridgeError.unauthorized {
                screen?.onEvent(.sendFailed)
                await conversations.deny(since: grant)
            } catch BridgeError.forbidden, BridgeError.notFound {
                guard !isClosed else { return }
                screen?.onEvent(.sendFailed)
                lose()
            } catch where Self.isCancellation(error) {
            } catch {
                screen?.onEvent(.sendFailed)
                if Self.isTransportOffline(error) {
                    conversations.offlineCache = true
                } else {
                    notice = Self.noticeForHTTPError(error)
                }
            }
        }
    }

    func markLatestReplyRead() {
        guard !conversations.isDemo, !isBlank,
              let latest = messages.last(where: { $0.role == "assistant" }),
              conversations.cachedSnapshot.lastReadMessageIDByConversation[key] != latest.id else { return }
        Task {
            await client.markConversationRead(messageID: latest.id, agentID: agentID, channelID: channelID)
        }
    }

    func saveDraftSoon() {
        draftSave?.cancel()
        draftSave = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await client.setDraft(draft, agentID: agentID, channelID: channelID)
            let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = await client.pendingRetry(agentID: agentID, channelID: channelID),
               existing.text != trimmed || (!attachments.isEmpty && existing.attachmentDigests != attachments.map(\.fingerprint)) {
                await client.setPendingRetry(nil, agentID: agentID, channelID: channelID)
            }
        }
    }

    @discardableResult
    func saveDraft() async -> Bool {
        draftSave?.cancel()
        return await client.setDraft(draft, agentID: agentID, channelID: channelID)
    }

    func add(_ attachment: BridgeAttachmentPayload) {
        if isClosed {
            Self.removeStagedFileIfNeeded(attachment.fileURL)
        } else {
            attachments.append(attachment)
        }
    }

    func removeAttachment(id: String) {
        for item in attachments where item.id == id {
            Self.removeStagedFileIfNeeded(item.fileURL)
        }
        attachments.removeAll { $0.id == id }
        Task { await dropRetryIfChanged() }
    }

    func dropRetryIfChanged() async {
        guard let existing = conversations.cachedSnapshot.pendingRetriesByConversation[key] else { return }
        if existing.text != draft.trimmingCharacters(in: .whitespacesAndNewlines)
            || existing.attachmentDigests != attachments.map(\.fingerprint) {
            await client.setPendingRetry(nil, agentID: agentID, channelID: channelID)
        }
    }

    func pauseIfUnseen() {
        guard !isShown else { return }
        replyWait?.cancel()
        replyWait = nil
        awaitedTurn = nil
        settingsWork?.cancel()
        settingsWork = nil
    }

    func stopWaiting() {
        replyWait?.cancel()
        replyWait = nil
        awaitedTurn = nil
        waitingForReply = false
    }

    func lose() {
        stopWaiting()
        draftSave?.cancel()
        shownPage = askedPages
        messages = []
        nextBefore = nil
        draft = ""
        removeAttachments()
        for screen in screens {
            screen.conversationEmptied()
        }
        notice = "bridgeSelectedAgentUnavailable"
    }

    func close() {
        isClosed = true
        stopWaiting()
        draftSave?.cancel()
        settingsWork?.cancel()
        removeAttachments()
    }

    private func removeAttachments() {
        for item in attachments {
            Self.removeStagedFileIfNeeded(item.fileURL)
        }
        attachments = []
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    static func isTransportOffline(_ error: Error) -> Bool {
        if let bridgeError = error as? BridgeError {
            return bridgeError.isTransportOffline
        }
        if let urlError = error as? URLError, urlError.code != .cancelled {
            return true
        }
        return false
    }

    static func noticeForHTTPError(_ error: Error) -> LocalizedStringKey {
        guard let bridgeError = error as? BridgeError else {
            return "chatServerErrorNotice"
        }
        switch bridgeError {
        case .rateLimited:
            return "bridgeRateLimited"
        case .notFound:
            return "bridgeSelectedAgentUnavailable"
        case .conflict:
            return "bridgeSendConflict"
        case .payloadTooLarge:
            return "chatAttachmentPayloadTooLarge"
        case .invalidInput:
            return "bridgeSendInvalid"
        default:
            return "chatServerErrorNotice"
        }
    }

    nonisolated static func removeStagedFileIfNeeded(_ url: URL?) {
        guard let url else { return }
        let stagedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MobileDeskAttachments", isDirectory: true)
            .standardizedFileURL.path
        if url.standardizedFileURL.path.hasPrefix(stagedRoot) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
