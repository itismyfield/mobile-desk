#if DEBUG && CARD_GALLERY
import SwiftUI

enum GalleryMode {
    static let current = UserDefaults.standard.string(forKey: "card-mode") ?? ""
}

@main struct AgentCardGallery: App {
    var body: some Scene {
        WindowGroup {
            if CommandLine.arguments.contains("-agent-card-demo") { Gallery() }
            else { Text(verbatim: "-agent-card-demo") }
        }
    }
}

private struct Gallery: View {
    @Environment(\.horizontalSizeClass) private var width
    @State private var samples = makeSamples()
    private var sessions: [AgentCardSession] { samples.map(\.session) }
    private static let preview = UIGraphicsImageRenderer(size: CGSize(width: 460, height: 180)).pngData { context in
        UIColor.systemIndigo.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 460, height: 180))
        UIColor.systemYellow.setFill()
        context.cgContext.fillEllipse(in: CGRect(x: 306, y: 28, width: 72, height: 72))
        for (i, x) in [-100, 140, 240].enumerated() {
            [UIColor.systemTeal, .systemMint, .systemCyan][i].setFill()
            context.cgContext.fillEllipse(in: CGRect(x: x, y: 90 + 18 * i, width: 380, height: 210))
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                let columns = width == .regular ? 2 : 1
                HStack(alignment: .top, spacing: 18) {
                    ForEach(0..<columns, id: \.self) { column in
                        LazyVStack(spacing: 16) {
                            ForEach(sessions.indices.filter { $0 % columns == column }, id: \.self) { i in
                                AgentCardView(session: sessions[i], attachments: ["cover.png": Self.preview]) { text in
                                    AnyView(Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)))
                                }
                            }
                        }
                    }
                }.padding(16).frame(maxWidth: 1190)
            }
            .defaultScrollAnchor(UserDefaults.standard.bool(forKey: "card-end") ? .bottom : .top)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("card.gallery").navigationBarTitleDisplayMode(.inline)
        }
    }

    private static func permission(_ command: String) -> String {
        #"""
        {"id":"root","component":"Card","children":["title","command","place","answers"]},
        {"id":"title","component":"Header","text":"이 명령을 실행할까요?"},
        {"id":"command","component":"Text","text":"```\n\#(command)\n```"},
        {"id":"place","component":"Fields","fields":[{"label":"폴더","value":"~/album_2027"}]},
        {"id":"answers","component":"Row","children":["allow","deny"]},
        {"id":"allow","component":"Button","label":"허용","variant":"success","action":{"event":{"name":"allow"}}},
        {"id":"deny","component":"Button","label":"거절","variant":"danger","action":{"event":{"name":"deny"}}}
        """#
    }

    private static func makeSamples() -> [(session: AgentCardSession, transport: AgentCardSample)] {
        let examples = [
            #"""
            {"id":"root","component":"Card","accentColor":2457056,"children":["title","status","more"]},
            {"id":"title","component":"Header","text":"사진 120장 중 96장 정리 완료"},
            {"id":"status","component":"Text","text":"**중복 18장**을 따로 모았어요. 원본은 모두 남겨 뒀어요."},
            {"id":"more","component":"Details","summary":"남은 24장은 촬영 날짜가 없어요","text":"파일을 만든 날짜로 정리할 수 있어요."}
            """#,
            #"""
            {"id":"root","component":"Chart","title":"이번 주에 정리한 사진","kind":"line","labels":["월","화","수","목","금","토","일"],"unit":"장","series":[{"name":"하루 처리량","values":[24,38,32,55,64,58,96]}]}
            """#,
            #"""
            {"id":"root","component":"Card","children":["title","table"]},
            {"id":"title","component":"Header","text":"보관 방법 3가지"},
            {"id":"table","component":"Table","headers":["형식","용량","인쇄 품질","저장 시간"],"rows":[["원본","1.8 GB","최상","4분"],["고화질","620 MB","높음","2분"],["미리보기","85 MB","낮음","15초"]]}
            """#,
            #"""
            {"id":"root","component":"Column","children":["pick","go"]},
            {"id":"pick","component":"ChoicePicker","label":"어떤 사진을 보관할까요?","variant":"multipleSelection","submitOnSelect":false,"value":{"@path":"/selected"},"options":[{"label":"원본","value":"raw"},{"label":"편집본","value":"edited"}]},
            {"id":"go","component":"Button","variant":"primary","child":"label","action":{"event":{"name":"archive"}}},
            {"id":"label","component":"Text","text":"보관 방법 보내기"}
            """#,
            #"""
            {"id":"root","component":"Modal","label":"의견 쓰기","title":"앨범에 남길 의견","fields":[{"id":"cover","label":"표지","type":"select","options":[{"label":"해변","value":"beach"},{"label":"숲","value":"forest"}]},{"id":"comment","label":"의견","multiline":true},{"id":"copies","label":"인쇄 부수","type":"number","value":2,"required":false}]}
            """#,
            #"""
            {"id":"root","component":"Card","children":["title","cover","note"]},
            {"id":"title","component":"Header","text":"여행 앨범 표지"},
            {"id":"cover","component":"Image","url":"attachment://cover.png","description":"해 질 무렵의 푸른 언덕"},
            {"id":"note","component":"Context","text":"가로로 인쇄할 표지예요."}
            """#,
            #"""
            {"id":"root","component":"Card","children":["title","summary","fields","line","list","actions"]},
            {"id":"title","component":"Header","text":"인쇄 전 확인할 내용","separator":true},
            {"id":"summary","component":"Section","text":"표지와 본문은 종이 두께가 달라요. 미리보기에서 사진이 접히는 위치를 확인하세요.","image":"attachment://cover.png"},
            {"id":"fields","component":"Fields","fields":[{"label":"본문","value":"48쪽"},{"label":"표지","value":"무광"}]},
            {"id":"line","component":"Divider"},
            {"id":"list","component":"List","ordered":true,"items":["가로 사진은 두 쪽에 걸쳐 배치했어요.","세로 사진은 한 쪽에 한 장씩 넣었어요.",{"text":"마지막 두 쪽은 비어 있어요.","action":"more"}]},
            {"id":"more","component":"Overflow","options":["docs"]},
            {"id":"docs","component":"LinkButton","label":"도움말","url":"https://example.org/"},
            {"id":"actions","component":"Row","children":["go"]},
            {"id":"go","component":"Button","child":"label","action":{"event":{"name":"preview"}}},
            {"id":"label","component":"Text","text":"미리보기 요청"}
            """#,
            #"""
            {"id":"root","component":"Card","children":["header","unknown","context"]},
            {"id":"header","component":"Header","text":"여행 사진 48장"},
            {"id":"unknown","component":"Panorama"},
            {"id":"context","component":"Context","text":"원본은 모두 보관했어요."}
            """#,
            permission(#"rm -rf build/*cache* && git clean -fd"#),
            permission((1...60).map { "ffmpeg -i album/photo_\($0).png -vf scale=1600:-1 -q:v 3 export/2027/photo_\($0).jpg" }.joined(separator: #" && \\\n  "#) + " && echo finished")
        ]
        let start = UserDefaults.standard.integer(forKey: "start-card")
        let mode = GalleryMode.current
        let asking = mode.hasPrefix("permission")
        let state = asking ? String(mode.dropFirst("permission-".count)) : mode
        let index = asking ? [mode: state == "long" ? 9 : 8] : ["sending": 3, "sent": 3, "expired": 3, "failed": 3, "discord": 3, "unknown-result": 3, "withdrawn": 3, "changed": 3, "sheet": 4, "required": 4,
                     "expanded": 0, "value": 1, "table": 1, "bar": 1, "stackedBar": 1, "pie": 1, "area": 1, "scatter": 1, "unknown": 7]
        return examples.enumerated().dropFirst(index[mode] ?? start).prefix(index[mode] == nil ? examples.count : 1).map { i, raw in
            var nodes = raw
            if mode == "sheet" {
                nodes = nodes.replacingOccurrences(of: "\"type\":\"select\"", with: #""type":"select","value":"beach""#)
                    .replacingOccurrences(of: "\"multiline\":true", with: #""multiline":true,"value":"표지에 날짜를 넣어 주세요.""#)
            }
            if ["bar", "stackedBar", "pie", "area", "scatter"].contains(mode) {
                nodes = nodes.replacingOccurrences(of: "line", with: mode)
                if mode == "stackedBar" {
                    nodes = nodes.replacingOccurrences(of: "하루 처리량", with: "원본").replacingOccurrences(of: "96]}]", with: #"96]},{"name":"편집본","values":[10,15,8,12,21,14,18]}]"#)
                }
            }
            if let image = UserDefaults.standard.string(forKey: "card-image") {
                nodes = nodes.replacingOccurrences(of: "attachment://cover.png", with: image)
            }
            let source = #"{"version":"1.0","createSurface":{"surfaceId":"sample-\#(i)","catalogId":"https://openui.com/catalogs/channels","dataModel":{"selected":["raw"]},"components":[\#(nodes)]}}"#
            let envelope = try! JSONDecoder().decode(CardValue.self, from: Data(source.utf8))
            let cardState: AgentCard.State = switch state {
            case "sending": .sending
            case "sent", "discord": .answered
            case "unknown-result": .unknown
            case "withdrawn": .withdrawn
            case "expired": .expired
            default: .open
            }
            var card = AgentCard(id: "sample-\(i)", agentID: "alpha", channelID: "1", parentChannelID: mode == "changed" ? "2" : "1",
                                 kind: i >= 8 ? AgentCard.permission : "card", createdAt: "", surface: envelope, revision: 0, state: cardState)
            if ["sent", "discord"].contains(state) {
                card.answeredBy = state == "sent" ? "app" : "discord"
                card.answer = asking ? "허용" : "원본"
            }
            let transport = AgentCardSample(card, fails: mode == "failed" || CommandLine.arguments.contains("-fail-once"))
            let session = try! AgentCardSession(card, transport: transport)
            if mode == "failed", let send = session.surface.components["go"] { Task { await session.press(send) } }
            if mode == "changed" {
                session.writing = true
                card.revision = 1
                session.update(card)
            }
            return (session, transport)
        }
    }
}
#endif
