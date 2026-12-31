import AppKit
import ShotPromptCore
import ShotPromptPresentation
import XCTest

final class PanelStyleTests: XCTestCase {
    @MainActor
    func testKeycapsAndSpokenNames() throws {
        let font = NSFont.systemFont(ofSize: 13)
        let hint = "↩ new thread · ⇥ change · esc close"
        XCTAssertEqual(spokenStatus(hint), "Return new thread · Tab change · Escape close")
        let label = styledStatus(hint, tone: .normal, font: font)
        XCTAssertEqual(label.string, "\u{FFFC} New thread   \u{FFFC} Change   \u{FFFC} Close")
        var caps: [NSTextAttachment] = []
        label.enumerateAttribute(.attachment, in: NSRange(location: 0, length: label.length)) { value, _, _ in
            if let cap = value as? NSTextAttachment { caps.append(cap) }
        }
        XCTAssertEqual(caps.count, 3)
        for cap in caps {
            XCTAssertGreaterThanOrEqual(cap.bounds.width, 16)
            XCTAssertEqual(cap.bounds.height, 14)
            XCTAssertNotNil(try XCTUnwrap(cap.image).tiffRepresentation)
        }
        for tone in [StatusTone.attention, .error] {
            let message = styledStatus("check T3 · offline", tone: tone, font: font)
            XCTAssertEqual(message.string, "\u{FFFC} Check T3 · offline")
            XCTAssertNotNil(message.attribute(.attachment, at: 0, effectiveRange: nil))
        }
        XCTAssertEqual(inlineSymbol("shotprompt.nonexistent", color: .black, beside: font).length, 0)
    }

    @MainActor
    func testDestinationLayout() throws {
        let font = NSFont.systemFont(ofSize: 13)
        for (label, title, wraps) in [
            ("+ Project", "Project", false), ("→ One · Two · Project", "One · Two · Project", true),
            ("Other", "Other", false),
        ] {
            let result = destinationTitle(label, font: font, wraps: wraps)
            XCTAssertEqual(result.string, "\u{FFFC} \(title)  \u{FFFC}")
            let style = try XCTUnwrap(
                result.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertEqual(style.lineBreakMode, wraps ? .byWordWrapping : .byTruncatingTail)
            XCTAssertEqual(style.alignment, wraps ? .left : .center)
            if wraps {
                XCTAssertGreaterThan(style.headIndent, 0)
                XCTAssertEqual(style.tailIndent, -style.headIndent)
                XCTAssertEqual(result.attribute(.foregroundColor, at: 8, effectiveRange: nil) as? NSColor, .labelColor)
                XCTAssertEqual(
                    result.attribute(.foregroundColor, at: 15, effectiveRange: nil) as? NSColor, .secondaryLabelColor)
            }
        }
    }

    @MainActor
    func testPanelMaskAndButtons() {
        let mask = roundedMask(size: NSSize(width: 80, height: 40), radius: 12)
        XCTAssertEqual(mask.resizingMode, .stretch)
        XCTAssertEqual(mask.capInsets.left, 12)
        XCTAssertNotNil(mask.tiffRepresentation)
        let button = NSButton(frame: .zero)
        panelButtonStyle(button)
        XCTAssertTrue(button.isBordered)
        XCTAssertEqual(button.controlSize, .small)
        XCTAssertEqual(button.font?.pointSize, 11)
    }
}
