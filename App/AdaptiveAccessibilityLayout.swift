import SwiftUI

struct AdaptiveAccessibilityStack<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let horizontalAlignment: VerticalAlignment
    let verticalAlignment: HorizontalAlignment
    let horizontalSpacing: CGFloat?
    let verticalSpacing: CGFloat?
    @ViewBuilder let content: () -> Content

    init(
        horizontalAlignment: VerticalAlignment = .center,
        verticalAlignment: HorizontalAlignment = .leading,
        horizontalSpacing: CGFloat? = nil,
        verticalSpacing: CGFloat? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.horizontalAlignment = horizontalAlignment
        self.verticalAlignment = verticalAlignment
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
        self.content = content
    }

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: verticalAlignment, spacing: verticalSpacing ?? horizontalSpacing) {
                content()
            }
        } else {
            HStack(alignment: horizontalAlignment, spacing: horizontalSpacing) {
                content()
            }
        }
    }
}
