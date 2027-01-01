import SwiftUI

@MainActor
struct ControlApprovalSheet: View {
    let runtime: CallRuntime
    let request: CallRuntime.Question

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private typealias AnswerState = SwiftUI.State<Set<UUID>>
    private typealias HeightState = SwiftUI.State<CGFloat>
    @AnswerState private var answered: Set<UUID> = []
    @HeightState private var measuredHeight: CGFloat = 240

    private var sheetDetents: Set<PresentationDetent> {
        if dynamicTypeSize.isAccessibilitySize {
            return [.large]
        }
        return [.height(min(max(measuredHeight, 200), 460)), .medium, .large]
    }

    var body: some View {
        VStack(spacing: 16) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Label("controlApprovalTitle", systemImage: "hand.raised.fill")
                        .font(CardFont.title)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: request.text)
                        .font(CardFont.body)
                        .lineSpacing(CardFont.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { contentHeight in
                    if !dynamicTypeSize.isAccessibilitySize, contentHeight > 0 {
                        measuredHeight = contentHeight + 124
                    }
                }
            }
            .id(request.id)
            .scrollIndicators(.visible)
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: dynamicTypeSize.isAccessibilitySize ? .infinity : nil)

            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 10))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                Button { respond(false) } label: {
                    Text("notificationDeny")
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(TintedButtonStyle())
                .accessibilityIdentifier("approvalDenyButton")

                Button { respond(true) } label: {
                    Text("notificationAllow")
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(.accentFill)
                .accessibilityIdentifier("approvalAllowButton")
            }
            .font(CardFont.label)
            .disabled(answered.contains(request.id))
            .animation(AppMotion.resolve(AppMotion.press, reduceMotion: reduceMotion), value: answered)
        }
        .padding(20)
        .interactiveDismissDisabled()
        .presentationDetents(sheetDetents)
        .presentationDragIndicator(.visible)
    }

    private func respond(_ allow: Bool) {
        guard answered.insert(request.id).inserted else { return }
        let allowed = runtime.respond(to: request.id, allow: allow, userInitiated: true)
        if allow {
            AppHaptics.shared.finished(allowed)
        } else {
            AppHaptics.shared.tapFeedback()
        }
    }
}
