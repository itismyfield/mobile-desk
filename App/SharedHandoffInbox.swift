import Foundation
import Observation

struct SharedHandoffFailure: Equatable, Identifiable {
    let item: SharedHandoffItem
    let channels: [BridgeAgentChannel]

    var id: String { item.id }
}

@MainActor
@Observable
final class SharedHandoffInbox {
    private(set) var presentedFailure: SharedHandoffFailure?
    @ObservationIgnored private var waitingFailures: [SharedHandoffFailure] = []
    @ObservationIgnored private var deferredIDs: Set<String> = []
    @ObservationIgnored private var consuming = false
    @ObservationIgnored private var redirected = false
    @ObservationIgnored let store: SharedWidgetStore

    init(store: SharedWidgetStore = .live()) {
        self.store = store
    }

    func clear() {
        try? store.clear()
        deferredIDs = []
        waitingFailures = []
        presentedFailure = nil
    }

    func retryDeferredOnNextOpen() {
        deferredIDs = []
    }

    func dismissFailure() {
        presentedFailure = nil
    }

    func presentNextFailure() {
        guard presentedFailure == nil, !waitingFailures.isEmpty else { return }
        presentedFailure = waitingFailures.removeFirst()
    }

    func delete(_ failure: SharedHandoffFailure) {
        try? store.removeHandoff(id: failure.id)
        dismissFailure()
    }

    func redirect(_ failure: SharedHandoffFailure, to channelID: String) {
        var item = failure.item
        item.channelID = channelID
        if (try? store.updateHandoff(item)) != nil {
            deferredIDs.remove(item.id)
            redirected = true
        }
        dismissFailure()
    }

    func consume(client: BridgeClient, router: ChatNavigationRouter) async {
        guard !consuming else { return }
        consuming = true
        defer { consuming = false }
        store.discardStaging(olderThan: Date().addingTimeInterval(-24 * 60 * 60))
        var destination: ChatNavigationTarget?
        repeat {
            redirected = false
            for item in store.pendingHandoffs() where !deferredIDs.contains(item.id) {
                if let target = await deliver(item, client: client, router: router) { destination = target }
            }
        } while redirected
        if let destination {
            router.open(agentID: destination.agentID, channelID: destination.channelID)
        }
    }

    private func deliver(
        _ item: SharedHandoffItem,
        client: BridgeClient,
        router: ChatNavigationRouter
    ) async -> ChatNavigationTarget? {
        let bridge = await client.cachedSnapshot()
        guard let grantVersion = bridge.grantVersion else { return nil }
        guard item.grantVersion == grantVersion else {
            try? store.removeHandoff(id: item.id)
            return nil
        }
        guard !bridge.agents.isEmpty else { return nil }
        guard let agent = bridge.agents.first(where: { $0.id == item.agentID }) else {
            report(item)
            return nil
        }
        if let channelID = item.channelID, !agent.channels.contains(where: { $0.id == channelID }) {
            report(item, channels: agent.channels)
            return nil
        }
        let target = ChatNavigationTarget(agentID: agent.id, channelID: item.channelID ?? agent.channels.first?.id)
        let delivered = switch item.delivery {
        case .draft: await addToDraft(item, target: target, client: client, router: router)
        case .sendOnOpen: await send(item, to: target, client: client)
        }
        guard delivered else { return nil }
        try? store.removeHandoff(id: item.id)
        return target
    }

    private func addToDraft(
        _ item: SharedHandoffItem,
        target: ChatNavigationTarget,
        client: BridgeClient,
        router: ChatNavigationRouter
    ) async -> Bool {
        let text = item.messageText
        let saved = if let appendToDraft = router.appendToDraft {
            await appendToDraft(text, target)
        } else {
            await client.updateDraft(agentID: target.agentID, channelID: target.channelID) {
                SharedHandoffItem.mergedDraft(existing: $0, adding: text)
            }
        }
        if !saved { report(item) }
        return saved
    }

    private func send(_ item: SharedHandoffItem, to target: ChatNavigationTarget, client: BridgeClient) async -> Bool {
        do {
            let fileSpecs = item.attachments.map { attachment in
                (attachment.filename, attachment.mimeType, store.attachmentURL(attachment, in: item))
            }
            let attachments = try await Task.detached(priority: .userInitiated) {
                try fileSpecs.map { filename, mimeType, fileURL in
                    try BridgeAttachmentPayload(
                        filename: filename,
                        mimeType: mimeType,
                        fileURL: fileURL
                    )
                }
            }.value
            _ = try await client.sendMessage(
                agentID: target.agentID,
                text: item.messageText,
                originID: item.id,
                channelID: target.channelID,
                attachments: attachments
            )
            return true
        } catch let error as BridgeError {
            switch error {
            case .unreachable, .timedOut, .deliveryUnknown, .rateLimited, .unavailable, .sendFailed,
                 .notPaired, .unauthorized:
                break
            default:
                report(item)
            }
        } catch is URLError {
        } catch {
            report(item)
        }
        return false
    }

    private func report(_ item: SharedHandoffItem, channels: [BridgeAgentChannel] = []) {
        deferredIDs.insert(item.id)
        guard presentedFailure?.id != item.id, !waitingFailures.contains(where: { $0.id == item.id }) else { return }
        waitingFailures.append(SharedHandoffFailure(item: item, channels: channels))
        presentNextFailure()
    }
}
