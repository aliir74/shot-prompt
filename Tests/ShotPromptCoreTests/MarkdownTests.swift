import XCTest

@testable import ShotPromptCore

final class MarkdownTests: XCTestCase {
    func testFoldedPromptKeepsItsLiteralFormatting() {
        XCTAssertEqual(foldSummary([.prompt("  **Keep**\n this  ")]), "**Keep** this")
        XCTAssertEqual(foldSummary([.fold(turn: 2, summary: "Earlier answer", open: false)]), "Earlier answer")
    }

    func testParagraphs() {
        XCTAssertEqual(markdownBlocks("Hello\nworld\n\nBye"), [.paragraph("Hello\nworld"), .paragraph("Bye")])
        XCTAssertEqual(markdownBlocks("a\r\nb"), [.paragraph("a\nb")])
        XCTAssertEqual(markdownBlocks(""), [])
        XCTAssertEqual(markdownBlocks("\n\n"), [])
    }

    func testHeadings() {
        XCTAssertEqual(
            markdownBlocks("# Title\n## Sub\n####### seven\n#nospace"),
            [
                .heading(level: 1, text: "Title"), .heading(level: 2, text: "Sub"),
                .paragraph("####### seven\n#nospace"),
            ])
    }

    func testLists() {
        XCTAssertEqual(
            markdownBlocks("- a\n* b\n  - c\n1. one\n2) two"),
            [
                .listItem(marker: "•", depth: 0, text: "a"), .listItem(marker: "•", depth: 0, text: "b"),
                .listItem(marker: "•", depth: 1, text: "c"), .listItem(marker: "1.", depth: 0, text: "one"),
                .listItem(marker: "2.", depth: 0, text: "two"),
            ])
        XCTAssertEqual(
            markdownBlocks("- a\n  more\n\nafter"),
            [.listItem(marker: "•", depth: 0, text: "a more"), .paragraph("after")])
        XCTAssertEqual(
            markdownBlocks("Intro:\n- a"), [.paragraph("Intro:"), .listItem(marker: "•", depth: 0, text: "a")])
        XCTAssertEqual(markdownBlocks("-not a list\n**bold** line"), [.paragraph("-not a list\n**bold** line")])
        XCTAssertEqual(markdownBlocks("3 apples\n4x"), [.paragraph("3 apples\n4x")], "digits need . or ) and a space")
        XCTAssertEqual(markdownBlocks("+ c"), [.listItem(marker: "•", depth: 0, text: "c")])
        // Inside a paragraph only a list that starts at 1 begins a list (CommonMark); bullets always do.
        XCTAssertEqual(markdownBlocks("It shipped in\n2026. Then more"), [.paragraph("It shipped in\n2026. Then more")])
        XCTAssertEqual(
            markdownBlocks("Steps:\n1. a\n2. b"),
            [
                .paragraph("Steps:"), .listItem(marker: "1.", depth: 0, text: "a"),
                .listItem(marker: "2.", depth: 0, text: "b"),
            ])
        XCTAssertEqual(
            markdownBlocks("Steps:\n- a"), [.paragraph("Steps:"), .listItem(marker: "•", depth: 0, text: "a")])
        XCTAssertEqual(
            markdownBlocks("1. a\n2026. b"),
            [.listItem(marker: "1.", depth: 0, text: "a"), .listItem(marker: "2026.", depth: 0, text: "b")])
    }

    func testQuotes() {
        XCTAssertEqual(markdownBlocks("> q1\n>q2\nplain"), [.quote("q1\nq2"), .paragraph("plain")])
    }

    func testCode() {
        XCTAssertEqual(
            markdownBlocks("```swift\nlet a = 1\n\n# not a heading\n```\nafter"),
            [.code(language: "swift", text: "let a = 1\n\n# not a heading"), .paragraph("after")])
        XCTAssertEqual(
            markdownBlocks("text\n```\ncode line"), [.paragraph("text"), .code(language: "", text: "code line")],
            "a block never closed runs to the end (a reply still arriving)")
        XCTAssertEqual(markdownBlocks("```"), [.code(language: "", text: "")])
        XCTAssertEqual(markdownBlocks("  ```sh extra\nls\n  ```"), [.code(language: "sh", text: "ls")])
        // Backticks later on the opening line make it inline code in a paragraph.
        XCTAssertEqual(markdownBlocks("```ls``` lists\nnext"), [.paragraph("```ls``` lists\nnext")])
        // Only a line of backticks (and spaces) closes a block.
        XCTAssertEqual(
            markdownBlocks("```md\n```swift\nx\n```` \nafter"),
            [.code(language: "md", text: "```swift\nx"), .paragraph("after")])
    }

    func testOtherSyntaxStaysText() {
        XCTAssertEqual(markdownBlocks("| a | b |\n|---|---|"), [.paragraph("| a | b |\n|---|---|")])
        XCTAssertEqual(markdownBlocks("---"), [.paragraph("---")])
    }

    func s(_ text: String, bold: Bool = false, italic: Bool = false, code: Bool = false) -> InlineSpan {
        InlineSpan(text: text, bold: bold, italic: italic, code: code)
    }

    func joined(_ spans: [InlineSpan]) -> String { spans.map(\.text).joined() }

    func testInlineSpans() {
        XCTAssertEqual(inlineSpans("plain"), [s("plain")])
        XCTAssertEqual(inlineSpans(""), [])
        XCTAssertEqual(inlineSpans("a **b** c"), [s("a "), s("b", bold: true), s(" c")])
        XCTAssertEqual(inlineSpans("*i* and `x`"), [s("i", italic: true), s(" and "), s("x", code: true)])
        XCTAssertEqual(inlineSpans("***both***"), [s("both", bold: true, italic: true)])
    }

    func testLinks() {
        XCTAssertEqual(inlineSpans("[link](https://x.y)"), [s("link (https://x.y)")])
        let spans = inlineSpans("see [a **b**](https://x.y) now")
        XCTAssertEqual(joined(spans), "see a b (https://x.y) now")
        // Foundation drops emphasis inside link text (one plain "a b" run), so
        // only the text and the address once after the link are pinned.
        XCTAssertEqual(spans.filter { $0.text.contains("https://x.y") }.count, 1)
        XCTAssertEqual(inlineSpans("<https://x.y>"), [s("https://x.y")], "the text already is the address")
    }

    func testUnclosedAndLineBreaks() {
        let unclosed = inlineSpans("unclosed **bold")
        XCTAssertEqual(joined(unclosed), "unclosed **bold")
        XCTAssertFalse(unclosed.contains(where: \.bold))
        // How Foundation splits runs around a line break is not pinned.
        let lines = inlineSpans("one\ntwo")
        XCTAssertEqual(joined(lines).split(whereSeparator: \.isWhitespace).joined(separator: " "), "one two")
        XCTAssertFalse(lines.contains { $0.bold || $0.italic || $0.code })
    }

    func testCopyText() {
        XCTAssertEqual(copyText(.code(language: "sh", text: "ls")), "ls")
        XCTAssertEqual(copyText(.quote("q")), "q")
        XCTAssertNil(copyText(.paragraph("p")))
        XCTAssertNil(copyText(.heading(level: 1, text: "h")))
        XCTAssertNil(copyText(.listItem(marker: "•", depth: 0, text: "i")))
        XCTAssertNil(copyText(.prompt("ask")))
        XCTAssertNil(copyText(.fold(turn: 0, summary: "s", open: false)))
    }

    func testMirrorBlocks() {
        XCTAssertEqual(mirrorBlocks([MirrorTurn(prompt: "ask", markdown: "A")]), [.paragraph("A")])
        XCTAssertEqual(
            mirrorBlocks([MirrorTurn(prompt: "ask", markdown: "A\n\nA2"), MirrorTurn(prompt: "shorter", markdown: "B")]
            ),
            [.fold(turn: 0, summary: "A", open: false), .prompt("shorter"), .paragraph("B")],
            "the first prompt is in the panel's header, and an earlier reply folds")
        XCTAssertEqual(mirrorBlocks([]), [])
    }

    func testMirrorBlocksOpenFold() {
        let turns = [
            MirrorTurn(prompt: "a", markdown: "A\n\nA2"), MirrorTurn(prompt: "b", markdown: "B"),
            MirrorTurn(prompt: "c", markdown: "C"),
        ]
        XCTAssertEqual(
            mirrorBlocks(turns, open: [1]),
            [
                .fold(turn: 0, summary: "A", open: false),
                .prompt("b"), .fold(turn: 1, summary: "B", open: true), .paragraph("B"),
                .prompt("c"), .paragraph("C"),
            ])
        XCTAssertEqual(mirrorBlocks(turns, open: [2]).last, .paragraph("C"), "the last reply never folds")
        XCTAssertEqual(
            mirrorBlocks([MirrorTurn(prompt: "a", markdown: ""), MirrorTurn(prompt: "b", markdown: "B")]),
            [.prompt("b"), .paragraph("B")], "an empty reply has no line to fold")
    }

    func testFoldSummary() {
        XCTAssertEqual(
            foldSummary(markdownBlocks("**Gap found:** the flow\ncloses.\n\nMore")), "Gap found: the flow closes.")
        XCTAssertEqual(foldSummary(markdownBlocks("```sh\nls\npwd\n```")), "ls pwd")
        XCTAssertEqual(foldSummary(markdownBlocks("- [link](https://x.y) item")), "link (https://x.y) item")
        XCTAssertEqual(foldSummary([]), "")
    }

    func testFirstChange() {
        let a = MarkdownBlock.paragraph("a")
        let b = MarkdownBlock.paragraph("b")
        let c = MarkdownBlock.paragraph("c")
        let x = MarkdownBlock.paragraph("x")
        XCTAssertEqual(firstChange([a, b], [a, b, c]), 2)
        XCTAssertEqual(firstChange([a, b], [a, x]), 1)
        XCTAssertEqual(firstChange([a], [a]), 1)
        XCTAssertEqual(firstChange([], []), 0)
        XCTAssertEqual(firstChange([a, b], [a]), 1)
    }
}
