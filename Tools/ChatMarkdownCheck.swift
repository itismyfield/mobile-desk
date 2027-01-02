import Foundation

@main struct ChatMarkdownCheck {
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    static func main() {
        let basic = """
        | Name | Count |
        |---|---|
        | Apples | 3 |
        | Bananas | 12 |
        """
        let basicBlocks = MarkdownParser.parseBlocks(basic)
        expect(basicBlocks.count == 1, "basic table should parse as a single block, got \(basicBlocks)")
        expect(
            basicBlocks[0] == .table(
                id: 0,
                table: MarkdownTable(
                    headers: ["Name", "Count"],
                    alignments: [.leading, .leading],
                    rows: [["Apples", "3"], ["Bananas", "12"]]
                )
            ),
            "basic table mismatch: \(basicBlocks[0])"
        )

        let alignedAndNoOuterPipes = """
        Summary:
        Item | Status | Total
        :--- | :---: | ---:
        Build | **Pass** | 128
        Lint | `0` | 4
        Next line after table.
        """
        let mixedBlocks = MarkdownParser.parseBlocks(alignedAndNoOuterPipes)
        expect(mixedBlocks.count == 3, "expected paragraph + table + paragraph, got \(mixedBlocks)")
        expect(mixedBlocks[0] == .paragraph(id: 0, text: "Summary:"), "leading paragraph mismatch")
        expect(
            mixedBlocks[1] == .table(
                id: 1,
                table: MarkdownTable(
                    headers: ["Item", "Status", "Total"],
                    alignments: [.leading, .center, .trailing],
                    rows: [
                        ["Build", "**Pass**", "128"],
                        ["Lint", "`0`", "4"]
                    ]
                )
            ),
            "aligned table mismatch: \(mixedBlocks[1])"
        )
        expect(mixedBlocks[2] == .paragraph(id: 2, text: "Next line after table."), "trailing paragraph mismatch")

        let escapedAndCodePipe = """
        | Expression | Meaning |
        | --- | --- |
        | `a | b` | bitwise or |
        | foo \\| bar | literal pipe |
        | short |
        | one | two | extra |
        """
        let edgeBlocks = MarkdownParser.parseBlocks(escapedAndCodePipe)
        expect(edgeBlocks.count == 1, "edge table should be 1 block, got \(edgeBlocks)")
        expect(
            edgeBlocks[0] == .table(
                id: 0,
                table: MarkdownTable(
                    headers: ["Expression", "Meaning"],
                    alignments: [.leading, .leading],
                    rows: [
                        ["`a | b`", "bitwise or"],
                        ["foo | bar", "literal pipe"],
                        ["short", ""],
                        ["one", "two"]
                    ]
                )
            ),
            "escaped/code/uneven rows mismatch: \(edgeBlocks[0])"
        )

        let crlf = "| A | B |\r\n| --- | --- |\r\n| 1 | 2 |"
        let crlfBlocks = MarkdownParser.parseBlocks(crlf)
        expect(
            crlfBlocks == [
                .table(
                    id: 0,
                    table: MarkdownTable(
                        headers: ["A", "B"],
                        alignments: [.leading, .leading],
                        rows: [["1", "2"]]
                    )
                )
            ],
            "CRLF table mismatch: \(crlfBlocks)"
        )

        let headerOnly = """
        | Only | Header |
        | --- | ---: |
        """
        let headerOnlyBlocks = MarkdownParser.parseBlocks(headerOnly)
        expect(
            headerOnlyBlocks == [
                .table(
                    id: 0,
                    table: MarkdownTable(
                        headers: ["Only", "Header"],
                        alignments: [.leading, .trailing],
                        rows: []
                    )
                )
            ],
            "header-only table mismatch: \(headerOnlyBlocks)"
        )

        let singleColumn = """
        | Single |
        | --- |
        | Value |
        """
        let singleColumnBlocks = MarkdownParser.parseBlocks(singleColumn)
        expect(
            singleColumnBlocks == [
                .table(
                    id: 0,
                    table: MarkdownTable(
                        headers: ["Single"],
                        alignments: [.leading],
                        rows: [["Value"]]
                    )
                )
            ],
            "single-column table mismatch: \(singleColumnBlocks)"
        )

        let insideCodeFence = """
        ```markdown
        | Name | Count |
        |---|---|
        | Apples | 3 |
        ```
        """
        let fenceBlocks = MarkdownParser.parseBlocks(insideCodeFence)
        expect(
            fenceBlocks == [.code(id: 0, code: "| Name | Count |\n|---|---|\n| Apples | 3 |")],
            "table inside code fence must stay code: \(fenceBlocks)"
        )

        let mismatchedColumns = """
        | Name | Count |
        | --- |
        | Apples | 3 |
        """
        let mismatchBlocks = MarkdownParser.parseBlocks(mismatchedColumns)
        expect(
            mismatchBlocks == [.paragraph(id: 0, text: mismatchedColumns)],
            "mismatched separator column count must stay paragraph: \(mismatchBlocks)"
        )

        let setextNotTable = """
        Heading
        ---
        Body
        """
        let setextBlocks = MarkdownParser.parseBlocks(setextNotTable)
        expect(
            setextBlocks == [.paragraph(id: 0, text: setextNotTable)],
            "pipe-less separator must not become a table: \(setextBlocks)"
        )

        let pipesWithoutSeparator = """
        A | B
        C | D
        """
        let plainPipeBlocks = MarkdownParser.parseBlocks(pipesWithoutSeparator)
        expect(
            plainPipeBlocks == [.paragraph(id: 0, text: pipesWithoutSeparator)],
            "pipes without separator row must stay paragraph: \(plainPipeBlocks)"
        )

        let tableBeforeHeadingAndList = """
        | Key | Value |
        | --- | --- |
        | Mode | Fast |
        ## Next
        - Item one
        1. First
        """
        let mixedAfter = MarkdownParser.parseBlocks(tableBeforeHeadingAndList)
        expect(
            mixedAfter == [
                .table(
                    id: 0,
                    table: MarkdownTable(
                        headers: ["Key", "Value"],
                        alignments: [.leading, .leading],
                        rows: [["Mode", "Fast"]]
                    )
                ),
                .heading(id: 1, level: 2, text: "Next"),
                .bullet(id: 2, text: "Item one"),
                .numbered(id: 3, marker: "1.", text: "First")
            ],
            "table followed by heading and lists mismatch: \(mixedAfter)"
        )

        let koreanWide = """
        | 항목 | 상태 | 설명 |
        | :--- | :---: | :--- |
        | 마크다운 표 | 완료 | 파이프 기호 대신 정렬된 표로 표시합니다. |
        """
        let koreanBlocks = MarkdownParser.parseBlocks(koreanWide)
        expect(
            koreanBlocks == [
                .table(
                    id: 0,
                    table: MarkdownTable(
                        headers: ["항목", "상태", "설명"],
                        alignments: [.leading, .center, .leading],
                        rows: [["마크다운 표", "완료", "파이프 기호 대신 정렬된 표로 표시합니다."]]
                    )
                )
            ],
            "Korean table mismatch: \(koreanBlocks)"
        )

        let emptyFirstHeader = """
        | | Simulator | Device |
        | --- | --- | --- |
        | Project | `project.yml` | `Tools/device_project.yml` |
        """
        let emptyFirstBlocks = MarkdownParser.parseBlocks(emptyFirstHeader)
        expect(
            emptyFirstBlocks == [
                .table(
                    id: 0,
                    table: MarkdownTable(
                        headers: ["", "Simulator", "Device"],
                        alignments: [.leading, .leading, .leading],
                        rows: [["Project", "`project.yml`", "`Tools/device_project.yml`"]]
                    )
                )
            ],
            "empty first header cell mismatch: \(emptyFirstBlocks)"
        )

        expect(MarkdownParser.plainInlineText("**Apples** and `code`") == "Apples and code", "plainInlineText mismatch")
    }
}
