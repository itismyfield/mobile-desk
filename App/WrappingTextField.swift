import SwiftUI

struct WrappingTextField: View {
    let label: LocalizedStringKey
    let placeholder: LocalizedStringKey
    @Binding var text: String
    var focused: FocusState<Bool>.Binding

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .foregroundStyle(.secondaryText)
                    .tint(.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            TextField(label, text: $text, prompt: Text(verbatim: ""), axis: .vertical)
                .accessibilityLabel(label)
                .accessibilityHint(text.isEmpty ? Text(placeholder) : Text(verbatim: ""))
                .focused(focused)
                .onChange(of: text) { _, value in
                    guard value.contains(where: \.isNewline) else { return }
                    text = value.filter { !$0.isNewline }
                    focused.wrappedValue = false
                }
        }
    }
}
