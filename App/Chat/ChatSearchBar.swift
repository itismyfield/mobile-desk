import SwiftUI

struct ChatSearchState: Equatable {
    var isShowing = false
    var query = ""

    var isActive: Bool {
        isShowing && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct ChatSearchBar: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var search: ChatSearchState
    @FocusState.Binding var searchFocused: Bool
    let matchCount: Int

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    input
                    HStack(spacing: 8) {
                        if search.isActive {
                            Text(verbatim: AppStrings.format("chatSearchMatchCountFormat", defaultValue: "%lld found", matchCount))
                                .font(.footnote)
                                .foregroundStyle(.secondaryText)
                                .monospacedDigit()
                                .accessibilityIdentifier("chatSearchCount")
                        }
                        Spacer(minLength: 0)
                        Button {
                            close()
                        } label: {
                            Text("done")
                                .font(.subheadline.weight(.medium))
                                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                                .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("chatSearchDoneButton")
                    }
                }
            } else {
                HStack(spacing: 8) {
                    input
                    if search.isActive {
                        Text(verbatim: AppStrings.format("chatSearchMatchCountFormat", defaultValue: "%lld found", matchCount))
                            .font(.footnote)
                            .foregroundStyle(.secondaryText)
                            .monospacedDigit()
                            .lineLimit(1)
                            .accessibilityIdentifier("chatSearchCount")
                    }
                    Button {
                        close()
                    } label: {
                        Text("done")
                            .font(.subheadline.weight(.medium))
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("chatSearchDoneButton")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Divider()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chatSearchBar")
    }

    private var input: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.footnote)
                .foregroundStyle(.secondaryText)
                .accessibilityHidden(true)
            TextField("chatSearchPlaceholder", text: $search.query)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .submitLabel(.search)
                .focused($searchFocused)
                .accessibilityIdentifier("chatSearchField")
            if !search.query.isEmpty {
                Button {
                    search.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondaryText)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("chatSearchClear"))
                .accessibilityIdentifier("chatSearchClearButton")
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, search.query.isEmpty ? 10 : 0)
        .frame(minHeight: 44)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
                .onTapGesture { searchFocused = true }
        }
    }

    private func close() {
        search = ChatSearchState()
        searchFocused = false
    }
}
