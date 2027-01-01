import Foundation

@MainActor
final class StandInAgentActions: AgentActionHost {
    static let everyCall: [(name: String, value: String, ran: String)] = [
        ("agents", "", "agents"), ("decisions", "", "decisions "), ("decisions", "d-1", "decisions d-1"),
        ("choose_option", "d-1|1,3", "choose 1,3 for d-1"), ("send_opinion", "d-1|더 | 싸게", "opinion 더 | 싸게 on d-1"),
        ("send_message", "alpha|회의 잡아 줘", "send 회의 잡아 줘 to alpha"), ("last_answer", "alpha", "last answer of alpha"),
        ("stop_agent", "alpha", "stop alpha")
    ]

    var isConnected = true
    var succeeds = true
    var gate: AsyncStream<Void>?
    private(set) var ran: [String] = []

    private func run(_ text: String) async -> CallActionResult {
        ran.append(text)
        let succeeds = succeeds
        if let gate { await Task { for await _ in gate { break } }.value }
        return .init(succeeded: succeeds, lines: ["\(succeeds ? "done" : "failed"): \(text)", "id 41"])
    }

    func agents() async -> CallActionResult { await run("agents") }
    func decisions(_ id: String) async -> CallActionResult { await run("decisions \(id)") }
    func choose(_ options: String, for decisionID: String) async -> CallActionResult { await run("choose \(options) for \(decisionID)") }
    func sendOpinion(_ text: String, on decisionID: String) async -> CallActionResult { await run("opinion \(text) on \(decisionID)") }
    func send(_ text: String, to id: String) async -> CallActionResult { await run("send \(text) to \(id)") }
    func lastAnswer(of id: String) async -> CallActionResult { await run("last answer of \(id)") }
    func stop(_ id: String) async -> CallActionResult { await run("stop \(id)") }
}
