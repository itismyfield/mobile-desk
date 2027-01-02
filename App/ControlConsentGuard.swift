import Foundation

enum ControlConsentGuard {
    enum State: Sendable, Equatable {
        case disarmed
        case armed(grantID: UUID, summary: String, expiresAt: ContinuousClock.Instant, routeRequired: Bool)
    }

    static let noDeadline = ContinuousClock.now + .nanoseconds(Int64.max)
}

struct ControlKey: Sendable, Equatable {
    let rawValue: String
    static let escape = Self(rawValue: "escape")
    static let left = Self(rawValue: "left")
    static let right = Self(rawValue: "right")
    static let up = Self(rawValue: "up")
    static let down = Self(rawValue: "down")
    static let spotlight = Self(rawValue: "spotlight")
    static let appSwitcher = Self(rawValue: "app_switcher")
}

enum ControlSettingsScreen: String, CaseIterable, Sendable {
    case bluetooth, wifi, cellular, hotspot, battery, display, sounds, notifications, focus, general, storage
    case softwareUpdate = "software_update"
    case about, accessibility, location, wallpaper
    case controlCenter = "control_center"
    case siri, root, appearance

    static let receiver = ControlTarget(appName: "설정", bundleID: "com.apple.Preferences")
    static let supportedNames = allCases.map(\.rawValue).joined(separator: ", ")
}

enum ControlStep: Sendable, Equatable {
    case tap(x: Double, y: Double)
    case swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, durationMilliseconds: Int)
    case drag(fromX: Double, fromY: Double, toX: Double, toY: Double, durationMilliseconds: Int)
    case typeText(text: String, field: String)
    case enter(field: String)
    case delete(count: Int, field: String)
    case home
    case key(ControlKey)
    case longPress(x: Double, y: Double, durationMilliseconds: Int)
    case openApp(name: String, bundleID: String?)
    case openURL(url: String, receiverName: String, receiverBundleID: String?)
    case openSetting(ControlSettingsScreen)
    case wait(milliseconds: Int)
    case press(names: [String])
}

struct ControlTarget: Sendable, Hashable {
    let appName: String
    let bundleID: String?

    var isResolved: Bool {
        appName.contains { !$0.isWhitespace } && bundleID?.contains { !$0.isWhitespace } == true
    }
}

struct ControlStepEnvelope: Sendable, Equatable {
    let id: UUID
    let step: ControlStep
}

enum ControlBlockReason: Sendable, Equatable {
    case notArmed, expired, cancelled, driverFailed
    case invalidRequest, unsupportedVersion, unsupported
    case duplicateStep, routeLost, trustRejected, identityUnverified, identityMismatch, deliveryUncertain
    case textUnconfirmed, nameNotUnique
}

enum ControlDeliveryOutcome: String, Codable, Sendable, Equatable {
    case notSent = "not_sent"
    case accepted
    case submitted
    case failed
    case uncertain
}

struct ControlStepDelivery: Sendable, Equatable {
    let stepID: UUID
    let outcome: ControlDeliveryOutcome
    let reason: ControlBlockReason?
    var detail: String? = nil
}

enum ControlEffect: String, Codable, Sendable, Equatable {
    case confirmed
    case unconfirmed
    case notChecked = "not_checked"
}

struct ControlExecutionReport: Sendable, Equatable {
    let executedSteps: Int
    let stoppedStepID: UUID?
    let lastDelivery: ControlStepDelivery?
    let effect: ControlEffect
    let screenRevision: Int?
}

enum ControlExecutionResult: Sendable, Equatable {
    case completed(ControlExecutionReport)
    case blocked(reason: ControlBlockReason, report: ControlExecutionReport)
}

extension ControlStep {
    var isWait: Bool {
        if case .wait = self { return true }
        return false
    }

    var duration: Duration {
        switch self {
        case .wait(let ms), .longPress(_, _, let ms), .drag(_, _, _, _, let ms), .swipe(_, _, _, _, let ms): .milliseconds(ms)
        default: .zero
        }
    }

    var destination: ControlTarget? {
        switch self {
        case .openApp(let name, let id?), .openURL(_, let name, let id?): ControlTarget(appName: name, bundleID: id)
        case .openSetting: ControlSettingsScreen.receiver
        default: nil
        }
    }

    var isValid: Bool {
        func unit(_ v: Double) -> Bool { v.isFinite && (0...1).contains(v) }
        func label(_ s: String) -> Bool { s.contains { !$0.isWhitespace } }
        switch self {
        case .longPress(let x, let y, let ms): return unit(x) && unit(y) && ms > 0
        case .tap(let x, let y): return unit(x) && unit(y)
        case .swipe(let x, let y, let u, let v, let ms), .drag(let x, let y, let u, let v, let ms):
            return [x, y, u, v].allSatisfy(unit) && (x != u || y != v) && ms > 0
        case .typeText(let text, let field):
            return label(field) && !text.isEmpty && text.utf8.count <= 4096 &&
                text.unicodeScalars.allSatisfy {
                    ($0.value >= 0x20 && $0.value != 0x7F && !(0x80...0x9F).contains($0.value)) ||
                        $0 == "\n" || $0 == "\t"
                }
        case .enter(let field): return label(field)
        case .delete(let count, let field): return count > 0 && label(field)
        case .openApp(let name, _): return label(name)
        case .openURL(let url, let name, _):
            guard label(name), url.hasPrefix("https:" + "/" + "/"), !url.contains(where: { $0.isWhitespace }),
                  url.rangeOfCharacter(from: .controlCharacters) == nil,
                  let parts = URLComponents(string: url), parts.url != nil, parts.host?.isEmpty == false,
                  parts.user == nil, parts.password == nil else { return false }
            return true
        case .wait(let ms): return ms > 0
        case .press(let names):
            return !names.isEmpty && names.allSatisfy {
                label($0) && $0.rangeOfCharacter(from: .controlCharacters) == nil
            }
        case .home, .key, .openSetting: return true
        }
    }

    static func validRequest(_ steps: [Self]) -> Bool {
        !steps.isEmpty && steps.allSatisfy(\.isValid)
    }
}

extension ControlExecutionResult {
    static func rejected(_ reason: ControlBlockReason) -> Self {
        .blocked(reason: reason, report: .init(
            executedSteps: 0, stoppedStepID: nil, lastDelivery: nil, effect: .notChecked, screenRevision: nil
        ))
    }
}
