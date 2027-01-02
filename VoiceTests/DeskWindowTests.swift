import AVFoundation
import SwiftUI
import XCTest
@testable import MobileDesk

@MainActor
final class DeskWindowTests: XCTestCase {
    func testRoutesAndSetupBelongToOneWindow() async throws {
        let call = try await Call(.macAgent)
        let center = NotificationCenter()
        let lifecycle = CallLifecycle(runtime: call.runtime, center: center)
        lifecycle.update(active: true, protectedDataAvailable: true)
        let notifications = call.runtime.notifications
        let windows = DeskWindows(catchUp: CatchUpStore(demoMode: .bundle))
        let first = DeskWindowState()
        let second = DeskWindowState()
        notifications.deliverRoute(.chat(agentID: "early", channelID: "one"))
        windows.register(first, notifications: notifications)
        windows.register(second, notifications: notifications)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(first.router.consume(), ChatNavigationTarget(agentID: "early", channelID: "one"))
        XCTAssertNil(second.router.pendingTarget)
        first.tab = .automations
        second.tab = .skills
        windows.activate(second)
        notifications.deliverRoute(.catchUp(decisionID: nil))
        XCTAssertTrue(windows.catchUp.engine[second.id].isPresented)
        XCTAssertFalse(windows.catchUp.engine[first.id].isPresented)
        let original = windows.catchUp.engine[first.id]
        let target = try XCTUnwrap(original.activeOrder.dropFirst().first)
        notifications.deliverRoute(.catchUp(decisionID: target))
        try await eventually("The selected window did not open the requested decision") {
            windows.catchUp.engine.card(in: second.id)?.id == target
        }
        XCTAssertEqual(windows.catchUp.engine[first.id], original)
        notifications.deliverRoute(.chat(agentID: "agent", channelID: nil))
        XCTAssertEqual(second.router.consume()?.agentID, "agent")
        XCTAssertNil(first.router.pendingTarget)
        XCTAssertEqual(first.tab, .automations)
        XCTAssertEqual(second.tab, .chat)
        XCTAssertFalse(windows.catchUp.engine[second.id].isPresented)

        windows.activate(first)
        notifications.deliverRoute(.chat(agentID: "front", channelID: nil))
        XCTAssertEqual(first.router.consume()?.agentID, "front")
        XCTAssertNil(second.router.pendingTarget)
        first.tab = .skills
        second.open(SharedWidgetLink.catchUp.url, catchUp: windows.catchUp)
        XCTAssertTrue(windows.catchUp.engine[second.id].isPresented)
        second.open(SharedWidgetLink.agent(id: "link", channelID: "two").url, catchUp: windows.catchUp)
        XCTAssertEqual(second.router.consume(), ChatNavigationTarget(agentID: "link", channelID: "two"))
        XCTAssertFalse(windows.catchUp.engine[second.id].isPresented)
        XCTAssertEqual(first.tab, .skills)
        XCTAssertNil(first.router.pendingTarget)

        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        try await eventually("Lock must prevent setup") { !lifecycle.canInteract }
        lifecycle.update(active: false)
        call.runtime.pendingSetupDestination = .enrollment
        windows.handleSetupIfReady(lifecycle)
        XCTAssertFalse(first.showsEnrollment)
        center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        XCTAssertFalse(lifecycle.canInteract)
        lifecycle.update(active: true)
        try await eventually("Setup should resume after unlock and foreground") { lifecycle.canInteract }
        windows.handleSetupIfReady(lifecycle)
        XCTAssertTrue(first.showsEnrollment)
        XCTAssertEqual(first.tab, .settings)
        XCTAssertFalse(second.showsEnrollment)
        windows.activate(second)
        call.runtime.pendingSetupDestination = .callAISelector
        windows.handleSetupIfReady(lifecycle)
        XCTAssertTrue(second.showsCallAISelector)
        XCTAssertEqual(second.tab, .call)
        XCTAssertFalse(first.showsCallAISelector)
        XCTAssertNil(call.runtime.pendingSetupDestination)
    }

    func testNotificationBetweenWindowsOpensOnce() {
        let windows = DeskWindows(catchUp: CatchUpStore(demoMode: .bundle))
        let notifications = QuestionNotifications()
        do {
            let first = DeskWindowState()
            windows.register(first, notifications: notifications)
        }
        XCTAssertNil(windows.front)
        notifications.deliverRoute(.catchUp(decisionID: nil))
        let next = DeskWindowState()
        windows.register(next, notifications: notifications)
        XCTAssertTrue(windows.catchUp.engine[next.id].isPresented)
        windows.catchUp.closeDeck(in: next.id)
        windows.register(next, notifications: notifications)
        XCTAssertFalse(windows.catchUp.engine[next.id].isPresented)
        XCTAssertEqual(windows.catchUp.engine.decks.count, 1)
    }

    func testSharedDraftOpensInFrontWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SharedWidgetStore(directory: root.appendingPathComponent("shared"), isShared: true)
        let bridge = BridgeLocalStore(directory: root.appendingPathComponent("bridge"))
        try await bridge.update { state in
            state.grantVersion = "test"
            state.agents = [BridgeAgent(id: "alpha", name: "Alpha", channels: [
                BridgeAgentChannel(id: "one", name: "One", provider: "claude")
            ])]
        }
        let client = BridgeClient(store: bridge, keyStore: InMemoryBridgeKeyStore(),
                                  transport: { _ in throw URLError(.notConnectedToInternet) })
        let inbox = SharedHandoffInbox(store: store)
        try store.enqueue(SharedHandoffItem(
            id: "item", grantVersion: "test", createdAt: Date(), agentID: "alpha", channelID: "one",
            agentName: "Alpha", text: "Shared draft", url: nil, note: nil, attachments: [], delivery: .draft
        ))
        let windows = DeskWindows(catchUp: CatchUpStore(demoMode: .bundle))
        let first = DeskWindowState(), second = DeskWindowState()
        let notifications = QuestionNotifications()
        windows.register(first, notifications: notifications)
        windows.register(second, notifications: notifications)
        windows.activate(second)
        first.tab = .settings
        second.tab = .call
        await windows.consume(inbox, client: client)
        XCTAssertEqual(second.router.consume(), ChatNavigationTarget(agentID: "alpha", channelID: "one"))
        XCTAssertEqual(second.tab, .chat)
        XCTAssertNil(first.router.pendingTarget)
        XCTAssertEqual(first.tab, .settings)
        XCTAssertTrue(store.pendingHandoffs().isEmpty)
        let draft = await client.draft(agentID: "alpha", channelID: "one")
        XCTAssertEqual(draft, "Shared draft")
    }

    @diagnose(DeprecatedDeclaration, as: ignored, reason: "Exercise the same interruption notifications as the app")
    func testOneAudioRecoveryWithZeroOneAndTwoWindows() async throws {
        let audio = AudioSessionLog()
        try audio.install()
        defer { audio.uninstall() }
        let call = try await Call(.macAgent)
        let lifecycle = CallLifecycle(runtime: call.runtime)
        let windows = DeskWindows(catchUp: CatchUpStore(demoMode: .bundle))
        let conversations = Conversations(client: .shared, isDemo: true)
        let inbox = SharedHandoffInbox()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var hosts: [UIWindow] = []
        defer {
            for host in hosts {
                host.isHidden = true
                host.rootViewController = nil
            }
        }
        try await call.start()
        let center = NotificationCenter.default
        for count in 0...2 {
            if count > 0 {
                let host = UIWindow(windowScene: scene)
                host.rootViewController = UIHostingController(rootView: DeskWindow(
                    windows: windows, callLifecycle: lifecycle, conversations: conversations,
                    sharedInbox: inbox, language: .constant("en"), resolvedLocale: Locale(identifier: "en")
                ))
                hosts.append(host)
                host.isHidden = false
                try await eventually("Window did not appear") {
                    windows.front != nil && windows.catchUp.engine.decks.count == count
                }
            }
            audio.clear()
            center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
            ])
            try await eventually("Audio did not pause") { call.runtime.isCallAudioPaused }
            XCTAssertEqual(audio.events.filter { $0 == .on }.count, 0)
            center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue
            ])
            try await eventually("Audio did not resume") { !call.runtime.isCallAudioPaused }
            XCTAssertEqual(audio.events.filter { $0 == .on }.count, 1, "Interruption with \(count) windows")
            call.checkStillLive()
            audio.clear()
            center.post(name: AVAudioSession.routeChangeNotification, object: nil, userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            ])
            try await eventually("Route did not recover") {
                audio.events.contains(.on) && !call.runtime.isCallAudioPaused
            }
            XCTAssertEqual(audio.events.filter { $0 == .on }.count, 1, "Route change with \(count) windows")
            call.checkStillLive()
        }
        await call.stop()
    }
}
