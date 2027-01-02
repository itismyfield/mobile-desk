import Foundation

struct RunnerLogEntry: Codable, Sendable, Equatable {
    let ts: Int64
    let pid: Int32
    let bootTs: Int64
    let locked: Bool
    let memoryBytes: UInt64
    let network: String
    let event: String
    let detail: String?

    enum CodingKeys: String, CodingKey {
        case ts
        case pid
        case bootTs = "boot_ts"
        case locked
        case memoryBytes = "memory_bytes"
        case network
        case event
        case detail
    }

    init(
        ts: Int64,
        pid: Int32,
        bootTs: Int64,
        locked: Bool,
        memoryBytes: UInt64,
        network: String,
        event: String,
        detail: String? = nil
    ) {
        self.ts = ts
        self.pid = pid
        self.bootTs = bootTs
        self.locked = locked
        self.memoryBytes = memoryBytes
        self.network = network
        self.event = event
        self.detail = detail
    }
}

struct RunnerRunSummary: Codable, Sendable, Equatable {
    let pid: Int32
    let bootTs: Int64
    let startedAt: Int64
    let lastSeenAt: Int64
    let lifetimeSecs: UInt64
    let lockedSecs: UInt64
    let suspendedCount: Int
    let maxSuspendedGapSecs: UInt64
    let endReason: String
    let endDetail: String?

    enum CodingKeys: String, CodingKey {
        case pid
        case bootTs = "boot_ts"
        case startedAt = "started_at"
        case lastSeenAt = "last_seen_at"
        case lifetimeSecs = "lifetime_secs"
        case lockedSecs = "locked_secs"
        case suspendedCount = "suspended_count"
        case maxSuspendedGapSecs = "max_suspended_gap_secs"
        case endReason = "end_reason"
        case endDetail = "end_detail"
    }
}

enum RunnerLogAnalyzer {
    static let suspendThresholdSecs: Int64 = 15
    static let bootDriftToleranceSecs: Int64 = 5

    static func sanitizeFailureDetail(_ raw: String?) -> String {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "assertion", "timeout", "launch_failed", "unexpected":
            return raw!.trimmingCharacters(in: .whitespacesAndNewlines)
        default:
            return "unexpected"
        }
    }

    static func summarize(
        entries: [RunnerLogEntry],
        currentPID: Int32,
        currentBootTs: Int64,
        includeCurrent: Bool = false
    ) -> [RunnerRunSummary] {
        var groups: [[RunnerLogEntry]] = []
        for entry in entries {
            if let lastGroup = groups.last,
               let head = lastGroup.first,
               head.pid == entry.pid,
               abs(head.bootTs - entry.bootTs) <= bootDriftToleranceSecs {
                groups[groups.count - 1].append(entry)
            } else {
                groups.append([entry])
            }
        }

        var summaries: [RunnerRunSummary] = []
        for group in groups {
            guard let first = group.first, let last = group.last else { continue }
            let isCurrent = first.pid == currentPID && abs(first.bootTs - currentBootTs) <= bootDriftToleranceSecs
            if isCurrent && !includeCurrent {
                continue
            }

            var suspendedCount = 0
            var maxSuspendedGap: UInt64 = 0
            var lockedSecs: UInt64 = 0
            for i in 1..<group.count {
                let prev = group[i - 1]
                let cur = group[i]
                let gap = cur.ts - prev.ts
                if gap > suspendThresholdSecs {
                    suspendedCount += 1
                    let gapU64 = UInt64(gap)
                    if gapU64 > maxSuspendedGap {
                        maxSuspendedGap = gapU64
                    }
                } else if gap > 0 && prev.locked {
                    lockedSecs += UInt64(gap)
                }
            }

            let lifetimeSecs: UInt64 = last.ts > first.ts ? UInt64(last.ts - first.ts) : 0
            let endReason: String
            let endDetail: String?
            if isCurrent {
                endReason = "running"
                endDetail = nil
            } else if last.event == "completed" {
                endReason = "completed"
                endDetail = nil
            } else if last.event == "terminated" {
                endReason = "terminated"
                endDetail = nil
            } else if last.event == "test_failed" {
                endReason = "test_failed"
                endDetail = sanitizeFailureDetail(last.detail)
            } else if abs(currentBootTs - last.bootTs) > bootDriftToleranceSecs {
                endReason = "reboot"
                endDetail = nil
            } else {
                endReason = "unobserved_exit"
                endDetail = "no_end_marker"
            }

            summaries.append(RunnerRunSummary(
                pid: first.pid,
                bootTs: first.bootTs,
                startedAt: first.ts,
                lastSeenAt: last.ts,
                lifetimeSecs: lifetimeSecs,
                lockedSecs: lockedSecs,
                suspendedCount: suspendedCount,
                maxSuspendedGapSecs: maxSuspendedGap,
                endReason: endReason,
                endDetail: endDetail
            ))
        }
        return summaries
    }
}

final class RunnerLogStore: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(url: URL) {
        self.url = url
    }

    func append(_ entry: RunnerLogEntry) {
        guard var data = try? encoder.encode(entry) else { return }
        data.append(0x0a)
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }

    func loadAll() -> [RunnerLogEntry] {
        lock.lock()
        let raw = try? Data(contentsOf: url)
        lock.unlock()
        guard let raw, !raw.isEmpty else { return [] }
        var out: [RunnerLogEntry] = []
        for line in raw.split(separator: 0x0a) {
            guard !line.isEmpty else { continue }
            if let entry = try? decoder.decode(RunnerLogEntry.self, from: Data(line)) {
                out.append(entry)
            }
        }
        return out
    }
}
