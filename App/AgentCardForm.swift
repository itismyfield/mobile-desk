import SwiftUI

struct AgentCardPicker: View {
    let session: AgentCardSession
    let node: CardValue
    var choice: Binding<[String]>?
    @State private var draft: [String]?
    private var card: AgentCardSurface { session.surface }
    private var selected: [String] { choice?.wrappedValue ?? draft ?? card.resolve(node["value"]).items.map(\.text) }
    private var confirm: Bool { choice == nil && node.multiple && node["submitOnSelect"] != .bool(false) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if choice == nil, let label = node.fields["label"] { Text(verbatim: card.resolve(label).text).font(CardFont.label) }
            ForEach(node["options"].items, id: \.selfValue) { option in
                let value = option.selfValue
                let checked = selected.contains(value)
                Button {
                    AppHaptics.shared.selectionChanged()
                    let next = node.multiple ? (checked ? selected.filter { $0 != value } : selected + [value]) : [value]
                    if let choice { choice.wrappedValue = next }
                    else if confirm { draft = next }
                    else { Task { await session.press(node, selection: next) } }
                } label: {
                    HStack {
                        Image(systemName: node.multiple ? (checked ? "checkmark.circle.fill" : "circle") : (checked ? "largecircle.fill.circle" : "circle"))
                            .font(.title3).foregroundStyle(checked ? AnyShapeStyle(Color.accentText) : AnyShapeStyle(.tertiary)).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: card.resolve(option["label"]).text)
                            if let detail = option.fields["description"] { Text(verbatim: card.resolve(detail).text).font(CardFont.note).foregroundStyle(.secondaryText) }
                        }
                    }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(checked ? .isSelected : [])
            }
            if confirm {
                Button("card.submitChoices") {
                    let values = selected
                    draft = nil
                    Task { await session.press(node, selection: values) }
                }.buttonStyle(.borderedProminent).tint(.accentFill).controlSize(.large).disabled(selected.isEmpty)
            }
        }
    }
}

private extension CardValue {
    var selfValue: String { self["value"].text }
}

struct AgentCardForm: View {
    let session: AgentCardSession
    let node: CardValue
    @Environment(\.dismiss) private var dismiss
    @State private var draft: AgentCardDraft

    init(session: AgentCardSession, node: CardValue) {
        self.session = session
        self.node = node
        _draft = State(initialValue: session.draft(node))
    }

    private var valid: Bool {
        var card = session.surface
        return (try? card.activate(node.id, inputs: draft.inputs, choices: draft.choices)) != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                ForEach(node["selections"].items, id: \.id) { field in
                    if let menu = session.surface.components[field["menu"].text] {
                        Section {
                            if node["fields"].items.isEmpty {
                                AgentCardPicker(session: session, node: menu).disabled(session.phase != .live)
                            } else {
                                AgentCardPicker(session: session, node: menu, choice: Binding(
                                    get: { draft.choices[field.id] ?? [] }, set: { draft.choices[field.id] = $0 }
                                ))
                            }
                        } header: {
                            if !node["fields"].items.isEmpty {
                                HStack {
                                    Text(verbatim: session.surface.label(menu))
                                    if field.required && draft.choices[field.id]?.isEmpty != false { Text("card.required").foregroundStyle(.dangerText) }
                                    if !field.required { Text("card.optional") }
                                }
                            }
                        }
                    }
                }
                ForEach(node["fields"].items, id: \.id) { field in
                    let name = session.surface.resolve(field["label"]).text
                    let multiline = field["multiline"] == .bool(true)
                    let numeric = field["type"].text == "number"
                    Section {
                        TextField(name, text: Binding(get: { draft.inputs[field.id] ?? "" }, set: { draft.inputs[field.id] = $0 }), axis: multiline ? .vertical : .horizontal)
                            .lineLimit(multiline ? 3...12 : 1...1).keyboardType(numeric ? .numbersAndPunctuation : .default)
                        if numeric, let raw = draft.inputs[field.id], !raw.isEmpty, CardValue.decimal(raw) == nil {
                            Text("card.number").font(.footnote).foregroundStyle(.dangerText)
                        }
                    } header: {
                        HStack {
                            Text(verbatim: name)
                            if field.required && draft.inputs[field.id]?.isEmpty != false { Text("card.required").foregroundStyle(.dangerText) }
                            if !field.required { Text("card.optional") }
                        }
                    }
                }
            }
            .navigationTitle(session.surface.resolve(node["title"]).text).navigationBarTitleDisplayMode(.inline)
            .onAppear { session.writing = true }
            .onDisappear { session.writing = false }
            .onChange(of: session.phase) { _, phase in if phase != .live { dismiss() } }
            .onChange(of: session.card.revision) { dismiss() }
            .onChange(of: draft) { _, draft in session.drafts[node.id] = draft }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("cancel") { dismiss() }.tint(.primary) }
                ToolbarItem(placement: .confirmationAction) {
                    if !node["fields"].items.isEmpty {
                        Button("send") {
                            dismiss()
                            Task { await session.press(node, inputs: draft.inputs, choices: draft.choices) }
                        }.tint(.primary).disabled(session.phase != .live || !valid)
                    }
                }
            }
        }
    }
}
