import SwiftUI

struct MarkdownMessageText: View {
    private enum Block: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case bullet(id: Int, text: String)
        case numbered(id: Int, marker: String, text: String)
        case code(id: Int, code: String)
        case paragraph(id: Int, text: String)

        var id: Int {
            switch self {
            case .heading(let id, _, _),
                 .bullet(let id, _),
                 .numbered(let id, _, _),
                 .code(let id, _),
                 .paragraph(let id, _):
                return id
            }
        }
    }

    let source: String
    var font = Font.body

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Self.parseBlocks(source)) { block in
                switch block {
                case .heading(_, let level, let text):
                    inlineMarkdown(text)
                        .font(level <= 1 ? .title3.weight(.semibold) : (level == 2 ? .headline : .subheadline.weight(.semibold)))
                        .padding(.top, 4)
                case .bullet(_, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: "•")
                            .font(font)
                            .foregroundStyle(.secondaryText)
                        inlineMarkdown(text)
                            .font(font)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .numbered(_, let marker, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: marker)
                            .font(font.monospacedDigit())
                            .foregroundStyle(.secondaryText)
                        inlineMarkdown(text)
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
                case .paragraph(_, let text):
                    inlineMarkdown(text)
                        .font(font)
                }
            }
        }
        .lineSpacing(CardFont.leading)
    }

    private func inlineMarkdown(_ text: String) -> Text {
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

    private static func parseBlocks(_ raw: String) -> [Block] {
        let lines = raw.components(separatedBy: .newlines)
        var blocks: [Block] = []
        var paragraphBuffer: [String] = []
        var codeBuffer: [String] = []
        var inCodeFence = false
        var nextID = 0

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            let joined = paragraphBuffer.joined(separator: "\n")
            blocks.append(.paragraph(id: nextID, text: joined))
            nextID += 1
            paragraphBuffer.removeAll()
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCodeFence {
                    blocks.append(.code(id: nextID, code: codeBuffer.joined(separator: "\n")))
                    nextID += 1
                    codeBuffer.removeAll()
                    inCodeFence = false
                } else {
                    flushParagraph()
                    inCodeFence = true
                }
                continue
            }
            if inCodeFence {
                codeBuffer.append(line)
                continue
            }
            if trimmed.isEmpty {
                flushParagraph()
                continue
            }
            if trimmed.hasPrefix("### ") {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: 3, text: String(trimmed.dropFirst(4))))
                nextID += 1
            } else if trimmed.hasPrefix("## ") {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: 2, text: String(trimmed.dropFirst(3))))
                nextID += 1
            } else if trimmed.hasPrefix("# ") {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: 1, text: String(trimmed.dropFirst(2))))
                nextID += 1
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushParagraph()
                blocks.append(.bullet(id: nextID, text: String(trimmed.dropFirst(2))))
                nextID += 1
            } else if let dotRange = trimmed.range(of: ". "),
                      dotRange.lowerBound > trimmed.startIndex,
                      trimmed[trimmed.startIndex..<dotRange.lowerBound].allSatisfy(\.isNumber) {
                flushParagraph()
                let marker = String(trimmed[trimmed.startIndex...dotRange.lowerBound])
                let rest = String(trimmed[dotRange.upperBound...])
                blocks.append(.numbered(id: nextID, marker: marker, text: rest))
                nextID += 1
            } else {
                paragraphBuffer.append(line)
            }
        }

        if inCodeFence, !codeBuffer.isEmpty {
            blocks.append(.code(id: nextID, code: codeBuffer.joined(separator: "\n")))
            nextID += 1
        }
        flushParagraph()
        return blocks
    }
}
