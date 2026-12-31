import Foundation

enum CallProfileCheck {
    private struct CheckFailure: Error {
        let check: String
    }

    private static func expect(_ condition: Bool, _ check: String) throws {
        guard condition else { throw CheckFailure(check: check) }
    }

    private static func expectError(_ expected: CallProfileError, _ operation: () throws -> Void) throws {
        do {
            try operation()
        } catch let actual as CallProfileError where actual == expected {
            return
        }
        throw CheckFailure(check: "예상 오류: \(expected)")
    }

    private static func checkDocuments() throws {
        func parse(_ text: String, filename: String = "SKILL.md") throws -> SkillDocument {
            try SkillDocument(data: Data(text.utf8), filename: filename)
        }

        let body = "\n# 점검\r\n" + (1...150).map { "\($0). 입력과 결과를 확인합니다.  \r\n" }.joined() + "\n---\n끝  \n\n"
        let input = "\u{feff}---\r\nname: review\r\ndescription: 'Owner''s checklist: #1'\r\nenabled: true\r\n---\r\n" + body
        let document = try parse(input)
        let draft = document.draft()
        try expect(draft.title == "review" && draft.description == "Owner's checklist: #1", "헤더와 따옴표 읽기")
        try expect(body.count > 1000 && draft.steps.utf8.elementsEqual(body.utf8), "긴 본문과 공백, 줄바꿈 보존")
        try expect(draft.enabled && draft.id != document.draft().id, "가져온 스킬은 새 활성 초안")
        let rendered = try SkillDocument(skill: draft).render()
        try expect(rendered.hasPrefix("---\nname: ") && rendered.contains("\ndescription: "), "표준 헤더")
        let roundTrip = try parse(rendered)
        try expect(roundTrip == document && roundTrip.body.utf8.elementsEqual(body.utf8), "긴 SKILL.md 왕복")

        let tools = ["allowed-tools:", "- Read", "- Grep", "disable-model-invocation: true"]
        let metadata = [
            "license:  'MIT'", "metadata:", "  name: nested", "  description: |-",
            "    첫 줄  ", "", "    다음 줄: 그대로", "  tags:", "    - review"
        ]
        let extra = tools + metadata
        let header = ["---", "name: review"] + tools + ["description: >-", "  check", "  this"] + metadata
        let imported = try parse(header.joined(separator: "\n") + "\n---\n본문")
        try expect(imported.draft().extraFrontmatter == extra, "추가 헤더의 순서와 들여쓰기 보존")
        let encoded = try JSONEncoder().encode(CallProfile(skills: [imported.draft()]))
        let restored = try JSONDecoder().decode(CallProfile.self, from: encoded)
        guard var edited = restored.skills.first else { throw CheckFailure(check: "추가 헤더 복원") }
        edited.title = "updated"
        let exported = try SkillDocument(skill: edited).render()
        let expected = "---\nname: \"updated\"\ndescription: \"check this\"\n" + extra.joined(separator: "\n") + "\n---\n본문"
        try expect(exported.utf8.elementsEqual(expected.utf8), "JSON 저장과 제목 수정 후 추가 헤더 원문 보존")
        try expect(try parse(exported) == SkillDocument(skill: edited), "추가 헤더가 있는 SKILL.md 왕복")

        let special = CallSkill(title: "테스트: #1", steps: "  - 점검", enabled: true,
                                description: "경로 \"a\\b\"\n---\n다음 줄")
        let escaped = try parse(SkillDocument(skill: special).render())
        try expect(escaped == SkillDocument(skill: special) && escaped.draft().enabled, "메타데이터 이스케이프")
        let folded = try parse("---\nname: test\ndescription: >-\n  check\n  this\n---\n내용")
        try expect(folded.description == "check this", "여러 줄 설명")
        let wrapped = try parse("---\nname: \"test #1\" # info\ndescription: check\n  this\n---\n내용")
        try expect(wrapped.name == "test #1" && wrapped.description == "check this", "헤더 주석과 이어지는 설명")
        let plain = "소개\n## 목차\n# 첫 제목\n# 다음 제목\n본문"
        let markdown = try parse(plain, filename: "notes.MD")
        try expect(markdown.name == "notes" && markdown.description == "첫 제목" &&
                   markdown.body == plain && markdown.draft().enabled, "파일명과 첫 제목 추출")
        let noHeading = try parse("\n  첫 줄  \n둘째 줄", filename: "준비.사항.md")
        try expect(noHeading.name == "준비.사항" && noHeading.description == "첫 줄", "첫 줄 대체")
        let noName = try parse("---\ndescription: 유지\n---\n본문")
        try expect(noName.name == "SKILL" && noName.description == "유지", "이름만 대체")
        let noDescription = try parse("---\nname: a\n---\n소개\n# 제목\n본문")
        try expect(noDescription.name == "a" && noDescription.description == "제목", "설명만 대체")
        for fields in ["name: ''\ndescription: null", "name:\ndescription: ", "license: MIT"] {
            let fallback = try parse("---\n\(fields)\n---\n본문")
            try expect(fallback.name == "SKILL" && fallback.description == "본문", "비어 있는 메타데이터 대체")
        }

        for invalid in ["", "  \n", "내용\0", "---\nname: a\ndescription: b\n본문",
                        "---\nname: a\ndescription: b\n---\n \n",
                        "---\nname: a\nname: b\ndescription: b\n---\n본문",
                        "---\nname: a\ndescription: \"열림\n---\n본문"] {
            try expectError(.invalidSkill) { _ = try parse(invalid) }
        }
        try expectError(.invalidSkill) { _ = try SkillDocument(data: Data([0xff]), filename: "bad.md") }

        let files = ["notes.MD": Data(plain.utf8), "a/SKILL.md": Data(rendered.utf8),
                     "a/readme.md": Data(), "a/b/SKILL.md": Data(), ".git/SKILL.md": Data(),
                     "../SKILL.md": Data(), ".hidden.md": Data(), "other.txt": Data()]
        try expect(try SkillDocument.scan(files) == [document, markdown], "폴더 범위와 파일 순서")
        try expectError(.invalidSkill) { _ = try SkillDocument.scan(["broken.md": Data()]) }

        let legacy = #"{"systemPrompt":"기존","skills":[{"id":"450D939B-E470-4478-8058-0E623F424756","title":"이름","steps":"본문","enabled":true}]}"#
        let profile = try JSONDecoder().decode(CallProfile.self, from: Data(legacy.utf8))
        guard let skill = profile.skills.first else { throw CheckFailure(check: "기존 스킬") }
        try expect(skill.enabled && skill.description == nil && skill.extraFrontmatter == nil && skill.steps == "본문", "기존 JSON 호환")
        try expect(try parse(SkillDocument(skill: skill).render()).description == "이름", "기존 스킬 설명 대체")
        let saved = try JSONEncoder().encode(CallProfile(skills: [draft]))
        try expect(try JSONDecoder().decode(CallProfile.self, from: saved).skills == [draft], "가져온 설명과 본문 저장")
    }

    static func run() throws {
        try checkDocuments()
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        let file = directory.appendingPathComponent("CallProfile.json")
        let store = CallProfileStore(file: file)
        let base = "기존 승인과 중단 지침\n"

        try expect(try store.load() == CallProfile(), "파일이 없으면 빈 프로필")
        try expect(try CallProfile().instructions(base: base) == base, "빈 프로필의 원문")

        let first = CallSkill(title: "첫 절차", steps: "確認する")
        try expect(first.enabled, "수동 추가 시 기본 활성화")
        let second = CallSkill(title: "다음 절차", steps: "Vérifier", enabled: true)
        let disabled = CallSkill(title: "미선택", steps: String(repeating: "숨", count: 16000), enabled: false)
        var profile = CallProfile(systemPrompt: "  한국어로 안내  ", skills: [first, disabled, second])
        try store.save(profile)
        let loaded = try store.load()
        try expect(loaded == profile, "저장과 조회")
        let instructions = try loaded.instructions(base: base)
        try expect(instructions.hasPrefix(base), "기존 지침 보존")
        try expect(instructions.contains("Owner preferences\n  한국어로 안내  "), "사용자 지침 보존")
        try expect(instructions.contains("Selected procedures\n첫 절차\n確認する\n\n다음 절차\nVérifier"), "선택한 절차의 순서와 언어")
        try expect(!instructions.contains(disabled.title), "미선택 절차 제외")
        let inactive = CallProfile(systemPrompt: " \n\t", skills: [disabled])
        try expect(!inactive.hasPrompt, "공백 지침 무시")
        try expect(try inactive.instructions(base: base) == base, "미선택 절차만 있으면 원문 유지")

        profile.skills.swapAt(0, 2)
        profile.skills[0].steps += "\n記録する"
        try store.save(profile)
        let reordered = try store.load().instructions(base: base)
        try expect(reordered.contains("다음 절차\nVérifier\n記録する\n\n첫 절차\n確認する"), "수정한 절차와 순서 유지")
        try expect(!instructions.contains("記録する"), "진행 중인 통화 지침 유지")

        profile.skills.removeAll()
        try store.save(profile)
        try expect(try store.load() == profile, "절차 삭제 저장")

        try expectError(.duplicateSkill) { try store.save(CallProfile(skills: [first, first])) }
        try expectError(.invalidSkill) { try store.save(CallProfile(skills: [.init(title: "제목", steps: " \n")])) }
        try expect(try store.load() == profile, "검증 실패 후 기존 저장 유지")
        let longText = String(repeating: "가나다", count: 8000)
        let oversized = CallProfile(systemPrompt: longText, skills: [.init(title: "긴 절차", steps: longText)])
        try store.save(oversized)
        try expect(try store.load() == oversized, "긴 지침과 켠 스킬 저장 및 복원")
        let full = try oversized.instructions(base: longText)
        try expect(full.components(separatedBy: longText).count == 4, "긴 지침과 절차 생략 없음")

        try store.save(CallProfile())
        try expect(try store.load() == CallProfile(), "사용자 지침 삭제 저장")

        let corrupt = Data("손상된 JSON".utf8)
        try corrupt.write(to: file, options: .atomic)
        try expectError(.storage) { _ = try store.load() }
        try expect(try Data(contentsOf: file) == corrupt, "손상된 파일 원본 유지")
        try expectError(.storage) { try store.save(profile) }
        let invalid = CallProfile(skills: [first, first])
        try JSONEncoder().encode(invalid).write(to: file)
        try expectError(.storage) { _ = try store.load() }
    }
}
