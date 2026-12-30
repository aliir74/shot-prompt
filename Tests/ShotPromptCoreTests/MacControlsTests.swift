import AppKit
import XCTest

@testable import ShotPrompt
@testable import ShotPromptCore

// Only construct standalone controls. The executable's launch globals are not initialized under XCTest.
final class MacControlsTests: XCTestCase {
    @MainActor
    private func key(_ code: UInt16, flags: NSEvent.ModifierFlags = [], text: String = "") throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    @MainActor
    func testCapturePressAndKeyboardNavigation() throws {
        _ = NSApplication.shared
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 120))
        let click = ClickView(frame: parent.bounds)
        var presses = 0
        click.onClick = { presses += 1 }
        XCTAssertTrue(click.acceptsFirstMouse(for: nil))
        XCTAssertFalse(click.mouseDownCanMoveWindow)
        XCTAssertTrue(click.accessibilityPerformPress())
        let event = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        click.mouseDown(with: event)
        XCTAssertEqual(presses, 2)

        let thumb = ThumbView(frame: NSRect(x: 0, y: 0, width: 80, height: 60))
        parent.addSubview(thumb)
        thumb.frameCapture(radius: 6)
        thumb.frameCapture(radius: 8)
        XCTAssertEqual(parent.subviews.count, 2)
        XCTAssertTrue(parent.subviews.first === thumb.shadowView)
        thumb.setFrameOrigin(NSPoint(x: 15, y: 20))
        thumb.setFrameSize(NSSize(width: 90, height: 70))
        XCTAssertEqual(thumb.shadowView.frame, thumb.frame)
        XCTAssertEqual(thumb.shadowView.layer?.cornerRadius, 8)
        XCTAssertFalse(thumb.acceptsFirstResponder)
        XCTAssertFalse(thumb.accessibilityPerformPress())
        thumb.onPress = { presses += 1 }
        XCTAssertTrue(thumb.accessibilityPerformPress())
        XCTAssertEqual(presses, 3)
        var keys: [ChipKey] = []
        thumb.onKey = { action, _ in keys.append(action) }
        XCTAssertTrue(thumb.canBecomeKeyView)
        XCTAssertTrue(thumb.becomeFirstResponder())
        XCTAssertEqual(thumb.layer?.borderWidth, 2)
        thumb.keyDown(with: try key(123))
        XCTAssertTrue(thumb.resignFirstResponder())
        XCTAssertEqual(thumb.layer?.borderWidth, 0.5)
        thumb.removeFromSuperview()
        XCTAssertTrue(parent.subviews.isEmpty)

        let chip = ChipButton(frame: parent.bounds)
        XCTAssertTrue(chip.acceptsFirstMouse(for: nil))
        XCTAssertFalse(chip.canBecomeKeyView)
        chip.onKey = { action, _ in keys.append(action) }
        XCTAssertTrue(chip.acceptsFirstResponder)
        chip.keyDown(with: try key(51))
        chip.keyDown(with: try key(124))
        XCTAssertEqual(keys, [.previous, .remove, .next])
        chip.isEnabled = false
        XCTAssertFalse(chip.acceptsFirstResponder)
    }

    @MainActor
    func testToolProgressReusesLabelsAndClears() throws {
        _ = NSApplication.shared
        let activity = ActivityView()
        XCTAssertTrue(activity.isFlipped)
        XCTAssertEqual(activity.intrinsicContentSize.height, ActivityView.dotsHeight)
        let clip = try XCTUnwrap(activity.subviews.compactMap { $0 as? FlippedView }.first)
        XCTAssertTrue(clip.isFlipped)
        let running = ToolLine(id: 1, label: "Compile", state: .running)
        activity.update([running])
        activity.update([running])
        XCTAssertEqual(clip.subviews.count, 1)
        let first = try XCTUnwrap(clip.subviews.first as? NSTextField)
        XCTAssertEqual(first.stringValue, "›\tCompile")
        XCTAssertEqual(first.toolTip, "Compile")
        XCTAssertGreaterThan(activity.intrinsicContentSize.height, ActivityView.dotsHeight)
        let failure = ToolLine(id: 2, label: "Check", state: .failed)
        activity.update([ToolLine(id: 1, label: "Compile", state: .done), failure])
        XCTAssertEqual(first.stringValue, "✓\tCompile")
        let second = try XCTUnwrap(clip.subviews.last as? NSTextField)
        XCTAssertEqual(second.stringValue, "✕\tCheck")
        XCTAssertEqual(
            second.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemRed
        )
        activity.update([failure])
        activity.update([])
        XCTAssertEqual(activity.intrinsicContentSize.height, ActivityView.dotsHeight)
    }

    @MainActor
    func testDestinationRows() throws {
        _ = NSApplication.shared
        let table = PopupTable()
        XCTAssertFalse(table.acceptsFirstResponder)
        XCTAssertTrue(table.acceptsFirstMouse(for: nil))
        let header = PopupCell(.header("Projects"))
        XCTAssertEqual(header.textField?.stringValue, "Projects")
        XCTAssertNil(header.imageView)
        let folder = PopupCell(.addFolder)
        XCTAssertEqual(folder.textField?.stringValue, addFolderTitle)
        XCTAssertEqual(folder.toolTip, addFolderToolTip)
        let project = PopupItem(target: .newThread(root: "/demo"), title: "Demo", detail: "", toolTip: "/demo")
        let cell = PopupCell(.item(project))
        XCTAssertEqual(cell.subviews.compactMap { $0 as? NSTextField }.count, 1)
        XCTAssertEqual(cell.toolTip, "/demo")
        for (state, linked) in [(ThreadState.active, false), (.active, true), (.settled, false), (.snoozed, false)] {
            let item = PopupItem(
                target: .thread(id: "test"), title: "Review", detail: "Project", toolTip: "Review in Project",
                state: state, linked: linked)
            let row = PopupCell(.item(item))
            row.frame = NSRect(x: 0, y: 0, width: 300, height: 52)
            row.layoutSubtreeIfNeeded()
            let fields = row.subviews.compactMap { $0 as? NSTextField }
            XCTAssertEqual(fields.map(\.stringValue), ["Review", "Project"])
            XCTAssertNotNil(row.imageView?.image)
            XCTAssertGreaterThan(try XCTUnwrap(fields.first).frame.minY, try XCTUnwrap(fields.last).frame.minY)
            row.backgroundStyle = .emphasized
            XCTAssertEqual(row.imageView?.contentTintColor, .alternateSelectedControlTextColor)
            row.backgroundStyle = .normal
            XCTAssertEqual(row.imageView?.contentTintColor, .controlAccentColor)
        }
    }
}
