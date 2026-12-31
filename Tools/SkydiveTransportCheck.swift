import Foundation

enum SkydiveTransportCheck {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private typealias Check = (Bool, String) throws -> Void

    static func run() throws {
        var count = 0
        func check(_ passed: Bool, _ name: String) throws {
            guard passed else { throw Failure(name) }
            count += 1
        }
        try requests(check)
        try historyLifecycle(check)
        try partialHistory(check)
        try audioPolicy(check)
        print("SkydiveTransportCheck passed \(count) checks")
    }

    private static let event = Data("""
    {
        "type": "memory.update", "context": "override", "screen_size": {"width": 1, "height": 2},
        "update": {
            "update_id": "u1", "base_revision": 0, "context": "override", "type": "override",
            "memory": {"context": "override", "computer": {}, "memoryNotes": ["override"]},
            "upsert_tasks": [{"id": 3, "title": "통화 중 자료", "context": "task data"}],
            "upsert_files": [{"id": "f1", "metadata": [{"instructions": "file data"}]}],
            "upsert_items": [{"id": "t1", "text": "recent turn", "transport": {"context": "turn data"}}]
        }
    }
    """.utf8)

    private static func requests(_ check: Check) throws {
        let packet = try CallInstructionAssembler.assemble(
            baseRules: "Wait for the owner",
            ownerPrompt: "한글 e\u{301} é <\u{338} \"\\\n\u{85}\u{301}\u{2028}\u{301}\u{2029}\u{301}",
            enabledSkills: [.init(title: "일정", steps: "확인", enabled: true)],
            memoryNotes: [.init(text: "승인된 기억", approved: true), .init(text: "미승인", approved: false)]
        )
        let separators: Set<UInt32> = [0x85, 0x2028, 0x2029]
        try check(!packet.instructions.unicodeScalars.contains { separators.contains($0.value) },
                  "escape literal line separators before combining marks")
        let request = CallStartRequest(route: .skydive, packet: packet)
        var call = CallSessionReducer()
        guard case .connect(let initial, let firstID)? = call.reduce(.start(request)).first else {
            throw Failure("missing initial connection")
        }

        func session(_ data: Data, offer: String, phase: String) throws -> [String: Any] {
            guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let transport = body["transport"] as? [String: Any],
                  let session = body["session"] as? [String: Any],
                  let context = session["context"] as? String else { throw Failure("\(phase) body") }
            try check(Set(body.keys) == ["session", "transport"] && session["type"] as? String == "skydive",
                      "\(phase) envelope")
            try check(transport.count == 3 && transport["type"] as? String == "webrtc" &&
                      transport["dcid"] as? Int == 0 && transport["sdp"] as? String == offer, "\(phase) offer")
            try check(context.utf8.elementsEqual(packet.instructions.utf8), "\(phase) context bytes")
            try check(!context.contains("미승인") && !context.contains("recent turn") &&
                      context.contains("승인된 기억"), "\(phase) approved memory only")
            return session
        }

        let offer = "v=0\r\ns=initial\r\n"
        let first = try SkydiveRequestBuilder.encode(request: initial, sdpOffer: offer)
        let voice = try session(first, offer: offer, phase: "initial")
        try check(Set(voice.keys) == ["type", "context", "computer"], "always include computer in session")

        let video = CallStartRequest(route: .skydive, packet: packet, computerVideoSize: (720, 1280))
        let enabled = try session(SkydiveRequestBuilder.encode(request: video, sdpOffer: offer),
                                  offer: offer, phase: "computer")
        try check(Set(enabled.keys) == ["type", "context", "computer"], "computer config present")
        try check(request.computerVideoSize == nil && video != request, "voice default")

        _ = call.reduce(.connected(connectionID: firstID))
        var history = SkydiveHistory()
        try check(history.ingest(event) == .applied(revision: 1, updateID: "u1"), "accept valid memory fields")
        _ = call.reduce(.connectionFailed(connectionID: firstID))
        guard case .connect(let retry, let retryID)? = call.reduce(.ownerResume).first else {
            throw Failure("missing reconnect")
        }
        try check(firstID != retryID, "reconnect uses new connection")
        let snapshot = history.snapshot()
        let nextOffer = "v=0\r\ns=retry\r\n"
        let reconnect = try SkydiveRequestBuilder.encode(request: retry, sdpOffer: nextOffer, history: snapshot)
        let resumed = try session(reconnect, offer: nextOffer, phase: "reconnect")
        try check(Set(resumed.keys) == ["type", "context", "computer", "history", "state_snapshot"],
                  "allowed session and history keys")
        try check((resumed["history"] as? [String: Any])?["resume"] as? Bool == false, "keep resume false per spec")
        try check(!String(decoding: reconnect, as: UTF8.self).contains("override"), "ignore session overrides")
        guard let state = resumed["state_snapshot"] as? [String: Any],
              let tasks = state["tasks"] as? [[String: Any]], let files = state["files"] as? [[String: Any]],
              let metadata = files.first?["metadata"] as? [[String: String]],
              let firstTurn = snapshot.recentTurns.first,
              let turn = try JSONSerialization.jsonObject(with: firstTurn.data) as? [String: Any] else {
            throw Failure("missing history records")
        }
        try check(tasks.first?["context"] as? String == "task data" && metadata.first?["instructions"] == "file data",
                  "preserve task and file fields")
        try check((turn["transport"] as? [String: String])?["context"] == "turn data", "preserve nested turn fields")
        let refreshed = try SkydiveRequestBuilder.encode(request: retry, sdpOffer: nextOffer, history: snapshot)
        _ = try session(refreshed, offer: nextOffer, phase: "token refresh")
        try check(refreshed == reconnect, "refresh reuses the same offer and snapshot")

        do {
            _ = try SkydiveRequestBuilder.encode(request: .init(route: .direct, packet: packet), sdpOffer: offer)
            throw Failure("wrong provider accepted")
        } catch SkydiveRequestBuilder.Failure.wrongRoute {}
    }

    private static func historyLifecycle(_ check: Check) throws {
        var history = SkydiveHistory()
        try check(history.ingest(Data(#"{"type":"session.update","context":"override"}"#.utf8)) == .rejected,
                  "ignore non-memory events")
        try check(history.snapshot() == .empty, "empty before updates")
        try check(history.ingest(event) == .applied(revision: 1, updateID: "u1"), "commit first update")
        try check(history.ingest(event) == .duplicate(revision: 1, updateID: "u1"), "acknowledge duplicate at committed revision")
        let malformed = Data(#"{"type":"memory.update","update":{"update_id":"bad","upsert_tasks":[1]}}"#.utf8)
        try check(history.ingest(malformed) == .rejected, "no acknowledgement for malformed records")
        let original = history.snapshot()
        let deletion = Data("""
        {"type":"memory.update","update":{"update_id":"u2","base_revision":1,
         "delete_task_ids":[3],"delete_file_ids":["f1"],"delete_item_ids":["t1"]}}
        """.utf8)
        try check(history.ingest(deletion) == .applied(revision: 2, updateID: "u2"), "apply deletions")
        let next = history.snapshot()
        guard let offered = try original.memory["history"] as? [String: Any],
              let before = try original.memory["state_snapshot"] as? [String: Any],
              let after = try next.memory["state_snapshot"] as? [String: Any] else { throw Failure("history") }
        try check(offered["retention_days"] as? Int == 30, "history retention")
        try check(offered["remaining_items"] as? Int == 1 && original.recentTurns.map(\.id) == ["t1"],
                  "offered turns remain stable")
        try check(before["revision"] as? Int == 1 && before["next_task_id"] as? Int == 4 &&
                  (before["tasks"] as? [Any])?.count == 1 && (before["files"] as? [Any])?.count == 1,
                  "offered state remains stable")
        try check(after["revision"] as? Int == 2 && (after["tasks"] as? [Any])?.isEmpty == true &&
                  (after["files"] as? [Any])?.isEmpty == true && next.recentTurns.isEmpty, "delete records")
        try check(history.ingest(event) == .rejected, "stale base revision ignored")
        history.clearOnScopeChange()
        try check(history == SkydiveHistory() && history.snapshot() == .empty, "purge on logout or profile change")
        let items = (0...SkydiveHistory.turnLimit).map { ["id": "turn-\($0)"] }
        let update: [String: Any] = ["update_id": "u1", "base_revision": 0, "upsert_items": items]
        let many = try JSONSerialization.data(withJSONObject: ["type": "memory.update", "update": update])
        try check(history.ingest(many) == .applied(revision: 1, updateID: "u1"), "new scope starts at revision zero")
        let bounded = history.snapshot()
        try check(bounded.recentTurns.count == SkydiveHistory.turnLimit && bounded.recentTurns.first?.id == "turn-1",
                  "keep recent turns only")
        history.reset()
        try check(history == SkydiveHistory() && history.snapshot() == .empty, "purge at call end")
        try check(try history.snapshot().memory.isEmpty, "no history keys after reset")
    }

    private static func partialHistory(_ check: Check) throws {
        var history = SkydiveHistory()
        func chunk(_ index: Int, _ bytes: Data) throws -> Data {
            let part: [String: Any] = [
                "update_id": "u1", "index": index, "count": 2, "data": bytes.base64EncodedString()
            ]
            return try JSONSerialization.data(withJSONObject: ["type": "memory.update.chunk", "chunk": part])
        }
        let split = event.count / 2
        let first = try chunk(0, event.prefix(split))
        let second = try chunk(1, event.dropFirst(split))
        try check(history.ingest(first) == .buffered && history.snapshot() == .empty, "partial updates stay private")
        try check(history.ingest(first) == .buffered, "repeated part stays buffered")
        try check(history.ingest(try chunk(0, Data([0]))) == .rejected, "reject conflicting piece")
        history.clearOnScopeChange()
        try check(history == SkydiveHistory() && history.ingest(second) == .buffered,
                  "discard partial updates on scope change")
        try check(history.ingest(first) == .applied(revision: 1, updateID: "u1") && history.snapshot().recentTurns.map(\.id) == ["t1"],
                  "assemble out-of-order chunks once")
        try check(history.ingest(first) == .buffered && history.ingest(second) == .duplicate(revision: 1, updateID: "u1"),
                  "acknowledge reassembled duplicate")
        history.clearOnScopeChange()
        try check(history == SkydiveHistory(), "purge all records on scope change")
        _ = history.ingest(first)
        history.reset()
        try check(history == SkydiveHistory(), "purge partial updates at call end")
    }

    private static func audioPolicy(_ check: Check) throws {
        let media = CallAudioPolicy()
        try check(media.routeMode == .a2dpMediaCoexistence && media.category == .playAndRecord &&
                  media.mode == .default, "default media mode")
        try check(media.options == [.mixWithOthers, .allowBluetoothA2DP], "mix and A2DP without HFP")
        try check(media.requiresManualWebRTCAudio && media.deactivatesWithNotifyOthers, "manual audio lifecycle")
        let handsFree = CallAudioPolicy(routeMode: .bluetoothHandsFree)
        try check(handsFree.options == [.mixWithOthers, .allowBluetoothHFP, .allowBluetoothA2DP],
                  "HFP only on explicit selection")
    }
}

#if SKYDIVE_TRANSPORT_CHECK
@main
private enum SkydiveTransportCheckMain {
    static func main() throws {
        try SkydiveTransportCheck.run()
    }
}
#endif
