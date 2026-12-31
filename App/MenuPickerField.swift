import SwiftUI

struct MenuPickerField<Options: View>: View {
    let title: LocalizedStringKey
    @Binding var selection: String
    let value: Text
    @ViewBuilder let options: Options

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).accessibilityHidden(true)
                menu(alignment: .leading)
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(title).accessibilityHidden(true)
                Spacer(minLength: 0)
                menu(alignment: .trailing)
            }
        }
    }

    private func menu(alignment: TextAlignment) -> some View {
        Menu {
            Picker(title, selection: $selection) { options }
                .pickerStyle(.inline)
        } label: {
            HStack(spacing: 6) {
                value
                    .multilineTextAlignment(alignment)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(title))
        .accessibilityValue(value)
    }
}
