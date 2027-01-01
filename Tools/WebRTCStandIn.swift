import CoreVideo
import Foundation

public func RTCInitializeSSL() -> Bool { true }

public enum RTCSdpSemantics { case unifiedPlan }
public enum RTCSdpType { case offer, answer }
public enum RTCIceGatheringState { case new, gathering, complete }
public enum RTCIceConnectionState { case new, checking, connected, completed, failed, disconnected, closed }
public enum RTCSignalingState { case stable, closed }
public enum RTCDataChannelState { case connecting, open, closing, closed }
public enum RTCRtpTransceiverDirection { case sendRecv, sendOnly }
public enum RTCDegradationPreference: Int { case maintainResolution = 2 }
public enum RTCVideoRotation { case _0 }

public final class RTCIceServer {
    public init(urlStrings: [String]) {}
}

public final class RTCConfiguration {
    public var sdpSemantics = RTCSdpSemantics.unifiedPlan
    public var iceServers: [RTCIceServer] = []
    public init() {}
}

public final class RTCMediaConstraints {
    public init(mandatoryConstraints: [String: String]?, optionalConstraints: [String: String]?) {}
}

public final class RTCSessionDescription {
    public let sdp: String
    public init(type: RTCSdpType, sdp: String) { self.sdp = sdp }
}

public class RTCMediaStreamTrack {
    public var isEnabled = true
}

public final class RTCAudioSource {}
public final class RTCAudioTrack: RTCMediaStreamTrack {}
public final class RTCVideoTrack: RTCMediaStreamTrack {}

public protocol RTCVideoCapturerDelegate: AnyObject {
    func capturer(_ capturer: RTCVideoCapturer, didCapture frame: RTCVideoFrame)
}

public final class RTCVideoCapturer {
    public init(delegate: any RTCVideoCapturerDelegate) {}
}

public final class RTCVideoSource: RTCVideoCapturerDelegate {
    public func capturer(_ capturer: RTCVideoCapturer, didCapture frame: RTCVideoFrame) {}
}

public final class RTCCVPixelBuffer {
    public init(pixelBuffer: CVPixelBuffer) {}
}

public final class RTCVideoFrame {
    public init(buffer: RTCCVPixelBuffer, rotation: RTCVideoRotation, timeStampNs: Int64) {}
}

public final class RTCRtpParameters {
    public var degradationPreference: NSNumber?
}

public final class RTCRtpSender {
    public var parameters = RTCRtpParameters()
    public let track: RTCMediaStreamTrack?
    public let startedEnabled: Bool

    init(track: RTCMediaStreamTrack) {
        self.track = track
        startedEnabled = track.isEnabled
    }
}

public final class RTCRtpReceiver {
    public let track: RTCMediaStreamTrack?
    init(track: RTCMediaStreamTrack) { self.track = track }
}

public final class RTCRtpTransceiverInit {
    public var direction = RTCRtpTransceiverDirection.sendRecv
    public var streamIds: [String] = []
    public init() {}
}

public final class RTCRtpTransceiver {
    public let sender: RTCRtpSender
    public let receiver: RTCRtpReceiver

    init(sending track: RTCMediaStreamTrack) {
        sender = RTCRtpSender(track: track)
        receiver = RTCRtpReceiver(track: track is RTCAudioTrack ? RTCAudioTrack() : RTCVideoTrack())
    }
}

public final class RTCDataBuffer {
    public let data: Data
    public init(data: Data, isBinary: Bool) { self.data = data }
}

public final class RTCDataChannelConfiguration {
    public var isNegotiated = false
    public var channelId: Int32 = -1
    public var isOrdered = true
    public init() {}
}

public protocol RTCDataChannelDelegate: AnyObject {
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel)
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer)
}

public final class RTCDataChannel {
    public weak var delegate: (any RTCDataChannelDelegate)?
    public private(set) var readyState = RTCDataChannelState.open
    public private(set) var sent: [Data] = []

    public func sendData(_ buffer: RTCDataBuffer) -> Bool {
        sent.append(buffer.data)
        return true
    }

    public func close() { readyState = .closed }
}

public final class RTCMediaStream {}
public final class RTCIceCandidate {}

public final class RTCStatistics {
    public let type: String
    public let values: [String: NSObject]

    init(type: String, values: [String: NSObject]) {
        self.type = type
        self.values = values
    }
}

public final class RTCStatisticsReport {
    public let statistics: [String: RTCStatistics]
    init(_ statistics: [String: RTCStatistics]) { self.statistics = statistics }
}

public protocol RTCPeerConnectionDelegate: AnyObject {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState)
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream)
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream)
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection)
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState)
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState)
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate)
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate])
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel)
}

public final class RTCPeerConnection {
    nonisolated(unsafe) public static var latest: RTCPeerConnection?
    public weak var delegate: (any RTCPeerConnectionDelegate)?
    public let iceGatheringState = RTCIceGatheringState.complete
    public private(set) var localDescription: RTCSessionDescription?
    public private(set) var transceivers: [RTCRtpTransceiver] = []
    public private(set) var channel: RTCDataChannel?

    init(delegate: (any RTCPeerConnectionDelegate)?) {
        self.delegate = delegate
        Self.latest = self
    }

    public func add(_ track: RTCMediaStreamTrack, streamIds: [String]) -> RTCRtpSender? {
        addTransceiver(with: track, init: RTCRtpTransceiverInit())?.sender
    }

    public func addTransceiver(with track: RTCMediaStreamTrack, init: RTCRtpTransceiverInit) -> RTCRtpTransceiver? {
        transceivers.append(RTCRtpTransceiver(sending: track))
        return transceivers.last
    }

    public func dataChannel(forLabel label: String, configuration: RTCDataChannelConfiguration) -> RTCDataChannel? {
        channel = RTCDataChannel()
        return channel
    }

    public func offer(for constraints: RTCMediaConstraints,
                      completionHandler: @escaping (RTCSessionDescription?, (any Error)?) -> Void) {
        completionHandler(RTCSessionDescription(type: .offer, sdp: "v=0\r\ns=offer\r\n"), nil)
    }

    public func setLocalDescription(_ description: RTCSessionDescription,
                                    completionHandler: @escaping ((any Error)?) -> Void) {
        localDescription = description
        completionHandler(nil)
    }

    public func setRemoteDescription(_ description: RTCSessionDescription,
                                     completionHandler: @escaping ((any Error)?) -> Void) {
        completionHandler(nil)
    }

    public func statistics(completionHandler: @escaping (RTCStatisticsReport) -> Void) {
        completionHandler(RTCStatisticsReport([
            "pair": RTCStatistics(type: "candidate-pair", values: ["packetsReceived": NSNumber(value: 7)]),
        ]))
    }

    public func close() {}
}

public final class RTCPeerConnectionFactory {
    public init() {}

    public func peerConnection(with configuration: RTCConfiguration, constraints: RTCMediaConstraints,
                               delegate: (any RTCPeerConnectionDelegate)?) -> RTCPeerConnection? {
        RTCPeerConnection(delegate: delegate)
    }

    public func audioSource(with constraints: RTCMediaConstraints?) -> RTCAudioSource { RTCAudioSource() }
    public func audioTrack(with source: RTCAudioSource, trackId: String) -> RTCAudioTrack { RTCAudioTrack() }
    public func videoSource(forScreenCast: Bool) -> RTCVideoSource { RTCVideoSource() }
    public func videoTrack(with source: RTCVideoSource, trackId: String) -> RTCVideoTrack { RTCVideoTrack() }
}
