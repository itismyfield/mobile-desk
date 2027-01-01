import SwiftUI

extension Color {
    init(cardRGB rgb: Int) {
        self.init(red: Double(rgb >> 16 & 255) / 255, green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

enum CardFont {
    static let title = Font.headline
    static let label = Font.subheadline.weight(.semibold)
    static let body = Font.subheadline
    static let note = Font.footnote
    static let leading: CGFloat = 3
}

struct CardDisclosureStyle: DisclosureGroupStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion)) { configuration.isExpanded.toggle() }
            } label: {
                HStack {
                    configuration.label
                    Spacer(minLength: 8)
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.forward")
                        .font(.caption.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? Text("card.expanded") : Text("card.collapsed"))
            if configuration.isExpanded { configuration.content }
        }
    }
}

struct CardProseText: View {
    let source: String

    var body: some View {
        let parts = CardProse.parts(source)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(parts.indices, id: \.self) { i in
                let pieces = parts[i].pieces
                let lines = VStack(alignment: .leading, spacing: 0) {
                    ForEach(pieces.indices, id: \.self) { Text(verbatim: pieces[$0].isEmpty ? " " : pieces[$0]) }
                }
                if parts[i].code {
                    lines.font(CardFont.body.monospaced()).frame(maxWidth: .infinity, alignment: .leading).padding(10)
                        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                } else { lines }
            }
        }
    }
}

struct AgentCardView: View {
    let session: AgentCardSession
    var question: String?
    var attachments: [String: Data] = [:]
    let markdown: (String) -> AnyView
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var size
    @State private var modal: CardValue?
    @State private var expanded = [String: Bool]()
    private var card: AgentCardSurface { session.surface }
    private var locked: Bool { session.phase != .live }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if session.card.channelID != session.card.parentChannelID {
                Label("card.thread", systemImage: "number").font(CardFont.note).foregroundStyle(.secondary)
            }
            if let question { markdown(question) }
            component("root")
            status
        }
        .font(CardFont.body)
        .lineSpacing(CardFont.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 10)
        .disclosureGroupStyle(CardDisclosureStyle())
        #if DEBUG && CARD_GALLERY
        .onAppear {
            if GalleryMode.current == "expanded" { expanded["more"] = true }
            if ["sheet", "required"].contains(GalleryMode.current) { modal = card.components["root"] }
        }
        #endif
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .overlay(alignment: .leading) {
            if let root = card.components["root"], let color = Int((root.fields["accentColor"] ?? root["accent_color"]).text) {
                Color(cardRGB: color).frame(width: 4)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.quaternary))
        .frame(maxWidth: 580, alignment: .leading)
        .animation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion), value: session.phase)
        .onChange(of: session.phase) { old, new in
            guard session.pressed, session.notice != .invalid, old == .sending || new == .failed else { return }
            let sent = new == .answered || (new == .live && session.notice == nil && session.card.refused == nil)
            sent ? AppHaptics.shared.replySent() : AppHaptics.shared.replyFailed()
        }
        .onChange(of: session.notice) { _, notice in
            if notice == .invalid { AppHaptics.shared.replyFailed() }
        }
        .environment(\.openURL, OpenURLAction { CardValue.string($0.absoluteString).https == nil ? .discarded : .systemAction })
        .sheet(isPresented: Binding(get: { modal != nil }, set: { if !$0 { modal = nil } })) {
            if let modal { AgentCardForm(session: session, node: modal) }
        }
    }

    @ViewBuilder private var status: some View {
        switch session.phase {
        case .live:
            if let refused = session.card.refused { Text(verbatim: refused) }
            switch session.notice {
            case .invalid: Text("card.invalid").foregroundStyle(.secondary)
            case .changed: Label("card.changed", systemImage: "arrow.triangle.2.circlepath")
            case .off: Text("card.off").foregroundStyle(.secondary)
            case nil: ending
            }
        case .sending: HStack { ProgressView(); Text("card.sending") }
        case .unknown:
            Text("card.unknown")
            action("card.recheck") { await session.recheck() }
        case .answered, .expired, .withdrawn: ending
        case .failed:
            Text("card.failed")
            action("retry") { await session.retry() }
        }
    }

    @ViewBuilder private var ending: some View {
        switch session.ending {
        case .sent: result("card.sent")
        case .discord: result("card.answeredDiscord")
        case .device: result("card.answeredDevice")
        case .answered: result("card.answered")
        case .expired: Label("card.expired", systemImage: "clock")
        case .timedOut: Label("card.permissionExpired", systemImage: "clock")
        case .ended: Label("card.permissionEnded", systemImage: "xmark.circle")
        case .withdrawn: Label("card.withdrawn", systemImage: "xmark.circle")
        case nil: EmptyView()
        }
    }

    private func result(_ key: LocalizedStringKey) -> some View {
        let title = Text(key)
        return Label {
            if let answer = session.answer { Text("\(title) · \(answer)") } else { title }
        } icon: { Image(systemName: "checkmark.circle.fill") }
    }

    private func action(_ title: LocalizedStringKey, _ run: @escaping () async -> Void) -> some View {
        Button(title) { Task { await run() } }
            .buttonStyle(TouchTargetButtonStyle(.automatic)).frame(minHeight: 44).disabled(session.busy)
    }

    private func prose(_ text: String) -> AnyView {
        session.permission ? AnyView(CardProseText(source: text)) : markdown(text)
    }

    private var fallback: some View { Text("card.unsupported").foregroundStyle(.secondary) }

    private func component(_ id: String, _ ancestors: Set<String> = []) -> AnyView {
        guard let node = card.components[id], !ancestors.contains(id) else { return AnyView(fallback) }
        return AnyView(content(node, ancestors.union([id])))
    }

    private func children(_ node: CardValue, _ path: Set<String>) -> some View {
        ForEach(node["children"].items.map(\.text), id: \.self) { component($0, path) }
    }

    private var layout: AnyLayout {
        size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
    }

    @ViewBuilder private func content(_ node: CardValue, _ path: Set<String>) -> some View {
        let text = card.resolve(node["text"]).text
        switch node.kind {
        case "Card", "Column":
            VStack(alignment: .leading, spacing: 12) {
                if node.kind == "Card" && node.id != "root" { Divider() }
                if let title = node.fields["title"] { Text(verbatim: card.resolve(title).text).font(CardFont.title) }
                if node["children"].items.isEmpty { fallback } else { children(node, path) }
            }
        case "Row":
            ViewThatFits(in: .horizontal) {
                HStack(spacing: session.permission ? 40 : nil) { children(node, path) }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading) { children(node, path) }
            }
        case "Header":
            Text(verbatim: text).font(node["size"].text == "1" ? .title3.weight(.semibold) : node["size"].text == "3" ? CardFont.label : CardFont.title).accessibilityAddTraits(.isHeader)
            if node["separator"] == .bool(true) { Divider() }
        case "Text": prose(text).textSelection(.enabled)
        case "Context": Text(verbatim: text).font(CardFont.note).foregroundStyle(.secondary)
        case "Section":
            layout {
                prose(text).frame(maxWidth: .infinity, alignment: .leading)
                image(card.resolve(node["image"]), alt: "").frame(width: 72)
            }
        case "Image": image(card.resolve(node["url"]), alt: card.resolve(node["description"]).text)
        case "Fields":
            ForEach(node["fields"].items.indices, id: \.self) { i in
                let field = node["fields"].items[i]
                layout {
                    Text(verbatim: card.resolve(field["label"]).text).foregroundStyle(.secondary)
                    if !size.isAccessibilitySize { Spacer(minLength: 4) }
                    prose(card.resolve(field["value"]).text)
                }.accessibilityElement(children: .combine)
            }
        case "Table":
            AgentCardTable(headers: card.resolve(node["headers"]).items.map(\.text), rows: card.resolve(node["rows"]).items.map { $0.items.map(\.text) })
        case "List":
            let ordered = node["ordered"] == .bool(true)
            let number = String(node["items"].items.count) + "."
            let actions = node["items"].items.contains { $0.fields["action"] != nil }
            ForEach(node["items"].items.indices, id: \.self) { i in
                let item = node["items"].items[i]
                layout {
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: ordered ? number : "•").hidden()
                            .overlay(alignment: .trailing) { Text(verbatim: ordered ? "\(i + 1)." : "•") }
                            .monospacedDigit().foregroundStyle(.secondary).accessibilityHidden(true)
                        prose(card.resolve(item.fields["text"] ?? item).text)
                    }
                    if let action = item.fields["action"] { component(action.text, path) }
                }.frame(minHeight: actions ? 44 : nil, alignment: .leading)
            }
        case "Details":
            DisclosureGroup(isExpanded: Binding(get: { expanded[node.id] ?? (node["open"] == .bool(true)) }, set: { value in
                expanded[node.id] = value
            })) {
                VStack(alignment: .leading, spacing: 10) {
                    if !text.isEmpty { prose(text) }
                    children(node, path)
                }.frame(maxWidth: .infinity, alignment: .leading)
            } label: { Text(verbatim: card.resolve(node["summary"]).text) }
        case "Divider": Divider()
        case "Button":
            let style = (node.fields["variant"] ?? node["style"]).text
            let button = Button { Task { await session.press(node) } } label: {
                Text(verbatim: card.label(node)).font(CardFont.label).frame(minWidth: 24, minHeight: 30)
            }.disabled(locked)
            Group {
                if ["primary", "success", "danger"].contains(style) {
                    button.buttonStyle(.borderedProminent).tint(style == "danger" ? .red : style == "success" ? .green : .accentColor)
                } else { button.buttonStyle(.bordered) }
            }.padding(.vertical, session.permission ? 8 : 0)
        case "LinkButton":
            if let url = card.resolve(node["url"]).https {
                Link(destination: url) { Label(card.label(node), systemImage: "arrow.up.right").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }.disabled(session.phase == .sending)
            } else { fallback }
        case "Overflow":
            Menu {
                ForEach(node["options"].items.map(\.text), id: \.self) { component($0, path) }
            } label: { Label("card.more", systemImage: "ellipsis.circle").frame(minWidth: 44, minHeight: 44) }.disabled(session.phase == .sending)
        case "ChoicePicker", "Select": AgentCardPicker(session: session, node: node).disabled(locked)
        case "Modal":
            Button { modal = node } label: { Text(verbatim: card.label(node)).font(CardFont.label).frame(minWidth: 24, minHeight: 30) }
                .buttonStyle(.borderedProminent).disabled(locked)
        case "Chart": AgentCardChart(node: node)
        default: fallback
        }
    }

    @ViewBuilder private func image(_ value: CardValue, alt: String) -> some View {
        Group {
            if value.text.hasPrefix("attachment://"), let data = attachments[String(value.text.dropFirst(13))], let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFit()
            } else if let url = value.https {
                AsyncImage(url: url) { phase in
                    if let image = phase.image { image.resizable().scaledToFit() }
                    else if phase.error != nil { Text("card.imageError") }
                    else { ProgressView() }
                }
            } else { Text("card.imageError") }
        }.clipShape(RoundedRectangle(cornerRadius: 10)).accessibilityLabel(Text(verbatim: alt)).accessibilityHidden(alt.isEmpty)
    }
}

struct AgentCardTable: View {
    let headers: [String]
    let rows: [[String]]
    @State private var width: CGFloat = 0
    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 10) {
                GridRow {
                    ForEach(headers.indices, id: \.self) { Text(verbatim: headers[$0]).font(CardFont.note).foregroundStyle(.secondary).fixedSize().frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.isHeader) }
                }
                ForEach(rows.indices, id: \.self) { i in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        ForEach(rows[i].indices, id: \.self) { j in
                            Text(verbatim: rows[i][j]).monospacedDigit().fixedSize().frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityLabel(Text(verbatim: (headers.indices.contains(j) ? headers[j] + ", " : "") + rows[i][j]))
                        }
                    }
                }
            }.font(CardFont.body).padding(.vertical, 6).frame(minWidth: width, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}
