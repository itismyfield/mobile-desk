import SwiftUI

struct OpaqueTopBar: ViewModifier {
    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .top, spacing: 0) {
            Divider()
                .background {
                    Color(uiColor: .systemGroupedBackground)
                        .ignoresSafeArea(edges: .top)
                }
        }
    }
}

struct RegularWidthOpaqueTopBar: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    func body(content: Content) -> some View {
        if horizontalSizeClass == .regular {
            content.modifier(OpaqueTopBar())
        } else {
            content
        }
    }
}
