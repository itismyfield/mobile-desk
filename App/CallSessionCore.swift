import Foundation

enum CallRoute: Sendable, Equatable {
    case skydive, openRouter, direct, agentDesk
}

struct CallStartRequest: Sendable, Equatable {
    let route: CallRoute
    let packet: CallInstructionPacket
    let computerVideoSize: (width: Int, height: Int)?

    init(route: CallRoute, packet: CallInstructionPacket, computerVideoSize: (width: Int, height: Int)? = nil) {
        self.route = route
        self.packet = packet
        self.computerVideoSize = computerVideoSize
    }

    func forReconnect() -> Self {
        CallStartRequest(route: route, packet: packet.forReconnect(), computerVideoSize: computerVideoSize)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.route == rhs.route && lhs.packet == rhs.packet &&
            lhs.computerVideoSize?.width == rhs.computerVideoSize?.width &&
            lhs.computerVideoSize?.height == rhs.computerVideoSize?.height
    }
}

struct CallLiveState: Sendable, Equatable {
    let request: CallStartRequest
    fileprivate(set) var turn = 1
}

enum CallEndReason: Sendable, Equatable {
    case ownerStop, remoteEnded, connectionFailed, audioInterrupted, routeLost
}

enum CallSessionState: Sendable, Equatable {
    case idle
    case connecting(CallStartRequest)
    case live(CallLiveState)
    case reconnecting(CallLiveState, attempt: Int)
    case ended(CallEndReason)
}

enum CallSessionEvent: Sendable, Equatable {
    case start(CallStartRequest)
    case enableComputer(CallStartRequest)
    case connected(connectionID: Int)
    case connectionFailed(connectionID: Int)
    case remoteEnded(connectionID: Int)
    case turnCompleted(connectionID: Int, turn: Int)
    case bargeIn, audioInterrupted, routeLost, ownerResume, reconnectFailed, ownerStop
}

enum CallSessionEffect: Sendable, Equatable {
    case connect(CallStartRequest, connectionID: Int)
    case startCapture, stopCapture, stopPlayback
    case cancelTurn, discardPendingInput, releaseControl, disconnect
    case callEnded(CallEndReason)
}

struct CallSessionReducer: Sendable, Equatable {
    private(set) var state: CallSessionState = .idle
    private(set) var connectionID: Int?
    private var lastConnectionID = 0

    mutating func reduce(_ event: CallSessionEvent) -> [CallSessionEffect] {
        switch event {
        case .start(let request):
            switch state {
            case .idle, .ended:
                state = .connecting(request)
                return connect(request)
            default:
                return []
            }
        case .enableComputer(let request):
            guard case .live(let live) = state, live.request.route == .skydive, live.request.computerVideoSize == nil,
                  request.route == .skydive, request.computerVideoSize != nil else { return [] }
            state = .reconnecting(CallLiveState(request: request, turn: live.turn + 1), attempt: 0)
            return tearDown()
        case .connected(let id):
            guard id == connectionID else { return [] }
            switch state {
            case .connecting(let request):
                state = .live(CallLiveState(request: request))
            case .reconnecting(let live, _):
                state = .live(live)
            default:
                return []
            }
            return [.startCapture]
        case .turnCompleted(let id, let turn):
            guard id == connectionID, case .live(var live) = state, live.turn == turn else { return [] }
            live.turn += 1
            state = .live(live)
            return []
        case .bargeIn:
            guard case .live(var live) = state else { return [] }
            live.turn += 1
            state = .live(live)
            return [.stopPlayback, .cancelTurn]
        case .audioInterrupted:
            return interrupt(.audioInterrupted)
        case .routeLost:
            return interrupt(.routeLost)
        case .connectionFailed(let id):
            guard id == connectionID else { return [] }
            return interrupt(.connectionFailed)
        case .ownerResume:
            guard case .reconnecting(let live, let attempt) = state, connectionID == nil else { return [] }
            state = .reconnecting(live, attempt: attempt + 1)
            return connect(live.request)
        case .reconnectFailed:
            guard case .reconnecting = state, connectionID == nil else { return [] }
            return end(.connectionFailed)
        case .remoteEnded(let id):
            guard id == connectionID else { return [] }
            return end(.remoteEnded)
        case .ownerStop:
            if case .ended = state { return [] }
            return end(.ownerStop)
        }
    }

    private mutating func connect(_ request: CallStartRequest) -> [CallSessionEffect] {
        lastConnectionID += 1
        connectionID = lastConnectionID
        return [.connect(request, connectionID: lastConnectionID)]
    }

    private mutating func interrupt(_ reason: CallEndReason) -> [CallSessionEffect] {
        guard connectionID != nil else { return [] }
        switch state {
        case .connecting:
            return end(reason)
        case .live(var live):
            live.turn += 1
            state = .reconnecting(live, attempt: 0)
        case .reconnecting:
            break
        default:
            return []
        }
        return tearDown()
    }

    private mutating func end(_ reason: CallEndReason) -> [CallSessionEffect] {
        state = .ended(reason)
        return tearDown() + [.callEnded(reason)]
    }

    private mutating func tearDown() -> [CallSessionEffect] {
        connectionID = nil
        return [.releaseControl, .stopCapture, .stopPlayback, .cancelTurn, .discardPendingInput, .disconnect]
    }
}
