import SwiftUI

struct TintedButtonStyle: PrimitiveButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let destructive = configuration.role == .destructive
        Button(role: configuration.role, action: configuration.trigger) {
            configuration.label
                .foregroundStyle(!isEnabled ? Color.secondary : destructive ? .dangerText : .accentText)
        }
        .buttonStyle(.bordered)
        .tint(destructive ? .dangerFill : .accentFill)
    }
}
