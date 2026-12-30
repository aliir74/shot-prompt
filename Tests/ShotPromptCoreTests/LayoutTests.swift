import CoreGraphics
import XCTest

@testable import ShotPromptCore

final class LayoutTests: XCTestCase {
    let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)

    func testClamp() {
        let size = CGSize(width: 100, height: 50)
        XCTAssertEqual(clamp(origin: CGPoint(x: 300, y: 300), size: size, in: screen), CGPoint(x: 300, y: 300))
        XCTAssertEqual(clamp(origin: CGPoint(x: -20, y: -20), size: size, in: screen), CGPoint(x: 8, y: 8))
        XCTAssertEqual(clamp(origin: CGPoint(x: 990, y: 790), size: size, in: screen), CGPoint(x: 892, y: 742))
        let second = CGRect(x: 1000, y: 100, width: 500, height: 400)
        XCTAssertEqual(clamp(origin: CGPoint(x: 0, y: 0), size: size, in: second, margin: 0), CGPoint(x: 1000, y: 100))
    }

    func testIconOrigin() {
        let mouse = CGPoint(x: 600, y: 200)
        // Inside the capture's top-left corner, not by the mouse.
        let capture = CGRect(x: 200, y: 200, width: 400, height: 300)
        XCTAssertEqual(iconOrigin(capture: capture, mouse: mouse, visible: screen), CGPoint(x: 208, y: 428))
        // A capture at the top-left of the screen keeps the icon on it.
        XCTAssertEqual(
            iconOrigin(
                capture: CGRect(x: -5, y: 700, width: 100, height: 110), mouse: mouse,
                visible: screen), CGPoint(x: 8, y: 728))
        // No region known: just past the mouse.
        XCTAssertEqual(
            iconOrigin(capture: nil, mouse: CGPoint(x: 400, y: 400), visible: screen), CGPoint(x: 408, y: 328))
        // At the bottom right corner it stays on screen.
        XCTAssertEqual(iconOrigin(capture: nil, mouse: CGPoint(x: 999, y: 1), visible: screen), CGPoint(x: 928, y: 8))
    }

    func testPanelOrigin() {
        let icon = CGRect(x: 408, y: 328, width: iconSize, height: iconSize)
        XCTAssertEqual(panelOrigin(iconFrame: icon, panelHeight: 84, visible: screen), CGPoint(x: 408, y: 308))
        let corner = CGRect(x: 928, y: 8, width: iconSize, height: iconSize)
        XCTAssertEqual(panelOrigin(iconFrame: corner, panelHeight: 84, visible: screen), CGPoint(x: 512, y: 8))
        XCTAssertEqual(PanelMetrics.width, 480)
        XCTAssertEqual(PanelMetrics.minHeight, 126)
        // Composing, the prompt sits beside the thumbnail; in a reply panel
        // it lines up with the reply, which starts 12 pt in.
        XCTAssertEqual(PanelMetrics.inputX(mirroring: false), PanelMetrics.thumb + 28)
        XCTAssertEqual(PanelMetrics.inputX(mirroring: true), 12)
    }

    func testFitPrompt() {
        // Empty prompt: one line, panel at its minimum.
        XCTAssertEqual(
            fitPrompt(usedHeight: 0, lineHeight: 17.6, maxLines: 6),
            PromptFit(height: 18, scrolls: false, panelHeight: 126))
        // Three lines: the panel grows past its minimum.
        XCTAssertEqual(
            fitPrompt(usedHeight: 53.2, lineHeight: 17.6, maxLines: 6),
            PromptFit(height: 54, scrolls: false, panelHeight: 136))
        // Exactly at the cap: no scroller yet.
        XCTAssertEqual(
            fitPrompt(usedHeight: 108, lineHeight: 18, maxLines: 6),
            PromptFit(height: 108, scrolls: false, panelHeight: 190))
        // Past the cap: capped and scrolling.
        XCTAssertEqual(
            fitPrompt(usedHeight: 300, lineHeight: 18, maxLines: 6),
            PromptFit(height: 108, scrolls: true, panelHeight: 190))
    }

    func testPromptStaysTopAlignedAsTheComposerGrows() {
        for lines in 1...7 {
            for chips: CGFloat in [0, 24, 46] {
                let fit = fitPrompt(
                    usedHeight: CGFloat(lines * 18), lineHeight: 18,
                    maxLines: 6, chips: chips, destinationRow: 42)
                XCTAssertEqual(fit.panelHeight - fit.promptY - fit.height, 16)
                XCTAssertGreaterThanOrEqual(fit.promptY, PanelMetrics.composeBottom + chips + 42)
                XCTAssertGreaterThanOrEqual(fit.panelHeight, PanelMetrics.minHeight + 42)
            }
        }
    }

    func testGrownFrame() {
        let f = CGRect(x: 100, y: 500, width: 420, height: 84)
        XCTAssertEqual(grownFrame(f, height: 120, visible: screen), CGRect(x: 100, y: 464, width: 420, height: 120))
        XCTAssertEqual(grownFrame(f, height: 120, visible: nil), CGRect(x: 100, y: 464, width: 420, height: 120))
        let low = CGRect(x: 100, y: 20, width: 420, height: 84)
        XCTAssertEqual(
            grownFrame(low, height: 174, visible: screen), CGRect(x: 100, y: 8, width: 420, height: 174),
            "stops at the bottom of the screen")
        XCTAssertEqual(grownFrame(low, height: 174, visible: nil), CGRect(x: 100, y: -70, width: 420, height: 174))
    }

    func testFade() {
        let view = CGRect(x: 0, y: 0, width: 300, height: 108)
        XCTAssertEqual(
            fade(visible: view, documentHeight: 50, scrolls: false),
            Fade(top: false, bottom: false, edge: 24.0 / 108))
        XCTAssertEqual(
            fade(visible: view, documentHeight: 300, scrolls: true),
            Fade(top: false, bottom: true, edge: 24.0 / 108), "at the top")
        XCTAssertEqual(
            fade(visible: view.offsetBy(dx: 0, dy: 100), documentHeight: 300, scrolls: true),
            Fade(top: true, bottom: true, edge: 24.0 / 108), "in the middle")
        XCTAssertEqual(
            fade(visible: view.offsetBy(dx: 0, dy: 192), documentHeight: 300, scrolls: true),
            Fade(top: true, bottom: false, edge: 24.0 / 108), "at the bottom")
        XCTAssertEqual(fade(visible: .zero, documentHeight: 0, scrolls: false).edge, 0.5, "zero height")
    }

    func testPopupHeight() {
        let item = PopupRow.item(PopupItem(target: .thread(id: "1"), title: "t", detail: "", toolTip: ""))
        // 54 search + (2 headers × 28 + 3 rows × 48) + 8 padding. Plain literals: CI's
        // compiler times out type-checking the sum next to the enum array.
        let rows: [PopupRow] = [.header("a"), item, item, .header("b"), item]
        XCTAssertEqual(popupHeight(rows), 262)
        XCTAssertEqual(popupHeight([]), 62)
        XCTAssertEqual(
            popupHeight(Array(repeating: item, count: 20)), 514, "54 + 452 cap + 8: the list caps and scrolls")
        XCTAssertEqual(popupHeight([.addFolder]), 96)
        let project = PopupRow.item(PopupItem(target: .newThread(root: "/"), title: "p", detail: "", toolTip: ""))
        let initial =
            [.header("Threads")] + Array(repeating: item, count: maxThreads)
            + [.header("Projects")] + Array(repeating: project, count: maxPopupProjects) + [.addFolder]
        XCTAssertLessThanOrEqual(initial.map(PopupMetrics.height).reduce(0, +), PopupMetrics.maxListHeight)
        XCTAssertEqual(PopupMetrics.padding, 8)
        XCTAssertEqual(PopupMetrics.gap, 4)
    }

    func testPopupFrame() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        XCTAssertEqual(
            popupFrame(panel: CGRect(x: 100, y: 500, width: 420, height: 84), height: 200, visible: visible),
            CGRect(x: 100, y: 296, width: 420, height: 200), "under the panel")
        XCTAssertEqual(
            popupFrame(panel: CGRect(x: 100, y: 150, width: 420, height: 84), height: 200, visible: visible),
            CGRect(x: 100, y: 238, width: 420, height: 200), "above it near the bottom of the screen")
        // Room neither under nor above: kept on the screen.
        XCTAssertEqual(
            popupFrame(
                panel: CGRect(x: 1300, y: 100, width: 420, height: 84), height: 200,
                visible: CGRect(x: 0, y: 0, width: 1440, height: 300)),
            CGRect(x: 1012, y: 92, width: 420, height: 200))
    }

    func testTargetLayout() {
        XCTAssertEqual(
            targetLayout(containerWidth: 420, labelWidth: 60.2, hintMinX: 104, hintWidth: 110),
            TargetLayout(chipFrame: CGRect(x: 331, y: 10, width: 77, height: 26), hintWidth: 219))
        let wide = targetLayout(containerWidth: 420, labelWidth: 500, hintMinX: 104, hintWidth: 110)
        XCTAssertEqual(wide.chipFrame.width, 186)
        XCTAssertEqual(wide.hintWidth, 110, "the hint keeps its full width")
        let error = targetLayout(containerWidth: 420, labelWidth: 500, hintMinX: 104, hintWidth: 600)
        XCTAssertEqual(error.chipFrame.width, 60, "a long error shrinks the chip to its minimum")
        XCTAssertEqual(error.hintWidth, 236)
        let tiny = targetLayout(containerWidth: 100, labelWidth: 60.2, hintMinX: 104, hintWidth: 110)
        XCTAssertEqual(tiny.chipFrame.width, 60)
        XCTAssertEqual(tiny.hintWidth, 0, "never negative")
        XCTAssertEqual(TargetChipMetrics.height, 26)
        XCTAssertEqual(TargetChipMetrics.padding, 16)
        XCTAssertEqual(TargetChipMetrics.minWidth, 60)
        XCTAssertEqual(TargetChipMetrics.gap, 8)
    }

    func testFitMirror() {
        // replyY: 42 status row + 18 prompt + 2 × 6 field inset + 8 gap.
        XCTAssertEqual(
            fitMirror(replyContent: 100, promptHeight: 18, chips: 0, visibleHeight: 900),
            MirrorFit(replyY: 80, replyHeight: 100, scrolls: false, panelHeight: 236))
        XCTAssertEqual(
            fitMirror(replyContent: 1000, promptHeight: 18, chips: 0, visibleHeight: 900),
            MirrorFit(replyY: 80, replyHeight: 420, scrolls: true, panelHeight: 556))
        XCTAssertEqual(
            fitMirror(replyContent: 1000, promptHeight: 18, chips: 0, visibleHeight: 400),
            MirrorFit(replyY: 80, replyHeight: 248, scrolls: true, panelHeight: 384), "a short screen")
        // A short reply: the panel hugs it, no empty band under it.
        XCTAssertEqual(
            fitMirror(replyContent: 16, promptHeight: 18, chips: 0, visibleHeight: 900),
            MirrorFit(replyY: 80, replyHeight: 20, scrolls: false, panelHeight: 156))
        XCTAssertEqual(
            fitMirror(replyContent: 500, promptHeight: 18, chips: 0, visibleHeight: 100),
            MirrorFit(replyY: 80, replyHeight: 20, scrolls: true, panelHeight: 156))
        XCTAssertEqual(
            fitMirror(replyContent: 100, promptHeight: 36, chips: 24, visibleHeight: 900),
            MirrorFit(replyY: 122, replyHeight: 100, scrolls: false, panelHeight: 278))
        XCTAssertEqual(MirrorMetrics.header, 48)
    }

    func testFollowsBottom() {
        XCTAssertTrue(followsBottom(visibleMaxY: 500, documentHeight: 510))
        XCTAssertFalse(followsBottom(visibleMaxY: 300, documentHeight: 510), "scrolled up to read")
        XCTAssertTrue(followsBottom(visibleMaxY: 200, documentHeight: 100))
    }

    func testReplyButtonsX() {
        let all = replyButtonsX(widths: [40, 30, 60], shown: [true, true, true], right: 300)
        XCTAssertEqual(all.xs, [260, 222, 154])
        XCTAssertEqual(all.statusRight, 146)
        let some = replyButtonsX(widths: [40, 30, 60], shown: [false, true, false], right: 300)
        XCTAssertEqual(some.xs, [nil, 270, nil])
        XCTAssertEqual(some.statusRight, 262)
        let none = replyButtonsX(widths: [40], shown: [false], right: 300)
        XCTAssertEqual(none.xs, [nil])
        XCTAssertEqual(none.statusRight, 300)
    }

    func testThumbFrameHugsTheImage() {
        let box = CGRect(x: 10, y: 10, width: 64, height: 64)
        // A wide capture: full width, top edge kept, no empty band above it.
        XCTAssertEqual(
            thumbFrame(image: CGSize(width: 1600, height: 400), in: box, alignTop: true),
            CGRect(x: 10, y: 58, width: 64, height: 16))
        // A tall one: full height, centred across.
        XCTAssertEqual(
            thumbFrame(image: CGSize(width: 300, height: 600), in: box, alignTop: true),
            CGRect(x: 26, y: 10, width: 32, height: 64))
        // A panorama is never a hairline.
        XCTAssertEqual(thumbFrame(image: CGSize(width: 5000, height: 100), in: box, alignTop: true).height, 12)
        // In the reply header it sits in the row's middle.
        XCTAssertEqual(
            thumbFrame(
                image: CGSize(width: 400, height: 400), in: CGRect(x: 12, y: 100, width: 44, height: 30),
                alignTop: false), CGRect(x: 19, y: 100, width: 30, height: 30))
        // No size known: the whole box.
        XCTAssertEqual(thumbFrame(image: .zero, in: box, alignTop: true), box)
    }
}
