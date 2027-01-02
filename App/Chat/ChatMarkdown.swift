import SwiftUI

struct MarkdownMessageText: View {
    let source: String
    var font = Font.body

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(MarkdownParser.parseBlocks(source)) { block in
                switch block {
                case .heading(_, let level, let text):
                    inlineMarkdown(text, font: headingFont(level: level))
                        .font(headingFont(level: level))
                        .padding(.top, 4)
                case .bullet(_, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: "•")
                            .font(font)
                            .foregroundStyle(.secondaryText)
                        inlineMarkdown(text, font: font)
                            .font(font)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .numbered(_, let marker, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: marker)
                            .font(font.monospacedDigit())
                            .foregroundStyle(.secondaryText)
                        inlineMarkdown(text, font: font)
                            .font(font)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .code(_, let code):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(verbatim: code)
                            .font(.callout.monospaced())
                            .foregroundStyle(.primary)
                            .padding(10)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                case .table(_, let table):
                    MarkdownTableView(table: table, font: font)
                case .paragraph(_, let text):
                    inlineMarkdown(text, font: font)
                        .font(font)
                }
            }
        }
        .lineSpacing(CardFont.leading)
    }

    private func headingFont(level: Int) -> Font {
        level <= 1 ? .title3.weight(.semibold) : (level == 2 ? .headline : .subheadline.weight(.semibold))
    }

    static func inlineMarkdown(_ text: String, font: Font) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if var parsed = try? AttributedString(markdown: text, options: options) {
            for run in parsed.runs where run.inlinePresentationIntent == .stronglyEmphasized {
                parsed[run.range].inlinePresentationIntent = nil
                parsed[run.range].font = font.weight(.semibold)
            }
            return Text(parsed)
        }
        return Text(verbatim: text)
    }

    private func inlineMarkdown(_ text: String, font: Font) -> Text {
        Self.inlineMarkdown(text, font: font)
    }
}

private struct MarkdownTableView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let table: MarkdownTable
    let font: Font
    @State private var containerWidth: CGFloat = 0

    private var maxCellWidth: CGFloat {
        let available = containerWidth > 0 ? containerWidth - 28 : 240
        if dynamicTypeSize.isAccessibilitySize {
            return max(available, 180)
        }
        return min(max(available * 0.72, 160), 300)
    }

    var body: some View {
        if !table.headers.isEmpty {
            ScrollView(.horizontal) {
                MarkdownTableLayout(
                    columnCount: table.headers.count,
                    rowCount: 1 + table.rows.count,
                    maxCellWidth: maxCellWidth,
                    minTableWidth: containerWidth
                ) {
                    Color(uiColor: .quaternarySystemFill)
                        .accessibilityHidden(true)
                    ForEach(table.headers.indices, id: \.self) { column in
                        cellView(
                            table.headers[column],
                            alignment: table.alignments.indices.contains(column) ? table.alignments[column] : .leading,
                            cellFont: font.weight(.semibold),
                            isHeader: true,
                            headerTitle: nil
                        )
                    }
                    ForEach(table.rows.indices, id: \.self) { row in
                        Rectangle()
                            .fill(row == 0 ? Color(uiColor: .separator) : Color(uiColor: .separator).opacity(0.6))
                            .accessibilityHidden(true)
                        ForEach(table.headers.indices, id: \.self) { column in
                            let text = table.rows[row].indices.contains(column) ? table.rows[row][column] : ""
                            cellView(
                                text,
                                alignment: table.alignments.indices.contains(column) ? table.alignments[column] : .leading,
                                cellFont: font,
                                isHeader: false,
                                headerTitle: table.headers[column]
                            )
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5)
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("markdownTable")
        }
    }

    private func cellView(
        _ text: String,
        alignment: MarkdownTableAlignment,
        cellFont: Font,
        isHeader: Bool,
        headerTitle: String?
    ) -> some View {
        let cellAlignment = swiftUIAlignment(alignment)
        let textAlignment = swiftUITextAlignment(alignment)
        let displayText = text.isEmpty ? " " : text
        let label = accessibilityLabel(for: text, headerTitle: headerTitle)
        return MarkdownMessageText.inlineMarkdown(displayText, font: cellFont)
            .font(cellFont.monospacedDigit())
            .foregroundStyle(.primary)
            .multilineTextAlignment(textAlignment)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: cellAlignment)
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityHidden(label.isEmpty)
            .accessibilityAddTraits(isHeader ? .isHeader : [])
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
    }

    private func accessibilityLabel(for text: String, headerTitle: String?) -> String {
        let value = MarkdownParser.plainInlineText(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let headerTitle else { return value }
        let header = MarkdownParser.plainInlineText(headerTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        if header.isEmpty { return value }
        if value.isEmpty { return header }
        return "\(header), \(value)"
    }

    private func swiftUIAlignment(_ alignment: MarkdownTableAlignment) -> Alignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    private func swiftUITextAlignment(_ alignment: MarkdownTableAlignment) -> TextAlignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}

private struct MarkdownTableLayout: Layout {
    let columnCount: Int
    let rowCount: Int
    let maxCellWidth: CGFloat
    let minTableWidth: CGFloat

    private let headerDividerHeight: CGFloat = 1
    private let rowDividerHeight: CGFloat = 0.5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let metrics = measure(subviews: subviews)
        return CGSize(width: metrics.totalWidth, height: metrics.totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let metrics = measure(subviews: subviews)
        guard columnCount > 0, rowCount > 0, !subviews.isEmpty else { return }

        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: metrics.totalWidth, height: metrics.rowHeights[0])
        )

        var y = bounds.minY
        var index = 1
        for row in 0..<rowCount {
            if row > 0, index < subviews.count {
                let dividerHeight = row == 1 ? headerDividerHeight : rowDividerHeight
                subviews[index].place(
                    at: CGPoint(x: bounds.minX, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: metrics.totalWidth, height: dividerHeight)
                )
                y += dividerHeight
                index += 1
            }
            var x = bounds.minX
            for column in 0..<columnCount {
                guard index < subviews.count else { break }
                let width = metrics.columnWidths[column]
                subviews[index].place(
                    at: CGPoint(x: x, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: width, height: nil)
                )
                x += width
                index += 1
            }
            y += metrics.rowHeights[row]
        }
    }

    private func measure(subviews: Subviews) -> (columnWidths: [CGFloat], rowHeights: [CGFloat], totalWidth: CGFloat, totalHeight: CGFloat) {
        guard columnCount > 0, rowCount > 0, !subviews.isEmpty else {
            return ([], [], 0, 0)
        }
        var columnWidths = Array(repeating: CGFloat(0), count: columnCount)
        var index = 1
        for row in 0..<rowCount {
            if row > 0 { index += 1 }
            for column in 0..<columnCount {
                guard index < subviews.count else { break }
                let ideal = subviews[index].sizeThatFits(ProposedViewSize(width: nil, height: nil))
                columnWidths[column] = max(columnWidths[column], ceil(min(ideal.width, maxCellWidth)))
                index += 1
            }
        }

        let naturalWidth = columnWidths.reduce(0, +)
        if minTableWidth > naturalWidth {
            let extra = (minTableWidth - naturalWidth) / CGFloat(columnCount)
            for column in 0..<columnCount {
                columnWidths[column] += extra
            }
        }
        let totalWidth = columnWidths.reduce(0, +)

        var rowHeights = Array(repeating: CGFloat(0), count: rowCount)
        index = 1
        for row in 0..<rowCount {
            if row > 0 { index += 1 }
            for column in 0..<columnCount {
                guard index < subviews.count else { break }
                let fitted = subviews[index].sizeThatFits(ProposedViewSize(width: columnWidths[column], height: nil))
                rowHeights[row] = max(rowHeights[row], ceil(fitted.height))
                index += 1
            }
        }

        var totalHeight = rowHeights.reduce(0, +)
        if rowCount > 1 {
            totalHeight += headerDividerHeight + CGFloat(rowCount - 2) * rowDividerHeight
        }
        return (columnWidths, rowHeights, totalWidth, totalHeight)
    }
}
