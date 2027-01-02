import SwiftUI

@MainActor
@Observable
final class ChatScroll {
    static let bottomID = "chat-bottom-sentinel"
    private static let nearBottomTolerance: CGFloat = 48
    private static let settledBottomTolerance: CGFloat = 16

    var isNearBottom = true
    var hasUnreadBelow = false
    var viewportHeight: CGFloat = 0
    private(set) var requestToken = UUID()
    @ObservationIgnored var contentMaxY: CGFloat?
    @ObservationIgnored private(set) var pinningToBottom = false
    @ObservationIgnored private(set) var visibleAnchorMessageID: String?
    @ObservationIgnored private(set) var visibleMessageMidY: [String: CGFloat] = [:]
    @ObservationIgnored private(set) var pendingAnchor: UnitPoint = .bottom
    @ObservationIgnored private(set) var pendingAnimated = true
    @ObservationIgnored private var pendingTarget: String?
    @ObservationIgnored private var settleTask: Task<Void, Never>?

    var isAtBottomOfContent: Bool? {
        guard viewportHeight > 0, let contentMaxY else { return nil }
        return contentMaxY <= viewportHeight + Self.nearBottomTolerance
    }

    var isSettledAtBottom: Bool {
        guard viewportHeight > 0, let contentMaxY else { return false }
        return contentMaxY <= viewportHeight + Self.settledBottomTolerance
    }

    @discardableResult
    func updateViewportHeight(_ newHeight: CGFloat, keepsBottom: Bool) -> Bool {
        let previous = viewportHeight
        let shrank = previous > 0 && newHeight < previous - 8
        let shouldPin = shrank && keepsBottom && (isNearBottom || pinningToBottom)
        viewportHeight = newHeight
        if shouldPin {
            pinningToBottom = true
            isNearBottom = true
            request(to: ChatScroll.bottomID, anchor: .bottom, animated: true)
            return false
        }
        return syncNearBottomFromGeometry()
    }

    @discardableResult
    func updateContentMaxY(_ newMaxY: CGFloat) -> Bool {
        let previous = contentMaxY
        contentMaxY = newMaxY
        if pinningToBottom {
            if isSettledAtBottom {
                pinningToBottom = false
                return syncNearBottomFromGeometry()
            }
            if let previous, newMaxY > previous + 4 {
                pinningToBottom = false
                stopSettling()
                return syncNearBottomFromGeometry()
            }
            return false
        }
        return syncNearBottomFromGeometry()
    }

    func keepBottomOnFocus(canScroll: Bool) {
        guard canScroll, isNearBottom else { return }
        pinningToBottom = true
        request(to: ChatScroll.bottomID, anchor: .bottom, animated: true)
    }

    func finishPinning() {
        guard pinningToBottom else { return }
        pinningToBottom = false
        _ = syncNearBottomFromGeometry()
    }

    @discardableResult
    private func syncNearBottomFromGeometry() -> Bool {
        guard let near = isAtBottomOfContent else { return false }
        if near != isNearBottom {
            isNearBottom = near
        }
        return near
    }

    func request(to targetID: String, anchor: UnitPoint = .bottom, animated: Bool = true) {
        pendingTarget = targetID
        pendingAnchor = anchor
        pendingAnimated = animated
        requestToken = UUID()
    }

    func takePendingTarget() -> String? {
        defer { pendingTarget = nil }
        return pendingTarget
    }

    func settle(_ work: @escaping @MainActor () async -> Void) {
        settleTask?.cancel()
        settleTask = Task { await work() }
    }

    func stopSettling() {
        settleTask?.cancel()
        settleTask = nil
    }

    func resetGeometry() {
        visibleMessageMidY = [:]
        contentMaxY = nil
        pinningToBottom = false
    }

    func setVisible(_ messageID: String, midY: CGFloat?) {
        if let midY {
            visibleMessageMidY[messageID] = midY
        } else if visibleMessageMidY.removeValue(forKey: messageID) == nil {
            return
        }
        guard viewportHeight > 0 else { return }
        let targetY = viewportHeight * 0.5
        visibleAnchorMessageID = visibleMessageMidY.filter { !$0.key.hasPrefix(ChatRow.cardPrefix) }.min { lhs, rhs in
            let dl = abs(lhs.value - targetY)
            let dr = abs(rhs.value - targetY)
            return dl == dr ? lhs.key < rhs.key : dl < dr
        }?.key
    }
}
