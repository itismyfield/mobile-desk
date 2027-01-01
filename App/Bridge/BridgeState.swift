import Foundation
import Observation

struct BridgeAccess: Equatable, Sendable {
    let grantVersion: String?
    let agents: [BridgeAgent]

    init(_ snapshot: BridgeCacheSnapshot) {
        grantVersion = snapshot.grantVersion
        agents = snapshot.agents
    }
}

@MainActor
@Observable
final class BridgeState {
    @ObservationIgnored private let saved: BridgeCacheSnapshot
    @ObservationIgnored private var revision = 0
    private var latest: BridgeCacheSnapshot?
    private var latestAccess: BridgeAccess?

    var snapshot: BridgeCacheSnapshot { latest ?? saved }
    var access: BridgeAccess { latestAccess ?? BridgeAccess(saved) }

    nonisolated init(_ saved: BridgeCacheSnapshot) {
        self.saved = saved
    }

    func receive(_ next: BridgeCacheSnapshot, revision number: Int) {
        guard number > revision else { return }
        revision = number
        latest = next
        latestAccess = BridgeAccess(next)
    }
}
