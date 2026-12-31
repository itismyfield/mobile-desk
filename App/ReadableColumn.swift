import SwiftUI

struct ReadableColumn: ViewModifier {
    static let maxWidth: CGFloat = 740
    static let inset: CGFloat = 16

    @State private var width: CGFloat = 0

    private var margin: CGFloat? {
        width > Self.maxWidth ? (width - Self.maxWidth) / 2 + Self.inset : nil
    }

    func body(content: Content) -> some View {
        content
            .contentMargins(.horizontal, margin, for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}
