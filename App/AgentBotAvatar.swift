import Foundation

struct AgentBotAvatar: Codable, Hashable {
    let shape: String
    let color: String
    let face: String
    let seed: UInt32

    private static let shapes = [
        "clover", "flower", "triangle", "square", "blob", "ghost", "circle", "drop", "star",
        "droid", "mech", "alien", "hexagon", "cat", "cloud", "pill", "pebble", "puddle"
    ]
    private static let colors = [
        "#51B5FF", "#FF8B61", "#A38AFF", "#49CBA6", "#FFC44F", "#F77FB4",
        "#83CE53", "#6592FF", "#EE6868", "#4BD2DE", "#C587EC", "#EAA969"
    ]
    private static let faces = ["eyes", "mouth"]

    struct Roster {
        private(set) var slots: [String: Int]

        init(slots: [String: Int] = [:]) {
            self.slots = slots
        }

        mutating func avatar(for agentID: String) -> AgentBotAvatar {
            let hash = agentID.utf8.reduce(UInt64(14_695_981_039_346_656_037)) {
                ($0 ^ UInt64($1)) &* 1_099_511_628_211
            }
            let count = shapes.count * colors.count * faces.count
            let preferred = Int(hash % UInt64(count))
            let slot: Int
            if let existing = slots[agentID] {
                slot = existing
            } else {
                let occupied = Set(slots.values)
                slot = (0..<count).lazy.map { (preferred + $0) % count }
                    .first { !occupied.contains($0) } ?? preferred
                slots[agentID] = slot
            }
            let shape = slot % shapes.count
            let palette = slot / shapes.count
            let face = (palette / colors.count + shape) % faces.count
            return AgentBotAvatar(
                shape: shapes[shape],
                color: colors[palette % colors.count],
                face: faces[face],
                seed: UInt32(truncatingIfNeeded: hash) &* 2_654_435_761
            )
        }
    }
}

#if os(iOS)
import BotAvatarsKit
import SwiftUI

@MainActor
private enum SavedBotAvatars {
    static let key = "agentBotAvatarSlots.v1"
    static var roster = AgentBotAvatar.Roster(slots: UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:])

    static func avatar(for agentID: String) -> AgentBotAvatar {
        let count = roster.slots.count
        let avatar = roster.avatar(for: agentID)
        if count != roster.slots.count {
            UserDefaults.standard.set(roster.slots, forKey: key)
        }
        return avatar
    }
}

private extension AgentTaskStatus {
    var customPose: BotAvatarPose? {
        var pose = BotAvatarPose()
        switch self {
        case .needsReply:
            pose.roll = -0.18
            pose.pitch = 0.16
            pose.lookX = 0.45
            pose.lookY = -0.6
        case .stalled:
            pose.pitch = -0.24
            pose.roll = 0.12
            pose.eyeOpen = 0.48
            pose.sy = 0.88
            pose.y = 6
        case .completed:
            pose.w = SIMD3(0, 1, 0)
            pose.laugh = 1
            pose.roll = 0.1
            pose.y = -4
        case .inProgress, .failed, .skipped:
            return nil
        }
        return pose
    }
}

struct AgentBotAvatarView: View {
    let avatar: AgentBotAvatar
    let status: AgentTaskStatus?
    let size: Double

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale

    init(agentID: String, status: AgentTaskStatus?, size: Double) {
        self.init(avatar: SavedBotAvatars.avatar(for: agentID), status: status, size: size)
    }

    init(avatar: AgentBotAvatar, status: AgentTaskStatus?, size: Double) {
        self.avatar = avatar
        self.status = status
        self.size = size
    }

    var body: some View {
        let type = BotAvatarType(rawValue: avatar.shape) ?? .clover
        let face = BotAvatarFace(rawValue: avatar.face)
        let color = BotColor(avatar.color)
        let state: BotAvatarState = status == .inProgress ? .working : status == .failed ? .sleeping : .default
        Group {
            if let pose = status?.customPose {
                Canvas { context, _ in
                    var config = BotAvatarDrawConfig(type: type, face: face, color: color)
                    config.shading = .plastic
                    config.still = true
                    config.theme = scheme
                    config.scale = min(2, displayScale)
                    drawBotAvatarFrame(&context, box: size, pose: pose, cfg: config, state: BotAvatarRenderState())
                }
                .frame(width: size * BOT_AVATAR_OVERSCAN, height: size * BOT_AVATAR_OVERSCAN)
                .offset(y: -size * BOT_AVATAR_RISE)
            } else {
                BotAvatar(
                    type: type, face: face, state: state, size: size, color: color,
                    saturation: 1, paused: reduceMotion, seed: Double(avatar.seed) / 4_294_967_296,
                    shading: .plastic, interactive: false
                )
            }
        }
        .frame(width: size, height: size)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

#if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
struct BotAvatarStageView: View {
    private struct Entry: Identifiable {
        let id: String
        let label: String
        let avatar: AgentBotAvatar
    }

    private static let entries: [Entry] = {
        var roster = AgentBotAvatar.Roster()
        if let raw = ProcessInfo.processInfo.environment["BOT_AVATAR_STAGE_ROSTER"],
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed: [(String, String)] = raw
                .split(whereSeparator: \.isNewline)
                .compactMap { line in
                    let parts = line.split(separator: "|", maxSplits: 1).map {
                        String($0).trimmingCharacters(in: .whitespaces)
                    }
                    guard let id = parts.first, !id.isEmpty else { return nil }
                    let label = parts.count > 1 && !parts[1].isEmpty ? parts[1] : id
                    return (id, label)
                }
            if !parsed.isEmpty {
                return parsed.map { Entry(id: $0.0, label: $0.1, avatar: roster.avatar(for: $0.0)) }
            }
        }
        return (1...24).map { idx in
            let id = String(format: "agent-%02d", idx)
            return Entry(id: id, label: id, avatar: roster.avatar(for: id))
        }
    }()
    @State private var status: AgentTaskStatus?

    var body: some View {
        VStack {
            Picker("Status", selection: $status) {
                Text("Idle").tag(nil as AgentTaskStatus?)
                ForEach(AgentTaskStatus.allCases, id: \.self) { choice in
                    Text(verbatim: choice.englishLabel).tag(Optional(choice))
                }
            }
            .pickerStyle(.menu)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 124))], spacing: 26) {
                    ForEach(Self.entries) { entry in
                        VStack(spacing: 10) {
                            AgentBotAvatarView(avatar: entry.avatar, status: status, size: 76)
                            Text(verbatim: entry.label)
                                .font(.caption)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 28)
            }
        }
    }
}
#endif
#endif
