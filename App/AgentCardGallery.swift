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

@MainActor private final class SampleTransport: AgentCardTransport {
    var fail = GalleryMode.current == "failed" || CommandLine.arguments.contains("-fail-once")
    func send(_ press: AgentCardPress) async throws {
        if fail { fail = false; throw CardError.invalid }
    }
}

private struct Gallery: View {
    @Environment(\.horizontalSizeClass) private var width
    @State private var sessions = samples()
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
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("card.gallery").navigationBarTitleDisplayMode(.inline)
        }
    }

    private static func samples() -> [AgentCardSession] {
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
            """#
        ]
        let start = UserDefaults.standard.integer(forKey: "start-card")
        let mode = GalleryMode.current
        let index = ["sending": 3, "sent": 3, "expired": 3, "failed": 3, "sheet": 4, "required": 4,
                     "expanded": 0, "value": 1, "table": 1, "bar": 1, "stackedBar": 1, "pie": 1, "unknown": 7]
        return examples.enumerated().dropFirst(index[mode] ?? start).prefix(index[mode] == nil ? examples.count : 1).map { i, raw in
            var nodes = raw
            if mode == "sheet" {
                nodes = nodes.replacingOccurrences(of: "\"type\":\"select\"", with: #""type":"select","value":"beach""#)
                    .replacingOccurrences(of: "\"multiline\":true", with: #""multiline":true,"value":"표지에 날짜를 넣어 주세요.""#)
            }
            if ["bar", "stackedBar", "pie"].contains(mode) {
                nodes = nodes.replacingOccurrences(of: "line", with: mode)
                if mode == "stackedBar" {
                    nodes = nodes.replacingOccurrences(of: "하루 처리량", with: "원본").replacingOccurrences(of: "96]}]", with: #"96]},{"name":"편집본","values":[10,15,8,12,21,14,18]}]"#)
                }
            }
            let source = #"{"version":"1.0","createSurface":{"surfaceId":"sample-\#(i)","catalogId":"https://openui.com/catalogs/channels","dataModel":{"selected":["raw"]},"components":[\#(nodes)]}}"#
            let envelope = try! JSONDecoder().decode(CardValue.self, from: Data(source.utf8))
            let phase: AgentCardSession.Phase = switch mode {
            case "sending": .sending
            case "sent": .closed("원본")
            case "expired": .expired
            default: .live
            }
            let session = AgentCardSession(try! AgentCardSurface(envelope), transport: SampleTransport(), phase: phase)
            if mode == "failed", let send = session.surface.components["go"] { Task { await session.press(send) } }
            return session
        }
    }
}
#endif
