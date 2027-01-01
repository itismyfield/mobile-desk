import Foundation

enum NearbySpeechFilter {
    private static let openers = [
        "아", "어", "응", "네", "음", "야", "근데", "그럼", "진짜", "여보세요",
        "너", "넌", "나", "난", "우리", "다들", "오늘", "내일", "지금", "이제", "벌써", "아직", "먼저",
        "아침", "점심", "저녁", "엄마", "아빠", "여보", "자기야", "얘들아", "할머니", "할아버지", "언니", "오빠", "누나", "형",
        "hey", "hi", "hello", "so", "um", "uh", "oh", "well", "okay", "ok", "yeah", "yes",
        "mom", "dad", "mommy", "daddy", "honey", "babe", "sweetie", "guys", "kids", "grandma", "grandpa"
    ].joined(separator: "|")

    private static let remarks = [
        "여보세요 (?:(?:어|응|네|나|난|저|지금) )*(?:집|밖|회사)(?:이야|이에요|야|예요)",
        "(?:이따|이따가|나중에|금방|곧) 다시 ?전화 ?(?:할게|할게요|드릴게요|줄게)",
        "전화 잘못 (?:거셨어요|거셨습니다)",
        "(?:밥|점심|저녁|아침)(?:은|은요)? ?(?:먹었어|먹었어요|먹었니|먹었냐|드셨어|드셨어요)",
        "(?:아침|점심|저녁)에 뭐 드셨어요",
        "(?:뭐|뭘) 먹고 싶(?:어|어요|니)",
        "밥 (?:먹자|먹으러 (?:가자|와)|다 됐어)",
        "잘 (?:먹겠습니다|먹었습니다)",
        "조심(?:히|해서) (?:가|가요|가세요|들어가|들어가세요|다녀와|다녀오세요|와)",
        "잘 (?:다녀와|다녀오세요|갔다 와)",
        "(?:나|난|내가) 먼저 (?:씻을게|씻는다)",
        "양치(?:질)?(?:는|부터)? ?(?:다 )?(?:했니|하고 자|하고 자야지)",
        "이 ?닦고 (?:자|자야지)",
        "손 (?:씻었니|씻고 와)",
        "(?:너|넌) 숙제(?:는)? (?:다 )?(?:했어|했니|했냐)",
        "숙제(?:는)? (?:다 )?(?:했니|했냐)",
        "(?:엄마|아빠|할머니|할아버지|언니|오빠|누나|형) (?:나|저) (?:배고파|배고파요|졸려|심심해|왔어|왔어요|다녀왔어|다녀올게)",
        "(?:엄마|아빠|여보|자기야|얘들아|할머니|할아버지|언니|오빠|누나|형) (?:이것|이거|저것|저거) 좀 (?:봐|봐요|봐봐|봐 봐|봐 줘)",
        "(?:이리|일로) 와 ?봐",
        "(?:ill|i will|let me|can i) call you (?:right )?back(?: later| soon| tonight| tomorrow| in a (?:bit|few|minute|second|sec))?",
        "did you eat(?: (?:breakfast|lunch|dinner))?(?: yet| already)?",
        "have you eaten(?: (?:breakfast|lunch|dinner))?(?: yet| already)?",
        "what(?:s| is) for (?:breakfast|lunch|dinner)(?: today| tonight)?",
        "what do you want (?:to eat|for (?:breakfast|lunch|dinner))(?: today| tonight)?",
        "(?:breakfast|lunch|dinner)(?:s| is) ready",
        "(?:lets|time to) eat",
        "drive safe(?:ly)?",
        "get home safe",
        "(?:brush your teeth|wash your hands)(?: now| first| before (?:bed|dinner|lunch|breakfast))?",
        "did you (?:brush your teeth|wash your hands|finish your homework|do your homework)(?: yet| already)?",
        "have you (?:brushed your teeth|washed your hands|finished your homework|done your homework)(?: yet| already)?",
        "(?:im|i am) (?:gonna|going to) (?:take a )?shower first",
        "(?:mom|dad|mommy|daddy|honey|babe|guys|kids|grandma|grandpa) (?:look|look at (?:this|that|me)|come here|watch (?:this|me)|im (?:home|hungry|bored))"
    ].joined(separator: "|")

    private static let pattern = "^(?:(?:\(openers)|\(remarks)) )*(?:\(remarks))$"

    static func isNearby(_ text: String) -> Bool {
        let words = text.lowercased()
            .replacing(/['’]/, with: "")
            .split { !$0.isLetter && !$0.isNumber }
        return words.count > 1 && words.joined(separator: " ").range(of: pattern, options: .regularExpression) != nil
    }
}
