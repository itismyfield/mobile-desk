import Foundation
#if canImport(AVFAudio) && os(iOS)
import AVFAudio
#endif

#if canImport(AVFAudio) && os(iOS)
final class SharedAudioSession: @unchecked Sendable {
    enum Use: Hashable {
        case reading(ObjectIdentifier), dictation(ObjectIdentifier), call, screenShare

        fileprivate var priority: Int {
            switch self {
            case .reading: 0
            case .dictation: 1
            case .call: 2
            case .screenShare: 3
            }
        }
    }

    static let shared = SharedAudioSession()
    private let lock = NSLock()
    private var uses: Set<Use> = []

    func start(_ use: Use, configure: (AVAudioSession) throws -> Void,
               route: (AVAudioSession) throws -> Void = { _ in }) throws {
        try lock.withLock {
            let session = AVAudioSession.sharedInstance()
            let configures = !uses.contains { $0.priority > use.priority }
            do {
                if configures { try configure(session) }
                try session.setActive(true)
                AppHaptics.enableDuringRecording(on: session)
                if configures { try route(session) }
                uses.insert(use)
            } catch {
                try? deactivateIfUnused(session)
                throw error
            }
        }
    }

    func stop(_ use: Use) throws {
        try lock.withLock {
            uses.remove(use)
            try deactivateIfUnused(.sharedInstance())
        }
    }

    private func deactivateIfUnused(_ session: AVAudioSession) throws {
        guard uses.isEmpty else { return }
        try session.setActive(false, options: .notifyOthersOnDeactivation)
    }
}
#endif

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
            activate: { try SharedAudioSession.shared.start(.call, configure: $0.configure, route: $0.route) },
            deactivate: { _ in try? SharedAudioSession.shared.stop(.call) }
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
