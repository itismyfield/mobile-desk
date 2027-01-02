import Foundation

enum MarkdownTableAlignment: Equatable, Sendable {
    case leading
    case center
    case trailing
}

struct MarkdownTable: Equatable, Sendable {
    let headers: [String]
    let alignments: [MarkdownTableAlignment]
    let rows: [[String]]
}

enum MarkdownBlock: Identifiable, Equatable, Sendable {
    case heading(id: Int, level: Int, text: String)
    case bullet(id: Int, text: String)
    case numbered(id: Int, marker: String, text: String)
    case code(id: Int, code: String)
    case table(id: Int, table: MarkdownTable)
    case paragraph(id: Int, text: String)

    var id: Int {
        switch self {
        case .heading(let id, _, _),
             .bullet(let id, _),
             .numbered(let id, _, _),
             .code(let id, _),
             .table(let id, _),
             .paragraph(let id, _):
            return id
        }
    }
}

enum MarkdownParser {
    static func parseBlocks(_ raw: String) -> [MarkdownBlock] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [MarkdownBlock] = []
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

        var index = 0
        while index < lines.count {
            let line = lines[index]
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
                index += 1
                continue
            }
            if inCodeFence {
                codeBuffer.append(line)
                index += 1
                continue
            }
            if trimmed.isEmpty {
                flushParagraph()
                index += 1
                continue
            }
            if trimmed.hasPrefix("### ") {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: 3, text: String(trimmed.dropFirst(4))))
                nextID += 1
                index += 1
            } else if trimmed.hasPrefix("## ") {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: 2, text: String(trimmed.dropFirst(3))))
                nextID += 1
                index += 1
            } else if trimmed.hasPrefix("# ") {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: 1, text: String(trimmed.dropFirst(2))))
                nextID += 1
                index += 1
            } else if isBulletLine(trimmed) {
                flushParagraph()
                blocks.append(.bullet(id: nextID, text: String(trimmed.dropFirst(2))))
                nextID += 1
                index += 1
            } else if let numbered = parseNumberedLine(trimmed) {
                flushParagraph()
                blocks.append(.numbered(id: nextID, marker: numbered.marker, text: numbered.text))
                nextID += 1
                index += 1
            } else if let parsedTable = parseTable(startingAt: index, in: lines) {
                flushParagraph()
                blocks.append(.table(id: nextID, table: parsedTable.table))
                nextID += 1
                index = parsedTable.nextIndex
            } else {
                paragraphBuffer.append(line)
                index += 1
            }
        }

        if inCodeFence, !codeBuffer.isEmpty {
            blocks.append(.code(id: nextID, code: codeBuffer.joined(separator: "\n")))
            nextID += 1
        }
        flushParagraph()
        return blocks
    }

    static func plainInlineText(_ text: String) -> String {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if let parsed = try? AttributedString(markdown: text, options: options) {
            return String(parsed.characters)
        }
        return text
    }

    private static func isBulletLine(_ trimmed: String) -> Bool {
        trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ")
    }

    private static func parseNumberedLine(_ trimmed: String) -> (marker: String, text: String)? {
        guard let dotRange = trimmed.range(of: ". "),
              dotRange.lowerBound > trimmed.startIndex,
              trimmed[trimmed.startIndex..<dotRange.lowerBound].allSatisfy(\.isNumber) else {
            return nil
        }
        let marker = String(trimmed[trimmed.startIndex...dotRange.lowerBound])
        let rest = String(trimmed[dotRange.upperBound...])
        return (marker, rest)
    }

    private static func isBlockStarter(_ trimmed: String) -> Bool {
        trimmed.isEmpty
            || trimmed.hasPrefix("```")
            || trimmed.hasPrefix("### ")
            || trimmed.hasPrefix("## ")
            || trimmed.hasPrefix("# ")
            || isBulletLine(trimmed)
            || parseNumberedLine(trimmed) != nil
    }

    private static func parseTable(startingAt start: Int, in lines: [String]) -> (table: MarkdownTable, nextIndex: Int)? {
        guard start + 1 < lines.count,
              let headers = splitTableRow(lines[start]),
              let alignments = parseSeparatorRow(lines[start + 1]),
              headers.count == alignments.count else {
            return nil
        }

        var rows: [[String]] = []
        var cursor = start + 2
        while cursor < lines.count {
            let trimmed = lines[cursor].trimmingCharacters(in: .whitespaces)
            if isBlockStarter(trimmed) {
                break
            }
            guard let rawCells = splitTableRow(lines[cursor]) else {
                break
            }
            let normalizedRow: [String]
            if rawCells.count < headers.count {
                normalizedRow = rawCells + Array(repeating: "", count: headers.count - rawCells.count)
            } else if rawCells.count > headers.count {
                normalizedRow = Array(rawCells.prefix(headers.count))
            } else {
                normalizedRow = rawCells
            }
            rows.append(normalizedRow)
            cursor += 1
        }

        return (MarkdownTable(headers: headers, alignments: alignments, rows: rows), cursor)
    }

    private static func parseSeparatorRow(_ line: String) -> [MarkdownTableAlignment]? {
        guard let cells = splitTableRow(line), !cells.isEmpty else {
            return nil
        }
        var alignments: [MarkdownTableAlignment] = []
        alignments.reserveCapacity(cells.count)
        for cell in cells {
            guard !cell.isEmpty else { return nil }
            let startsColon = cell.hasPrefix(":")
            let endsColon = cell.hasSuffix(":")
            var middle = Substring(cell)
            if startsColon {
                middle = middle.dropFirst()
            }
            if endsColon, !middle.isEmpty {
                middle = middle.dropLast()
            }
            guard !middle.isEmpty, middle.allSatisfy({ $0 == "-" }) else {
                return nil
            }
            if startsColon && endsColon {
                alignments.append(.center)
            } else if endsColon {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }

    private static func splitTableRow(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != "|" else { return nil }
        let chars = Array(trimmed)
        guard containsUnescapedPipeOutsideCode(chars) else { return nil }

        var start = 0
        var end = chars.count
        if chars[start] == "|" {
            start += 1
        }
        if end > start && chars[end - 1] == "|" {
            var backslashCount = 0
            var probe = end - 2
            while probe >= start && chars[probe] == "\\" {
                backslashCount += 1
                probe -= 1
            }
            if backslashCount % 2 == 0 {
                end -= 1
            }
        }
        guard start <= end else { return nil }

        var cells: [String] = []
        var current = ""
        var codeTicks = 0
        var i = start
        while i < end {
            let ch = chars[i]
            if ch == "\\", i + 1 < end {
                let next = chars[i + 1]
                if next == "|" {
                    current.append("|")
                    i += 2
                    continue
                }
                if next == "\\" {
                    current.append("\\\\")
                    i += 2
                    continue
                }
            }
            if ch == "`" {
                let runLength = countBackticks(in: chars, from: i, end: end)
                if codeTicks == 0 {
                    if hasClosingBackticks(in: chars, from: i + runLength, end: end, length: runLength) {
                        codeTicks = runLength
                    }
                } else if runLength == codeTicks {
                    codeTicks = 0
                }
                for _ in 0..<runLength {
                    current.append("`")
                }
                i += runLength
                continue
            }
            if ch == "|" && codeTicks == 0 {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current.removeAll(keepingCapacity: true)
                i += 1
                continue
            }
            current.append(ch)
            i += 1
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func containsUnescapedPipeOutsideCode(_ chars: [Character]) -> Bool {
        var codeTicks = 0
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "\\", i + 1 < chars.count {
                if chars[i + 1] == "|" || chars[i + 1] == "\\" {
                    i += 2
                    continue
                }
            }
            if ch == "`" {
                let runLength = countBackticks(in: chars, from: i, end: chars.count)
                if codeTicks == 0 {
                    if hasClosingBackticks(in: chars, from: i + runLength, end: chars.count, length: runLength) {
                        codeTicks = runLength
                    }
                } else if runLength == codeTicks {
                    codeTicks = 0
                }
                i += runLength
                continue
            }
            if ch == "|" && codeTicks == 0 {
                return true
            }
            i += 1
        }
        return false
    }

    private static func countBackticks(in chars: [Character], from start: Int, end: Int) -> Int {
        var count = 0
        var i = start
        while i < end && chars[i] == "`" {
            count += 1
            i += 1
        }
        return count
    }

    private static func hasClosingBackticks(in chars: [Character], from start: Int, end: Int, length: Int) -> Bool {
        var i = start
        while i < end {
            if chars[i] == "`" {
                let runLength = countBackticks(in: chars, from: i, end: end)
                if runLength == length {
                    return true
                }
                i += runLength
                continue
            }
            i += 1
        }
        return false
    }
}
