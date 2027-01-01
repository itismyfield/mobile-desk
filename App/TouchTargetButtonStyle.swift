import SwiftUI

struct TouchTargetButtonStyle<Base: PrimitiveButtonStyle>: PrimitiveButtonStyle {
    private let base: Base

    init(_ base: Base) {
        self.base = base
    }

    func makeBody(configuration: Configuration) -> some View {
        Button(configuration)
            .buttonStyle(base)
            .background {
                Color.clear
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: configuration.trigger)
            }
    }
}
