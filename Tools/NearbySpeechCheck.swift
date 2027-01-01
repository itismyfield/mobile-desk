import Foundation

@main
enum NearbySpeechCheck {
    private static let requests = """
    아니 파란 걸로
    아니 내일
    그거 말고 다른 거
    엄마한테
    엄마 번호
    아빠 생일 언제야
    엄마 어디야
    우리 여보 사진
    엄마 나 온 사진
    두 번째 거
    네 시
    둘 다
    더 크게
    여보세요
    여보세요 내 말 들려
    잠깐만
    멈춰 줘
    됐어 그만해
    밥 먹었어 잠깐만
    응 그걸로
    다시 해 줘
    왜 이렇게 오래 걸려
    집에 가자고 해
    밥 먹었냐고 물어봐
    아빠한테 밥 먹었어라고 보내
    아니 밥 먹었어로 바꿔
    아니 이따 다시 전화할게
    엄마한테 이따 다시 전화할게
    이따 다시 전화한다고 해
    세 시에 다시 전화할게
    내가 전화할게
    조심히 가라고 답해
    저녁 먹었는지 물어봐
    숙제 알림
    숙제 다 했어
    양치 알림 꺼
    설거지 세제 더 담아
    저녁 뭐 먹을까
    오늘 저녁은 그냥 시켜 먹자
    파란 거 밥 먹었어
    지금 통화 중이야
    나 지금 집이야
    비밀번호는 내가 직접 칠게
    민수가 금요일은 안 된대 토요일로 옮겨
    이것 좀 봐 봐
    no the blue one
    no tomorrow
    wait
    stop
    the second one
    send it
    not that
    mom's birthday
    mom can come at five
    dad's number
    she said seven works better
    say good night
    good night
    ask did you eat
    tell her I'll call you back
    no, I'll call you back
    write dinner's ready
    the blue one did you eat
    what's for dinner on Friday
    find what's for dinner in my notes
    I'll call them back
    look at this
    add brush your teeth before bed
    tell Dad to drive safe
    I'm on a call so type it
    who are you texting
    why is it taking so long
    turn off wifi but leave bluetooth on
    set a homework reminder
    """
    private static let nearby = """
    밥 먹었어?
    엄마 저녁 먹었어?
    점심에 뭐 드셨어요
    너 뭐 먹고 싶어?
    얘들아 밥 먹자
    밥 먹으러 와
    여보세요 어 나 지금 집이야.
    응 이따 다시 전화할게.
    나중에 다시 전화할게요
    조심히 가
    조심해서 들어가세요
    잘 다녀와
    나 먼저 씻을게.
    양치하고 자야지
    숙제는 다 했니
    너 숙제 다 했어?
    아빠 이것 좀 봐 봐
    엄마 나 배고파
    이리 와 봐
    잘 먹겠습니다
    did you eat
    Hey, have you eaten yet?
    What's for dinner?
    What’s for dinner tonight?
    What do you want for dinner?
    Dinner's ready!
    Okay guys, let's eat
    I'll call you back in a bit
    Hello? Can I call you back later?
    drive safe
    brush your teeth before bed
    have you finished your homework
    Did you wash your hands?
    I'm gonna shower first.
    Dad look at this
    Mom, I'm hungry
    """
    private static let unclear = """
    문 좀 닫아 줄래?
    그거 좀 줘
    아니 모레
    불 좀 켜 봐
    엄마가 일곱 시래
    진짜? 누가 그래
    취소됐대 비 때문에
    누구랑 얘기해?
    커피 마실 사람
    배고파
    hold on a sec
    pass me that
    it's freezing, turn that off
    who told you
    the second one looks better
    you said you'd book it
    never mind, I'll do it
    they broke up apparently
    """

    static func main() {
        let groups = [(requests, false), (nearby, true), (unclear, false)].map { text, skipped in
            (sentences: text.split(separator: "\n").map(String.init), skipped: skipped)
        }
        let wrong = groups.flatMap { group in group.sentences.filter { NearbySpeechFilter.isNearby($0) != group.skipped } }
        guard wrong.isEmpty else {
            print("misjudged:", wrong)
            exit(1)
        }
        print("NearbySpeechCheck passed \(groups.map(\.sentences.count)) sentences")
    }
}
