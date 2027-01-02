import SwiftUI

#if DEBUG
enum ChatDemoMode {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-chat-demo")
    }

    static var allowsSimulatedReply: Bool {
        isEnabled && ProcessInfo.processInfo.arguments.contains("-chat-demo-incoming-reply")
    }

    static var showsWorkingStatus: Bool {
        isEnabled && ProcessInfo.processInfo.arguments.contains("-chat-demo-working")
    }

    static var showsModelPicker: Bool {
        isEnabled && ProcessInfo.processInfo.arguments.contains("-chat-demo-model-picker")
    }

    static var showsNewConversationConfirm: Bool {
        isEnabled && ProcessInfo.processInfo.arguments.contains("-chat-demo-new-conversation")
    }

    static var showsOrigins: Bool {
        isEnabled && ProcessInfo.processInfo.arguments.contains("-chat-demo-origins")
    }

    static var failsSendOffline: Bool {
        isEnabled && ProcessInfo.processInfo.arguments.contains("-chat-demo-offline-send")
    }

    static var showsMarkdownTables: Bool {
        isEnabled && ProcessInfo.processInfo.arguments.contains("-chat-demo-markdown-tables")
    }

    static func makeMarkdownTableTurns(from start: Date, channelID: String?) -> [BridgeMessage] {
        let turns: [(String, String)] = [
            (
                "Show the check matrix.",
                """
                | Item | Status | Time | Notes |
                | :--- | :---: | ---: | :--- |
                | Parser | **Done** | 12ms | Handles pipes, alignment, and escaped `|` characters cleanly. |
                | Layout | Ready | 48ms | Scrolls horizontally when wide and wraps long descriptions. |

                All checks finished.
                """
            ),
            (
                "Also show the count summary as a table.",
                """
                Here is the count summary:

                | Name | Count |
                | --- | ---: |
                | **Apples** | 3 |
                | Bananas | 12 |
                """
            )
        ]
        return turns.enumerated().flatMap { index, turn in
            let at = start.addingTimeInterval(Double(index) * 60).ISO8601Format()
            let id = "demo-table-\(index)"
            return [
                BridgeMessage(
                    id: "\(id):user", turnID: id, role: "user", text: turn.0, createdAt: at,
                    channelID: channelID, model: nil
                ),
                BridgeMessage(
                    id: "\(id):assistant", turnID: id, role: "assistant", text: turn.1, createdAt: at,
                    channelID: channelID, model: nil
                )
            ]
        }
    }

    static func makeOriginTurns(from start: Date, channelID: String?) -> [BridgeMessage] {
        let report = BridgeMessageAttachment(
            id: "demo-origin-file", filename: "overnight-report.txt", mimeType: "text/plain",
            sizeBytes: 2048, url: nil, thumbnailBase64: nil
        )
        let turns: [(BridgeMessageOrigin?, String, [BridgeMessageAttachment], String)] = [
            (.routine(name: "아침 점검"), "밤사이 쌓인 로그를 읽고 실패한 작업을 정리해 줘. 다시 돌려도 되는 일은 바로 돌리고, 결과는 세 줄로 남겨 줘.", [report], "실패한 작업은 없습니다."),
            (.routine(name: nil), "저장 공간을 확인해 줘.", [], "저장 공간은 넉넉합니다."),
            (.agent, "화면 검토를 마쳤습니다. 고칠 곳은 두 곳입니다.", [], "두 곳을 고치겠습니다."),
            (.decision, "[사용자 결정 ref=demo] 배포 시각 → 선택: 오늘 저녁" + String(repeating: "\n배포 전에 확인할 일을 차례대로 살펴봐 줘.", count: 40), [], "오늘 저녁에 배포하겠습니다."),
            (nil, "배포가 끝나면 알려 줘.", [], "끝나면 바로 알려 드리겠습니다.")
        ]
        return turns.enumerated().flatMap { index, turn in
            let at = start.addingTimeInterval(Double(index) * 60).ISO8601Format()
            let id = "demo-origin-\(index)"
            return [
                BridgeMessage(
                    id: "\(id):user", turnID: id, role: "user", text: turn.1, createdAt: at,
                    channelID: channelID, model: nil, attachments: turn.2, origin: turn.0
                ),
                BridgeMessage(
                    id: "\(id):assistant", turnID: id, role: "assistant", text: turn.3, createdAt: at,
                    channelID: channelID, model: nil
                )
            ]
        }
    }

    static func makeCard() -> AgentCard? {
        let source = #"""
        {"version":"1.0","createSurface":{"surfaceId":"demo-card","catalogId":"https://openui.com/catalogs/channels","dataModel":{"next":["photo"]},"components":[
        {"id":"root","component":"Card","accentColor":2457056,"children":["title","status","more","pick","go"]},
        {"id":"title","component":"Header","text":"화면 다듬기 12개 중 9개 완료"},
        {"id":"status","component":"Fields","fields":[{"label":"끝남","value":"**9개**"},{"label":"남음","value":"**3개**"}]},
        {"id":"more","component":"Details","summary":"iPad 가로 화면은 사진 확인이 남았습니다","text":"세로 화면과 iPhone은 확인했습니다."},
        {"id":"pick","component":"ChoicePicker","label":"먼저 할 일","variant":"multipleSelection","submitOnSelect":false,"value":{"@path":"/next"},"options":[{"label":"iPad 사진 확인","value":"photo"},{"label":"큰 글자 확인","value":"type"},{"label":"어두운 화면 확인","value":"dark"}]},
        {"id":"go","component":"Button","variant":"primary","child":"label","action":{"event":{"name":"start"}}},
        {"id":"label","component":"Text","text":"고른 일부터 시작"}]}}
        """#
        guard let surface = try? JSONDecoder().decode(CardValue.self, from: Data(source.utf8)) else { return nil }
        return AgentCard(
            id: "demo-card", agentID: "alpha", channelID: "ch-01-cc", parentChannelID: "ch-01-cc", kind: "card",
            createdAt: Date.now.ISO8601Format(), afterTurnID: "demo-chat-turn-6", surface: surface, revision: 0, state: .open
        )
    }

    static func makeSnapshot(now: Date = Date()) -> BridgeCacheSnapshot {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let koreanNames = [
            "알파 비서", "베타 비서", "감마 분석가", "델타 기획자", "엡실론 디자이너", "제타 개발자",
            "에타 검토자", "세타 테스터", "이오타 관리자", "카파 정리원", "람다 조사관", "뮤 번역가",
            "뉴 일정 비서", "크시 문서 담당", "오미크론 알림", "파이 빌드 봇", "로 네트워크", "시그마 보안",
            "타우 데이터", "입실론 미디어", "피 번역기", "카이 아카이브", "프시 모니터링", "오메가 보조"
        ]
        let samplePreviews = [
            "오늘 배포 전 체크리스트 다섯 항목을 모두 확인했습니다.",
            "어제 요청한 회의록 요약을 문서 폴더에 정리해 두었습니다.",
            "테스트 73건 모두 통과했고 경고는 0건입니다.",
            "내일 오전 9시 일정 알림을 예약해 두었습니다.",
            "네트워크 응답 지연은 24ms로 안정적입니다.",
            "첨부해 주신 사진 두 장에서 표 항목을 추출했습니다."
        ]

        var agents: [BridgeAgent] = []
        var latestByAgent: [String: BridgeMessage] = [:]
        var messagesByAgent: [String: [BridgeMessage]] = [:]
        var lastReadByConv: [String: String] = [:]

        for idx in 0..<24 {
            let num = String(format: "%02d", idx + 1)
            let id = idx == 0 ? "alpha" : idx == 1 ? "beta" : "alpha-\(num)"
            let channels: [BridgeAgentChannel] = idx < 4
                ? [
                    BridgeAgentChannel(id: "ch-\(num)-cc", name: "claude", provider: "claude"),
                    BridgeAgentChannel(id: "ch-\(num)-ag", name: "antigravity", provider: "antigravity")
                ]
                : [
                    BridgeAgentChannel(id: "ch-\(num)-cc", name: "claude", provider: "claude")
                ]
            let agent = BridgeAgent(
                id: id,
                name: "Alpha \(num)",
                nameKo: koreanNames[idx],
                channels: channels
            )
            agents.append(agent)

            let minutesAgo = Double((idx + 1) * 17)
            let ts = iso.string(from: now.addingTimeInterval(-minutesAgo * 60))
            let preview = BridgeMessage(
                id: "demo-latest-\(num)",
                turnID: "demo-turn-\(num)",
                role: "assistant",
                text: samplePreviews[idx % samplePreviews.count],
                createdAt: ts,
                channelID: channels.first?.id,
                model: nil
            )
            latestByAgent[id] = preview
            let convKey = BridgeClient.conversationKey(agentID: id, channelID: channels.first?.id)
            if idx == 0 {
                var thread: [BridgeMessage] = []
                let earlierBase = now.addingTimeInterval(-50 * 3600)
                let todayBase = now.addingTimeInterval(-3 * 3600)
                let pairs: [(Date, String, String)] = [
                    (earlierBase, "user", "빌드 로그에 남은 경고 두 건을 정리해 줄래?"),
                    (earlierBase.addingTimeInterval(180), "assistant", "두 건 모두 Swift 6 동시성 경고였습니다. Actor 격리를 맞춰 0건으로 정리했습니다."),
                    (earlierBase.addingTimeInterval(420), "user", "테스트 결과도 함께 남겨 줘."),
                    (earlierBase.addingTimeInterval(600), "assistant", "오프라인 테스트 88건과 비밀값 검사까지 통과했습니다."),
                    (todayBase, "user", "오늘 오전 화면 다듬기 항목 어디까지 진행됐어?"),
                    (todayBase.addingTimeInterval(240), "assistant", "머리 부분 배경 가림, 말풍선 시각, 날짜 구분선, 24명 에이전트 목록을 반영했습니다."),
                    (todayBase.addingTimeInterval(480), "user", "위로 스크롤했을 때 파란 말풍선이 제목 뒤로 비치지 않는지도 봐 줘."),
                    (todayBase.addingTimeInterval(720), "assistant", "상단 바 배경을 불투명하게 맞춰 스크롤해도 제목 영역이 깔끔하게 유지됩니다."),
                    (todayBase.addingTimeInterval(1020), "user", "Mac 연결 화면 경고 문구도 버튼 위로 올렸지?"),
                    (todayBase.addingTimeInterval(1260), "assistant", "네, 연결 버튼 바로 위에 배치했고 큰 글자에서도 줄바꿈으로 잘리지 않습니다."),
                    (todayBase.addingTimeInterval(1560), "user", "고른 에이전트 줄에 파란 점과 체크가 같이 뜨던 것도 고쳤어?"),
                    (todayBase.addingTimeInterval(1800), "assistant", "고른 줄에는 체크만 표시하고, 안 읽은 다른 에이전트에만 파란 점을 남겼습니다."),
                    (todayBase.addingTimeInterval(2100), "user", "남은 일을 정리해서 보여 줘."),
                    (todayBase.addingTimeInterval(2220), "assistant", "먼저 할 일을 골라 주시면 이어서 진행하겠습니다.")
                ]
                for (i, item) in pairs.enumerated() {
                    thread.append(
                        BridgeMessage(
                            id: "demo-chat-\(i)",
                            turnID: "demo-chat-turn-\(i / 2)",
                            role: item.1,
                            text: item.2,
                            createdAt: iso.string(from: item.0),
                            channelID: channels.first?.id,
                            model: nil
                        )
                    )
                }
                if showsOrigins {
                    thread += makeOriginTurns(from: todayBase.addingTimeInterval(2400), channelID: channels.first?.id)
                }
                if showsMarkdownTables {
                    thread += makeMarkdownTableTurns(from: todayBase.addingTimeInterval(3600), channelID: channels.first?.id)
                }
                messagesByAgent[convKey] = thread
                if let last = thread.last {
                    latestByAgent[id] = last
                }
                lastReadByConv[convKey] = "demo-chat-0"
            } else {
                messagesByAgent[convKey] = [preview]
                if idx % 3 != 1 {
                    lastReadByConv[convKey] = preview.id
                }
            }
        }

        return BridgeCacheSnapshot(
            bridgeURL: "https://demo-mac.example:8446",
            grantVersion: "demo-grant-v1",
            agents: agents,
            selectedAgentID: "alpha",
            selectedChannelID: "ch-01-cc",
            messagesByAgent: messagesByAgent,
            lastReadMessageIDByConversation: lastReadByConv,
            latestMessageByAgent: latestByAgent,
            updatedAt: now
        )
    }
}
#endif
