import Foundation

public struct BotColor: Hashable, Sendable {
    public init?(_ css: String) {}
}

@main
struct BotAvatarMotionCheck {
    static func main() {
        for size in [28.0, 56.0] {
            for state in [BotAvatarState.default, .sleeping, .working] {
                let pixel = 1.0 / 3
                let sim = BotAvatarSim(seed: 0.37, state: state)
                var drawn = sim.pose
                var draws = 0
                let seconds = 120
                for _ in 0..<(seconds * 60) {
                    sim.update(1.0 / 60)
                    if sim.pose.visiblyMoved(from: drawn, size: size) {
                        drawn = sim.pose
                        draws += 1
                    }
                    let now = sim.pose
                    let points = size / 100
                    precondition(abs(now.y - drawn.y) * points < pixel, "\(state) height")
                    precondition(abs(now.yaw - drawn.yaw) * 30 * points < pixel, "\(state) turn")
                    precondition(abs(now.blinkL - drawn.blinkL) * 5.4 * points < pixel, "\(state) left eye")
                    precondition(abs(now.blinkR - drawn.blinkR) * 5.4 * points < pixel, "\(state) right eye")
                    precondition(abs(now.lookX - drawn.lookX) * points < pixel, "\(state) look")
                    precondition(abs(now.sy - drawn.sy) * 100 * points < pixel, "\(state) stretch")
                }
                let rate = Double(draws) / Double(seconds)
                print("\(state.rawValue) \(Int(size)) pt: \(String(format: "%.1f", rate)) draws per second")
                precondition(rate < (state == .sleeping ? 20 : state == .default ? 40 : 60), "\(state) \(size) draws \(rate)")
            }
        }
    }
}
