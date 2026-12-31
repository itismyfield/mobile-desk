import Foundation

struct SkillDocument: Equatable, Sendable {
    let name: String
    let description: String
    let body: String
    let extraFrontmatter: [String]?

    init(skill: CallSkill) {
        name = skill.title
        let summary = skill.description ?? ""
        description = summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? name : summary
        body = skill.steps
        extraFrontmatter = skill.extraFrontmatter
    }

    func draft() -> CallSkill {
        CallSkill(title: name, steps: body, description: description, extraFrontmatter: extraFrontmatter)
    }

    init(data: Data, filename: String) throws {
        guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0) else {
            throw CallProfileError.invalidSkill
        }
        var source = text[...]
        if source.first == "\u{feff}" { source.removeFirst() }
        let firstLine = source.prefix { !$0.isNewline }
        var header = [Substring]()
        if firstLine.trimmingCharacters(in: .whitespaces) == "---" {
            source = source[firstLine.endIndex...].dropFirst()
            while true {
                guard let end = source.firstIndex(where: \.isNewline) else { throw CallProfileError.invalidSkill }
                let line = source[..<end]
                source = source[source.index(after: end)...]
                if line.trimmingCharacters(in: .whitespaces) == "---", !line.hasPrefix(" ") { break }
                header.append(line)
            }
        }
        let metadata = try Self.metadata(header)
        name = metadata.name ?? URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        extraFrontmatter = metadata.extra
        description = metadata.description ?? Self.summary(source)
        body = String(source)
        guard [name, description, body].allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw CallProfileError.invalidSkill
        }
    }

    private static func summary(_ body: Substring) -> String {
        var first = ""
        for line in body.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("# ") || text.hasPrefix("#\t") {
                return text.dropFirst().trimmingCharacters(in: .whitespaces)
            }
            if first.isEmpty { first = text }
        }
        return first
    }

    private static func metadata(_ header: [Substring]) throws -> (name: String?, description: String?, extra: [String]?) {
        var fields = [String: String]()
        var extra = [String]()
        var lines = header[...]
        while let line = lines.popFirst() {
            if line.isEmpty || line.first?.isWhitespace == true || line.hasPrefix("#") || line.hasPrefix("- ") {
                extra.append(String(line))
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { throw CallProfileError.invalidSkill }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard key == "name" || key == "description" else {
                extra.append(String(line))
                continue
            }
            guard fields[key] == nil else { throw CallProfileError.invalidSkill }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.isEmpty || value.hasPrefix("#") {
                var cont = [String]()
                while let next = lines.first, next.hasPrefix(" ") {
                    cont.append(next.trimmingCharacters(in: .whitespaces))
                    lines.removeFirst()
                }
                fields[key] = cont.joined(separator: " ")
            } else if ["|", "|-", ">", ">-"].contains(value) {
                var block = [String]()
                while let next = lines.first, next.isEmpty || next.hasPrefix(" ") {
                    block.append(next.trimmingCharacters(in: .whitespaces))
                    lines.removeFirst()
                }
                fields[key] = block.joined(separator: value.hasPrefix(">") ? " " : "\n")
            } else if value.hasPrefix("\"") {
                guard let match = value.wholeMatch(of: /("(?:[^"\\]|\\.)*")(?:\s+#.*)?/),
                      let decoded = try? JSONDecoder().decode(String.self, from: Data(match.1.utf8)) else {
                    throw CallProfileError.invalidSkill
                }
                fields[key] = decoded
            } else if value.hasPrefix("'") {
                guard let match = value.wholeMatch(of: /'((?:[^']|'')*)'(?:\s+#.*)?/) else {
                    throw CallProfileError.invalidSkill
                }
                fields[key] = match.1.replacingOccurrences(of: "''", with: "'")
            } else {
                guard let first = value.first, !"#[]{}|>&*!".contains(first) else { throw CallProfileError.invalidSkill }
                var plain = value
                while let next = lines.first, next.hasPrefix(" ") {
                    plain += " " + next.trimmingCharacters(in: .whitespaces)
                    lines.removeFirst()
                }
                let scalar = plain[..<(plain.range(of: " #")?.lowerBound ?? plain.endIndex)]
                    .trimmingCharacters(in: .whitespaces)
                fields[key] = ["null", "~"].contains(scalar.lowercased()) ? "" : scalar
            }
        }
        let present = fields.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return (present["name"], present["description"], extra.isEmpty ? nil : extra)
    }

    func render() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        func quoted(_ value: String) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        var header = try ["---", "name: \(quoted(name))", "description: \(quoted(description))"]
        header.append(contentsOf: extraFrontmatter ?? [])
        return header.joined(separator: "\n") + "\n---\n" + body
    }

    static func scan(_ files: [String: Data]) throws -> [SkillDocument] {
        try files.sorted { $0.key < $1.key }.compactMap { path, data in
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }),
                  let filename = parts.last,
                  (parts.count == 1 && filename.lowercased().hasSuffix(".md")) ||
                  (parts.count == 2 && filename.lowercased() == "skill.md") else { return nil }
            return try SkillDocument(data: data, filename: String(filename))
        }
    }
}

#if canImport(SwiftUI)
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let skillMarkdown = UTType(filenameExtension: "md") ?? .plainText
}

struct SkillFileDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.skillMarkdown]
    let document: SkillDocument

    init(skill: CallSkill) {
        document = SkillDocument(skill: skill)
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CallProfileError.invalidSkill }
        document = try SkillDocument(data: data, filename: configuration.file.preferredFilename ?? "SKILL.md")
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(try document.render().utf8))
    }

    static func read(from url: URL) throws -> SkillDocument {
        guard url.pathExtension.lowercased() == "md" else { throw CallProfileError.invalidSkill }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var error: NSError?
        var result: Result<SkillDocument, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { file in
            result = Result { try SkillDocument(data: Data(contentsOf: file), filename: url.lastPathComponent) }
        }
        if let error { throw error }
        guard let result else { throw CallProfileError.invalidSkill }
        return try result.get()
    }
}
#endif
