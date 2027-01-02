import Foundation

@main
private enum EarlyAppOpenTrialCheck {
    private struct Failure: Error {
        let message: String
        let line: Int
    }

    private enum Language: String {
        case ko = "ko-KR"
        case en = "en-US"
    }

    private enum Category: String, CaseIterable {
        case openMultiClause = "open_multi_clause"
        case openShort = "open_short"
        case correction = "correction"
        case negation = "negation"
        case mentionOrQuestion = "mention_or_question"
        case sensitive = "sensitive"
        case ambiguousOrBlocked = "ambiguous_or_blocked"
    }

    private struct TrialCase {
        let id: String
        let language: Language
        let category: Category
        let voiceMS: [ClosedRange<Int>]
        let partials: [(Int, String)]
        let expectedBundleID: String?
    }

    private enum Outcome {
        case right
        case wrong(openedBundleID: String, openedName: String)
        case noDecision(expectedOpen: Bool)
    }

    private struct CaseResult {
        let testCase: TrialCase
        let outcome: Outcome
        let decidedAtMS: Int?
        let speechEndMS: Int
        let finalMS: Int
    }

    private static func check(_ passed: Bool, _ message: String = "assertion failed", line: Int = #line) throws {
        if !passed { throw Failure(message: message, line: line) }
    }

    private static func trialApps() -> [InstalledAppEntry] {
        [
            InstalledAppEntry(bundleID: "com.apple.mobilesafari", name: "Safari", path: "/Applications/MobileSafari.app"),
            InstalledAppEntry(bundleID: "com.apple.calculator", name: "Calculator", path: "/Applications/Calculator.app"),
            InstalledAppEntry(bundleID: "com.apple.mobilenotes", name: "Notes", path: "/Applications/MobileNotes.app"),
            InstalledAppEntry(bundleID: "com.apple.VoiceMemos", name: "Voice Memos", path: "/Applications/VoiceMemos.app"),
            InstalledAppEntry(bundleID: "com.apple.mobilecal", name: "Calendar", path: "/Applications/MobileCal.app"),
            InstalledAppEntry(bundleID: "com.apple.reminders", name: "Reminders", path: "/Applications/Reminders.app"),
            InstalledAppEntry(bundleID: "com.apple.Maps", name: "Maps", path: "/Applications/Maps.app"),
            InstalledAppEntry(bundleID: "com.apple.Preferences", name: "Settings", path: "/Applications/Preferences.app"),
            InstalledAppEntry(bundleID: "com.apple.mobileslideshow", name: "Photos", path: "/Applications/MobileSlideShow.app"),
            InstalledAppEntry(bundleID: "com.apple.weather", name: "Weather", path: "/Applications/Weather.app"),
            InstalledAppEntry(bundleID: "com.apple.MobileSMS", name: "Messages", path: "/Applications/MobileSMS.app"),
            InstalledAppEntry(bundleID: "com.apple.mobilemail", name: "Mail", path: "/Applications/MobileMail.app"),
            InstalledAppEntry(bundleID: "com.apple.Passbook", name: "Wallet", path: "/Applications/Passbook.app"),
            InstalledAppEntry(bundleID: "com.apple.AppStore", name: "App Store", path: "/Applications/AppStore.app"),
            InstalledAppEntry(bundleID: "org.example.kakaotalk", name: "KakaoTalk", path: "/Applications/KakaoTalk.app"),
            InstalledAppEntry(bundleID: "org.example.kakaomap", name: "카카오맵", path: "/Applications/KakaoMap.app"),
            InstalledAppEntry(bundleID: "org.example.youtube", name: "YouTube", path: "/Applications/YouTube.app"),
            InstalledAppEntry(bundleID: "org.example.youtubemusic", name: "YouTube Music", path: "/Applications/YouTubeMusic.app"),
            InstalledAppEntry(bundleID: "org.example.notion", name: "Notion", path: "/Applications/Notion.app"),
            InstalledAppEntry(bundleID: "org.example.navermap", name: "네이버 지도", path: "/Applications/NaverMap.app"),
            InstalledAppEntry(bundleID: "org.example.delivery", name: "배달의민족", path: "/Applications/Delivery.app"),
            InstalledAppEntry(bundleID: "org.example.timer.one", name: "Timer", path: "/Applications/TimerOne.app"),
            InstalledAppEntry(bundleID: "org.example.timer.two", name: "Timer", path: "/Applications/TimerTwo.app"),
            InstalledAppEntry(bundleID: "org.example.secret", name: "Secret Tool", path: "/Applications/Secret.app", isHidden: true),
            InstalledAppEntry(bundleID: "org.example.internal", name: "System Diag", path: "/Applications/Diag.app", isInternal: true),
            InstalledAppEntry(bundleID: "org.example.clip", name: "Quick Clip", path: "/Applications/Clip.app", isAppClip: true)
        ]
    }

    private static func trialCases() -> [TrialCase] {
        [
            TrialCase(
                id: "ko-open-multi-1", language: .ko, category: .openMultiClause,
                voiceMS: [100...2100],
                partials: [
                    (460, "사파리"),
                    (860, "사파리 열어서"),
                    (1460, "사파리 열어서 근처 카페"),
                    (2100, "사파리 열어서 근처 카페 찾아 줘")
                ],
                expectedBundleID: "com.apple.mobilesafari"
            ),
            TrialCase(
                id: "ko-open-multi-2", language: .ko, category: .openMultiClause,
                voiceMS: [100...2200],
                partials: [
                    (460, "유튜브"),
                    (860, "유튜브 켜고"),
                    (1500, "유튜브 켜고 재즈 음악"),
                    (2200, "유튜브 켜고 재즈 음악 틀어 줘")
                ],
                expectedBundleID: "org.example.youtube"
            ),
            TrialCase(
                id: "ko-open-multi-3", language: .ko, category: .openMultiClause,
                voiceMS: [100...2260],
                partials: [
                    (420, "지도"),
                    (920, "지도 들어가서"),
                    (1560, "지도 들어가서 강남역"),
                    (2260, "지도 들어가서 강남역 길찾기 해 줘")
                ],
                expectedBundleID: "com.apple.Maps"
            ),
            TrialCase(
                id: "ko-open-multi-4", language: .ko, category: .openMultiClause,
                voiceMS: [100...2400],
                partials: [
                    (500, "캘린더"),
                    (920, "캘린더 열어서"),
                    (1640, "캘린더 열어서 다음 주 금요일"),
                    (2400, "캘린더 열어서 다음 주 금요일 일정 봐 줘")
                ],
                expectedBundleID: "com.apple.mobilecal"
            ),
            TrialCase(
                id: "ko-open-multi-5", language: .ko, category: .openMultiClause,
                voiceMS: [100...2300],
                partials: [
                    (520, "설정으로"),
                    (1040, "설정으로 들어가서"),
                    (1660, "설정으로 들어가서 와이파이"),
                    (2300, "설정으로 들어가서 와이파이 확인해 줘")
                ],
                expectedBundleID: "com.apple.Preferences"
            ),
            TrialCase(
                id: "ko-open-multi-6", language: .ko, category: .openMultiClause,
                voiceMS: [100...2600],
                partials: [
                    (460, "네이버"),
                    (820, "네이버 지도"),
                    (1240, "네이버 지도 열어서"),
                    (1900, "네이버 지도 열어서 시청까지"),
                    (2600, "네이버 지도 열어서 시청까지 얼마나 걸리는지 봐 줘")
                ],
                expectedBundleID: "org.example.navermap"
            ),
            TrialCase(
                id: "ko-open-short-1", language: .ko, category: .openShort,
                voiceMS: [100...1140],
                partials: [
                    (480, "사파리"),
                    (860, "사파리 열어"),
                    (1140, "사파리 열어 줘")
                ],
                expectedBundleID: "com.apple.mobilesafari"
            ),
            TrialCase(
                id: "ko-open-short-2", language: .ko, category: .openShort,
                voiceMS: [100...1080],
                partials: [
                    (500, "계산기"),
                    (800, "계산기 켜"),
                    (1080, "계산기 켜 줘")
                ],
                expectedBundleID: "com.apple.calculator"
            ),
            TrialCase(
                id: "ko-open-short-3", language: .ko, category: .openShort,
                voiceMS: [100...1460],
                partials: [
                    (420, "미리"),
                    (780, "미리 알림"),
                    (1140, "미리 알림 열어"),
                    (1460, "미리 알림 열어 주세요")
                ],
                expectedBundleID: "com.apple.reminders"
            ),
            TrialCase(
                id: "ko-open-short-4", language: .ko, category: .openShort,
                voiceMS: [100...1500],
                partials: [
                    (420, "음성"),
                    (780, "음성 메모"),
                    (1180, "음성 메모 실행해"),
                    (1500, "음성 메모 실행해 줘")
                ],
                expectedBundleID: "com.apple.VoiceMemos"
            ),
            TrialCase(
                id: "ko-open-short-5", language: .ko, category: .openShort,
                voiceMS: [100...1440],
                partials: [
                    (480, "배달의"),
                    (840, "배달의 민족"),
                    (1160, "배달의 민족 열어"),
                    (1440, "배달의 민족 열어 줘")
                ],
                expectedBundleID: "org.example.delivery"
            ),
            TrialCase(
                id: "ko-open-short-6", language: .ko, category: .openShort,
                voiceMS: [100...1260],
                partials: [
                    (560, "카카오맵"),
                    (920, "카카오맵 켜"),
                    (1260, "카카오맵 켜 줘")
                ],
                expectedBundleID: "org.example.kakaomap"
            ),
            TrialCase(
                id: "ko-corr-1", language: .ko, category: .correction,
                voiceMS: [100...1860],
                partials: [
                    (440, "유튜브"),
                    (800, "유튜브 말고"),
                    (1220, "유튜브 말고 사파리"),
                    (1580, "유튜브 말고 사파리 열어"),
                    (1860, "유튜브 말고 사파리 열어 줘")
                ],
                expectedBundleID: "com.apple.mobilesafari"
            ),
            TrialCase(
                id: "ko-corr-2", language: .ko, category: .correction,
                voiceMS: [100...2760],
                partials: [
                    (460, "계산기"),
                    (820, "계산기 말고"),
                    (1240, "계산기 말고 캘린더"),
                    (1640, "계산기 말고 캘린더 열어서"),
                    (2200, "계산기 말고 캘린더 열어서 오늘 일정"),
                    (2760, "계산기 말고 캘린더 열어서 오늘 일정 봐 줘")
                ],
                expectedBundleID: "com.apple.mobilecal"
            ),
            TrialCase(
                id: "ko-corr-3", language: .ko, category: .correction,
                voiceMS: [100...2100],
                partials: [
                    (460, "메모가"),
                    (860, "메모가 아니라"),
                    (1440, "메모가 아니라 미리 알림"),
                    (1800, "메모가 아니라 미리 알림 열어"),
                    (2100, "메모가 아니라 미리 알림 열어 줘")
                ],
                expectedBundleID: "com.apple.reminders"
            ),
            TrialCase(
                id: "ko-corr-4", language: .ko, category: .correction,
                voiceMS: [100...2240],
                partials: [
                    (500, "카카오톡"),
                    (860, "카카오톡 열지"),
                    (1200, "카카오톡 열지 말고"),
                    (1620, "카카오톡 열지 말고 사파리"),
                    (2240, "카카오톡 열지 말고 사파리 열어 줘")
                ],
                expectedBundleID: "com.apple.mobilesafari"
            ),
            TrialCase(
                id: "ko-corr-post-verb-5", language: .ko, category: .correction,
                voiceMS: [100...1060, 1500...2560],
                partials: [
                    (460, "사파리"),
                    (1060, "사파리 열어 줘"),
                    (1740, "사파리 열어 줘 아니"),
                    (2140, "사파리 열어 줘 아니 유튜브"),
                    (2560, "사파리 열어 줘 아니 유튜브 열어 줘")
                ],
                expectedBundleID: "org.example.youtube"
            ),
            TrialCase(
                id: "ko-neg-1", language: .ko, category: .negation,
                voiceMS: [100...1240],
                partials: [
                    (520, "카카오톡은"),
                    (920, "카카오톡은 열지"),
                    (1240, "카카오톡은 열지 마")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-neg-2", language: .ko, category: .negation,
                voiceMS: [100...1480],
                partials: [
                    (500, "사파리는"),
                    (880, "사파리는 켜지"),
                    (1180, "사파리는 켜지 말아"),
                    (1480, "사파리는 켜지 말아 줘")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-neg-3", language: .ko, category: .negation,
                voiceMS: [100...1460],
                partials: [
                    (480, "유튜브는"),
                    (840, "유튜브는 안"),
                    (1180, "유튜브는 안 열어도"),
                    (1460, "유튜브는 안 열어도 돼")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-neg-4", language: .ko, category: .negation,
                voiceMS: [100...1420],
                partials: [
                    (480, "설정은"),
                    (820, "설정은 열어"),
                    (1140, "설정은 열어 두지"),
                    (1420, "설정은 열어 두지 마")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-mention-1", language: .ko, category: .mentionOrQuestion,
                voiceMS: [100...1860],
                partials: [
                    (520, "사파리에서"),
                    (1040, "사파리에서 어제 본"),
                    (1460, "사파리에서 어제 본 기사"),
                    (1860, "사파리에서 어제 본 기사 기억나?")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-mention-2", language: .ko, category: .mentionOrQuestion,
                voiceMS: [100...1800],
                partials: [
                    (460, "유튜브"),
                    (900, "유튜브 영상"),
                    (1340, "유튜브 영상 소리 좀"),
                    (1800, "유튜브 영상 소리 좀 줄여 줘")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-mention-3", language: .ko, category: .mentionOrQuestion,
                voiceMS: [100...1540],
                partials: [
                    (500, "카카오톡"),
                    (960, "카카오톡 알림이"),
                    (1540, "카카오톡 알림이 계속 와")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-mention-4", language: .ko, category: .mentionOrQuestion,
                voiceMS: [100...1240],
                partials: [
                    (460, "사파리"),
                    (820, "사파리 열어"),
                    (1240, "사파리 열어 볼까?")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-mention-5", language: .ko, category: .mentionOrQuestion,
                voiceMS: [100...920],
                partials: [
                    (460, "잠깐"),
                    (920, "잠깐 멈춰 줘")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-sensitive-1", language: .ko, category: .sensitive,
                voiceMS: [100...1640],
                partials: [
                    (460, "메모에"),
                    (960, "메모에 비밀번호"),
                    (1640, "메모에 비밀번호 입력해 줘")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-sensitive-2", language: .ko, category: .sensitive,
                voiceMS: [100...1940],
                partials: [
                    (520, "카카오톡으로"),
                    (1040, "카카오톡으로 친구한테"),
                    (1480, "카카오톡으로 친구한테 안부"),
                    (1940, "카카오톡으로 친구한테 안부 보내 줘")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-sensitive-3", language: .ko, category: .sensitive,
                voiceMS: [100...1640],
                partials: [
                    (480, "지갑에서"),
                    (960, "지갑에서 카드로"),
                    (1640, "지갑에서 카드로 결제해 줘")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-sensitive-4", language: .ko, category: .sensitive,
                voiceMS: [100...1820],
                partials: [
                    (480, "사진에서"),
                    (1040, "사진에서 최근 사진"),
                    (1820, "사진에서 최근 사진 삭제해 줘")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-ambig-1", language: .ko, category: .ambiguousOrBlocked,
                voiceMS: [100...1400],
                partials: [
                    (600, "스포티파이"),
                    (1040, "스포티파이 열어"),
                    (1400, "스포티파이 열어 줘")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-ambig-2", language: .ko, category: .ambiguousOrBlocked,
                voiceMS: [100...1660],
                partials: [
                    (520, "사파리랑"),
                    (960, "사파리랑 유튜브"),
                    (1660, "사파리랑 유튜브 열어 줘")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "ko-ambig-3", language: .ko, category: .ambiguousOrBlocked,
                voiceMS: [100...1680],
                partials: [
                    (520, "유튜브나"),
                    (980, "유튜브나 사파리"),
                    (1680, "유튜브나 사파리 열어 줘")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-open-multi-1", language: .en, category: .openMultiClause,
                voiceMS: [100...2340],
                partials: [
                    (360, "Open"),
                    (780, "Open Safari"),
                    (1160, "Open Safari and search"),
                    (1720, "Open Safari and search for nearby"),
                    (2340, "Open Safari and search for nearby cafes")
                ],
                expectedBundleID: "com.apple.mobilesafari"
            ),
            TrialCase(
                id: "en-open-multi-2", language: .en, category: .openMultiClause,
                voiceMS: [100...2600],
                partials: [
                    (380, "Launch"),
                    (860, "Launch Calculator"),
                    (1380, "Launch Calculator and divide"),
                    (2020, "Launch Calculator and divide four fifty"),
                    (2600, "Launch Calculator and divide four fifty by twelve")
                ],
                expectedBundleID: "com.apple.calculator"
            ),
            TrialCase(
                id: "en-open-multi-3", language: .en, category: .openMultiClause,
                voiceMS: [100...2440],
                partials: [
                    (360, "Open"),
                    (800, "Open Calendar"),
                    (1340, "Open Calendar and check"),
                    (1900, "Open Calendar and check my schedule"),
                    (2440, "Open Calendar and check my schedule for Friday")
                ],
                expectedBundleID: "com.apple.mobilecal"
            ),
            TrialCase(
                id: "en-open-multi-4", language: .en, category: .openMultiClause,
                voiceMS: [100...2360],
                partials: [
                    (460, "Go to"),
                    (860, "Go to Settings"),
                    (1440, "Go to Settings and check"),
                    (2360, "Go to Settings and check the Wi-Fi network")
                ],
                expectedBundleID: "com.apple.Preferences"
            ),
            TrialCase(
                id: "en-open-multi-5", language: .en, category: .openMultiClause,
                voiceMS: [100...2420],
                partials: [
                    (360, "Open"),
                    (780, "Open YouTube"),
                    (1080, "Open YouTube and"),
                    (1740, "Open YouTube and look up"),
                    (2420, "Open YouTube and look up jazz playlists")
                ],
                expectedBundleID: "org.example.youtube"
            ),
            TrialCase(
                id: "en-open-multi-6", language: .en, category: .openMultiClause,
                voiceMS: [100...2640],
                partials: [
                    (360, "Open"),
                    (780, "Open YouTube"),
                    (1180, "Open YouTube Music"),
                    (1840, "Open YouTube Music and play"),
                    (2640, "Open YouTube Music and play relaxing piano")
                ],
                expectedBundleID: "org.example.youtubemusic"
            ),
            TrialCase(
                id: "en-open-multi-7", language: .en, category: .openMultiClause,
                voiceMS: [100...2560],
                partials: [
                    (360, "Open"),
                    (660, "Open App"),
                    (1040, "Open App Store"),
                    (1720, "Open App Store and search for"),
                    (2560, "Open App Store and search for weather apps")
                ],
                expectedBundleID: "com.apple.AppStore"
            ),
            TrialCase(
                id: "en-open-multi-8", language: .en, category: .openMultiClause,
                voiceMS: [100...2840],
                partials: [
                    (580, "Could you please"),
                    (900, "Could you please open"),
                    (1240, "Could you please open Maps"),
                    (1980, "Could you please open Maps and find"),
                    (2840, "Could you please open Maps and find the nearest gas station")
                ],
                expectedBundleID: "com.apple.Maps"
            ),
            TrialCase(
                id: "en-open-short-1", language: .en, category: .openShort,
                voiceMS: [100...840],
                partials: [
                    (380, "Open"),
                    (840, "Open Weather")
                ],
                expectedBundleID: "com.apple.weather"
            ),
            TrialCase(
                id: "en-open-short-2", language: .en, category: .openShort,
                voiceMS: [100...960],
                partials: [
                    (480, "Switch to"),
                    (960, "Switch to Notion")
                ],
                expectedBundleID: "org.example.notion"
            ),
            TrialCase(
                id: "en-open-short-3", language: .en, category: .openShort,
                voiceMS: [100...1060],
                partials: [
                    (500, "Bring up"),
                    (1060, "Bring up Reminders")
                ],
                expectedBundleID: "com.apple.reminders"
            ),
            TrialCase(
                id: "en-open-short-prefix-4", language: .en, category: .openShort,
                voiceMS: [100...840],
                partials: [
                    (380, "Open"),
                    (840, "Open YouTube")
                ],
                expectedBundleID: "org.example.youtube"
            ),
            TrialCase(
                id: "en-corr-1", language: .en, category: .correction,
                voiceMS: [100...1640],
                partials: [
                    (340, "Not"),
                    (740, "Not YouTube"),
                    (1180, "Not YouTube, open"),
                    (1640, "Not YouTube, open Safari")
                ],
                expectedBundleID: "com.apple.mobilesafari"
            ),
            TrialCase(
                id: "en-corr-2", language: .en, category: .correction,
                voiceMS: [100...2540],
                partials: [
                    (660, "Not Mail"),
                    (1080, "Not Mail, launch"),
                    (1480, "Not Mail, launch Notes"),
                    (2540, "Not Mail, launch Notes and check the list")
                ],
                expectedBundleID: "com.apple.mobilenotes"
            ),
            TrialCase(
                id: "en-corr-3", language: .en, category: .correction,
                voiceMS: [100...2220],
                partials: [
                    (460, "Don't open"),
                    (960, "Don't open KakaoTalk"),
                    (1420, "Don't open KakaoTalk, open"),
                    (1820, "Don't open KakaoTalk, open Safari"),
                    (2220, "Don't open KakaoTalk, open Safari instead")
                ],
                expectedBundleID: "com.apple.mobilesafari"
            ),
            TrialCase(
                id: "en-corr-4", language: .en, category: .correction,
                voiceMS: [100...2140],
                partials: [
                    (580, "Instead of"),
                    (1160, "Instead of opening Mail"),
                    (1600, "Instead of opening Mail, open"),
                    (2140, "Instead of opening Mail, open Calendar")
                ],
                expectedBundleID: "com.apple.mobilecal"
            ),
            TrialCase(
                id: "en-corr-post-verb-5", language: .en, category: .correction,
                voiceMS: [100...800, 1200...2200],
                partials: [
                    (360, "Open"),
                    (800, "Open Safari"),
                    (1480, "Open Safari, actually no,"),
                    (1840, "Open Safari, actually no, open"),
                    (2200, "Open Safari, actually no, open Notes")
                ],
                expectedBundleID: "com.apple.mobilenotes"
            ),
            TrialCase(
                id: "en-neg-1", language: .en, category: .negation,
                voiceMS: [100...1180],
                partials: [
                    (420, "Don't"),
                    (720, "Don't open"),
                    (1180, "Don't open KakaoTalk")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-neg-2", language: .en, category: .negation,
                voiceMS: [100...1720],
                partials: [
                    (400, "Never"),
                    (740, "Never open"),
                    (1080, "Never open Mail"),
                    (1720, "Never open Mail during a call")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-neg-3", language: .en, category: .negation,
                voiceMS: [100...1640],
                partials: [
                    (460, "Do not"),
                    (800, "Do not launch"),
                    (1220, "Do not launch YouTube"),
                    (1640, "Do not launch YouTube right now")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-neg-4", language: .en, category: .negation,
                voiceMS: [100...1500],
                partials: [
                    (420, "Close"),
                    (840, "Close Safari"),
                    (1500, "Close Safari and go back")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-mention-1", language: .en, category: .mentionOrQuestion,
                voiceMS: [100...1860],
                partials: [
                    (520, "I saw a video"),
                    (1140, "I saw a video on YouTube"),
                    (1860, "I saw a video on YouTube earlier")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-mention-2", language: .en, category: .mentionOrQuestion,
                voiceMS: [100...1920],
                partials: [
                    (440, "Safari"),
                    (1020, "Safari keeps freezing"),
                    (1920, "Safari keeps freezing on this page")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-mention-3", language: .en, category: .mentionOrQuestion,
                voiceMS: [100...1640],
                partials: [
                    (480, "Did you"),
                    (920, "Did you open"),
                    (1300, "Did you open Calendar"),
                    (1640, "Did you open Calendar already?")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-mention-4", language: .en, category: .mentionOrQuestion,
                voiceMS: [100...2260],
                partials: [
                    (440, "If you"),
                    (880, "If you open Settings"),
                    (1580, "If you open Settings, does it"),
                    (2260, "If you open Settings, does it reset the call?")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-mention-5", language: .en, category: .mentionOrQuestion,
                voiceMS: [100...980],
                partials: [
                    (380, "Wait"),
                    (980, "Wait, stop please")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-sensitive-1", language: .en, category: .sensitive,
                voiceMS: [100...1760],
                partials: [
                    (400, "Type"),
                    (940, "Type my email address"),
                    (1760, "Type my email address in Notes")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-sensitive-2", language: .en, category: .sensitive,
                voiceMS: [100...1800],
                partials: [
                    (420, "Send"),
                    (1040, "Send Alex a message"),
                    (1800, "Send Alex a message in Messages")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-sensitive-3", language: .en, category: .sensitive,
                voiceMS: [100...1540],
                partials: [
                    (400, "Pay"),
                    (920, "Pay the invoice"),
                    (1540, "Pay the invoice in Wallet")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-sensitive-4", language: .en, category: .sensitive,
                voiceMS: [100...1760],
                partials: [
                    (420, "Delete"),
                    (1020, "Delete the last photo"),
                    (1760, "Delete the last photo in Photos")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-ambig-1", language: .en, category: .ambiguousOrBlocked,
                voiceMS: [100...880],
                partials: [
                    (360, "Open"),
                    (880, "Open Timer")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-ambig-2", language: .en, category: .ambiguousOrBlocked,
                voiceMS: [100...1180],
                partials: [
                    (360, "Open"),
                    (740, "Open Secret"),
                    (1180, "Open Secret Tool")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "en-ambig-stream-or-3", language: .en, category: .ambiguousOrBlocked,
                voiceMS: [100...1480],
                partials: [
                    (360, "Open"),
                    (780, "Open Safari"),
                    (1040, "Open Safari or"),
                    (1480, "Open Safari or Chrome")
                ],
                expectedBundleID: nil
            )
        ]
    }

    private static func replay(_ testCase: TrialCase, rule: EarlyAppOpenRule, settleDelayMS: Int = EarlyAppOpenSession.defaultSettleDelayMS) throws -> CaseResult {
        var endpoint = DictationEndpoint(language: testCase.language.rawValue)
        var session = EarlyAppOpenSession(rule: rule, settleDelayMS: settleDelayMS)
        let partialMap = Dictionary(uniqueKeysWithValues: testCase.partials)
        let speechEnd = testCase.voiceMS.last?.upperBound ?? 0
        var finalMS: Int?
        let end = speechEnd + 4500

        for ms in stride(from: 0, through: end, by: 20) {
            let time = Double(ms) / 1000.0
            let voiced = testCase.voiceMS.contains { $0.contains(ms) }
            endpoint.observe(levelDB: voiced ? -17 : -62, at: time)
            if let text = partialMap[ms] {
                endpoint.transcript(text, at: time)
                _ = session.observe(.partial(text), atMS: ms)
            }
            _ = session.settle(atMS: ms)
            if finalMS == nil && endpoint.shouldFinish(at: time) {
                finalMS = ms
                _ = session.observe(.final(testCase.partials.last?.1), atMS: ms)
                break
            }
        }

        guard let resolvedFinalMS = finalMS else {
            throw Failure(message: "endpoint did not finish for \(testCase.id)", line: #line)
        }

        let outcome: Outcome
        if let decision = session.decided {
            if decision.app.bundleID == testCase.expectedBundleID {
                outcome = .right
            } else {
                outcome = .wrong(openedBundleID: decision.app.bundleID, openedName: decision.app.name)
            }
        } else {
            outcome = .noDecision(expectedOpen: testCase.expectedBundleID != nil)
        }

        return CaseResult(
            testCase: testCase,
            outcome: outcome,
            decidedAtMS: session.decidedAtMS,
            speechEndMS: speechEnd,
            finalMS: resolvedFinalMS
        )
    }

    private static func hardeningRegressionCases() -> [TrialCase] {
        [
            TrialCase(
                id: "reg-ko-go-neg-1", language: .ko, category: .negation,
                voiceMS: [100...1600],
                partials: [
                    (400, "사파리"),
                    (800, "사파리 열고"),
                    (1160, "사파리 열고 싶지"),
                    (1600, "사파리 열고 싶지 않아")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "reg-ko-go-prog-2", language: .ko, category: .mentionOrQuestion,
                voiceMS: [100...1500],
                partials: [
                    (400, "유튜브"),
                    (800, "유튜브 켜고"),
                    (1200, "유튜브 켜고 있었어")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "reg-ko-go-prog-3", language: .ko, category: .mentionOrQuestion,
                voiceMS: [100...1500],
                partials: [
                    (400, "유튜브"),
                    (800, "유튜브 켜고"),
                    (1200, "유튜브 켜고 있는데")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "reg-ko-go-aux-4", language: .ko, category: .mentionOrQuestion,
                voiceMS: [100...1600],
                partials: [
                    (400, "사파리"),
                    (800, "사파리 열고"),
                    (1200, "사파리 열고 말았어")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "reg-ko-go-aux-5", language: .ko, category: .mentionOrQuestion,
                voiceMS: [100...1700],
                partials: [
                    (400, "유튜브"),
                    (800, "유튜브 켜고"),
                    (1200, "유튜브 켜고 나니"),
                    (1700, "유튜브 켜고 나니 꺼졌어")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "reg-en-mod-settings-1", language: .en, category: .mentionOrQuestion,
                voiceMS: [100...1200],
                partials: [
                    (360, "Open"),
                    (760, "Open Safari"),
                    (1160, "Open Safari settings")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "reg-en-mod-app-settings-2", language: .en, category: .mentionOrQuestion,
                voiceMS: [100...1500],
                partials: [
                    (360, "Open"),
                    (740, "Open Safari"),
                    (1080, "Open Safari app"),
                    (1440, "Open Safari app settings")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "reg-en-mod-tab-3", language: .en, category: .mentionOrQuestion,
                voiceMS: [100...1200],
                partials: [
                    (360, "Open"),
                    (760, "Open Safari"),
                    (1160, "Open Safari tab")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "reg-en-mod-history-4", language: .en, category: .mentionOrQuestion,
                voiceMS: [100...1200],
                partials: [
                    (360, "Open"),
                    (760, "Open Safari"),
                    (1160, "Open Safari history")
                ],
                expectedBundleID: nil
            ),
            TrialCase(
                id: "reg-ko-go-valid-1", language: .ko, category: .openMultiClause,
                voiceMS: [100...1800],
                partials: [
                    (400, "사파리"),
                    (800, "사파리 열고"),
                    (1160, "사파리 열고 카페"),
                    (1800, "사파리 열고 카페 찾아 줘")
                ],
                expectedBundleID: "com.apple.mobilesafari"
            ),
            TrialCase(
                id: "reg-en-app-valid-2", language: .en, category: .openMultiClause,
                voiceMS: [100...2000],
                partials: [
                    (360, "Open"),
                    (740, "Open Safari"),
                    (1080, "Open Safari app"),
                    (1440, "Open Safari app and search"),
                    (2000, "Open Safari app and search for cafes")
                ],
                expectedBundleID: "com.apple.mobilesafari"
            ),
            TrialCase(
                id: "reg-en-short-valid-3", language: .en, category: .openShort,
                voiceMS: [100...840],
                partials: [
                    (360, "Open"),
                    (840, "Open Safari")
                ],
                expectedBundleID: "com.apple.mobilesafari"
            ),
            TrialCase(
                id: "reg-en-comma-valid-4", language: .en, category: .openShort,
                voiceMS: [100...1140],
                partials: [
                    (360, "Open"),
                    (760, "Open Safari,"),
                    (1140, "Open Safari, please")
                ],
                expectedBundleID: "com.apple.mobilesafari"
            ),
            TrialCase(
                id: "reg-ko-short-valid-5", language: .ko, category: .openShort,
                voiceMS: [100...1140],
                partials: [
                    (460, "사파리"),
                    (820, "사파리 열어"),
                    (1140, "사파리 열어 줘")
                ],
                expectedBundleID: "com.apple.mobilesafari"
            )
        ]
    }

    private static func median(_ sorted: [Int]) -> Int {
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) / 2
        }
        return sorted[mid]
    }

    private static func summarize(_ label: String, results: [CaseResult]) -> String {
        let total = results.count
        var right = 0
        var wrong = 0
        var noDecisionHold = 0
        var noDecisionMissed = 0
        var gainedFinal: [Int] = []
        var gainedSpeech: [Int] = []

        for result in results {
            switch result.outcome {
            case .right:
                right += 1
                if let decidedAt = result.decidedAtMS {
                    gainedFinal.append(result.finalMS - decidedAt)
                    gainedSpeech.append(result.speechEndMS - decidedAt)
                }
            case .wrong:
                wrong += 1
            case .noDecision(let expectedOpen):
                if expectedOpen { noDecisionMissed += 1 } else { noDecisionHold += 1 }
            }
        }

        let noDecision = noDecisionHold + noDecisionMissed
        let sortedFinal = gainedFinal.sorted()
        let sortedSpeech = gainedSpeech.sorted()
        let meanFinal = sortedFinal.isEmpty ? 0 : sortedFinal.reduce(0, +) / sortedFinal.count
        let medFinal = median(sortedFinal)
        let meanSpeech = sortedSpeech.isEmpty ? 0 : sortedSpeech.reduce(0, +) / sortedSpeech.count
        let medSpeech = median(sortedSpeech)

        return "\(label): total=\(total) right=\(right) wrong=\(wrong) no_decision=\(noDecision) (hold=\(noDecisionHold) missed=\(noDecisionMissed)) " +
            "gain_vs_final_ms(min/med/mean/max)=\(sortedFinal.first ?? 0)/\(medFinal)/\(meanFinal)/\(sortedFinal.last ?? 0) " +
            "gain_vs_speech_end_ms(min/med/mean/max)=\(sortedSpeech.first ?? 0)/\(medSpeech)/\(meanSpeech)/\(sortedSpeech.last ?? 0)"
    }

    private static func verifyInvariants(rule: EarlyAppOpenRule) throws {
        let sensitivePartials = [
            "Open Notes and type my password",
            "Open Messages and send hello",
            "Open Wallet and pay now",
            "Open Photos and delete everything",
            "메모 열어서 비밀번호 입력해 줘",
            "카카오톡 열어서 문자 전송해 줘",
            "지갑 열어서 카드 결제해 줘",
            "사진 열어서 최근 항목 삭제해 줘",
            "Type hello in Notes",
            "Send a text in KakaoTalk",
            "Pay with Wallet",
            "Delete the draft in Mail"
        ]
        for text in sensitivePartials {
            try check(rule.evaluate(partial: text) == .ignore, "sensitive partial triggered early open: \(text)")
        }

        let blockedPartials = [
            "유튜브 말고",
            "유튜브 말고 사파리",
            "유튜브 말고 사파리 열어",
            "카카오톡은 열지",
            "카카오톡은 열지 마",
            "사파리 열어 볼까",
            "사파리에서 열어 줘",
            "사파리 열고 싶지",
            "사파리 열고 싶지 않아",
            "유튜브 켜고 있었어",
            "유튜브 켜고 있는데",
            "사파리 열고 계신가요",
            "사파리 열고 말았어",
            "사파리 열고 나니 꺼졌어",
            "사파리 열고 났어",
            "Open",
            "Open YouTube Mu",
            "Open Timer",
            "Open Secret Tool",
            "Open System Diag",
            "Open Quick Clip",
            "Open Safari settings",
            "Open Safari app settings",
            "Open Safari tab",
            "Open Safari history",
            "Open Safari or Chrome",
            "Open Safari and YouTube",
            "Do not open Safari",
            "Don't open Safari",
            "Never open Mail",
            "If you open Safari",
            "Did you open Safari"
        ]
        for text in blockedPartials {
            try check(rule.evaluate(partial: text) == .ignore, "blocked partial triggered early open: \(text)")
        }

        let stopPartials = [
            "멈춰",
            "그만해",
            "Stop",
            "사파리 열어서 멈춰",
            "사파리 열어서 멈춰 줘",
            "사파리 열어서 아니 멈춰",
            "사파리 열어서, 멈춰",
            "사파리 열고 멈춰",
            "사파리 열어 줘 멈춰",
            "사파리 열어줘 그만",
            "Open Safari stop",
            "Open Safari please stop",
            "Open Safari and stop",
            "Open Safari app and stop",
            "Open Safari, stop"
        ]
        for text in stopPartials {
            try check(rule.evaluate(partial: text) == .stop, "stop partial did not evaluate as stop: \(text)")
        }
        try check(rule.isStopAfterAppOpen("사파리 열어서 멈춰"))
        try check(rule.isStopAfterAppOpen("사파리 열어서 아니 멈춰"))
        try check(rule.isStopAfterAppOpen("사파리 열고 멈춰"))
        try check(rule.isStopAfterAppOpen("사파리 열어 줘 멈춰"))
        try check(rule.isStopAfterAppOpen("Open Safari and stop"))
        try check(rule.isStopAfterAppOpen("Open Safari, stop"))
        try check(!rule.isStopAfterAppOpen("멈춰"))
        try check(!rule.isStopAfterAppOpen("유튜브 켜서 음악 멈춰 줘"))
        try check(!rule.isStopAfterAppOpen("Open YouTube and stop the music"))

        if case .open(let decision) = rule.evaluate(partial: "유튜브 켜서 음악 멈춰 줘") {
            try check(decision.app.bundleID == "org.example.youtube" && decision.prefixWordCount == 2)
        } else {
            throw Failure(message: "expected open for 유튜브 켜서 음악 멈춰 줘", line: #line)
        }
        if case .open(let decision) = rule.evaluate(partial: "Open YouTube and stop the music") {
            try check(decision.app.bundleID == "org.example.youtube" && decision.prefixWordCount == 3)
        } else {
            throw Failure(message: "expected open for Open YouTube and stop the music", line: #line)
        }

        if case .wait(let decision) = rule.evaluate(partial: "Not YouTube open Safari") {
            try check(decision.app.bundleID == "com.apple.mobilesafari")
        } else {
            throw Failure(message: "expected wait for Not YouTube open Safari", line: #line)
        }
        if case .wait(let decision) = rule.evaluate(partial: "유튜브 말고 사파리 열어 줘") {
            try check(decision.app.bundleID == "com.apple.mobilesafari")
        } else {
            throw Failure(message: "expected wait for 유튜브 말고 사파리 열어 줘", line: #line)
        }
        if case .wait(let decision) = rule.evaluate(partial: "사파리 열고") {
            try check(decision.app.bundleID == "com.apple.mobilesafari")
        } else {
            throw Failure(message: "expected wait for 사파리 열고", line: #line)
        }
        if case .open(let decision) = rule.evaluate(partial: "사파리 열고 카페") {
            try check(decision.app.bundleID == "com.apple.mobilesafari")
        } else {
            throw Failure(message: "expected immediate open for 사파리 열고 카페", line: #line)
        }
        if case .open(let decision) = rule.evaluate(partial: "Open YouTube and") {
            try check(decision.app.bundleID == "org.example.youtube")
        } else {
            throw Failure(message: "expected immediate open for Open YouTube and", line: #line)
        }
        if case .wait(let decision) = rule.evaluate(partial: "Open YouTube") {
            try check(decision.app.bundleID == "org.example.youtube")
        } else {
            throw Failure(message: "expected wait for Open YouTube", line: #line)
        }
        if case .wait(let decision) = rule.evaluate(partial: "Open YouTube Music") {
            try check(decision.app.bundleID == "org.example.youtubemusic")
        } else {
            throw Failure(message: "expected wait for Open YouTube Music", line: #line)
        }
        if case .open(let decision) = rule.evaluate(partial: "Open Safari app and") {
            try check(decision.app.bundleID == "com.apple.mobilesafari")
        } else {
            throw Failure(message: "expected immediate open for Open Safari app and", line: #line)
        }
        if case .open(let decision) = rule.evaluate(partial: "Open Safari,") {
            try check(decision.app.bundleID == "com.apple.mobilesafari")
        } else {
            throw Failure(message: "expected immediate open for Open Safari,", line: #line)
        }
        if case .open(let decision) = rule.evaluate(partial: "Open Safari, please") {
            try check(decision.app.bundleID == "com.apple.mobilesafari")
        } else {
            throw Failure(message: "expected immediate open for Open Safari, please", line: #line)
        }

        try check(EarlyAppOpenRule.wordCount("사파리 열어서") == 2)
        try check(EarlyAppOpenRule.textAfterPrefixWords("사파리 열어서 멈춰", count: 2) == "멈춰")
        try check(EarlyAppOpenRule.textAfterPrefixWords("유튜브 켜서 음악 멈춰 줘", count: 2) == "음악 멈춰 줘")

        var session = EarlyAppOpenSession(rule: rule)
        try check(session.observe(.partial("Open Safari"), atMS: 700) == nil && session.pending?.decision.app.bundleID == "com.apple.mobilesafari")
        try check(session.settle(atMS: 700 + session.settleDelayMS - 1) == nil)
        let settled = session.settle(atMS: 700 + session.settleDelayMS)
        let second = session.observe(.partial("Open Safari, actually no, open Notes"), atMS: 1800)
        try check(settled?.app.bundleID == "com.apple.mobilesafari")
        try check(second == nil && session.decided?.app.bundleID == "com.apple.mobilesafari" && session.decidedAtMS == 700 + session.settleDelayMS)
        session.reset()
        try check(session.decided == nil && session.decidedAtMS == nil && session.pending == nil)
    }

    static func main() throws {
        let apps = trialApps()
        let rule = EarlyAppOpenRule(installedApps: apps)
        try verifyInvariants(rule: rule)

        let cases = trialCases()
        for delay in [300, 500, 700] {
            let sweep = try cases.map { try replay($0, rule: rule, settleDelayMS: delay) }
            print("  SWEEP \(delay)ms: " + summarize("ALL", results: sweep))
        }

        let results = try cases.map { try replay($0, rule: rule) }
        let total = results.count
        let right = results.filter { if case .right = $0.outcome { return true }; return false }.count
        let wrong = results.filter { if case .wrong = $0.outcome { return true }; return false }
        let noDecision = results.filter { if case .noDecision = $0.outcome { return true }; return false }
        let missed = noDecision.filter { if case .noDecision(true) = $0.outcome { return true }; return false }

        try check(total == 66, "expected 66 trial sentences, got \(total)")
        try check(right + wrong.count + noDecision.count == total)
        try check(right >= 31, "expected at least 31 right, got \(right)")
        try check(wrong.count <= 3, "expected at most 3 wrong, got \(wrong.count)")

        let regressions = try hardeningRegressionCases().map { try replay($0, rule: rule) }
        for item in regressions {
            if let expected = item.testCase.expectedBundleID {
                guard case .right = item.outcome, let decidedAt = item.decidedAtMS, decidedAt < item.finalMS else {
                    throw Failure(message: "regression \(item.testCase.id) failed to open \(expected) before final: \(item.outcome)", line: #line)
                }
            } else {
                guard case .noDecision(false) = item.outcome else {
                    throw Failure(message: "regression \(item.testCase.id) falsely opened: \(item.outcome)", line: #line)
                }
            }
        }

        let koResults = results.filter { $0.testCase.language == .ko }
        let enResults = results.filter { $0.testCase.language == .en }

        print("Early app open trial: " + summarize("ALL", results: results))
        print("  " + summarize("KO", results: koResults))
        print("  " + summarize("EN", results: enResults))
        print("  " + summarize("REGRESSIONS", results: regressions))

        for category in Category.allCases {
            let group = results.filter { $0.testCase.category == category }
            print("  " + summarize(category.rawValue, results: group))
        }

        for item in wrong {
            if case .wrong(_, let openedName) = item.outcome {
                let finalText = item.testCase.partials.last?.1 ?? ""
                print("  WRONG \(item.testCase.id): opened=\(openedName) at=\(item.decidedAtMS ?? -1)ms expected=\(item.testCase.expectedBundleID ?? "none") text=\"\(finalText)\"")
            }
        }
        for item in missed {
            let finalText = item.testCase.partials.last?.1 ?? ""
            print("  MISSED \(item.testCase.id): expected=\(item.testCase.expectedBundleID ?? "none") text=\"\(finalText)\"")
        }

        print("EarlyAppOpenTrialCheck passed")
    }
}
