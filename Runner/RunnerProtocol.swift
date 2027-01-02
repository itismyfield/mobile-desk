import CryptoKit
import Foundation

struct RunnerCalculatorResult: Codable, Sendable, Equatable {
    let passed: Bool
    let bundleID: String
    let lhs: Int
    let rhs: Int
    let expected: Int
    let observedText: String
    let elapsedMs: Int
    let error: String?

    enum CodingKeys: String, CodingKey {
        case passed
        case bundleID = "bundle_id"
        case lhs
        case rhs
        case expected
        case observedText = "observed_text"
        case elapsedMs = "elapsed_ms"
        case error
    }
}

struct RunnerHello: Codable, Sendable, Equatable {
    let protocolVersion: Int
    let nonce: String
    let pid: Int32
    let bootTime: Int64
    let iosVersion: String
    let deviceModel: String
    let calculatorCheck: RunnerCalculatorResult?
    let previousRuns: [RunnerRunSummary]

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case nonce
        case pid
        case bootTime = "boot_time"
        case iosVersion = "ios_version"
        case deviceModel = "device_model"
        case calculatorCheck = "calculator_check"
        case previousRuns = "previous_runs"
    }
}

struct RunnerSignedEnvelope: Codable, Sendable, Equatable {
    let seq: UInt64
    let body: String
    let sig: String
}

enum RunnerCommandKind: String, Codable, Sendable, Equatable {
    case status
    case open
    case read
    case tap
    case screenshot
}

struct RunnerCommand: Codable, Sendable, Equatable {
    let cmd: RunnerCommandKind
    let bundleID: String?
    let x: Double?
    let y: Double?
    let label: String?

    enum CodingKeys: String, CodingKey {
        case cmd
        case bundleID = "bundle_id"
        case x
        case y
        case label
    }

    init(
        cmd: RunnerCommandKind,
        bundleID: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        label: String? = nil
    ) {
        self.cmd = cmd
        self.bundleID = bundleID
        self.x = x
        self.y = y
        self.label = label
    }
}

struct RunnerElement: Codable, Sendable, Equatable {
    let label: String
    let value: String
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

struct RunnerStatusPayload: Codable, Sendable, Equatable {
    let pid: Int32
    let uptimeSecs: UInt64
    let locked: Bool
    let memoryBytes: UInt64
    let network: String
    let iosVersion: String
    let lastConnectError: String?
    let calculatorCheck: RunnerCalculatorResult?
    let previousRuns: [RunnerRunSummary]

    enum CodingKeys: String, CodingKey {
        case pid
        case uptimeSecs = "uptime_secs"
        case locked
        case memoryBytes = "memory_bytes"
        case network
        case iosVersion = "ios_version"
        case lastConnectError = "last_connect_error"
        case calculatorCheck = "calculator_check"
        case previousRuns = "previous_runs"
    }
}

struct RunnerReply: Codable, Sendable, Equatable {
    let seq: UInt64
    let ok: Bool
    let error: String?
    let status: RunnerStatusPayload?
    let elements: [RunnerElement]?
    let pngBase64: String?
    let elapsedMs: Int

    enum CodingKeys: String, CodingKey {
        case seq
        case ok
        case error
        case status
        case elements
        case pngBase64 = "png_base64"
        case elapsedMs = "elapsed_ms"
    }

    init(
        seq: UInt64,
        ok: Bool,
        error: String? = nil,
        status: RunnerStatusPayload? = nil,
        elements: [RunnerElement]? = nil,
        pngBase64: String? = nil,
        elapsedMs: Int = 0
    ) {
        self.seq = seq
        self.ok = ok
        self.error = error
        self.status = status
        self.elements = elements
        self.pngBase64 = pngBase64
        self.elapsedMs = elapsedMs
    }
}

enum RunnerProtocolError: Error, Sendable, Equatable {
    case malformedEnvelope
    case invalidSequence
    case invalidSignature
    case malformedCommand
}

enum RunnerSigning {
    static let requiredKeyBytes = 32

    static func decodeHex(_ raw: String) -> Data? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count.isMultiple(of: 2) else { return nil }
        var out = Data()
        out.reserveCapacity(trimmed.count / 2)
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            let next = trimmed.index(idx, offsetBy: 2)
            guard let byte = UInt8(trimmed[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out
    }

    static func encodeHex(_ data: Data) -> String {
        let lut = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(data.count * 2)
        for byte in data {
            out.append(lut[Int(byte >> 4)])
            out.append(lut[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func decodeKey(hex: String) -> Data? {
        guard let data = decodeHex(hex), data.count == requiredKeyBytes else { return nil }
        return data
    }

    static func randomNonceHex() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        var rng = SystemRandomNumberGenerator()
        for i in bytes.indices {
            bytes[i] = UInt8.random(in: 0...255, using: &rng)
        }
        return encodeHex(Data(bytes))
    }

    static func canonicalMessage(nonce: String, seq: UInt64, body: String) -> Data {
        Data("\(nonce)\n\(seq)\n\(body)".utf8)
    }

    static func sign(key: Data, nonce: String, seq: UInt64, body: String) -> String {
        let symKey = SymmetricKey(data: key)
        let message = canonicalMessage(nonce: nonce, seq: seq, body: body)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: symKey)
        return encodeHex(Data(mac))
    }

    static func verify(key: Data, nonce: String, seq: UInt64, body: String, signatureHex: String) -> Bool {
        guard key.count == requiredKeyBytes,
              let provided = decodeHex(signatureHex),
              provided.count == 32 else {
            return false
        }
        let symKey = SymmetricKey(data: key)
        let message = canonicalMessage(nonce: nonce, seq: seq, body: body)
        return HMAC<SHA256>.isValidAuthenticationCode(provided, authenticating: message, using: symKey)
    }
}

protocol RunnerCommandExecuting: Sendable {
    func execute(_ command: RunnerCommand, seq: UInt64) -> RunnerReply
}

struct RunnerSession: Sendable {
    let key: Data
    let nonce: String
    private(set) var lastSeq: UInt64 = 0

    init(key: Data, nonce: String) {
        self.key = key
        self.nonce = nonce
    }

    mutating func verifyAndDecode(_ lineData: Data) -> Result<(seq: UInt64, command: RunnerCommand), RunnerProtocolError> {
        guard let envelope = try? JSONDecoder().decode(RunnerSignedEnvelope.self, from: lineData) else {
            return .failure(.malformedEnvelope)
        }
        guard envelope.seq > 0, envelope.seq > lastSeq else {
            return .failure(.invalidSequence)
        }
        guard RunnerSigning.verify(
            key: key,
            nonce: nonce,
            seq: envelope.seq,
            body: envelope.body,
            signatureHex: envelope.sig
        ) else {
            return .failure(.invalidSignature)
        }
        guard let command = try? JSONDecoder().decode(RunnerCommand.self, from: Data(envelope.body.utf8)) else {
            return .failure(.malformedCommand)
        }
        lastSeq = envelope.seq
        return .success((envelope.seq, command))
    }

    mutating func handleLine(
        _ lineData: Data,
        isLocked: Bool,
        executor: any RunnerCommandExecuting
    ) -> Result<RunnerReply, RunnerProtocolError> {
        switch verifyAndDecode(lineData) {
        case .failure(let error):
            return .failure(error)
        case .success(let verified):
            if isLocked && (verified.command.cmd == .tap || verified.command.cmd == .open) {
                return .success(RunnerReply(seq: verified.seq, ok: false, error: "locked"))
            }
            return .success(executor.execute(verified.command, seq: verified.seq))
        }
    }
}

enum RunnerConnectFailure: String, Error, Sendable, Equatable {
    case noRoute = "no_route"
    case refused = "refused"
    case timeout = "timeout"

    static func classify(posixCode: Int32) -> RunnerConnectFailure {
        switch posixCode {
        case ECONNREFUSED:
            .refused
        case ETIMEDOUT:
            .timeout
        case ENETUNREACH, EHOSTUNREACH, ENETDOWN, EHOSTDOWN, EADDRNOTAVAIL:
            .noRoute
        default:
            .noRoute
        }
    }
}
