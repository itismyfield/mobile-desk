import Foundation

protocol CallTransport: Sendable {
    func connect(request: CallStartRequest, connectionID: Int) async throws
    func disconnect(connectionID: Int) async
}

protocol ControlRouteAdapter: Sendable {
    func prepare(grantID: UUID) async throws
    func release(grantID: UUID) async
}

enum SkydiveRequestBuilder {
    enum Failure: Error {
        case wrongRoute
    }

    static func encode(
        request: CallStartRequest, sdpOffer: String, history: SkydiveHistorySnapshot = .empty
    ) throws -> Data {
        guard request.route == .skydive else { throw Failure.wrongRoute }
        var session: [String: Any] = [
            "type": "skydive",
            "context": request.packet.instructions,
            "computer": [
                "platform": "macos", "reasoning_effort": "low", "command_extensions": ["hangup"],
                "drawing": ["supported": ["ink", "annotations.clear"]], "previews": ["label_text"],
                "timing": ["sleep_mode": "relative", "client_monotonic": true, "client_action_freshness": true]
            ] as [String: Any]
        ]
        let memory = try history.memory
        session["history"] = memory["history"]
        session["state_snapshot"] = memory["state_snapshot"]
        let body: [String: Any] = [
            "session": session,
            "transport": ["type": "webrtc", "dcid": 0, "sdp": sdpOffer]
        ]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}
