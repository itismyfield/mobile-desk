import SwiftUI

struct TouchTargetToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration)
            .toggleStyle(.switch)
            .tint(.green)
            .frame(minWidth: 44, minHeight: 44)
            .background(alignment: .trailing) {
                Color.clear
                    .frame(width: 64)
                    .contentShape(Rectangle())
                    .onTapGesture { configuration.isOn.toggle() }
            }
    }
}
