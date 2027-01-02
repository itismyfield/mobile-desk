import Foundation

@main
@MainActor
enum ControlLiveActivityCheck {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func main() async throws {
        var checks = 0
        func check(_ passed: Bool, _ name: String) throws {
            guard passed else { throw Failure(name) }
            checks += 1
        }

        try check(ControlActivitySource.voiceCall.stopTarget(turn: nil) == "", "stop a call")
        try check(ControlActivitySource.homeAgent.stopTarget(turn: nil) == "unnamed", "unnamed activity")
        try check(ControlActivitySource.homeAgent.stopTarget(turn: "") == "unnamed", "unnamed notification")
        try check(ControlActivitySource.homeAgent.stopTarget(turn: "a1") == "a1", "stop only the displayed turn")
        try check(ControlActivitySource.voiceCall.displayTitle == "Mobile Desk", "voiceCall title")
        try check(ControlActivitySource.homeAgent.displayTitle == "집 에이전트", "homeAgent title")
        try check(ControlActivitySource.voiceCall.symbolName == "hand.tap.fill", "voiceCall icon")
        try check(ControlActivitySource.homeAgent.symbolName == "house.fill", "homeAgent icon")

        try check(ControlLiveActivityFormatting.maxGoalBytes == 2048, "maxGoalBytes restored to 2048")
        try check(
            ControlLiveActivityFormatting.normalizeGoal("  디스코드\n\t채널   찾는 중  ") == "디스코드 채널 찾는 중",
            "normalizeGoal flattens whitespace"
        )
        let longKorean = String(repeating: "가", count: 800)
        let boundedKorean = ControlLiveActivityFormatting.normalizeGoal(longKorean)
        try check(boundedKorean.utf8.count <= ControlLiveActivityFormatting.maxGoalBytes, "UTF-8 <= 2048B")
        try check(boundedKorean.count == 682, "multi-byte Korean preserves grapheme boundaries at 2048B")
        let longEmoji = String(repeating: "🔍", count: 600)
        let boundedEmoji = ControlLiveActivityFormatting.normalizeGoal(longEmoji)
        try check(boundedEmoji.utf8.count <= ControlLiveActivityFormatting.maxGoalBytes, "emoji UTF-8 <= 2048B")
        try check(boundedEmoji.count == 512, "4-byte emoji count exact at 2048B")

        try check(
            ControlLiveActivityFormatting.makeCompactGoal(from: "화면 찾는 중") == "화면 찾는 중",
            "short goal unchanged"
        )
        try check(
            ControlLiveActivityFormatting.makeCompactGoal(from: "디스코드 채널 찾는 중") == "디스코드 채널 찾는 중",
            "compactGoal does not pre-truncate at 10 chars"
        )
        try check(ControlLiveActivityFormatting.makeCompactGoal(from: "   \n  ").isEmpty, "blank compact empty")

        let defaultSnapshot = ControlLiveActivitySnapshot(active: true, goalText: "   \n ")
        try check(defaultSnapshot.goalText == "화면 조작 중", "blank goal falls back to default")
        try check(defaultSnapshot.compactGoal == "화면 조작 중", "default compact goal")
        try check(defaultSnapshot.source == .voiceCall, "default source voiceCall")

        let endedPushJSON = Data(#"{"active":false,"goalText":"","compactGoal":"","source":"homeAgent"}"#.utf8)
        let decodedEnded = try JSONDecoder().decode(ControlLiveActivitySnapshot.self, from: endedPushJSON)
        try check(!decodedEnded.active, "ended push active false")
        try check(decodedEnded.goalText == ControlLiveActivityFormatting.completedGoalText, "ended blank goal resolves localized done")
        try check(decodedEnded.compactGoal == ControlLiveActivityFormatting.completedGoalText, "ended blank compactGoal resolves localized done")
        try check(decodedEnded.source == .homeAgent, "ended push source homeAgent")

        let homeSnapshot = ControlLiveActivitySnapshot(
            active: true,
            goalText: "디스코드 채널 찾는 중",
            source: .homeAgent
        )
        try check(homeSnapshot.goalText == "디스코드 채널 찾는 중", "homeAgent goal")
        try check(homeSnapshot.compactGoal == "디스코드 채널 찾는 중", "homeAgent compact full")
        try check(homeSnapshot.source == .homeAgent, "homeAgent source")

        let legacyJSON = Data(#"{"active":true,"statusText":"화면 조작 중"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(ControlLiveActivitySnapshot.self, from: legacyJSON)
        try check(decodedLegacy.active == true, "legacy active decoded")
        try check(decodedLegacy.goalText == "화면 조작 중", "legacy statusText mapped to goalText")
        try check(decodedLegacy.compactGoal == "화면 조작 중", "legacy statusText mapped to compactGoal")
        try check(decodedLegacy.source == .voiceCall, "legacy source defaults to voiceCall")

        let encodedHome = try JSONEncoder().encode(homeSnapshot)
        let encodedText = String(decoding: encodedHome, as: UTF8.self)
        try check(!encodedText.contains("statusText"), "encoded snapshot uses modern keys only")
        let decodedHome = try JSONDecoder().decode(ControlLiveActivitySnapshot.self, from: encodedHome)
        try check(decodedHome == homeSnapshot, "modern snapshot round-trips cleanly")

        func isLate(_ showBefore: Double?, seen: String? = nil, at now: Double) -> Bool {
            LateGoalActivity.isLate(id: "new", showBefore: showBefore, seenID: seen, now: Date(timeIntervalSince1970: now))
        }
        try check(!isLate(1_000, at: 999), "goal shown in time stays")
        try check(isLate(1_000, at: 1_000), "goal shown late ends")
        try check(isLate(1_000, seen: "old", at: 1_200), "late goal ends after another goal was seen")
        try check(!isLate(1_000, seen: "new", at: 1_200), "goal seen in time stays after the app restarts")
        try check(!isLate(nil, at: 1_200), "goal without a deadline stays")

        var tokens = [ActivityPushTokenSnapshot]()
        var unblock: CheckedContinuation<Void, Never>?
        let observer = ActivityPushTokenObserver(environment: "sandbox", bundleID: "test") { snapshot in
            if snapshot.activityID == "first" {
                await withCheckedContinuation { unblock = $0 }
            }
            tokens.append(snapshot)
        }
        observer.observeGoal(id: "first", token: "old")
        for _ in 0..<20 where unblock == nil { await Task.yield() }
        try check(unblock != nil, "first token is in flight")
        observer.endGoal(id: "first")
        observer.updateToken("late", for: "first")
        observer.observeGoal(id: "second", token: "new")
        observer.endGoal(id: "first")
        observer.updateToken("late", for: "first")
        unblock?.resume()
        for _ in 0..<50 where tokens.count < 3 { await Task.yield() }
        try check(tokens.map(\.activityID) == ["first", "", "second"], "only the matching goal ends")
        try check(tokens.map(\.activityPushToken) == ["old", "", "new"], "a late token cannot restore an ended goal")

        let handoff = ActivityPushTokenObserver(environment: "sandbox", bundleID: "test")
        try check(handoff.observeGoal(id: "a", token: "one") == nil, "the first goal replaces nothing")
        try check(handoff.observeGoal(id: "a", token: "rotated") == nil, "a token change keeps the goal")
        let first = handoff.observeGoal(id: "b", token: "two")
        let second = handoff.observeGoal(id: "c", token: "three")
        try check(first == "a" && second == "b", "each handoff ends only its predecessor")
        handoff.endGoal(id: "a")
        handoff.updateToken("late", for: "b")
        try check(handoff.observeGoal(id: "d", token: "four") == "c", "late events leave the newest goal alone")

        var delivered = [ControlLiveActivitySnapshot]()
        var firstGate: CheckedContinuation<Void, Never>?
        var gateArmed = false

        let coalescer = ControlLiveActivityCoalescer { snapshot in
            delivered.append(snapshot)
            if gateArmed {
                gateArmed = false
                await withCheckedContinuation { continuation in
                    firstGate = continuation
                }
            }
        }

        let s1 = ControlLiveActivitySnapshot(active: true, goalText: "화면 조작 중")
        let s2 = ControlLiveActivitySnapshot(active: true, goalText: "디스코드 채널 찾는 중")
        let s3 = ControlLiveActivitySnapshot(active: true, goalText: "메시지 입력 중")
        let s4 = ControlLiveActivitySnapshot(active: true, goalText: "화면 찾는 중")

        coalescer.seed(s1)
        try check(!coalescer.enqueue(s1), "dedupe seeded snapshot")
        try check(delivered.isEmpty, "no delivery on dedupe")

        gateArmed = true
        try check(coalescer.enqueue(s2), "first distinct enqueue accepted")
        for _ in 0..<20 where firstGate == nil {
            await Task.yield()
        }
        try check(firstGate != nil && delivered == [s2], "first delivery started in-flight")
        try check(!coalescer.enqueue(s2), "dedupe same snapshot while in-flight")
        try check(coalescer.enqueue(s3), "intermediate update queued")
        try check(coalescer.enqueue(s4), "latest update overwrites intermediate")
        try check(!coalescer.enqueue(s4), "dedupe identical pending update")

        firstGate?.resume()
        firstGate = nil
        for _ in 0..<50 where coalescer.isUpdating {
            await Task.yield()
        }
        try check(!coalescer.isUpdating, "coalescer drained")
        try check(delivered == [s2, s4], "latest-wins dropped intermediate s3")
        try check(!coalescer.enqueue(s4), "dedupe after delivery")

        gateArmed = true
        try check(coalescer.enqueue(s3), "start s3 delivery")
        for _ in 0..<20 where firstGate == nil {
            await Task.yield()
        }
        try check(coalescer.enqueue(s4), "queue s4 while s3 in-flight")
        try check(coalescer.enqueue(s3), "queue back to s3 while s3 in-flight")
        firstGate?.resume()
        firstGate = nil
        for _ in 0..<50 where coalescer.isUpdating {
            await Task.yield()
        }
        try check(delivered == [s2, s4, s3], "reverting pending back to lastSubmitted avoids duplicate delivery")

        coalescer.reset()
        try check(coalescer.enqueue(s3), "reset clears dedupe cache")
        for _ in 0..<50 where coalescer.isUpdating {
            await Task.yield()
        }
        try check(delivered == [s2, s4, s3, s3], "post-reset delivery succeeds")

        #if DEBUG
        try check(GoalDemoMode.current(arguments: ["MobileDesk"]) == nil, "no goal demo flag")
        try check(GoalDemoMode.current(arguments: ["MobileDesk", "-goal-demo"]) == .start(GoalDemoMode.shortGoal), "bare -goal-demo defaults short")
        try check(GoalDemoMode.current(arguments: ["MobileDesk", "-goal-demo", "short"]) == .start(GoalDemoMode.shortGoal), "-goal-demo short")
        try check(GoalDemoMode.current(arguments: ["MobileDesk", "-goal-demo", "long"]) == .start(GoalDemoMode.longGoal), "-goal-demo long")
        try check(GoalDemoMode.longGoal.count == 120, "longGoal exact 120 chars")
        try check(GoalDemoMode.current(arguments: ["MobileDesk", "-goal-demo=end"]) == .end, "-goal-demo=end")
        try check(GoalDemoMode.current(arguments: ["MobileDesk", "-goal-demo", "직접 입력 목표"]) == .start("직접 입력 목표"), "-goal-demo custom")
        #endif

        print("ControlLiveActivityCheck passed \(checks) checks")
    }
}
