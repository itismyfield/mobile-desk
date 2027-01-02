import XCTest

extension XCUIApplication {
    @MainActor
    func drag(to element: XCUIElement, whenMissing direction: CGFloat) {
        let screen = frame
        let offset = element.exists ? screen.midY - element.frame.midY : direction * screen.height
        let limit = screen.height * 0.35
        let start = coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = start.withOffset(CGVector(dx: 0, dy: min(max(offset, -limit), limit)))
        start.press(forDuration: 0, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.1)
    }
}
