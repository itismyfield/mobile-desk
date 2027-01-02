#if MOBILE_DESK_LOCAL_TUNNEL_TEST
import Foundation
import Observation

@MainActor
@Observable
final class CallTestDiagnostics {
    var loginStatus = "idle"
    var videoMode: CallTestVideoMode = .solid
    var autoPrompt: CallTestAutoPrompt = .none
    var httpStatus = 0
    var iceCandidates = 0
    var lastClickCoord = "none"
    var lastEventTypes = ""
    var inkChars = 0
    var confirmOutcome = "none"
    var exchangeError = "none"
    var sessionCreated = 0
    var inboundEvents = 0
    var textSent = 0
    var taskResultTrace = ""
    var videoFramesSent = 0
    var allBlackFrames = 0
    var lastRenderMs = 0
    var maxRenderMs = 0
    var commandsReceived = 0
    var lastActionOutcome = "none"
    var resultsSent = 0
    var turnsCompleted = 0
    var recallCount = 0
    var lastRecallMs = 0
    var lastRecallIDs: [String] = []
    var remoteErrorCode = "none"
    var rejNoGrant = 0
    var rejMismatch = 0
    var rejPadding = 0
    var rejInvalid = 0
    var rejDelivery = 0
    var lastDeliveryError = ""
    struct SuiteStepRecord: Identifiable, Sendable {
        let id: Int
        var sentAt: String
        var firstActionAt: String = "-"
        var endedAt: String = "-"
        var cmds: Int = 0
        var fails: Int = 0
        var failDetail: String = ""
        var asks: Int = 0
        var reply: String = ""

        var line: String {
            let err = failDetail.isEmpty ? "" : " err=\(failDetail)"
            return "S\(id)[\(sentAt)→\(firstActionAt)→\(endedAt)] cmd=\(cmds) fail=\(fails) ask=\(asks)\(err) | \(reply)"
        }
    }

    var micIn = 0
    var micDelivered = 0
    var micRecording = false
    var micPeak = 0.0
    var outboundAudioBytes: Int64 = 0
    var suiteStatus = "idle"
    var suiteAskFailed = false
    var suiteRecords: [SuiteStepRecord] = []
    var suiteTrace: [String] = []
    var geoLog: [String] = []
    var voiceLog: [String] = []
    var sharePanelLog: [String] = []
    var bargeInCount = 0
    var suiteActiveIndex: Int?
    var suiteStepLastActivity: ContinuousClock.Instant?
    var suiteStepReceivedInk = false
    var screenControlStatus = "idle"
    var screenControlTotalMs = 0
    var screenControlError = ""
    var screenControlSteps: [String] = []

    func resetCall() {
        httpStatus = 0
        iceCandidates = 0
        lastClickCoord = "none"
        lastEventTypes = ""
        inkChars = 0
        confirmOutcome = "none"
        exchangeError = "none"
        sessionCreated = 0
        inboundEvents = 0
        textSent = 0
        videoFramesSent = 0
        allBlackFrames = 0
        lastRenderMs = 0
        maxRenderMs = 0
        commandsReceived = 0
        lastActionOutcome = "none"
        resultsSent = 0
        turnsCompleted = 0
        recallCount = 0
        lastRecallMs = 0
        lastRecallIDs = []
        remoteErrorCode = "none"
        rejNoGrant = 0
        rejMismatch = 0
        rejPadding = 0
        rejInvalid = 0
        rejDelivery = 0
        lastDeliveryError = ""
        micIn = 0
        micDelivered = 0
        micRecording = false
        micPeak = 0.0
        outboundAudioBytes = 0
        suiteStatus = "idle"
        suiteAskFailed = false
        suiteRecords = []
        suiteTrace = []
        geoLog = []
        voiceLog = []
        sharePanelLog = []
        bargeInCount = 0
        suiteActiveIndex = nil
        suiteStepLastActivity = nil
        suiteStepReceivedInk = false
        screenControlStatus = "idle"
        screenControlTotalMs = 0
        screenControlError = ""
        screenControlSteps = []
    }

    static func timestampNow() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        return formatter.string(from: Date())
    }

    func beginSuiteStep(_ step: Int) {
        let now = Self.timestampNow()
        suiteRecords.append(SuiteStepRecord(id: step, sentAt: now))
        suiteActiveIndex = suiteRecords.count - 1
        suiteStepLastActivity = .now
        suiteStepReceivedInk = false
    }

    func recordSuiteAction(failed: Bool, detail: String?) {
        guard let idx = suiteActiveIndex, idx < suiteRecords.count else { return }
        suiteRecords[idx].cmds += 1
        if suiteRecords[idx].firstActionAt == "-" {
            suiteRecords[idx].firstActionAt = Self.timestampNow()
        }
        if failed {
            suiteRecords[idx].fails += 1
            if let detail, !detail.isEmpty, suiteRecords[idx].failDetail.isEmpty {
                suiteRecords[idx].failDetail = detail
            }
        }
        suiteStepLastActivity = .now
    }

    func recordSuiteInk(_ text: String) {
        guard let idx = suiteActiveIndex, idx < suiteRecords.count else { return }
        if suiteRecords[idx].reply.isEmpty {
            suiteRecords[idx].reply = text
        } else {
            suiteRecords[idx].reply += " / " + text
        }
        suiteStepReceivedInk = true
        suiteStepLastActivity = .now
    }

    func recordSuiteAsk() {
        suiteAskFailed = true
        guard let idx = suiteActiveIndex, idx < suiteRecords.count else { return }
        suiteRecords[idx].asks += 1
        suiteStepLastActivity = .now
    }

    func endSuiteStep() {
        guard let idx = suiteActiveIndex, idx < suiteRecords.count else { return }
        suiteRecords[idx].endedAt = Self.timestampNow()
        suiteActiveIndex = nil
        saveSuiteLog()
    }

    func recordCommandTrace(_ command: SkydiveCommand) {
        let stepTag = suiteActiveIndex.map { "S\($0 + 1)" } ?? "S0"
        func num(_ value: Any?) -> String? {
            if let dict = value as? [String: Any], let inner = dict["absolute"] ?? dict["relative"] {
                return "\(inner)"
            }
            if let n = value as? NSNumber { return "\(n)" }
            return nil
        }
        var detail = ""
        if let body = try? JSONSerialization.jsonObject(with: command.body) as? [String: Any] {
            if let x = num(body["x"]), let y = num(body["y"]) {
                detail = " (\(x),\(y))"
            } else if let sx = num(body["start_x"]), let sy = num(body["start_y"]),
                      let ex = num(body["end_x"]), let ey = num(body["end_y"]) {
                detail = " (\(sx),\(sy))->(\(ex),\(ey))"
            } else if let dx = num(body["dx"] ?? body["scroll_x"]), let dy = num(body["dy"] ?? body["scroll_y"]) {
                detail = " d(\(dx),\(dy))"
            } else if let sec = num(body["seconds"]) {
                detail = " \(sec)s"
            }
        }
        suiteTrace.append("\(Self.timestampNow()) \(stepTag) \(command.type)\(detail)")
    }

    func recordTurnCompleted() {
        let stepTag = suiteActiveIndex.map { "S\($0 + 1)" } ?? "S0"
        suiteTrace.append("\(Self.timestampNow()) \(stepTag) turn.completed")
    }

    func recordGeometry(_ detail: String) {
        let entry = "\(Self.timestampNow()) \(detail)"
        geoLog.append(entry)
        UserDefaults.standard.set(geoLog, forKey: "mobile_desk_geo_log")
    }

    static func timestampMsNow() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        return formatter.string(from: Date())
    }

    func recordVoice(_ line: String) {
        voiceLog.append("\(Self.timestampMsNow()) \(line)")
        UserDefaults.standard.set(voiceLog, forKey: "mobile_desk_voice_log")
    }

    func recordSharePanel(_ line: String) {
        sharePanelLog.append("\(Self.timestampMsNow()) \(line)")
        UserDefaults.standard.set(sharePanelLog, forKey: "mobile_desk_share_panel_log")
    }

    func saveSuiteLog() {
        let lines = suiteRecords.map(\.line)
        UserDefaults.standard.set(lines, forKey: "mobile_desk_suite_log")
        UserDefaults.standard.set(suiteTrace, forKey: "mobile_desk_suite_trace")
        UserDefaults.standard.set(geoLog, forKey: "mobile_desk_geo_log")
        UserDefaults.standard.set(voiceLog, forKey: "mobile_desk_voice_log")
        UserDefaults.standard.set(sharePanelLog, forKey: "mobile_desk_share_panel_log")
    }

    func recordEventType(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String, !type.isEmpty, type.utf8.count <= 48,
              type.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }) else { return }
        var list = lastEventTypes.isEmpty ? [] : lastEventTypes.split(separator: ",").map(String.init)
        guard !list.contains(type), list.count < 12 else { return }
        list.append(type)
        lastEventTypes = list.joined(separator: ",")
    }

    func recordRejection(_ reason: SkydiveRejectionReason) {
        switch reason {
        case .noGrant: rejNoGrant += 1
        case .mismatch: rejMismatch += 1
        case .padding: rejPadding += 1
        case .invalid: rejInvalid += 1
        case .deliveryFailed: rejDelivery += 1
        }
    }
}
#endif
