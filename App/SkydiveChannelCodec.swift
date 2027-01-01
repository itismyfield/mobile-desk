import Foundation

struct SkydiveCommand: Sendable, Equatable, CustomStringConvertible {
    let id: String
    let type: String
    let body: Data
    var description: String { "SkydiveCommand(redacted)" }
}

struct SkydiveCommandResult: Sendable, Equatable {
    let commandID: String
    let succeeded: Bool
    let timestamp: Int64
    var unsentDetail: String?
}

enum SkydiveInboundEvent: Sendable, Equatable, CustomStringConvertible {
    case memoryEvent(Data)
    case sessionCreated
    case commands([SkydiveCommand])
    case turnCompleted, bargeIn
    case remoteError(code: String, param: String? = nil)
    case ignored, invalid

    var description: String { "SkydiveInboundEvent(redacted)" }

    func ingestHistory(_ ingest: (Data) -> SkydiveHistoryIngestResult) -> SkydiveOutboundEvent? {
        guard case .memoryEvent(let data) = self else { return nil }
        return SkydiveOutboundEvent.memoryAck(for: ingest(data))
    }
}

enum SkydiveOutboundEvent: Sendable, Equatable {
    case memoryUpdated(revision: Int, updateID: String)
    case commandResults([SkydiveCommandResult], heldModifiers: [String] = [])
    case textInput(text: String, eventID: UUID, submissionID: UUID)

    static func memoryAck(for result: SkydiveHistoryIngestResult) -> Self? {
        switch result {
        case .applied(let revision, let updateID), .duplicate(let revision, let updateID):
            .memoryUpdated(revision: revision, updateID: updateID)
        case .buffered, .rejected:
            nil
        }
    }
}

enum SkydiveChannelCodecError: Error, Sendable, Equatable {
    case invalidTextInput
}

enum SkydiveChannelCodec {
    static let maxTextInputUTF8Bytes = 4_000

    static func sanitizedTextInput(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxTextInputUTF8Bytes else { return nil }
        return trimmed
    }
    static func decode(_ data: Data) -> SkydiveInboundEvent {
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = message["type"] as? String, !type.isEmpty else { return .invalid }
        switch type {
        case "memory.update", "memory.chunk", "memory.update.chunk":
            return .memoryEvent(data)
        case "session.created": return .sessionCreated
        case "computer.commands":
            guard let updates = message["updates"] as? [Any] else { return .invalid }
            return .commands(updates.compactMap { raw in
                guard let update = raw as? [String: Any], update["op"] as? String == "ready",
                      let id = update["command_id"] as? String, id.contains(where: { !$0.isWhitespace }),
                      var command = update["command"] as? [String: Any], !command.isEmpty else { return nil }
                let key = "input_video_capture_ntp_ms"
                if command[key] == nil { command[key] = update[key] ?? message[key] }
                guard let body = try? JSONSerialization.data(withJSONObject: command, options: .sortedKeys)
                else { return nil }
                return SkydiveCommand(id: id, type: command["type"] as? String ?? "", body: body)
            })
        case "turn.completed":
            return .turnCompleted
        case "response.done":
            let status = (message["response"] as? [String: Any])?["status"] as? String
                ?? message["status"] as? String
            return status == "cancelled" ? .ignored : .turnCompleted
        case "barge.in", "barge_in", "turn.barge_in", "speech_started", "input_audio_buffer.speech_started":
            return .bargeIn
        case "error":
            let error = message["error"] as? [String: Any]
            func cleanIdentifier(_ raw: Any?) -> String? {
                guard let value = raw as? String, !value.isEmpty, value.utf8.count <= 64,
                      value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) })
                else { return nil }
                return value
            }
            let code = cleanIdentifier(error?["code"] ?? message["code"]) ?? "unknown"
            let param = cleanIdentifier(error?["param"] ?? message["param"])
            return .remoteError(code: code, param: param)
        default:
            return .ignored
        }
    }

    static func encode(_ event: SkydiveOutboundEvent) throws -> Data {
        let message: [String: Any]
        switch event {
        case .memoryUpdated(let revision, let updateID):
            message = [
                "type": "memory.updated",
                "event_id": UUID().uuidString,
                "update_id": updateID,
                "revision": revision,
                "outcome": "committed"
            ]
        case .commandResults(let results, let heldModifiers):
            message = [
                "type": "computer.command.results", "event_id": UUID().uuidString,
                "held_modifiers": heldModifiers,
                "results": results.map { result -> [String: Any] in
                    var item: [String: Any] = [
                        "command_id": result.commandID, "timestamp": result.timestamp,
                        "status": result.succeeded ? "succeeded" : "failed"
                    ]
                    if !result.succeeded { item["code"] = "execution_failed" }
                    return item
                }
            ]
        case .textInput(let text, let eventID, let submissionID):
            guard let trimmed = sanitizedTextInput(text), trimmed == text else {
                throw SkydiveChannelCodecError.invalidTextInput
            }
            message = [
                "type": "input.text.append",
                "event_id": eventID.uuidString,
                "submission_id": submissionID.uuidString,
                "source": "typed",
                "text": trimmed
            ]
        }
        return try JSONSerialization.data(withJSONObject: message, options: .sortedKeys)
    }
}
