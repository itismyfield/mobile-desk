import SwiftUI

struct CallTaskCardView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let card: CallTaskCardState
    let defaults: UserDefaults?

    private var accentColor: Color {
        switch card.state {
        case .inProgress: .accentText
        case .needsAnswer: .warningText
        case .done: .successText
        case .failed: .dangerText
        case .stopped: .secondaryText
        case .unknown: .warningText
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: card.state.symbolName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(accentColor)
                    .accessibilityHidden(true)
                Text(LocalizedStringKey(card.state.localizationKey))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(accentColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !card.goal.isEmpty {
                Text(verbatim: card.goal)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineSpacing(3)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let reason = card.reason, !reason.isEmpty {
                Text(verbatim: reason)
                    .font(.footnote)
                    .foregroundStyle(card.state == .failed ? .dangerText : .secondaryText)
                    .lineSpacing(3)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            accentColor.opacity(card.state == .needsAnswer || card.state == .failed ? 0.12 : 0.08),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(accentColor.opacity(card.state == .needsAnswer ? 0.45 : 0.18), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(card.accessibilitySummary(defaults: defaults))
        .accessibilityIdentifier("callTaskCard")
    }
}
