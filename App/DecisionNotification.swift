import Foundation
@preconcurrency import UserNotifications

extension ProxyNotificationRequest {
    static let decisionKind = "decision"
    static let identifierPrefix = "mobileDesk.ext."

    func failed(reason: String, hint: String) -> Self {
        Self(
            id: id, kind: kind, agentID: agentID, channelID: channelID,
            title: title, body: reason + "\n" + hint, options: options
        )
    }

    var categoryIdentifier: String? {
        kind == Self.decisionKind && options?.isEmpty == false ? NotificationCategories.decisionPrefix + id : nil
    }

    var category: UNNotificationCategory? {
        guard let categoryIdentifier, let options else { return nil }
        return UNNotificationCategory(
            identifier: categoryIdentifier,
            actions: options.map {
                UNNotificationAction(
                    identifier: NotificationCategories.optionPrefix + String($0.ordinal), title: $0.label, options: []
                )
            },
            intentIdentifiers: [],
            options: []
        )
    }

    var content: UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = [
            "agent_id": agentID,
            "channel_id": channelID,
            "kind": kind,
            "notification_id": id,
            "options": (options ?? []).map { ["ordinal": $0.ordinal, "label": $0.label] as [String: Any] }
        ]
        if let categoryIdentifier { content.categoryIdentifier = categoryIdentifier }
        return content
    }

    init?(decision content: UNNotificationContent) {
        let info = content.userInfo
        guard info["kind"] as? String == Self.decisionKind,
              let id = info["notification_id"] as? String, !id.isEmpty else { return nil }
        self.init(
            id: id,
            kind: Self.decisionKind,
            agentID: info["agent_id"] as? String ?? "",
            channelID: info["channel_id"] as? String ?? "",
            title: content.title,
            body: content.body,
            options: (info["options"] as? [[String: Any]])?.compactMap {
                guard let ordinal = $0["ordinal"] as? Int, let label = $0["label"] as? String else { return nil }
                return NotificationOption(ordinal: ordinal, label: label)
            }
        )
    }

    func post(_ completion: @escaping @Sendable ((any Error)?) -> Void) {
        let request = UNNotificationRequest(
            identifier: Self.identifierPrefix + (id.isEmpty ? UUID().uuidString : id), content: content, trigger: nil
        )
        guard let category else {
            UNUserNotificationCenter.current().add(request, withCompletionHandler: completion)
            return
        }
        NotificationCategories.register([category]) {
            UNUserNotificationCenter.current().add(request, withCompletionHandler: completion)
        }
    }
}

enum NotificationCategories {
    static let decisionPrefix = "mobileDesk.decision."
    static let optionPrefix = "mobileDesk.decision.option."

    static func ordinal(action: String) -> Int? {
        action.hasPrefix(optionPrefix) ? Int(action.dropFirst(optionPrefix.count)) : nil
    }

    static func merged(
        _ existing: Set<UNNotificationCategory>,
        adding: [UNNotificationCategory],
        keepingDecisionsOf delivered: Set<String>? = nil
    ) -> Set<UNNotificationCategory> {
        let replaced = Set(adding.map(\.identifier))
        return existing.filter { category in
            guard !replaced.contains(category.identifier) else { return false }
            guard let delivered, category.identifier.hasPrefix(decisionPrefix) else { return true }
            let id = category.identifier.dropFirst(decisionPrefix.count)
            return delivered.contains(ProxyNotificationRequest.identifierPrefix + id)
        }.union(adding)
    }

    static func register(
        _ adding: [UNNotificationCategory], droppingRemovedDecisions: Bool = false,
        completion: @escaping @Sendable () -> Void = {}
    ) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationCategories { existing in
            guard droppingRemovedDecisions else {
                center.setNotificationCategories(merged(existing, adding: adding))
                completion()
                return
            }
            center.getDeliveredNotifications { delivered in
                center.setNotificationCategories(merged(
                    existing, adding: adding, keepingDecisionsOf: Set(delivered.map(\.request.identifier))
                ))
                completion()
            }
        }
    }
}
