import Foundation
import Observation

@MainActor
@Observable
final class BridgeState {
    @ObservationIgnored private let saved: BridgeCacheSnapshot
    @ObservationIgnored private var revision = 0
    private var latest: BridgeCacheSnapshot?

    var snapshot: BridgeCacheSnapshot { latest ?? saved }

    nonisolated init(_ saved: BridgeCacheSnapshot) {
        self.saved = saved
    }

    func receive(_ next: BridgeCacheSnapshot, revision number: Int) {
        guard number > revision else { return }
        revision = number
        latest = next
    }
}
