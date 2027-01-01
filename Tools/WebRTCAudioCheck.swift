import Foundation
@preconcurrency import WebRTC

private actor Drops {
    private(set) var count = 0
    func add() { count += 1 }
}

@main
private enum WebRTCAudioCheck {
    private struct Failure: Error {
        let message: String
    }

    #if MOBILE_DESK_DEVICE_CHECK
    private static let audible = false
    #else
    private static let audible = true
    #endif

    private static func expect(_ passed: Bool, _ message: String) throws {
        guard passed else { throw Failure(message: message) }
    }

    static func main() async throws {
        for screen in [false, true] {
            for attempt in ["first call", "reconnect"] {
                try await call(screen: screen, name: "\(attempt), \(screen ? "with" : "without") screen")
            }
        }
        print("WebRTCAudioCheck passed")
    }

    private static func call(screen: Bool, name: String) async throws {
        let drops = Drops()
        let adapter = WebRTCPeerAdapter(config: WebRTCPeerConfig(allowVideoTrack: screen), onMessage: { _ in },
                                        onDisconnected: { await drops.add() })
        _ = try await adapter.createAudioOnlyOffer()
        guard let peer = RTCPeerConnection.latest, let audio = peer.transceivers.first,
              let microphone = audio.sender.track as? RTCAudioTrack,
              let voice = audio.receiver.track as? RTCAudioTrack else {
            throw Failure(message: "\(name): no audio tracks")
        }
        func expectAudio(_ moment: String) throws {
            try expect(microphone.isEnabled == audible, "\(name): microphone \(moment)")
            try expect(voice.isEnabled == audible, "\(name): ChatGPT voice \(moment)")
        }
        try expect(audio.sender.startedEnabled == audible, "\(name): microphone when it joins the call")
        try expectAudio("before the answer")
        try await adapter.applyRemoteAnswer("v=0\r\ns=answer\r\n")
        try expectAudio("after the answer")

        await adapter.setMicrophoneIsolated(true)
        try expect(!microphone.isEnabled, "\(name): microphone while it is off")
        await adapter.setMicrophoneIsolated(false)
        try expectAudio("after the microphone is turned back on")

        peer.delegate?.peerConnection(peer, didChange: RTCIceConnectionState.disconnected)
        for _ in 0..<100 where await drops.count == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try expect(await drops.count == 1, "\(name): a lost connection is reported")
        peer.delegate?.peerConnection(peer, didChange: RTCIceConnectionState.connected)
        try expectAudio("after the connection returns")

        let typed = Data("47 x 39".utf8)
        try await adapter.sendDataChannelMessage(typed)
        try expect(peer.channel?.sent == [typed], "\(name): typed text is sent")
        try expect(await adapter.receivedPacketCount() == 7, "\(name): received packets are counted")
        try expect(peer.transceivers.dropFirst().allSatisfy { $0.sender.track?.isEnabled == true },
                   "\(name): the screen is still sent")
        await adapter.close()
    }
}
