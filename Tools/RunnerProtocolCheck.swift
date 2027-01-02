import Foundation

private struct CheckError: Error {
    let message: String
    let line: Int
}

private func expect(_ cond: @autoclosure () -> Bool, _ message: String, line: Int = #line) throws {
    guard cond() else { throw CheckError(message: message, line: line) }
}

private final class StubExecutor: RunnerCommandExecuting, @unchecked Sendable {
    var executed: [RunnerCommandKind] = []

    func execute(_ command: RunnerCommand, seq: UInt64) -> RunnerReply {
        executed.append(command.cmd)
        switch command.cmd {
        case .status:
            let payload = RunnerStatusPayload(
                pid: 42,
                uptimeSecs: 12,
                locked: false,
                memoryBytes: 1024,
                network: "cellular",
                iosVersion: "27.0",
                lastConnectError: nil,
                calculatorCheck: nil,
                previousRuns: []
            )
            return RunnerReply(seq: seq, ok: true, status: payload)
        case .screenshot:
            return RunnerReply(seq: seq, ok: true, pngBase64: Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString())
        case .read:
            return RunnerReply(seq: seq, ok: true, elements: [
                RunnerElement(label: "Result", value: "252", x: 100, y: 80, width: 80, height: 30)
            ])
        case .open, .tap:
            return RunnerReply(seq: seq, ok: true)
        }
    }
}

private func makeLine(key: Data, nonce: String, seq: UInt64, command: RunnerCommand, overrideSig: String? = nil) throws -> Data {
    let body = String(decoding: try JSONEncoder().encode(command), as: UTF8.self)
    let sig = overrideSig ?? RunnerSigning.sign(key: key, nonce: nonce, seq: seq, body: body)
    return try JSONEncoder().encode(RunnerSignedEnvelope(seq: seq, body: body, sig: sig))
}

private func runPythonSigner(keyHex: String, nonce: String, seq: UInt64, body: String) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["python3", "-B", "Tools/runner_trial.py", "--sign-vector", keyHex, nonce, String(seq), body]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    process.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard process.terminationStatus == 0 else {
        throw CheckError(message: "python signer failed: \(text)", line: #line)
    }
    return text
}

@main
struct RunnerProtocolCheck {
    static func main() {
        do {
            try testSigningAndReplay()
            try testLockedGating()
            try testLogAnalyzerAndStore()
            try testPythonSignatureParity()
            print("RunnerProtocolCheck passed")
        } catch let err as CheckError {
            fputs("RunnerProtocolCheck failed at line \(err.line): \(err.message)\n", stderr)
            exit(1)
        } catch {
            fputs("RunnerProtocolCheck failed: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func testSigningAndReplay() throws {
        let keyHex = String(repeating: "ab", count: 32)
        guard let key = RunnerSigning.decodeKey(hex: keyHex) else {
            throw CheckError(message: "failed to decode 32-byte key", line: #line)
        }
        try expect(RunnerSigning.decodeKey(hex: "abcd") == nil, "short key rejected")
        let nonce = RunnerSigning.randomNonceHex()
        try expect(nonce.count == 64, "random nonce is 64 hex chars")

        var session = RunnerSession(key: key, nonce: nonce)
        let executor = StubExecutor()

        let valid1 = try makeLine(key: key, nonce: nonce, seq: 1, command: RunnerCommand(cmd: .status))
        guard case .success(let reply1) = session.handleLine(valid1, isLocked: false, executor: executor) else {
            throw CheckError(message: "valid signed command rejected", line: #line)
        }
        try expect(reply1.ok && reply1.seq == 1 && executor.executed == [.status], "valid command executed")

        guard case .failure(.invalidSequence) = session.handleLine(valid1, isLocked: false, executor: executor) else {
            throw CheckError(message: "replayed sequence accepted", line: #line)
        }

        let seqZero = try makeLine(key: key, nonce: nonce, seq: 0, command: RunnerCommand(cmd: .status))
        guard case .failure(.invalidSequence) = session.handleLine(seqZero, isLocked: false, executor: executor) else {
            throw CheckError(message: "zero sequence accepted", line: #line)
        }

        let badSig = try makeLine(key: key, nonce: nonce, seq: 2, command: RunnerCommand(cmd: .tap, x: 0.5, y: 0.5), overrideSig: String(repeating: "00", count: 32))
        guard case .failure(.invalidSignature) = session.handleLine(badSig, isLocked: false, executor: executor) else {
            throw CheckError(message: "invalid signature accepted", line: #line)
        }
        try expect(session.lastSeq == 1, "failed signature must not advance lastSeq")

        let wrongNonce = try makeLine(key: key, nonce: String(repeating: "cd", count: 32), seq: 2, command: RunnerCommand(cmd: .tap, x: 0.5, y: 0.5))
        guard case .failure(.invalidSignature) = session.handleLine(wrongNonce, isLocked: false, executor: executor) else {
            throw CheckError(message: "wrong nonce accepted", line: #line)
        }

        let valid2 = try makeLine(key: key, nonce: nonce, seq: 2, command: RunnerCommand(cmd: .read, bundleID: "com.apple.calculator"))
        guard case .success(let reply2) = session.handleLine(valid2, isLocked: false, executor: executor) else {
            throw CheckError(message: "seq 2 after rejected attempt failed", line: #line)
        }
        try expect(reply2.ok && reply2.elements?.first?.value == "252", "seq 2 succeeded cleanly")
    }

    private static func testLockedGating() throws {
        let key = RunnerSigning.decodeKey(hex: String(repeating: "12", count: 32))!
        let nonce = String(repeating: "ef", count: 32)
        var session = RunnerSession(key: key, nonce: nonce)
        let executor = StubExecutor()

        let tapLine = try makeLine(key: key, nonce: nonce, seq: 1, command: RunnerCommand(cmd: .tap, x: 0.5, y: 0.5))
        guard case .success(let tapReply) = session.handleLine(tapLine, isLocked: true, executor: executor) else {
            throw CheckError(message: "locked tap should return reply", line: #line)
        }
        try expect(!tapReply.ok && tapReply.error == "locked" && executor.executed.isEmpty, "locked tap rejected without executing")

        let openLine = try makeLine(key: key, nonce: nonce, seq: 2, command: RunnerCommand(cmd: .open, bundleID: "com.apple.calculator"))
        guard case .success(let openReply) = session.handleLine(openLine, isLocked: true, executor: executor) else {
            throw CheckError(message: "locked open should return reply", line: #line)
        }
        try expect(!openReply.ok && openReply.error == "locked" && executor.executed.isEmpty, "locked open rejected without executing")

        let statusLine = try makeLine(key: key, nonce: nonce, seq: 3, command: RunnerCommand(cmd: .status))
        guard case .success(let statusReply) = session.handleLine(statusLine, isLocked: true, executor: executor) else {
            throw CheckError(message: "locked status failed", line: #line)
        }
        try expect(statusReply.ok, "locked status allowed")

        let shotLine = try makeLine(key: key, nonce: nonce, seq: 4, command: RunnerCommand(cmd: .screenshot))
        guard case .success(let shotReply) = session.handleLine(shotLine, isLocked: true, executor: executor) else {
            throw CheckError(message: "locked screenshot failed", line: #line)
        }
        try expect(shotReply.ok && shotReply.pngBase64 != nil, "locked screenshot attempted and returned")
        try expect(executor.executed == [.status, .screenshot], "only status and screenshot executed while locked")
    }

    private static func testLogAnalyzerAndStore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("runner-log-check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RunnerLogStore(url: dir.appendingPathComponent("runner.jsonl"))

        let boot1: Int64 = 1_700_000_000
        let boot2: Int64 = 1_700_050_000

        let entries: [RunnerLogEntry] = [
            RunnerLogEntry(ts: 1000, pid: 101, bootTs: boot1, locked: false, memoryBytes: 100, network: "cellular", event: "start"),
            RunnerLogEntry(ts: 1005, pid: 101, bootTs: boot1, locked: true, memoryBytes: 110, network: "cellular", event: "heartbeat"),
            RunnerLogEntry(ts: 1010, pid: 101, bootTs: boot1, locked: true, memoryBytes: 110, network: "cellular", event: "heartbeat"),
            RunnerLogEntry(ts: 1055, pid: 101, bootTs: boot1, locked: false, memoryBytes: 120, network: "cellular", event: "heartbeat"),

            RunnerLogEntry(ts: 2000, pid: 102, bootTs: boot2, locked: false, memoryBytes: 100, network: "cellular", event: "start"),
            RunnerLogEntry(ts: 2010, pid: 102, bootTs: boot2, locked: false, memoryBytes: 100, network: "cellular", event: "terminated"),

            RunnerLogEntry(ts: 3000, pid: 103, bootTs: boot2, locked: false, memoryBytes: 100, network: "wifi", event: "start"),
            RunnerLogEntry(ts: 3015, pid: 103, bootTs: boot2, locked: false, memoryBytes: 100, network: "wifi", event: "test_failed", detail: "assertion"),

            RunnerLogEntry(ts: 4000, pid: 104, bootTs: boot2, locked: false, memoryBytes: 100, network: "cellular", event: "start"),
            RunnerLogEntry(ts: 4020, pid: 104, bootTs: boot2, locked: false, memoryBytes: 100, network: "cellular", event: "heartbeat"),

            RunnerLogEntry(ts: 4500, pid: 106, bootTs: boot2, locked: false, memoryBytes: 100, network: "wifi", event: "start"),
            RunnerLogEntry(ts: 4530, pid: 106, bootTs: boot2, locked: false, memoryBytes: 100, network: "wifi", event: "completed"),

            RunnerLogEntry(ts: 5000, pid: 105, bootTs: boot2, locked: false, memoryBytes: 100, network: "cellular", event: "start")
        ]
        for entry in entries {
            store.append(entry)
        }
        let reloaded = store.loadAll()
        try expect(reloaded == entries, "log store round-trips all entries")

        let summaries = RunnerLogAnalyzer.summarize(entries: reloaded, currentPID: 105, currentBootTs: boot2)
        try expect(summaries.count == 5, "excludes current running pid 105")

        try expect(summaries[0].pid == 101 && summaries[0].endReason == "reboot" && summaries[0].suspendedCount == 1 && summaries[0].maxSuspendedGapSecs == 45 && summaries[0].lockedSecs == 5 && summaries[0].lifetimeSecs == 55,
                   "run 101 classified as reboot with 45s suspension gap")
        try expect(summaries[1].pid == 102 && summaries[1].endReason == "terminated" && summaries[1].lifetimeSecs == 10,
                   "run 102 classified as terminated")
        try expect(summaries[2].pid == 103 && summaries[2].endReason == "test_failed" && summaries[2].endDetail == "assertion",
                   "run 103 classified as test_failed/assertion")
        try expect(summaries[3].pid == 104 && summaries[3].endReason == "unobserved_exit" && summaries[3].endDetail == "no_end_marker" && summaries[3].lifetimeSecs == 20,
                   "run 104 classified as unobserved_exit when same boot without end marker")
        try expect(summaries[4].pid == 106 && summaries[4].endReason == "completed" && summaries[4].lifetimeSecs == 30,
                   "run 106 classified as completed on clean exit")
    }

    private static func testPythonSignatureParity() throws {
        let keyHex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let nonce = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
        let body = #"{"bundle_id":"com.apple.calculator","cmd":"open"}"#
        let key = RunnerSigning.decodeKey(hex: keyHex)!
        let swiftSig = RunnerSigning.sign(key: key, nonce: nonce, seq: 7, body: body)
        let pySig = try runPythonSigner(keyHex: keyHex, nonce: nonce, seq: 7, body: body)
        try expect(swiftSig == pySig, "Swift and Python HMAC-SHA256 signatures must match: swift=\(swiftSig) py=\(pySig)")
        try expect(RunnerSigning.verify(key: key, nonce: nonce, seq: 7, body: body, signatureHex: pySig), "Swift verifies Python signature")
    }
}
