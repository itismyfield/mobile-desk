import Foundation
#if canImport(AVFAudio) && os(iOS)
import AVFAudio
#endif

final class ScreenShareAudioOwner: @unchecked Sendable {
    static let shared = ScreenShareAudioOwner()
    private let lock = NSLock()
    private var active = false

    var isActive: Bool { lock.withLock { active } }

    func setActive(_ value: Bool) {
        lock.withLock { active = value }
    }
}

struct SystemCallAudio: CallAudioActivator {
    private let start: @Sendable (CallAudioPolicy) async throws -> Void
    private let stop: @Sendable (CallAudioPolicy) async -> Void

    init(
        activate: @escaping @Sendable (CallAudioPolicy) async throws -> Void,
        deactivate: @escaping @Sendable (CallAudioPolicy) async -> Void
    ) {
        start = activate
        stop = deactivate
    }

    #if canImport(AVFAudio) && os(iOS)
    init() {
        self.init(
            activate: {
                if ScreenShareAudioOwner.shared.isActive {
                    let session = AVAudioSession.sharedInstance()
                    try session.setActive(true)
                    AppHaptics.enableDuringRecording(on: session)
                    return
                }
                try $0.activate(AVAudioSession.sharedInstance())
            },
            deactivate: {
                guard !ScreenShareAudioOwner.shared.isActive else { return }
                try? $0.deactivate(AVAudioSession.sharedInstance())
            }
        )
    }
    #endif

    func activate(policy: CallAudioPolicy) async throws {
        try await start(policy)
    }

    func deactivate(policy: CallAudioPolicy) async {
        await stop(policy)
    }
}
