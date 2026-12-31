import Foundation
import CoreFoundation

struct SkydiveHistorySnapshot: Sendable, Equatable {
    struct Turn: Sendable, Equatable {
        let id: String
        let data: Data
    }

    static let empty = Self()
    fileprivate(set) var revision = 0
    fileprivate(set) var recentTurns: [Turn] = []
    fileprivate var tasks: [Int: Data] = [:]
    fileprivate var files: [String: Data] = [:]
    fileprivate var nextTaskID = 1
    fileprivate var lastUpdateID = ""
    fileprivate var historyID = ""
    fileprivate var number = 0

    var memory: [String: Any] {
        get throws {
            guard revision > 0 else { return [:] }
            let history: [String: Any] = [
                "id": historyID, "number": number, "resume": false,
                "remaining_items": recentTurns.count, "retention_days": 30
            ]
            let state: [String: Any] = [
                "version": 1, "revision": revision, "last_update_id": lastUpdateID,
                "next_task_id": nextTaskID,
                "tasks": try tasks.sorted { $0.key < $1.key }.map { try JSONSerialization.jsonObject(with: $0.value) },
                "files": try files.sorted { $0.key < $1.key }.map { try JSONSerialization.jsonObject(with: $0.value) }
            ]
            return ["history": history, "state_snapshot": state]
        }
    }
}

enum SkydiveHistoryIngestResult: Sendable, Equatable {
    case applied(revision: Int, updateID: String)
    case duplicate(revision: Int, updateID: String)
    case buffered
    case rejected
}

struct SkydiveHistory: Sendable, Equatable {
    static let turnLimit = 32
    private static let byteLimit = 1_048_576
    private typealias Object = [String: Any]
    private enum Failure: Error { case invalid }

    private struct Assembly: Sendable, Equatable {
        let count: Int
        var parts: [Int: Data] = [:]
        var size = 0
    }

    private var assemblies: [String: Assembly] = [:]
    private var committed = SkydiveHistorySnapshot.empty
    private var issued = 0

    init() {}

    @discardableResult
    mutating func ingest(_ event: Data) -> SkydiveHistoryIngestResult {
        do {
            let message = try Self.object(event)
            switch message["type"] as? String {
            case "memory.update.chunk", "memory.chunk":
                guard let chunk = message["chunk"] as? Object else { return .rejected }
                return try collect(chunk)
            default:
                guard let update = Self.updateBody(message) else { return .rejected }
                return try apply(update)
            }
        } catch {
            return .rejected
        }
    }

    private static func updateBody(_ message: Object) -> Object? {
        switch message["type"] as? String {
        case "memory.update":
            return message["update"] as? Object ?? message
        default:
            return nil
        }
    }

    private mutating func collect(_ chunk: Object) throws -> SkydiveHistoryIngestResult {
        let id = try Self.identifier(chunk["update_id"])
        let count = try Self.integer(chunk["count"])
        let index = try Self.integer(chunk["index"])
        guard (1...1024).contains(count), (0..<count).contains(index),
              let encoded = chunk["data"] as? String else { return .rejected }
        if let existing = assemblies[id] {
            guard existing.count == count else { return .rejected }
            if let previous = existing.parts[index] {
                return previous.base64EncodedString() == encoded ? .buffered : .rejected
            }
        } else if assemblies.count >= 8 {
            return .rejected
        }

        let complete = (assemblies[id]?.parts.count ?? 0) + 1 == count
        let remaining = Self.byteLimit - (assemblies[id]?.size ?? 0)
        let padding = encoded.hasSuffix("==") ? 2 : (encoded.hasSuffix("=") ? 1 : 0)
        guard encoded.utf8.count / 4 * 3 - padding <= remaining else {
            if complete { assemblies[id] = nil }
            return .rejected
        }
        guard let bytes = Data(base64Encoded: encoded), bytes.count <= remaining,
              bytes.base64EncodedString() == encoded else { return .rejected }
        var assembly = assemblies.removeValue(forKey: id) ?? Assembly(count: count)
        assembly.parts[index] = bytes
        assembly.size += bytes.count
        guard complete else {
            assemblies[id] = assembly
            return .buffered
        }

        var joined = Data()
        joined.reserveCapacity(assembly.size)
        for position in 0..<count {
            guard let part = assembly.parts[position] else { return .rejected }
            joined.append(part)
        }
        let message = try Self.object(joined)
        guard let update = message["type"] == nil ? message : Self.updateBody(message),
              update["update_id"] as? String == id else { return .rejected }
        return try apply(update)
    }

    private mutating func apply(_ update: Object) throws -> SkydiveHistoryIngestResult {
        let id = try Self.identifier(update["update_id"])
        if id == committed.lastUpdateID { return .duplicate(revision: committed.revision, updateID: id) }
        if let base = update["base_revision"], try Self.integer(base) != committed.revision {
            return .rejected
        }

        var next = committed
        if let value = update["next_task_id"] {
            let number = try Self.integer(value)
            guard number > 0 else { return .rejected }
            next.nextTaskID = max(next.nextTaskID, number)
        }
        for task: Object in try Self.array(update["upsert_tasks"]) {
            let key = try Self.integer(task["id"])
            guard key > 0, key < Int.max else { return .rejected }
            next.tasks[key] = try Self.encode(task)
            next.nextTaskID = max(next.nextTaskID, key + 1)
        }
        for value: Any in try Self.array(update["delete_task_ids"]) {
            let key = try Self.integer(value)
            guard key > 0 else { return .rejected }
            next.tasks[key] = nil
        }
        for file: Object in try Self.array(update["upsert_files"]) {
            let key = try Self.identifier(file["id"])
            next.files[key] = try Self.encode(file)
        }
        for value: Any in try Self.array(update["delete_file_ids"]) {
            let key = try Self.identifier(value)
            next.files[key] = nil
        }

        var excluded = Set<String>()
        for value: Any in try Self.array(update["delete_item_ids"]) {
            excluded.insert(try Self.identifier(value))
        }
        for item: Object in try Self.array(update["upsert_items"]) {
            let key = try Self.identifier(item["id"])
            next.recentTurns.append(.init(id: key, data: try Self.encode(item)))
        }
        let newest = next.recentTurns.reversed().filter { excluded.insert($0.id).inserted }
        next.recentTurns = Array(newest.prefix(Self.turnLimit).reversed())
        next.lastUpdateID = id
        next.revision += 1
        committed = next
        return .applied(revision: next.revision, updateID: id)
    }

    private static func object(_ data: Data) throws -> Object {
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil,
              let value = try JSONSerialization.jsonObject(with: data) as? Object
        else { throw Failure.invalid }
        return value
    }

    private static func array<Element>(_ value: Any?) throws -> [Element] {
        guard let value else { return [] }
        guard let elements = value as? [Element] else { throw Failure.invalid }
        return elements
    }

    private static func integer(_ value: Any?) throws -> Int {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["d", "f"].contains(String(cString: number.objCType)),
              let result = number as? Int else { throw Failure.invalid }
        return result
    }

    private static func identifier(_ value: Any?) throws -> String {
        guard let text = value as? String, !text.isEmpty else { throw Failure.invalid }
        return text
    }

    private static func encode(_ value: Object) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    mutating func snapshot() -> SkydiveHistorySnapshot {
        guard committed.revision > 0 else { return .empty }
        issued += 1
        var snapshot = committed
        snapshot.number = issued
        snapshot.historyID = UUID().uuidString
        return snapshot
    }

    mutating func reset() {
        self = Self()
    }

    mutating func clearOnScopeChange() {
        reset()
    }
}
