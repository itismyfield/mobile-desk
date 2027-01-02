#if CONTROL_ENGINE_BRIDGE_CHECK
import Foundation

@main
private enum ControlEngineBridgeCheck {
    typealias Engine = ControlEngineBridge
    typealias Wire = ControlEngineWireTransport

    enum Failure: Error {
        case abi, unsupported, source, socket, grant, prepare, encoding, delivery, duplicate
        case lifecycle, cancel, lateResult, timeout, localWait, attach, credential
    }

    static let panel = Wire.Panel(width: 1488, height: 2266, rotation: 90)
    static let tap = ControlStep.tap(x: 0.5, y: 0.5)
    static let primary: UInt16 = 49152
    static let followUp: UInt16 = 60001
    static let relay = LocalAttachCredential(port: 49202, token: String(repeating: "a1", count: 32))

    final class Fixture: @unchecked Sendable {
        enum Mode {
            case attached, attachRejected, attachFollowUp, attachedAfterCancel
            case normal, wrongSource, changedSource, denied, waitingForGrant, rejectStart, rejectSupply, badEvent
            case submitted, interruptedSubmission, countedSubmission
            case failed, textMissing, textHeldBack, nameNotUnique, uncertain, mismatched, invalidCount, unknown, cancelled, expired
        }

        struct State {
            var permitted: [UInt16] = []
            var connected: [UInt16] = []
            var closed: [Int32] = []
            var requests: [Engine.Request] = []
            var supplies = 0
            var cancelledAt: ContinuousClock.Instant?
            var cancellations = 0
            var released: [UUID] = []
            var finish: (@Sendable () -> Void)?
            var permit: CheckedContinuation<Void, Never>?
        }

        let connection = UUID()
        let grant = UUID()
        let authentication = UUID()
        let mode: Mode
        let unsupportedStage: UInt32?
        let unsupportedDetail: String?
        let expectedDDIPath: String?
        let expiry = ContinuousClock.now + .seconds(30)
        private let lock = NSLock()
        private var state = State()

        init(
            _ mode: Mode = .normal,
            unsupportedStage: UInt32? = nil,
            unsupportedDetail: String? = nil,
            expectedDDIPath: String? = nil
        ) {
            self.mode = mode
            self.unsupportedStage = unsupportedStage
            self.unsupportedDetail = unsupportedDetail
            self.expectedDDIPath = expectedDDIPath
        }

        var attaching: Bool { [.attached, .attachRejected, .attachFollowUp, .attachedAfterCancel].contains(mode) }
        var snapshot: State { lock.withLock { state } }

        func wire(version: UInt32 = Engine.abiVersion, linked: Bool = false) -> Wire {
            Wire(connectionGeneration: connection, grantID: grant, expiresAt: expiry, panel: panel,
                 engine: linked ? .linked : Engine(version: version, start: start), bind: bind, reflect: reflect)
        }

        private func bind(_ endpoint: ControlRouteEndpoint) throws -> ControlEngineSocket {
            guard endpoint.sourceIP == "10.7.0.2", endpoint.destinationIP == "10.7.0.1",
                  (attaching ? [relay.port] : [primary, followUp]).contains(endpoint.port) else { throw Failure.source }
            let port = endpoint.port
            let fd: Int32 = port == followUp ? 11 : 10
            return .init(fd: fd, localAddress: { [self] in
                let wrong = mode == .wrongSource || (mode == .changedSource && snapshot.connected.contains(port))
                return (wrong ? "100.64.1.2" : "10.7.0.2", port + 1)
            }, establish: { [self] deadline in
                guard attaching ? snapshot.permitted.isEmpty : snapshot.permitted.last == port, deadline <= expiry, deadline > .now else { throw Failure.grant }
                lock.withLock { state.connected.append(port) }
            }, closeSocket: { [self] in
                lock.withLock { state.closed.append(fd) }
            })
        }

        private func reflect(_ action: TunnelReflectionAction, _ grantID: UUID) async throws {
            guard grantID == grant else { throw Failure.grant }
            switch action {
            case .selectPrimary(let pair):
                guard pair == TunnelPorts(client: primary + 1, service: primary) else { throw Failure.grant }
                lock.withLock { state.permitted.append(primary) }
            case .selectFollowUp(let service, let generation, let pair):
                guard mode != .denied, service == primary, generation == authentication,
                      pair == TunnelPorts(client: followUp + 1, service: followUp) else { throw Failure.grant }
                if mode == .waitingForGrant {
                    await withCheckedContinuation { continuation in
                        lock.withLock { state.permit = continuation }
                    }
                }
                lock.withLock { state.permitted.append(followUp) }
            default: throw Failure.grant
            }
        }

        private func start(
            _ request: Engine.Request, _ fd: Int32, _ trust: Data, _ callback: @escaping Engine.Callback
        ) -> Result<Engine.Handle, Engine.Status> {
            lock.withLock { state.requests.append(request) }
            guard request.connectionGeneration == connection, request.grantID == grant,
                  request.remainingNS > 0 else { return .failure(.invalidRequest) }
            if request.kind == .connect {
                guard request.remainingNS > 10_000_000_000 else { return .failure(.invalidRequest) }
            }
            @Sendable func finish(
                _ status: Engine.Status?, _ outcome: ControlDeliveryOutcome?, _ count: UInt32 = 0,
                stepID: UUID? = nil, stage: UInt32 = 0, detail: String? = nil
            ) {
                callback(.completed(.init(operationID: request.operationID, stepID: stepID ?? request.stepID,
                                          status: status, delivery: outcome, acceptedCount: count, stage: stage,
                                          errorDetail: detail)))
            }
            switch request.kind {
            case .connect where request.attachesToRelay:
                guard attaching, fd == 10, trust == Data(relay.token.utf8), request.nativeKind == 7,
                      request.input == Data(#"{"purpose":"control"}"#.utf8),
                      snapshot.connected == [relay.port] else { return .failure(.invalidRequest) }
                switch mode {
                case .attachRejected:
                    finish(unsupportedDetail?.hasPrefix("attach_busy") == true ? .blocked : .transportError,
                           .notSent, stage: 5, detail: unsupportedDetail)
                case .attachedAfterCancel: break
                case .attachFollowUp:
                    callback(.followUp(operationID: request.operationID, generation: authentication, port: followUp))
                default: finish(.ok, .notSent)
                }
            case .connect:
                guard request.nativeKind == 3 else { return .failure(.invalidRequest) }
                let expectedInput: Data
                if let expectedDDIPath {
                    expectedInput = (try? JSONSerialization.data(
                        withJSONObject: ["purpose": "control", "ddi_path": expectedDDIPath], options: .sortedKeys
                    )) ?? Data()
                } else {
                    expectedInput = Data(#"{"purpose":"control"}"#.utf8)
                }
                guard fd == 10, trust == Data([1]), request.input == expectedInput,
                      snapshot.connected == [primary] else { return .failure(.invalidRequest) }
                if mode == .rejectStart { return .failure(.trustRejected) }
                callback(.followUp(operationID: request.operationID, generation: authentication,
                                   port: mode == .badEvent ? 62078 : followUp))
            case .runStep:
                guard fd == -1, trust.isEmpty, request.screenRevision == 41,
                      snapshot.connected == (attaching ? [relay.port] : [primary, followUp])
                else { return .failure(.invalidRequest) }
                switch mode {
                case .submitted: finish(.ok, .submitted)
                case .interruptedSubmission: finish(.transportError, .submitted)
                case .countedSubmission: finish(.ok, .submitted, 1)
                case .failed: finish(.protocolError, .failed)
                case .textMissing: finish(.textUnconfirmed, .failed, stage: 8)
                case .textHeldBack: finish(.textUnconfirmed, .notSent, stage: 8)
                case .nameNotUnique: finish(.nameNotUnique, .notSent, stage: 8)
                case .uncertain: finish(.ok, .uncertain)
                case .mismatched: finish(.ok, .accepted, 1, stepID: UUID())
                case .invalidCount: finish(.ok, .accepted, 0)
                case .unknown: finish(nil, .accepted, 1)
                case .cancelled, .expired:
                    lock.withLock { state.finish = { finish(.ok, .accepted, 1) } }
                default: finish(.ok, .accepted, 1)
                }
            case .close:
                guard fd == -1, trust.isEmpty, request.input.isEmpty else { return .failure(.invalidRequest) }
                finish(.ok, .notSent)
            }
            return .success(.init(supply: { [self] generation, port, descriptor in
                lock.withLock { state.supplies += 1 }
                guard generation == authentication, port == followUp, descriptor == 11,
                      snapshot.connected == [primary, followUp] else { return .invalidRequest }
                if mode == .rejectSupply { return .transportError }
                if let unsupportedStage {
                    finish(.unsupported, .notSent, stage: unsupportedStage, detail: unsupportedDetail)
                } else {
                    finish(.ok, .notSent)
                }
                return .ok
            }, cancel: { [self] in
                lock.withLock {
                    state.cancelledAt = .now
                    state.cancellations += 1
                }
                if mode != .cancelled { finish(mode == .attachedAfterCancel ? .ok : .cancelled, .notSent) }
            }, release: { [self] in
                lock.withLock {
                    state.released.append(request.operationID)
                    state.finish = nil
                }
            }))
        }
    }

    static func submit(
        _ wire: Wire, _ step: ControlStep = tap, id: UUID = UUID(), source: String = "10.7.0.2",
        deadline: ContinuousClock.Instant = .now + .seconds(5)
    ) async -> ControlStepDelivery {
        await wire.send(step: step, stepID: id, screenRevision: 41, boundSourceIP: source, deadline: deadline)
    }

    static func prepared(_ fixture: Fixture) async throws -> Wire {
        let wire = fixture.wire()
        guard await wire.prepare(primaryPort: primary, trustRecord: Data([1])) == nil,
              try wire.boundSourceIP == "10.7.0.2", fixture.snapshot.supplies == 1,
              fixture.snapshot.closed.isEmpty, fixture.snapshot.released.count == 1 else { throw Failure.prepare }
        return wire
    }

    static func checkABI() async throws {
        guard Engine.abiVersion == 1 else { throw Failure.abi }
        let fixture = Fixture()
        var unsupported = [fixture.wire(version: 2)]
        #if MOBILE_DESK_CONTROL_ENGINE
        guard Engine.linked.supported, Engine.linked.version == MD_CONTROL_ABI_VERSION else { throw Failure.abi }
        guard MD_CONTROL_SUBMITTED == 4, Engine.deliveryOutcome(4) == .submitted,
              Engine.deliveryOutcome(3) == .uncertain, Engine.deliveryOutcome(-1) == nil else { throw Failure.abi }
        #else
        guard !Engine.linked.supported else { throw Failure.abi }
        unsupported.append(fixture.wire(linked: true))
        #endif
        for wire in unsupported {
            guard await wire.prepare(primaryPort: primary, trustRecord: Data([1])) == .unsupported,
                  await submit(wire).reason == .unsupported, fixture.snapshot.permitted.isEmpty,
                  fixture.snapshot.requests.isEmpty else { throw Failure.unsupported }
        }
    }

    static func checkConnectStages() async throws {
        for stage: UInt32 in [0, 5, 6, 7, 8] {
            let wire = Fixture(unsupportedStage: stage).wire()
            let result = await wire.prepareWithStage(primaryPort: primary, trustRecord: Data([1]))
            guard result.reason == .unsupported, result.stage == stage,
                  await submit(wire).reason == .notArmed else { throw Failure.unsupported }
        }
        let wire = Fixture(unsupportedStage: 9).wire()
        guard await wire.prepare(primaryPort: primary, trustRecord: Data([1])) == .driverFailed
        else { throw Failure.prepare }

        let ddiPath = "/tmp/mobile-desk-ddi-27"
        let ddiFixture = Fixture(expectedDDIPath: ddiPath)
        let ddiWire = ddiFixture.wire()
        guard await ddiWire.prepare(primaryPort: primary, trustRecord: Data([1]), ddiPath: ddiPath) == nil,
              ddiFixture.snapshot.supplies == 1 else { throw Failure.prepare }
        let missingDDI = Fixture(unsupportedStage: 6, unsupportedDetail: "ddi_not_mounted").wire()
        let detailed = await missingDDI.prepareDetailed(primaryPort: primary, trustRecord: Data([1]))
        guard detailed == .init(reason: .unsupported, stage: 6, detail: "ddi_not_mounted") else {
            throw Failure.prepare
        }
        let badDDI = Fixture().wire()
        guard await badDDI.prepare(primaryPort: primary, trustRecord: Data([1]), ddiPath: "/tmp/bad\npath") == .invalidRequest
        else { throw Failure.prepare }
    }

    static func checkAttach() async throws {
        #if MOBILE_DESK_CONTROL_ENGINE
        guard MD_CONTROL_ATTACH == 7 else { throw Failure.abi }
        #endif
        let fixture = Fixture(.attached)
        let wire = fixture.wire()
        guard await wire.prepareAttached(relay) == .init(reason: nil, stage: 0, detail: nil),
              fixture.snapshot.permitted.isEmpty, fixture.snapshot.supplies == 0,
              fixture.snapshot.closed.isEmpty, await submit(wire).outcome == .accepted else { throw Failure.attach }
        await wire.close()
        guard fixture.snapshot.requests.map(\.kind) == [.connect, .runStep, .close],
              fixture.snapshot.released.count == 3 else { throw Failure.lifecycle }

        let busy = await Fixture(.attachRejected, unsupportedDetail: "attach_busy:mac").wire().prepareAttached(relay)
        guard busy == .init(reason: .notArmed, stage: 5, detail: "attach_busy:mac"),
              !busy.allowsDirectFallback else { throw Failure.attach }
        let unavailable = await Fixture(.attachRejected, unsupportedDetail: "attach_inner_unavailable")
            .wire().prepareAttached(relay)
        guard unavailable.allowsDirectFallback else { throw Failure.attach }
        for (reason, stage, detail, expected) in [
            (nil, 0, nil, false), (.cancelled, 0, nil, false), (.expired, 0, nil, false), (.routeLost, 0, nil, true),
            (.unsupported, 6, "ddi_not_mounted", false), (.driverFailed, 6, "ddi_mount_failed", false),
            (.driverFailed, 6, nil, false), (.notArmed, 5, "attach_busy:mac", false),
            (.notArmed, 5, "attach_busy:app", false), (.driverFailed, 5, "attach_control_paused", false),
            (.driverFailed, 5, "attach_peer_not_allowed", false),
            (.trustRejected, 6, "rsd_hs:io:ConnectionReset", false),
            (.expired, 5, "attach_transport", false), (.cancelled, 5, "attach_transport", false),
            (.expired, 6, "rsd_hs:io:ConnectionReset", false), (.cancelled, 6, "disp_sock:Cancelled", false),
            (.driverFailed, 5, "attach_transport", true), (.driverFailed, 5, "attach_header", true),
            (.driverFailed, 5, "attach_unauthorized", true), (.driverFailed, 5, "attach_inner_unavailable", true),
            (.driverFailed, 6, "rsd_hs:io:ConnectionReset", true),
            (.driverFailed, 6, "rsd_conn:io:UnexpectedEof", true),
            (.driverFailed, 6, "disp_cli:io:ConnectionReset", true),
            (.unsupported, 6, "disp_sock:Unsupported", true),
            (.driverFailed, 5, "rsd_hs:io:ConnectionReset", false),
            (.driverFailed, 7, "rsd_hs:io:ConnectionReset", false)
        ] as [(ControlBlockReason?, UInt32, String?, Bool)] {
            guard Wire.PrepareResult(reason: reason, stage: stage, detail: detail).allowsDirectFallback == expected
            else { throw Failure.attach }
        }
        let unexpected = Fixture(.attachFollowUp)
        guard await unexpected.wire().prepareAttached(relay).reason != nil, unexpected.snapshot.supplies == 0,
              unexpected.snapshot.connected == [relay.port] else { throw Failure.attach }

        let late = Fixture(.attachedAfterCancel)
        let lateWire = late.wire()
        let attaching = Task { await lateWire.prepareAttached(relay) }
        let limit = ContinuousClock.now + .seconds(2)
        while late.snapshot.requests.isEmpty {
            guard ContinuousClock.now < limit else { throw Failure.timeout }
            await Task.yield()
        }
        attaching.cancel()
        guard await attaching.value.reason == .cancelled,
              late.snapshot.requests.map(\.kind) == [.connect, .close],
              late.snapshot.released.count == 2 else { throw Failure.lifecycle }

        let suite = "control-engine-bridge-check"
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure.attach }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.removePersistentDomain(forName: suite)
        guard UnifiedControlTunnel.isEnabled(in: defaults) else { throw Failure.attach }
        defaults.set(false, forKey: UnifiedControlTunnel.defaultsKey)
        guard !UnifiedControlTunnel.isEnabled(in: defaults) else { throw Failure.attach }
        defaults.set("NO", forKey: UnifiedControlTunnel.defaultsKey)
        guard !UnifiedControlTunnel.isEnabled(in: defaults) else { throw Failure.attach }
        defaults.set(true, forKey: UnifiedControlTunnel.defaultsKey)
        guard UnifiedControlTunnel.isEnabled(in: defaults) else { throw Failure.attach }
    }

    @MainActor
    static func checkCredential() async throws {
        func request(_ reply: String) async throws -> LocalAttachCredential {
            let channel = TunnelIPC(ports: { _ in nil }, exchange: { data in
                guard data == Data(#"{"issueLocalAttach":{}}"#.utf8) else { throw Failure.credential }
                return Data(reply.utf8)
            })
            return try await channel.issueLocalAttach()
        }
        func issued(_ port: Int, _ token: String) -> String {
            #"{"localAttachIssued":{"_0":{"port":\#(port),"token":"\#(token)"}}}"#
        }
        guard try await request(issued(49202, relay.token)) == relay,
              !"\(relay)".contains(relay.token) else { throw Failure.credential }
        for (reply, expected) in [
            (issued(49202, "short"), .invalidGrant), (issued(80, relay.token), .invalidGrant),
            (issued(49202, relay.token + " "), .invalidGrant),
            (#"{"rejected":{"_0":"invalidGrant"}}"#, .invalidGrant),
            (#"{"rejected":{"_0":"unavailable"}}"#, .tunnelUnavailable)
        ] as [(String, ControlRouteError)] {
            do {
                _ = try await request(reply)
            } catch let error as ControlRouteError where error == expected {
                continue
            }
            throw Failure.credential
        }
    }

    static func checkSockets() async throws {
        for mode: Fixture.Mode in [.wrongSource, .changedSource, .denied, .rejectStart, .rejectSupply, .badEvent] {
            let fixture = Fixture(mode)
            let wire = fixture.wire()
            let reason = await wire.prepare(primaryPort: primary, trustRecord: Data([1]))
            let state = fixture.snapshot
            guard reason != nil, (try? wire.boundSourceIP) == nil, await submit(wire).reason == .notArmed
            else { throw Failure.prepare }
            switch mode {
            case .wrongSource, .changedSource:
                guard reason == .routeLost, state.requests.isEmpty, state.closed == [10],
                      state.connected == (mode == .wrongSource ? [] : [primary]) else { throw Failure.source }
            case .rejectStart:
                guard reason == .trustRejected, state.closed == [10], state.cancellations == 0,
                      state.released.isEmpty else { throw Failure.lifecycle }
            default:
                guard state.cancellations == 1, state.released == state.requests.map(\.operationID),
                      state.supplies == (mode == .rejectSupply ? 1 : 0),
                      state.closed == (mode == .badEvent ? [] : [11]),
                      state.connected == (mode == .rejectSupply ? [primary, followUp] : [primary])
                else { throw Failure.socket }
            }
        }
    }

    static func checkSteps() async throws {
        let fixture = Fixture()
        let wire = try await prepared(fixture)
        let url = "https:\u{2F}\u{2F}example.org/"
        let input: [(ControlStep, [String: Any])] = [
            (tap, ["type": "tap", "x": 0.5, "y": 0.5]),
            (.swipe(fromX: 0.1, fromY: 0.2, toX: 0.7, toY: 0.8, durationMilliseconds: 120),
             ["type": "swipe", "from_x": 0.1, "from_y": 0.2, "to_x": 0.7, "to_y": 0.8, "duration_ms": 120]),
            (.drag(fromX: 0.2, fromY: 0.3, toX: 0.9, toY: 1, durationMilliseconds: 300),
             ["type": "drag", "from_x": 0.2, "from_y": 0.3, "to_x": 0.9, "to_y": 1, "duration_ms": 300]),
            (.home, ["type": "home"]),
            (.key(.spotlight), ["type": "key", "name": "spotlight"]),
            (.key(.appSwitcher), ["type": "key", "name": "app_switcher"]),
            (.key(.init(rawValue: "1")), ["type": "key", "name": "1"]),
            (.longPress(x: 0.5, y: 0.4, durationMilliseconds: 600),
             ["type": "long_press", "x": 0.5, "y": 0.4, "duration_ms": 600]),
            (.openApp(name: "App", bundleID: nil), ["type": "open_app", "app_name": "App"]),
            (.typeText(text: "A \"B\"", field: "Note"), ["type": "type_text", "text": "A \"B\"", "field": "Note"]),
            (.enter(field: "Note"), ["type": "enter", "field": "Note"]),
            (.delete(count: 2, field: "Note"), ["type": "delete", "count": 2, "field": "Note"]),
            (.openApp(name: "Notes", bundleID: "org.example.Notes"), ["type": "open_app", "app_name": "Notes"]),
            (.openURL(url: url, receiverName: "Browser", receiverBundleID: "org.example.Browser"),
             ["type": "open_url", "url": url, "receiver_name": "Browser"]),
            (.openSetting(.softwareUpdate), ["type": "open_setting", "name": "software_update"]),
            (.wait(milliseconds: 10), ["type": "wait", "milliseconds": 10])
        ]
        for (step, fields) in input {
            let id = UUID()
            let before = fixture.snapshot.requests.count
            let result = await submit(wire, step, id: id)
            let data: Data
            if step.isWait {
                guard result.outcome == .notSent, result.reason == .invalidRequest,
                      fixture.snapshot.requests.count == before else { throw Failure.localWait }
                data = try Wire.encode(step: step, stepID: id, panel: panel)
            } else {
                guard result == .init(stepID: id, outcome: .accepted, reason: nil),
                      let request = fixture.snapshot.requests.last, request.stepID == id, request.kind == .runStep
                else { throw Failure.delivery }
                data = request.input
                guard await submit(wire, .home, id: id).reason == .duplicateStep,
                      fixture.snapshot.requests.count == before + 1 else { throw Failure.duplicate }
            }
            var expected = fields
            expected["id"] = id.uuidString
            let envelope: [String: Any] = [
                "step": expected, "resolved_bundle_id": step.destination?.bundleID as Any? ?? NSNull(),
                "panel": ["width": 1488, "height": 2266, "rotation": 90]
            ]
            guard let json = try JSONSerialization.jsonObject(with: data) as? NSDictionary,
                  json.isEqual(to: envelope) else { throw Failure.encoding }
        }
        guard await submit(wire, source: "100.64.2.3").reason == .routeLost,
              await submit(wire, .tap(x: .nan, y: 0)).reason == .invalidRequest,
              await submit(wire, deadline: .now).reason == .expired else { throw Failure.source }
        await wire.close()
        await wire.close()
        let state = fixture.snapshot
        guard state.requests.count == input.count + 1, state.requests.last?.kind == .close, state.cancellations == 0,
              state.released == state.requests.map(\.operationID), Set(state.released).count == input.count + 1,
              (try? wire.boundSourceIP) == nil, await submit(wire).reason == .notArmed else { throw Failure.lifecycle }
    }

    static func checkDelivery() async throws {
        let submitted = Fixture(.submitted)
        let wire = try await prepared(submitted)
        let id = UUID()
        guard await submit(wire, id: id) == .init(stepID: id, outcome: .submitted, reason: nil),
              await submit(wire, id: id).reason == .duplicateStep, submitted.snapshot.requests.count == 2
        else { throw Failure.delivery }
        for mode: Fixture.Mode in [.failed, .uncertain, .interruptedSubmission, .countedSubmission,
                                   .mismatched, .invalidCount, .unknown] {
            let fixture = Fixture(mode)
            let wire = try await prepared(fixture)
            let id = UUID()
            let result = await submit(wire, id: id)
            guard result.stepID == id, result.outcome == (mode == .failed ? .failed : .uncertain),
                  result.reason == (mode == .failed ? .driverFailed : .deliveryUncertain),
                  await submit(wire, id: id).reason == .duplicateStep, fixture.snapshot.released.count == 2
            else { throw Failure.delivery }
        }
    }

    static func checkUnconfirmedText() async throws {
        guard Engine.Status(rawValue: 12) == .textUnconfirmed else { throw Failure.abi }
        for (mode, outcome) in [(Fixture.Mode.textMissing, ControlDeliveryOutcome.failed), (.textHeldBack, .notSent)] {
            let fixture = Fixture(mode)
            let wire = try await prepared(fixture)
            let id = UUID()
            guard await submit(wire, .typeText(text: "서울 날씨", field: "search"), id: id)
                    == .init(stepID: id, outcome: outcome, reason: .textUnconfirmed),
                  fixture.snapshot.requests.filter({ $0.kind == .runStep }).count == 1
            else { throw Failure.delivery }
        }

        guard Engine.Status(rawValue: 13) == .nameNotUnique,
              Engine.Status.nameNotUnique.reason == .nameNotUnique else { throw Failure.abi }
        let pressID = UUID()
        let encoded = try Wire.encode(step: .press(names: ["확인 버튼", "확인"]), stepID: pressID, panel: panel)
        let decoded = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        let stepObj = decoded?["step"] as? [String: Any]
        guard stepObj?["type"] as? String == "press_named",
              stepObj?["id"] as? String == pressID.uuidString,
              stepObj?["names"] as? [String] == ["확인 버튼", "확인"] else { throw Failure.encoding }
        for bad in [[String](), [" "], ["ok\n"]] {
            guard !ControlStep.press(names: bad).isValid,
                  (try? Wire.encode(step: .press(names: bad), stepID: UUID(), panel: panel)) == nil
            else { throw Failure.encoding }
        }
        let pressFixture = Fixture(.nameNotUnique)
        let pressWire = try await prepared(pressFixture)
        let notUniqueID = UUID()
        guard await submit(pressWire, .press(names: ["확인"]), id: notUniqueID)
                == .init(stepID: notUniqueID, outcome: .notSent, reason: .nameNotUnique),
              pressFixture.snapshot.requests.filter({ $0.kind == .runStep }).count == 1
        else { throw Failure.delivery }
    }

    static func checkCancellation() async throws {
        let waiting = Fixture(.waitingForGrant)
        let connecting = waiting.wire()
        let prepare = Task { await connecting.prepare(primaryPort: primary, trustRecord: Data([1])) }
        let limit = ContinuousClock.now + .seconds(2)
        while waiting.snapshot.permit == nil {
            guard ContinuousClock.now < limit else { throw Failure.timeout }
            await Task.yield()
        }
        prepare.cancel()
        waiting.snapshot.permit?.resume()
        guard await prepare.value == .cancelled, waiting.snapshot.connected == [primary],
              waiting.snapshot.closed == [11], waiting.snapshot.supplies == 0,
              waiting.snapshot.cancellations == 1, waiting.snapshot.released.count == 1 else { throw Failure.grant }

        let fixture = Fixture(.cancelled)
        let wire = try await prepared(fixture)
        let id = UUID()
        let task = Task { await submit(wire, id: id) }
        let timeout = ContinuousClock.now + .seconds(2)
        while fixture.snapshot.finish == nil {
            guard ContinuousClock.now < timeout else { throw Failure.timeout }
            await Task.yield()
        }
        guard await submit(wire, id: id).reason == .duplicateStep else { throw Failure.duplicate }
        let start = ContinuousClock.now
        task.cancel()
        task.cancel()
        while fixture.snapshot.cancelledAt == nil {
            guard ContinuousClock.now < timeout else { throw Failure.timeout }
            await Task.yield()
        }
        let pending = fixture.snapshot
        guard let cancelled = pending.cancelledAt, start.duration(to: cancelled) <= .milliseconds(5),
              pending.cancellations == 1, pending.released.count == 1, let finish = pending.finish
        else { throw Failure.cancel }
        finish()
        let result = await task.value
        guard result.outcome == .uncertain, result.reason == .cancelled, await submit(wire, id: id).reason == .duplicateStep,
              fixture.snapshot.released == fixture.snapshot.requests.map(\.operationID) else { throw Failure.lateResult }

        let expiring = Fixture(.expired)
        let short = try await prepared(expiring)
        let expired = await submit(short, deadline: .now + .milliseconds(80))
        guard expired.outcome == .notSent, expired.reason == .expired, expiring.snapshot.cancellations == 1,
              expiring.snapshot.released.count == 2 else { throw Failure.timeout }
    }

    static func main() async throws {
        try await checkABI()
        try await checkConnectStages()
        try await checkAttach()
        try await checkCredential()
        try await checkSockets()
        try await checkSteps()
        try await checkDelivery()
        try await checkUnconfirmedText()
        try await checkCancellation()
        print("ControlEngineBridgeCheck passed")
    }
}
#endif
