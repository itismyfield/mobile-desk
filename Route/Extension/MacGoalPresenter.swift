import Foundation
#if canImport(UserNotifications)
@preconcurrency import UserNotifications
#endif
#if canImport(os)
import os
#endif

enum MacGoalDeliveryResult: Sendable, Equatable {
    case delivered
    case failed(String)
}

enum MacGoalSanitizer {
    static let maxCharacters = 120
    static let maxUTF8Bytes = 240
    private static let bareCodePattern = try? NSRegularExpression(pattern: "^\\d{4,8}$")

    static func sanitize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if isSensitive(trimmed) { return nil }
        let flattened = trimmed
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let filteredScalars = flattened.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        }
        let cleaned = String(String.UnicodeScalarView(filteredScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !isSensitive(cleaned) else { return nil }
        var end = cleaned.startIndex
        var chars = 0
        var bytes = 0
        for ch in cleaned {
            let size = String(ch).utf8.count
            if chars + 1 > maxCharacters || bytes + size > maxUTF8Bytes { break }
            chars += 1
            bytes += size
            end = cleaned.index(after: end)
        }
        let bounded = String(cleaned[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        return bounded.isEmpty ? nil : bounded
    }

    static func isSensitive(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        if let bareCodePattern, bareCodePattern.firstMatch(in: text, range: range) != nil {
            return true
        }
        return SensitiveTextFilter.containsSensitiveData(text)
    }
}

protocol MacGoalPresenting: Sendable {
    func apply(_ event: ProxyGoalEvent) -> MacGoalDeliveryResult
    func clear()
}

struct MacGoalNotificationPayload: Sendable, Equatable {
    let identifier: String
    let categoryIdentifier: String
    let title: String
    let body: String
    let silent: Bool
    let passive: Bool
    let userInfo: [String: String]
}

protocol MacGoalNotificationSink: Sendable {
    func ensureStopCategory(categoryIdentifier: String, stopActionIdentifier: String, stopTitle: String)
    func post(_ payload: MacGoalNotificationPayload) -> MacGoalDeliveryResult
    func remove(identifier: String)
}

final class NotificationMacGoalPresenter: MacGoalPresenting {
    private let sink: any MacGoalNotificationSink
    private let isKorean: @Sendable () -> Bool

    init(
        sink: any MacGoalNotificationSink,
        isKorean: @escaping @Sendable () -> Bool = {
            Locale.preferredLanguages.first?.hasPrefix("ko") == true
        }
    ) {
        self.sink = sink
        self.isKorean = isKorean
    }

    func apply(_ event: ProxyGoalEvent) -> MacGoalDeliveryResult {
        switch event.action {
        case "clear":
            clear()
            return .delivered
        case "set":
            let korean = isKorean()
            let agent = MacGoalSanitizer.sanitize(event.agent)
            let withoutTask = agent != nil && event.goal.isEmpty
            guard let goal = withoutTask
                ? (korean ? "화면 조작 중" : "Controlling the screen")
                : MacGoalSanitizer.sanitize(event.goal)
            else {
                return .failed("sensitive_goal")
            }
            sink.ensureStopCategory(
                categoryIdentifier: MacGoalNotification.category,
                stopActionIdentifier: MacGoalNotification.stopAction,
                stopTitle: korean ? "멈추기" : "Stop"
            )
            let payload = MacGoalNotificationPayload(
                identifier: MacGoalNotification.identifier,
                categoryIdentifier: MacGoalNotification.category,
                title: agent ?? (korean ? "집 에이전트" : "Mac Agent"),
                body: goal,
                silent: true,
                passive: event.isUpdate,
                userInfo: ["kind": MacGoalNotification.kind, MacGoalNotification.turn: event.turn]
            )
            return sink.post(payload)
        default:
            return .failed("invalid_goal_action")
        }
    }

    func clear() {
        sink.remove(identifier: MacGoalNotification.identifier)
    }
}

#if canImport(UserNotifications) && canImport(os)
final class SystemMacGoalNotificationSink: MacGoalNotificationSink {
    func ensureStopCategory(categoryIdentifier: String, stopActionIdentifier: String, stopTitle: String) {
        let center = UNUserNotificationCenter.current()
        let semaphore = DispatchSemaphore(value: 0)
        let stopAction = UNNotificationAction(
            identifier: stopActionIdentifier,
            title: stopTitle,
            options: [.destructive]
        )
        let goalCategory = UNNotificationCategory(
            identifier: categoryIdentifier,
            actions: [stopAction],
            intentIdentifiers: [],
            options: []
        )
        center.getNotificationCategories { existing in
            var merged = existing.filter { $0.identifier != categoryIdentifier }
            merged.insert(goalCategory)
            UNUserNotificationCenter.current().setNotificationCategories(merged)
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + .seconds(2))
    }

    func post(_ payload: MacGoalNotificationPayload) -> MacGoalDeliveryResult {
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = payload.body
        content.sound = payload.silent ? nil : .default
        content.categoryIdentifier = payload.categoryIdentifier
        content.userInfo = payload.userInfo
        content.interruptionLevel = payload.passive ? .passive : .active
        let request = UNNotificationRequest(
            identifier: payload.identifier,
            content: content,
            trigger: nil
        )
        let semaphore = DispatchSemaphore(value: 0)
        let errorLock = OSAllocatedUnfairLock<String?>(initialState: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                errorLock.withLock { $0 = error.localizedDescription }
            }
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + .seconds(5)) == .timedOut {
            remove(identifier: payload.identifier)
            return .failed("notification_timeout")
        }
        if let message = errorLock.withLock({ $0 }) {
            remove(identifier: payload.identifier)
            return .failed(message)
        }
        return .delivered
    }

    func remove(identifier: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }
}

extension NotificationMacGoalPresenter {
    static func system() -> NotificationMacGoalPresenter {
        NotificationMacGoalPresenter(sink: SystemMacGoalNotificationSink())
    }
}
#endif
