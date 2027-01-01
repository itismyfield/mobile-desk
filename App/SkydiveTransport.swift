import Foundation

protocol SkydivePeerConnection: Sendable {
    func createAudioOnlyOffer() async throws -> String
    func applyRemoteAnswer(_ sdp: String) async throws
    func sendDataChannelMessage(_ data: Data) async throws
    func setMicrophoneIsolated(_ isolated: Bool) async
    func microphoneLevel() async -> Double?
    func receivedPacketCount() async -> Int?
    func close() async
}

protocol CallAudioActivator: Sendable {
    func activate(policy: CallAudioPolicy) async throws
    func deactivate(policy: CallAudioPolicy) async
}

protocol SkydiveTransportEvents: Sendable {
    func onComputer(_ event: SkydiveInboundEvent, connectionID: Int) async
    func onTurnCompleted(connectionID: Int) async
    func onBargeIn(connectionID: Int) async
    func onRemoteError(connectionID: Int, code: String, param: String?) async
}

actor SkydiveTransport: CallTransport {
    private struct Connection {
        let id: Int
        let peer: any SkydivePeerConnection
        let activation: Task<Void, Error>
        var negotiation: Task<Void, Error>?
    }

    private let account: SkydiveAccountClient
    private let peerFactory: @Sendable (Int, Bool) -> any SkydivePeerConnection
    private let audioPolicy: CallAudioPolicy
    private let audioActivator: any CallAudioActivator
    private let events: any SkydiveTransportEvents
    private let historyProvider: @Sendable () async -> SkydiveHistorySnapshot
    private let historyIngest: @Sendable (Data, Int) async -> SkydiveHistoryIngestResult
    private var connection: Connection?
    private var cleanup: Task<Void, Never>?

    init(
        account: SkydiveAccountClient,
        peerFactory: @escaping @Sendable (Int, Bool) -> any SkydivePeerConnection,
        audioPolicy: CallAudioPolicy = CallAudioPolicy(),
        audioActivator: any CallAudioActivator,
        events: any SkydiveTransportEvents,
        historyProvider: @escaping @Sendable () async -> SkydiveHistorySnapshot,
        historyIngest: @escaping @Sendable (Data, Int) async -> SkydiveHistoryIngestResult
    ) {
        self.account = account
        self.peerFactory = peerFactory
        self.audioPolicy = audioPolicy
        self.audioActivator = audioActivator
        self.events = events
        self.historyProvider = historyProvider
        self.historyIngest = historyIngest
    }

    func connect(request: CallStartRequest, connectionID: Int) async throws {
        try Task.checkCancellation()
        guard request.route == .skydive else { throw SkydiveAccountError.invalidRequest }
        if let connection { beginCleanup(connection) }
        let peer = peerFactory(connectionID, request.computerVideoSize != nil)
        let activation = Task { [cleanup, audioActivator, audioPolicy] in
            await cleanup?.value
            try Task.checkCancellation()
            try await audioActivator.activate(policy: audioPolicy)
        }
        let negotiation = Task { [account, historyProvider] in
            try await activation.value
            try Task.checkCancellation()
            let offer = try await peer.createAudioOnlyOffer()
            try Task.checkCancellation()
            let history = await historyProvider()
            let answer = try await account.exchangeAnswer(request: request, sdpOffer: offer, history: history)
            try Task.checkCancellation()
            try await peer.applyRemoteAnswer(answer)
        }
        connection = Connection(id: connectionID, peer: peer, activation: activation, negotiation: negotiation)
        do {
            try await withTaskCancellationHandler {
                try await negotiation.value
            } onCancel: {
                activation.cancel()
                negotiation.cancel()
            }
            try Task.checkCancellation()
            guard connection?.negotiation == negotiation else { throw CancellationError() }
            connection?.negotiation = nil
        } catch {
            if let connection, connection.negotiation == negotiation {
                await beginCleanup(connection).value
            }
            throw error
        }
    }

    @discardableResult
    private func beginCleanup(_ old: Connection) -> Task<Void, Never> {
        connection = nil
        old.negotiation?.cancel()
        old.activation.cancel()
        let task = Task { [audioActivator, audioPolicy] in
            await old.peer.close()
            _ = await old.activation.result
            await audioActivator.deactivate(policy: audioPolicy)
        }
        cleanup = task
        return task
    }

    func disconnect(connectionID: Int) async {
        guard let connection, connection.id == connectionID else { return }
        await beginCleanup(connection).value
    }

    private func activeConnection(_ id: Int) -> Connection? {
        guard let connection, connection.id == id, connection.negotiation == nil else { return nil }
        return connection
    }

    func receiveDataChannel(_ data: Data, connectionID: Int) async {
        guard let active = activeConnection(connectionID) else { return }
        let event = SkydiveChannelCodec.decode(data)
        switch event {
        case .memoryEvent:
            var payload: Data?
            _ = event.ingestHistory {
                payload = $0
                return .buffered
            }
            guard let payload else { return }
            let result = await historyIngest(payload, connectionID)
            guard connection?.activation == active.activation,
                  let ack = SkydiveOutboundEvent.memoryAck(for: result) else { return }
            await send(ack, connectionID: connectionID)
        case .sessionCreated, .commands:
            await events.onComputer(event, connectionID: connectionID)
        case .turnCompleted:
            await events.onTurnCompleted(connectionID: connectionID)
        case .bargeIn:
            await events.onBargeIn(connectionID: connectionID)
        case .remoteError(let code, let param):
            await events.onRemoteError(connectionID: connectionID, code: code, param: param)
        case .ignored, .invalid:
            break
        }
    }

    func classifySpeech(
        _ transcript: String, currentPlayback: String?, connectionID: Int
    ) async -> EchoBargeInFilter.Decision {
        guard activeConnection(connectionID) != nil else { return .noise }
        let decision = EchoBargeInFilter(playback: currentPlayback).classify(transcript)
        if decision == .bargeIn { await events.onBargeIn(connectionID: connectionID) }
        return decision
    }

    func isolateMicrophone(_ isolated: Bool, connectionID: Int) async {
        await activeConnection(connectionID)?.peer.setMicrophoneIsolated(isolated)
    }

    func microphoneLevel(connectionID: Int) async -> Double? {
        await activeConnection(connectionID)?.peer.microphoneLevel()
    }

    func receivedPacketCount(connectionID: Int) async -> Int? {
        await activeConnection(connectionID)?.peer.receivedPacketCount()
    }

    @discardableResult
    func sendResults(_ results: [SkydiveCommandResult], heldModifiers: [String] = [], connectionID: Int) async -> Bool {
        guard !results.isEmpty else { return false }
        return await send(.commandResults(results, heldModifiers: heldModifiers), connectionID: connectionID)
    }

    @discardableResult
    func sendText(_ rawText: String, connectionID: Int) async -> Bool {
        guard let text = SkydiveChannelCodec.sanitizedTextInput(rawText) else { return false }
        return await send(.textInput(text: text, eventID: UUID(), submissionID: UUID()), connectionID: connectionID)
    }

    @discardableResult
    private func send(_ event: SkydiveOutboundEvent, connectionID: Int) async -> Bool {
        guard let active = activeConnection(connectionID) else { return false }
        do {
            try await active.peer.sendDataChannelMessage(SkydiveChannelCodec.encode(event))
            return true
        } catch {
            return false
        }
    }
}
