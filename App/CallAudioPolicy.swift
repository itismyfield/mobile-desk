enum CallAudioRouteMode: String, Sendable {
    case a2dpMediaCoexistence = "a2dp"
    case bluetoothHandsFree = "hfp"
}

struct CallAudioPolicy: Sendable, Equatable {
    enum Category: Sendable { case playAndRecord }
    enum Mode: Sendable { case `default` }
    enum Option: Sendable, Hashable {
        case mixWithOthers, allowBluetoothA2DP, allowBluetoothHFP
    }

    let routeMode: CallAudioRouteMode
    let category = Category.playAndRecord
    let mode = Mode.default
    let requiresManualWebRTCAudio = true
    let deactivatesWithNotifyOthers = true

    init(routeMode: CallAudioRouteMode = .a2dpMediaCoexistence) {
        self.routeMode = routeMode
    }

    var options: Set<Option> {
        switch routeMode {
        case .a2dpMediaCoexistence: [.mixWithOthers, .allowBluetoothA2DP]
        case .bluetoothHandsFree: [.mixWithOthers, .allowBluetoothHFP, .allowBluetoothA2DP]
        }
    }
}

#if canImport(AVFAudio) && os(iOS)
import AVFAudio

extension CallAudioPolicy {
    static var saved: CallAudioPolicy {
        let mode = UserDefaults.standard.string(forKey: "callAudioRouteMode").flatMap(CallAudioRouteMode.init(rawValue:))
        return CallAudioPolicy(routeMode: mode ?? .a2dpMediaCoexistence)
    }

    func configure(_ session: AVAudioSession) throws {
        var flags: AVAudioSession.CategoryOptions = []
        for option in options {
            switch option {
            case .mixWithOthers: flags.insert(.mixWithOthers)
            case .allowBluetoothA2DP: flags.insert(.allowBluetoothA2DP)
            case .allowBluetoothHFP:
                #if compiler(>=6.2)
                flags.insert(.allowBluetoothHFP)
                #else
                flags.insert(.allowBluetooth)
                #endif
            }
        }
        try session.setCategory(.playAndRecord, mode: .default, options: flags)
        AppHaptics.enableDuringRecording(on: session)
    }

    func activate(_ session: AVAudioSession) throws {
        try configure(session)
        try session.setActive(true)
        AppHaptics.enableDuringRecording(on: session)
        do {
            let input: AVAudioSession.Port = routeMode == .a2dpMediaCoexistence ? .builtInMic : .bluetoothHFP
            try session.setPreferredInput(session.availableInputs?.first { $0.portType == input })
            let outputs = session.currentRoute.outputs
            let builtInOnly = !outputs.isEmpty && outputs.allSatisfy {
                $0.portType == .builtInReceiver || $0.portType == .builtInSpeaker
            }
            try session.overrideOutputAudioPort(builtInOnly ? .speaker : .none)
        } catch {
            try? deactivate(session)
            throw error
        }
    }

    func deactivate(_ session: AVAudioSession) throws {
        try session.setActive(false, options: deactivatesWithNotifyOthers ? .notifyOthersOnDeactivation : [])
    }
}
#endif
