import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(WebRTC)
@preconcurrency import WebRTC
import CoreVideo
#if os(iOS)
import AVFAudio
import CoreMedia
import AudioToolbox
#endif
#endif

enum WebRTCPeerError: Error, Sendable, Equatable {
    case invalidICEServer, invalidChannelLabel, frameworkUnavailable
    case invalidState, setupFailed, negotiationFailed, sendFailed
}

struct WebRTCPeerConfig: Sendable, Equatable {
    var audioOnly: Bool { !allowVideoTrack }
    let allowVideoTrack: Bool
    let allowScreenTrack: Bool
    let useManualAudio = true
    let dataChannelLabel: String
    let iceServers: [String]

    init(allowVideoTrack: Bool = false, allowScreenTrack: Bool = false) {
        self.allowVideoTrack = allowVideoTrack
        self.allowScreenTrack = allowVideoTrack && allowScreenTrack
        dataChannelLabel = ""
        iceServers = []
    }

    init(allowVideoTrack: Bool = false, allowScreenTrack: Bool = false,
         dataChannelLabel: String = "", iceServers: [String] = []) throws {
        guard dataChannelLabel.utf8.count <= 65535,
              !dataChannelLabel.utf8.contains(0) else { throw WebRTCPeerError.invalidChannelLabel }
        guard iceServers.allSatisfy(Self.validServer) else { throw WebRTCPeerError.invalidICEServer }
        self.dataChannelLabel = dataChannelLabel
        self.iceServers = iceServers
        self.allowVideoTrack = allowVideoTrack
        self.allowScreenTrack = allowVideoTrack && allowScreenTrack
    }

    func acceptsAnswer(_ sdp: String) -> Bool {
        !sdp.isEmpty && !sdp.utf8.contains(0)
    }

    private static func validServer(_ value: String) -> Bool {
        guard let colon = value.firstIndex(of: ":") else { return false }
        let scheme = value[..<colon].lowercased()
        guard ["stun", "stuns", "turn", "turns"].contains(scheme) else { return false }
        let parts = value[value.index(after: colon)...].split(separator: "?", omittingEmptySubsequences: false)
        if parts.count > 1 {
            guard parts.count == 2, scheme.hasPrefix("turn"),
                  parts[1] == "transport=tcp" || (scheme == "turn" && parts[1] == "transport=udp")
            else { return false }
        }
        guard var host = parts.first, host.utf8.allSatisfy({ (33...126).contains($0) }) else { return false }
        if !host.hasSuffix("]"), let separator = host.lastIndex(of: ":") {
            let port = host[host.index(after: separator)...]
            guard port.allSatisfy(\.isNumber), let number = UInt16(port), number > 0 else { return false }
            host = host[..<separator]
        }
        guard !host.isEmpty else { return false }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            var ip = in6_addr()
            return inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &ip) == 1
        }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            var ip = in_addr()
            return inet_pton(AF_INET, String(host), &ip) == 1
        }
        return host.utf8.count <= 253 && host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            (1...63).contains($0.count) && $0.first != "-" && $0.last != "-" &&
            $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }
    }
}

actor WebRTCPeerAdapter: SkydivePeerConnection {
    let config: WebRTCPeerConfig
    private let onMessage: @Sendable (Data) async -> Void
    private let onDisconnected: @Sendable () async -> Void

    init(
        config: WebRTCPeerConfig = WebRTCPeerConfig(),
        onMessage: @escaping @Sendable (Data) async -> Void,
        onDisconnected: @escaping @Sendable () async -> Void
    ) {
        self.config = config
        self.onMessage = onMessage
        self.onDisconnected = onDisconnected
    }

    func setMicrophoneIsolated(_ isolated: Bool) {
        #if canImport(WebRTC) && !MOBILE_DESK_DEVICE_CHECK
        microphoneTrack?.isEnabled = !isolated
        #endif
    }

    #if canImport(WebRTC)
    private enum Phase {
        case idle, creating, settingLocal, gathering, offered, answering, active, closed
    }

    private static let sslReady = RTCInitializeSSL()
    private var phase = Phase.idle
    private var factory: RTCPeerConnectionFactory?
    private var peer: RTCPeerConnection?
    private var microphoneTrack: RTCAudioTrack?
    private var channel: RTCDataChannel?
    private var delegate: PeerDelegate?
    private var eventsTask: Task<Void, Never>?
    private var gatheringTimeout: Task<Void, Never>?
    private var pendingOffer: CheckedContinuation<String, Error>?
    private var pendingAnswer: CheckedContinuation<Void, Error>?
    nonisolated let videoInput = WebRTCVideoInput()
    #if os(iOS)
    nonisolated let externalMicrophone = WebRTCExternalMicrophone()
    #endif

    func createAudioOnlyOffer() async throws -> String {
        guard phase == .idle else { throw WebRTCPeerError.invalidState }
        phase = .creating
        do {
            try preparePeer()
        } catch {
            close()
            throw error
        }
        guard let peer else { throw WebRTCPeerError.setupFailed }
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: ["OfferToReceiveAudio": "true", "OfferToReceiveVideo": "false"],
            optionalConstraints: nil
        )
        return try await withCheckedThrowingContinuation { continuation in
            pendingOffer = continuation
            peer.offer(for: constraints) { @Sendable [weak self] description, error in
                let text = error == nil ? description?.sdp : nil
                Task { await self?.installOffer(text) }
            }
        }
    }

    private func preparePeer() throws {
        guard Self.sslReady else { throw WebRTCPeerError.setupFailed }
        #if os(iOS)
        let audio = RTCAudioSession.sharedInstance()
        audio.useManualAudio = true
        audio.isAudioEnabled = false
        preserveAudioPolicy()
        #endif

        let factory: RTCPeerConnectionFactory
        #if os(iOS)
        if config.allowScreenTrack {
            guard #available(iOS 27.0, *) else { throw WebRTCPeerError.setupFailed }
            factory = RTCPeerConnectionFactory(
                encoderFactory: RTCDefaultVideoEncoderFactory(),
                decoderFactory: RTCDefaultVideoDecoderFactory(),
                audioDevice: externalMicrophone
            )
        } else {
            factory = RTCPeerConnectionFactory()
        }
        #else
        factory = RTCPeerConnectionFactory()
        #endif
        self.factory = factory
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        configuration.iceServers = config.iceServers.map { RTCIceServer(urlStrings: [$0]) }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let (events, sink) = AsyncStream<PeerDelegate.Event>.makeStream()
        let delegate = PeerDelegate(sink: sink) { [weak self] in
            Task { await self?.gatheringComplete() }
        }
        self.delegate = delegate
        let connection: RTCPeerConnection? = factory.peerConnection(
            with: configuration, constraints: constraints, delegate: delegate
        )
        guard let connection else { throw WebRTCPeerError.setupFailed }
        peer = connection
        let source = factory.audioSource(with: constraints)
        let track = factory.audioTrack(with: source, trackId: "skydive-audio")
        microphoneTrack = track
        #if MOBILE_DESK_DEVICE_CHECK
        track.isEnabled = false
        #endif
        guard connection.add(track, streamIds: ["skydive"]) != nil else { throw WebRTCPeerError.setupFailed }
        #if MOBILE_DESK_DEVICE_CHECK
        guard let voice = connection.transceivers.first?.receiver.track else { throw WebRTCPeerError.setupFailed }
        voice.isEnabled = false
        #endif
        if config.allowVideoTrack {
            let source = factory.videoSource(forScreenCast: true)
            let track = factory.videoTrack(with: source, trackId: "skydive-video")
            let settings = RTCRtpTransceiverInit()
            settings.direction = .sendOnly
            settings.streamIds = ["skydive"]
            guard let transceiver = connection.addTransceiver(with: track, init: settings) else {
                throw WebRTCPeerError.setupFailed
            }
            let parameters = transceiver.sender.parameters
            parameters.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainResolution.rawValue)
            transceiver.sender.parameters = parameters
            videoInput.attach(source)
        }

        let settings = RTCDataChannelConfiguration()
        settings.isNegotiated = true
        settings.channelId = 0
        settings.isOrdered = true
        guard let channel = connection.dataChannel(forLabel: config.dataChannelLabel, configuration: settings)
        else { throw WebRTCPeerError.setupFailed }
        self.channel = channel
        channel.delegate = delegate

        eventsTask = Task { [weak self] in
            var disconnected = false
            for await event in events {
                guard !Task.isCancelled, let self else { return }
                switch event {
                case .message(let data):
                    await self.onMessage(data)
                case .lost:
                    if !disconnected { await self.onDisconnected() }
                    disconnected = true
                case .connected:
                    disconnected = false
                }
            }
        }
    }

    #if os(iOS)
    private func preserveAudioPolicy() {
        let session = AVAudioSession.sharedInstance()
        let configuration = RTCAudioSessionConfiguration.webRTC()
        configuration.category = session.category.rawValue
        configuration.categoryOptions = session.categoryOptions
        configuration.mode = session.mode.rawValue
        RTCAudioSessionConfiguration.setWebRTC(configuration)
    }
    #endif

    private func installOffer(_ sdp: String?) {
        guard phase == .creating, let peer else { return }
        guard let sdp, !sdp.isEmpty else {
            finish(.negotiationFailed)
            return
        }
        phase = .settingLocal
        let offer = RTCSessionDescription(type: .offer, sdp: sdp)
        peer.setLocalDescription(offer) { @Sendable [weak self] error in
            let success = error == nil
            Task { await self?.localDescriptionSet(success) }
        }
    }

    private func localDescriptionSet(_ success: Bool) {
        guard phase == .settingLocal, let peer else { return }
        guard success else {
            finish(.negotiationFailed)
            return
        }
        phase = .gathering
        if peer.iceGatheringState == .complete {
            gatheringComplete()
            return
        }
        gatheringTimeout = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 5_000_000_000)
            } catch {
                return
            }
            await self?.gatheringExpired()
        }
    }

    private func gatheringExpired() {
        gatheringComplete()
    }

    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    private var offerIceCandidates = 0
    #endif

    private func gatheringComplete() {
        guard phase == .gathering else { return }
        guard let sdp = peer?.localDescription?.sdp, !sdp.isEmpty else {
            finish(.negotiationFailed)
            return
        }
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        offerIceCandidates = sdp.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("a=candidate:") }.count
        #endif
        gatheringTimeout?.cancel()
        gatheringTimeout = nil
        phase = .offered
        let continuation = pendingOffer
        pendingOffer = nil
        continuation?.resume(returning: sdp)
    }

    func applyRemoteAnswer(_ sdp: String) async throws {
        guard phase == .offered, let peer else { throw WebRTCPeerError.invalidState }
        guard config.acceptsAnswer(sdp) else { throw WebRTCPeerError.negotiationFailed }
        phase = .answering
        let answer = RTCSessionDescription(type: .answer, sdp: sdp)
        try await withCheckedThrowingContinuation { continuation in
            pendingAnswer = continuation
            peer.setRemoteDescription(answer) { @Sendable [weak self] error in
                let success = error == nil
                Task { await self?.remoteDescriptionSet(success) }
            }
        }
    }

    private func remoteDescriptionSet(_ success: Bool) {
        guard phase == .answering else { return }
        let continuation = pendingAnswer
        pendingAnswer = nil
        guard success else {
            phase = .offered
            continuation?.resume(throwing: WebRTCPeerError.negotiationFailed)
            return
        }
        phase = .active
        videoInput.activate()
        #if os(iOS)
        preserveAudioPolicy()
        if !config.allowScreenTrack { RTCAudioSession.sharedInstance().isAudioEnabled = true }
        #endif
        continuation?.resume()
    }

    func sendDataChannelMessage(_ data: Data) throws {
        guard phase == .active, let channel, channel.readyState == .open else {
            throw WebRTCPeerError.invalidState
        }
        guard channel.sendData(RTCDataBuffer(data: data, isBinary: false)) else {
            throw WebRTCPeerError.sendFailed
        }
    }

    func microphoneLevel() async -> Double? {
        guard phase == .active, let peer else { return nil }
        return await withCheckedContinuation { continuation in
            peer.statistics { report in
                continuation.resume(returning: report.statistics.values
                    .filter { $0.type == "media-source" && $0.values["kind"] as? String == "audio" }
                    .compactMap { ($0.values["audioLevel"] as? NSNumber)?.doubleValue }
                    .max())
            }
        }
    }

    func receivedPacketCount() async -> Int? {
        guard phase == .active, let peer else { return nil }
        return await withCheckedContinuation { continuation in
            peer.statistics { report in
                continuation.resume(returning: report.statistics.values
                    .filter { $0.type == "candidate-pair" }
                    .flatMap { pair in
                        ["packetsReceived", "responsesReceived", "requestsReceived"]
                            .compactMap { (pair.values[$0] as? NSNumber)?.intValue }
                    }
                    .reduce(0, +))
            }
        }
    }

    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    func iceCandidateCount() -> Int { offerIceCandidates }

    func outboundAudioBytes() async -> Int64 {
        guard let peer else { return 0 }
        return await withCheckedContinuation { continuation in
            peer.statistics { report in
                var total: Int64 = 0
                for (_, stat) in report.statistics where stat.type == "outbound-rtp" {
                    let kind = (stat.values["kind"] as? String) ?? (stat.values["mediaType"] as? String)
                    if kind == "audio", let num = stat.values["bytesSent"] as? NSNumber {
                        total += num.int64Value
                    }
                }
                continuation.resume(returning: total)
            }
        }
    }
    #endif

    func close() {
        finish(.invalidState)
    }

    private func finish(_ error: WebRTCPeerError) {
        guard phase != .closed else { return }
        phase = .closed
        videoInput.close()
        #if os(iOS)
        RTCAudioSession.sharedInstance().isAudioEnabled = false
        #endif
        gatheringTimeout?.cancel()
        gatheringTimeout = nil
        eventsTask?.cancel()
        eventsTask = nil
        delegate?.sink.finish()
        channel?.delegate = nil
        peer?.delegate = nil
        channel?.close()
        peer?.close()
        channel = nil
        peer = nil
        microphoneTrack = nil
        delegate = nil
        factory = nil
        pendingOffer?.resume(throwing: error)
        pendingOffer = nil
        pendingAnswer?.resume(throwing: error)
        pendingAnswer = nil
    }
    #else
    func createAudioOnlyOffer() async throws -> String { throw WebRTCPeerError.frameworkUnavailable }
    func applyRemoteAnswer(_ sdp: String) async throws { throw WebRTCPeerError.frameworkUnavailable }
    func sendDataChannelMessage(_ data: Data) async throws { throw WebRTCPeerError.frameworkUnavailable }
    func microphoneLevel() async -> Double? { nil }
    func receivedPacketCount() async -> Int? { nil }
    func close() async {}
    #endif
}

#if canImport(WebRTC)
final class WebRTCVideoInput: @unchecked Sendable {
    private let lock = NSLock()
    private var source: RTCVideoSource?
    private var capturer: RTCVideoCapturer?
    private var active = false

    fileprivate func attach(_ source: RTCVideoSource) {
        lock.withLock {
            self.source = source
            capturer = RTCVideoCapturer(delegate: source)
        }
    }

    fileprivate func activate() {
        lock.withLock { active = true }
    }

    fileprivate func close() {
        lock.withLock {
            active = false
            source = nil
            capturer = nil
        }
    }

    func send(_ pixels: CVPixelBuffer) -> Bool {
        lock.withLock {
            guard active, let capturer, let source else { return false }
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixels), rotation: ._0,
                                      timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds))
            source.capturer(capturer, didCapture: frame)
            return true
        }
    }
}

private final class PeerDelegate: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    enum Event: Sendable {
        case message(Data), lost, connected
    }

    let sink: AsyncStream<Event>.Continuation
    private let onGathered: @Sendable () -> Void

    init(sink: AsyncStream<Event>.Continuation, onGathered: @escaping @Sendable () -> Void) {
        self.sink = sink
        self.onGathered = onGathered
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete { onGathered() }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        switch newState {
        case .disconnected, .failed:
            sink.yield(.lost)
        case .connected, .completed:
            sink.yield(.connected)
        default:
            break
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        sink.yield(.message(buffer.data))
    }

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}
#endif

#if canImport(WebRTC) && os(iOS)
final class WebRTCExternalMicrophone: NSObject, RTCAudioDevice, @unchecked Sendable {
    let deviceInputSampleRate = 48_000.0
    let deviceOutputSampleRate = 48_000.0
    let inputIOBufferDuration = 0.01
    let outputIOBufferDuration = 0.01
    let inputNumberOfChannels = 1
    let outputNumberOfChannels = 1
    let inputLatency = 0.0
    let outputLatency = 0.0

    private let lock = NSLock()
    private var delegate: (any RTCAudioDeviceDelegate)?
    private var recording = false
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var injectedCount = 0
    private var deliveredCount = 0
    private var peakAmplitude = 0.0
    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    private var silentPlayout = false
    private var liveMicMuted = false
    private var playoutActiveFrames: Int64 = 0
    private var playoutPeak = 0.0
    #endif
    private let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                    channels: 1, interleaved: true)!
    private(set) var isPlayoutInitialized = false
    private(set) var isRecordingInitialized = false
    var isInitialized: Bool { lock.withLock { delegate != nil } }
    var isRecording: Bool { lock.withLock { recording } }
    var isPlaying: Bool { engine?.isRunning == true }

    func microphoneStats() -> (inCount: Int, delivered: Int, recording: Bool, peak: Double) {
        lock.withLock {
            let result = (injectedCount, deliveredCount, recording, peakAmplitude)
            peakAmplitude = 0.0
            return result
        }
    }

    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    func setSilentPlayout(_ enabled: Bool) {
        lock.withLock { silentPlayout = enabled }
        engine?.mainMixerNode.outputVolume = enabled ? 0.0 : 1.0
    }

    func setLiveMicMuted(_ muted: Bool) {
        lock.withLock { liveMicMuted = muted }
    }

    func playoutStats() -> (activeMs: Int, peak: Double) {
        lock.withLock {
            let ms = Int((playoutActiveFrames * 1000) / 48_000)
            return (ms, playoutPeak)
        }
    }

    func injectPCM16(_ data: Data) {
        let frameCount = data.count / 2
        guard frameCount > 0, let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(frameCount)),
              let dst = output.int16ChannelData?[0] else { return }
        output.frameLength = AVAudioFrameCount(frameCount)
        data.withUnsafeBytes { raw in
            guard let src = raw.bindMemory(to: Int16.self).baseAddress else { return }
            dst.update(from: src, count: frameCount)
        }
        lock.withLock {
            injectedCount += 1
            guard recording, let delegate else { return }
            var peak = 0
            for idx in 0..<frameCount {
                let level = abs(Int(dst[idx]))
                if level > peak { peak = level }
            }
            let normalized = Double(peak) / 32768.0
            if normalized > peakAmplitude { peakAmplitude = normalized }
            var flags = AudioUnitRenderActionFlags()
            var timestamp = AudioTimeStamp()
            timestamp.mHostTime = mach_absolute_time()
            timestamp.mFlags = .hostTimeValid
            let status = delegate.deliverRecordedData(&flags, &timestamp, 1, output.frameLength,
                                                      output.mutableAudioBufferList, nil, nil)
            if status == noErr { deliveredCount += 1 }
        }
    }
    #endif

    func initialize(with delegate: any RTCAudioDeviceDelegate) -> Bool {
        lock.withLock { self.delegate = delegate }
        return true
    }

    func terminateDevice() -> Bool {
        _ = stopRecording()
        _ = stopPlayout()
        lock.withLock { delegate = nil }
        isPlayoutInitialized = false
        isRecordingInitialized = false
        return true
    }

    func initializePlayout() -> Bool {
        isPlayoutInitialized = isInitialized
        return isPlayoutInitialized
    }

    func startPlayout() -> Bool {
        guard isPlayoutInitialized, let delegate = lock.withLock({ delegate }) else { return false }
        if isPlaying { return true }
        let playout = delegate.getPlayoutData
        let node = AVAudioSourceNode(format: pcm) { [weak self] _, timestamp, frames, output in
            var flags = AudioUnitRenderActionFlags()
            let status = playout(&flags, timestamp, 0, frames, output)
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            if status == noErr, let self,
               let buf = UnsafeMutableAudioBufferListPointer(output).first,
               let ptr = buf.mData?.assumingMemoryBound(to: Int16.self) {
                let count = Int(frames)
                var peak = 0
                for idx in 0..<count {
                    let level = abs(Int(ptr[idx]))
                    if level > peak { peak = level }
                }
                let norm = Double(peak) / 32768.0
                self.lock.withLock {
                    if norm > self.playoutPeak { self.playoutPeak = norm }
                    if norm > 0.01 { self.playoutActiveFrames += Int64(count) }
                }
            }
            #endif
            return status
        }
        let engine = AVAudioEngine()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: pcm)
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        if lock.withLock({ silentPlayout }) {
            engine.mainMixerNode.outputVolume = 0.0
        }
        #endif
        do {
            try engine.start()
            self.engine = engine
            return true
        } catch {
            return false
        }
    }

    func stopPlayout() -> Bool {
        engine?.stop()
        engine = nil
        return true
    }

    func initializeRecording() -> Bool {
        isRecordingInitialized = isInitialized
        return isRecordingInitialized
    }

    func startRecording() -> Bool {
        guard isRecordingInitialized else { return false }
        lock.withLock { recording = true }
        return true
    }

    func stopRecording() -> Bool {
        lock.withLock {
            recording = false
            converter = nil
        }
        return true
    }

    func inject(_ sample: CMSampleBuffer) {
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        if lock.withLock({ liveMicMuted }) { return }
        #endif
        lock.withLock { injectedCount += 1 }
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = AVAudioFormat(streamDescription: stream),
              format.sampleRate > 0, format.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM,
              let frames = Int32(exactly: CMSampleBufferGetNumSamples(sample)), frames > 0,
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames)) else { return }
        input.frameLength = UInt32(frames)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: frames,
                                                          into: input.mutableAudioBufferList) == noErr else { return }
        lock.withLock {
            guard recording, let delegate else { return }
            if converter?.inputFormat != format {
                converter = AVAudioConverter(from: format, to: pcm)
            }
            let capacity = ceil(Double(frames) * deviceInputSampleRate / format.sampleRate) + 32
            guard let converter, let size = UInt32(exactly: capacity),
                  let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: size) else { return }
            let packet = MicrophonePacket(input)
            let result = converter.convert(to: output, error: nil) { _, status in
                let data = packet.take()
                status.pointee = data == nil ? .noDataNow : .haveData
                return data
            }
            guard result != .error, output.frameLength > 0 else { return }
            if let channel = output.int16ChannelData?[0] {
                var peak = 0
                for idx in 0..<Int(output.frameLength) {
                    let level = abs(Int(channel[idx]))
                    if level > peak { peak = level }
                }
                let normalized = Double(peak) / 32768.0
                if normalized > peakAmplitude { peakAmplitude = normalized }
            }
            var flags = AudioUnitRenderActionFlags()
            var timestamp = AudioTimeStamp()
            timestamp.mHostTime = mach_absolute_time()
            timestamp.mFlags = .hostTimeValid
            let status = delegate.deliverRecordedData(&flags, &timestamp, 1, output.frameLength,
                                                      output.mutableAudioBufferList, nil, nil)
            if status == noErr { deliveredCount += 1 }
        }
    }

    private final class MicrophonePacket: @unchecked Sendable {
        private var buffer: AVAudioPCMBuffer?

        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }

        func take() -> AVAudioPCMBuffer? {
            defer { buffer = nil }
            return buffer
        }
    }
}
#endif
