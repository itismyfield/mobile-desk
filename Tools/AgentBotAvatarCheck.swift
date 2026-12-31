import Foundation

@main
struct AgentBotAvatarCheck {
    struct Row: Decodable {
        let agentID: String
        let expected: AgentBotAvatar
    }

    static func main() throws {
        let url = URL(fileURLWithPath: "Tests/Fixtures/bot_avatar_roster_24.json")
        let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: url))
        precondition(rows.count == 24)
        var roster = AgentBotAvatar.Roster()
        var appearances = Set<String>()
        var seeds = Set<UInt32>()
        for row in rows {
            let avatar = roster.avatar(for: row.agentID)
            precondition(avatar == row.expected, row.agentID)
            precondition(seeds.insert(avatar.seed).inserted, row.agentID)
            let appearance = [avatar.shape, avatar.color, avatar.face].joined(separator: "/")
            precondition(appearances.insert(appearance).inserted, appearance)
        }
        var fresh = AgentBotAvatar.Roster()
        for row in rows.reversed() {
            precondition(fresh.avatar(for: row.agentID) == row.expected)
        }

        let targetSlot = roster.slots["agent-01"]
        let collisionID = (100...50_000).lazy.map { "agent-\($0)" }.first { candidate in
            var isolated = AgentBotAvatar.Roster()
            _ = isolated.avatar(for: candidate)
            return isolated.slots[candidate] == targetSlot
        }!
        var isolated = AgentBotAvatar.Roster()
        _ = isolated.avatar(for: collisionID)
        precondition(isolated.slots[collisionID] == targetSlot)
        let resolved = roster.avatar(for: collisionID)
        precondition(Set(roster.slots.values).count == 25)
        let data = try PropertyListEncoder().encode(roster.slots)
        var restored = AgentBotAvatar.Roster(slots: try PropertyListDecoder().decode([String: Int].self, from: data))
        precondition(restored.avatar(for: collisionID) == resolved)
        for row in rows.reversed() {
            precondition(restored.avatar(for: row.agentID) == row.expected)
        }
    }
}
