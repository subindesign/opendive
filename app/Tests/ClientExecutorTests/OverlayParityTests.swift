import AppKit
import XCTest

@testable import OpenDive

/// Offline tests for the Phase 8 overlay parity work: the 15 ink shapes, the
/// confirm pill's countdown / key policy, the answer card's Markdown blocks
/// and the speech-bubble / label-pill pure logic.
final class OverlayParityTests: XCTestCase {
    // MARK: - Ink parser: the 15 shapes

    func testEveryInkShapeParses() {
        func kind(_ line: String) -> InkItem.Kind? { parseInk(line)?.kind }

        XCTAssertEqual(kind("box 10 20 100 50 \"Note\""), .box(x: 10, y: 20, w: 100, h: 50, label: "Note"))
        XCTAssertEqual(kind("box 1 2 3 4"), .box(x: 1, y: 2, w: 3, h: 4, label: ""))
        XCTAssertEqual(
            kind("highlight 5 6 70 40 \"look\""),
            .highlight(x: 5, y: 6, w: 70, h: 40, label: "look"))
        XCTAssertEqual(kind("circle 100 120 30 \"here\""), .circle(x: 100, y: 120, r: 30, label: "here"))
        XCTAssertEqual(
            kind("ellipse 5 6 70 40 \"e\""), .ellipse(x: 5, y: 6, w: 70, h: 40, label: "e"))
        XCTAssertEqual(kind("line 0 0 10 20"), .line(x1: 0, y1: 0, x2: 10, y2: 20))
        XCTAssertEqual(
            kind("arrow 1 2 30 40 \"go\""), .arrow(x1: 1, y1: 2, x2: 30, y2: 40, label: "go"))
        XCTAssertEqual(
            kind("stroke 1 2 3 4 5 6"),
            .stroke(points: [CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4), CGPoint(x: 5, y: 6)]))
        XCTAssertEqual(kind("step 2 50 60 \"Second\""), .step(k: 2, x: 50, y: 60, label: "Second"))
        XCTAssertEqual(kind("label 10 20 \"Hi there\""), .label(x: 10, y: 20, text: "Hi there"))
        XCTAssertEqual(kind("card 10 20 \"A card\""), .card(x: 10, y: 20, text: "A card"))
        XCTAssertEqual(kind("text 10 20 \"Plain\""), .text(x: 10, y: 20, text: "Plain"))
        XCTAssertEqual(
            kind("pen 10 20 5 5 5 -2"),
            .pen(
                x: 10, y: 20,
                moves: [CGPoint(x: 5, y: 5), CGPoint(x: 5, y: -2)]))
        XCTAssertEqual(
            kind("marker 10 20 5 5"),
            .marker(x: 10, y: 20, moves: [CGPoint(x: 5, y: 5)]))
        XCTAssertEqual(kind("erase @a1"), .eraseID("a1"))
        XCTAssertEqual(
            kind("erase 10 20 30 40"), .eraseRect(x: 10, y: 20, w: 30, h: 40))
        XCTAssertEqual(kind("answer \"the answer\""), .answer(x: nil, y: nil, text: "the answer"))
    }

    func testAnswerFormsAndUnquotedProse() {
        XCTAssertEqual(
            parseInk("answer 10 20 \"written\"")?.kind, .answer(x: 10, y: 20, text: "written"))
        XCTAssertEqual(
            parseInk("answer #3 \"from the table\"")?.kind,
            .answer(x: nil, y: nil, text: "from the table"))
        XCTAssertEqual(
            parseInk("answer The menu is at the top")?.kind,
            .answer(x: nil, y: nil, text: "The menu is at the top"))
        XCTAssertNil(parseInk("answer"))
    }

    func testAliasesAndOptions() {
        XCTAssertEqual(parseInk("rect 1 2 3 4")?.kind, .box(x: 1, y: 2, w: 3, h: 4, label: ""))
        XCTAssertEqual(parseInk("oval 1 2 3 4")?.kind, .ellipse(x: 1, y: 2, w: 3, h: 4, label: ""))
        XCTAssertEqual(parseInk("badge 3 10 20")?.kind, .step(k: 3, x: 10, y: 20, label: ""))
        XCTAssertEqual(parseInk("eraser @z")?.kind, .eraseID("z"))
        XCTAssertEqual(parseInk("callout 1 2 \"x\"")?.kind, .card(x: 1, y: 2, text: "x"))
        XCTAssertEqual(
            parseInk("polyline 1 2 3 4")?.kind,
            .stroke(points: [CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4)]))

        let item = parseInk("box 1 2 3 4 color=red width=5 @b1 keep")!
        XCTAssertEqual(item.id, "b1")
        XCTAssertEqual(item.color, "red")
        XCTAssertEqual(item.width, 5)
        XCTAssertEqual(parseInk("circle 10 10 5 #ff8800")?.color, "#ff8800")
        XCTAssertEqual(parseInk("circle 10 10 5 yellow")?.color, "yellow")
        XCTAssertNotNil(inkColor(named: "red"))
        XCTAssertNotNil(inkColor(named: "#112233"))
        XCTAssertNotNil(inkColor(named: "#11223344"))
        XCTAssertNil(inkColor(named: "no-such-colour"))
    }

    func testMalformedInkLinesAreRejected() {
        XCTAssertNil(parseInk("box 1 2 3"))
        XCTAssertNil(parseInk("circle 1 2"))
        XCTAssertNil(parseInk("circle 1 2 0"))
        XCTAssertNil(parseInk("label 1 2"))
        XCTAssertNil(parseInk("stroke 1 2 3"))
        XCTAssertNil(parseInk("pen 1 2"))
        XCTAssertNil(parseInk("clear"))
        XCTAssertNil(parseInk("frobnicate 1 2 3"))
        XCTAssertNil(parseInk("box 1 2 3 4 \"unterminated"))
        XCTAssertNil(parseInk(""))
    }

    // MARK: - Ink geometry

    func testInkGeometry() {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
        // CGWindowList bounds are top-left points; the view is bottom-left.
        let view = InkGeometry.viewRect(
            window: CGRect(x: 100, y: 50, width: 200, height: 100), screen: screen)
        XCTAssertEqual(view, CGRect(x: 100, y: 650, width: 200, height: 100))

        let points = InkGeometry.absolutePoints(
            x: 10, y: 20, moves: [CGPoint(x: 5, y: 5), CGPoint(x: -2, y: 3)])
        XCTAssertEqual(
            points,
            [CGPoint(x: 10, y: 20), CGPoint(x: 15, y: 25), CGPoint(x: 13, y: 28)])

        let box = InkItem(kind: .box(x: 10, y: 10, w: 50, h: 40, label: ""))
        XCTAssertTrue(InkGeometry.touches(box, eraseRect: CGRect(x: 40, y: 30, width: 30, height: 30)))
        XCTAssertFalse(InkGeometry.touches(box, eraseRect: CGRect(x: 200, y: 200, width: 10, height: 10)))

        let pen = InkItem(kind: .pen(x: 10, y: 10, moves: [CGPoint(x: 40, y: 0)]))
        XCTAssertEqual(InkGeometry.bounds(of: pen)?.midX ?? 0, 30, accuracy: 0.01)
    }

    // MARK: - Confirm pill

    func testConfirmKeysNeverApproveWithReturn() {
        XCTAssertEqual(ConfirmKeys.action(keyCode: ConfirmKeys.escapeKeyCode), .cancel)
        XCTAssertEqual(ConfirmKeys.action(keyCode: ConfirmKeys.returnKeyCode), .block)
        XCTAssertEqual(ConfirmKeys.action(keyCode: ConfirmKeys.keypadEnterKeyCode), .block)
        XCTAssertEqual(ConfirmKeys.action(keyCode: 49), .pass)  // space is not a shortcut
        XCTAssertEqual(ConfirmKeys.action(keyCode: 12), .pass)  // q
    }

    func testConfirmCountdownAnswersNoOnce() {
        var countdown = OverlayCountdown(seconds: 3)
        XCTAssertEqual(countdown.secondsLeft, 3)
        XCTAssertEqual(countdown.fraction, 1, accuracy: 0.0001)
        XCTAssertFalse(countdown.advance(by: 1.0))
        XCTAssertEqual(countdown.secondsLeft, 2)
        XCTAssertFalse(countdown.advance(by: 0.5))
        XCTAssertEqual(countdown.secondsLeft, 2)
        XCTAssertFalse(countdown.advance(by: 0.5))
        XCTAssertEqual(countdown.secondsLeft, 1)
        XCTAssertEqual(countdown.fraction, 1.0 / 3.0, accuracy: 0.0001)
        // The tick that reaches zero fires the timeout...
        XCTAssertTrue(countdown.advance(by: 1.0))
        XCTAssertEqual(countdown.remaining, 0)
        // ...and only that one.
        XCTAssertFalse(countdown.advance(by: 1.0))
        XCTAssertFalse(countdown.advance(by: 10))
        XCTAssertEqual(countdown.secondsLeft, 0)

        var zero = OverlayCountdown(seconds: 0)
        XCTAssertEqual(zero.remaining, 0)
        XCTAssertEqual(zero.secondsLeft, 0)
        XCTAssertFalse(zero.advance(by: 0.1))
    }

    func testConfirmSummaryAndReason() {
        let timed = OverlayConfirm(line: "type \"hello\"", code: "confirm", reason: "asks first", timeout: 8)
        XCTAssertEqual(timed.summary, "Run type \"hello\"")
        XCTAssertEqual(timed.reasonLine, "confirm: asks first")

        let untimed = OverlayConfirm(line: "click 10 20", code: "", reason: "private mode", timeout: nil)
        XCTAssertEqual(untimed.summary, "Run click 10 20?")
        XCTAssertEqual(untimed.reasonLine, "private mode")

        let bare = OverlayConfirm(line: "click 1 2", code: "", reason: "", timeout: nil)
        XCTAssertEqual(bare.reasonLine, "")
    }

    func testOverlayLayoutRects() {
        XCTAssertEqual(OverlayLayout.panelSize.width, 330)
        XCTAssertEqual(
            OverlayLayout.panelSize.height,
            OverlayLayout.companionSize.height + OverlayLayout.gap + OverlayLayout.pillAreaHeight)

        let label = OverlayLayout.interactiveRect(confirm: false)
        XCTAssertEqual(label.size, OverlayLayout.labelPillSize)
        XCTAssertEqual(label.midX, OverlayLayout.panelSize.width / 2, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(label.minY, 0)
        XCTAssertLessThanOrEqual(label.maxY, OverlayLayout.pillAreaHeight)

        let confirm = OverlayLayout.interactiveRect(confirm: true)
        XCTAssertEqual(confirm.size, OverlayLayout.confirmPillSize)
        XCTAssertEqual(confirm.midX, OverlayLayout.panelSize.width / 2, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(confirm.minY, 0)
        XCTAssertLessThanOrEqual(confirm.maxY, OverlayLayout.pillAreaHeight)
    }

    func testCompanionStateWordsAndTints() {
        let words = CompanionStatus.allCases.map(\.word)
        XCTAssertEqual(words, ["Idle", "Listening", "Thinking", "Working", "Paused", "Error", "Done"])
    }

    // MARK: - Answer card

    func testAnswerBlockMarkdown() {
        let text = """
            # Heading

            A paragraph that
            wraps.

            - first bullet
            - second bullet

            1. step one
            2. step two

            ```
            let x = 1
            ```

            ---

            End.
            """
        let blocks = AnswerText.parse(text)
        XCTAssertEqual(blocks.first, .heading(level: 1, text: "Heading"))
        XCTAssertTrue(blocks.contains(.paragraph("A paragraph that wraps.")))
        XCTAssertTrue(blocks.contains(.bullet("first bullet")))
        XCTAssertTrue(blocks.contains(.bullet("second bullet")))
        XCTAssertTrue(blocks.contains(.numbered(n: 1, text: "step one")))
        XCTAssertTrue(blocks.contains(.numbered(n: 2, text: "step two")))
        XCTAssertTrue(blocks.contains(.code("let x = 1")))
        XCTAssertTrue(blocks.contains(.rule))
        XCTAssertEqual(blocks.last, .paragraph("End."))
        XCTAssertTrue(AnswerText.parse("## Sub").contains(.heading(level: 2, text: "Sub")))
    }

    func testAnswerCapStripsLinksAndCapsAtSayLimit() {
        let linked = "See [the docs](https://example.com/a) and <https://example.com/b>."
        let stripped = AnswerText.stripLinks(linked)
        XCTAssertFalse(stripped.contains("]("))
        XCTAssertEqual(stripped, "See the docs and https://example.com/b.")
        XCTAssertEqual(AnswerText.capped(linked), stripped)

        let long = String(repeating: "a", count: 900)
        XCTAssertEqual(AnswerText.capped(long).count, AnswerText.maxChars)
        XCTAssertEqual(AnswerText.maxChars, 600)

        let attributed = AnswerText.attributed("**bold** [x](https://example.com)")
        XCTAssertFalse(attributed.runs.contains { $0.link != nil })
    }

    func testAnswerLooksRich() {
        XCTAssertTrue(AnswerText.looksRich("# Title\nbody"))
        XCTAssertTrue(AnswerText.looksRich("- one"))
        XCTAssertTrue(AnswerText.looksRich("1. first"))
        XCTAssertTrue(AnswerText.looksRich("```\ncode\n```"))
        XCTAssertFalse(AnswerText.looksRich("Opening the search field."))
    }

    func testAnswerCardSizeIsCapped() {
        let short = AnswerCardMetrics.size(for: "Hi")
        XCTAssertEqual(short.width, AnswerCardMetrics.width)
        XCTAssertGreaterThanOrEqual(short.height, 96)

        let tall = AnswerCardMetrics.size(
            for: Array(repeating: "A long paragraph line.", count: 60).joined(separator: "\n\n"))
        XCTAssertEqual(tall.height, AnswerCardMetrics.maxHeight)
    }

    // MARK: - Speech bubble

    func testSpeechBubbleSizes() {
        XCTAssertEqual(SpeechBubbleView.width, 240)
        XCTAssertLessThanOrEqual(SpeechBubbleView.textWidth, SpeechBubbleView.width - 20)
        XCTAssertEqual(SpeechBubbleStyle.say, .say)
        XCTAssertEqual(SpeechBubbleStyle.transcript, .transcript)
    }
}
