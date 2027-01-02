import SwiftUI

extension ShapeStyle where Self == Color {
    static var secondaryText: Color { .desk(light: 0x5F5F66, dark: 0xAEAEB6) }
    static var accentText: Color { .desk(light: 0x0055B8, dark: 0x5AB0FF) }
    static var successText: Color { .desk(light: 0x1B7332, dark: 0x30D158) }
    static var warningText: Color { .desk(light: 0x9A4F00, dark: 0xFF9F2E) }
    static var dangerText: Color { .desk(light: 0xC4161C, dark: 0xFF7A75) }
    static var activeText: Color { .desk(light: 0x006E75, dark: 0x40C8D8) }

    static var accentFill: Color { .desk(light: 0x005FCC, dark: 0x005FCC) }
    static var successFill: Color { .desk(light: 0x1B7332, dark: 0x1B7332) }
    static var warningFill: Color { .desk(light: 0x9A4F00, dark: 0x9A4F00) }
    static var dangerFill: Color { .desk(light: 0xC4161C, dark: 0xC4161C) }
    static var activeFill: Color { .desk(light: 0x006E75, dark: 0x006E75) }
    static var selectedSegmentFill: Color { .desk(light: 0xFFFFFF, dark: 0x6C6C70) }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(
            red: Double(rgb >> 16 & 0xFF) / 255,
            green: Double(rgb >> 8 & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255
        )
    }

    static func desk(light: UInt32, dark: UInt32) -> Color {
        #if os(iOS)
        Color(uiColor: UIColor { UIColor(Color(rgb: $0.userInterfaceStyle == .dark ? dark : light)) })
        #else
        Color(rgb: light)
        #endif
    }
}
