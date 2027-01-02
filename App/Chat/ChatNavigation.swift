import Foundation
#if canImport(Observation)
import Observation
#endif

struct ChatNavigationTarget: Equatable, Sendable {
    let agentID: String
    let channelID: String?
}

#if canImport(Observation)
@MainActor
@Observable
final class ChatNavigationRouter {
    var pendingTarget: ChatNavigationTarget?
    @ObservationIgnored var onOpen: (() -> Void)?
    @ObservationIgnored var appendToDraft: (@MainActor (String, ChatNavigationTarget) async -> Bool)?

    func open(agentID: String, channelID: String? = nil) {
        let trimmedAgent = agentID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAgent.isEmpty else { return }
        let trimmedChannel = channelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        onOpen?()
        pendingTarget = ChatNavigationTarget(
            agentID: trimmedAgent,
            channelID: trimmedChannel?.isEmpty == true ? nil : trimmedChannel
        )
    }

    func consume() -> ChatNavigationTarget? {
        defer { pendingTarget = nil }
        return pendingTarget
    }
}
#endif
