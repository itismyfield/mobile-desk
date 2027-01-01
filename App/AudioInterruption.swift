#if os(iOS)
import AVFAudio

extension Notification {
    @diagnose(DeprecatedDeclaration, as: ignored, reason: "The iOS 27 replacement is not verified with phone calls on a device")
    var beganAudioInterruption: Bool {
        userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
    }
}
#endif
