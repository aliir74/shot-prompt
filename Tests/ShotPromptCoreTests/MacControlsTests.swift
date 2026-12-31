import AppKit
import CoreAudio
import XCTest
import os

@testable import ShotPrompt
@testable import ShotPromptCore

// Only construct standalone controls. The executable's launch globals are not initialized under XCTest.
final class MacControlsTests: XCTestCase {
    @MainActor
    private func key(_ code: UInt16) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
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
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 120), styleMask: .borderless, backing: .buffered,
            defer: false)
        window.contentView = activity
        defer { window.contentView = nil }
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
        func waitForRemoval(_ label: NSTextField) {
            let deadline = ContinuousClock.now + .seconds(3)
            while label.superview != nil && ContinuousClock.now < deadline {
                CATransaction.flush()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            }
            XCTAssertNil(label.superview)
        }
        window.displayIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))
        activity.update([failure])
        waitForRemoval(first)
        XCTAssertEqual(clip.subviews, [second])
        activity.update([])
        waitForRemoval(second)
        XCTAssertTrue(clip.subviews.isEmpty)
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
        for (state, linked, symbol) in [
            (ThreadState.active, false, "bubble.left.and.bubble.right"), (.active, true, "desktopcomputer"),
            (.settled, false, "checkmark.circle"), (.snoozed, false, "moon.zzz"),
        ] {
            let item = PopupItem(
                target: .thread(id: "test"), title: "Review", detail: "Project", toolTip: "Review in Project",
                state: state, linked: linked)
            let row = PopupCell(.item(item))
            row.frame = NSRect(x: 0, y: 0, width: 300, height: 52)
            row.layoutSubtreeIfNeeded()
            let fields = row.subviews.compactMap { $0 as? NSTextField }
            XCTAssertEqual(fields.map(\.stringValue), ["Review", "Project"])
            let expected = try XCTUnwrap(NSImage(systemSymbolName: symbol, accessibilityDescription: nil))
            XCTAssertEqual(
                try XCTUnwrap(row.imageView?.image?.tiffRepresentation), try XCTUnwrap(expected.tiffRepresentation),
                symbol)
            XCTAssertGreaterThan(try XCTUnwrap(fields.first).frame.minY, try XCTUnwrap(fields.last).frame.minY)
            row.backgroundStyle = .emphasized
            XCTAssertEqual(row.imageView?.contentTintColor, .alternateSelectedControlTextColor)
            row.backgroundStyle = .normal
            XCTAssertEqual(row.imageView?.contentTintColor, .controlAccentColor)
        }
    }
}

extension MacControlsTests {
    @MainActor
    private func pixels(_ view: NSView, draw: (() -> Void)? = nil) throws -> Data {
        let w = Int(view.bounds.width)
        let h = Int(view.bounds.height)
        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: w * 4, bitsPerPixel: 32))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.clear(view.bounds)
        if let draw { draw() } else { view.draw(view.bounds) }
        return Data(bytes: try XCTUnwrap(bitmap.bitmapData), count: w * h * 4)
    }

    @MainActor
    func testPlaceholderDisappearsWhileEditing() throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 240, height: 60)
        let editor = PromptTextView(frame: frame)
        // Match the compose panel’s TextKit 1 layout path.
        _ = editor.layoutManager
        editor.font = .systemFont(ofSize: 14)
        editor.textContainerInset = NSSize(width: 4, height: 8)
        let empty = try pixels(editor)
        editor.placeholder = "Ask a question"
        XCTAssertNotEqual(try pixels(editor), empty)
        editor.string = "Example"
        let typed = try pixels(editor)
        editor.placeholder = "Different hint"
        XCTAssertEqual(try pixels(editor), typed)
        XCTAssertNotEqual(typed, empty)
    }

    @MainActor
    func testChipAndDestinationHighlights() throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 120, height: 30)
        let chip = ChipButton(frame: frame)
        chip.title = "Context"
        chip.isBordered = false
        XCTAssertGreaterThan(chip.chipWidth, chip.fittingSize.width)
        let normal = try pixels(chip)
        chip.highlight(true)
        XCTAssertNotEqual(try pixels(chip), normal)
        chip.highlight(false)
        XCTAssertEqual(try pixels(chip), normal)
        chip.isBordered = true
        XCTAssertNotEqual(try pixels(chip), normal)

        let row = PopupRowView(frame: frame)
        row.selectionHighlightStyle = .none
        let plain = try pixels(row) { row.drawSelection(in: row.bounds) }
        XCTAssertTrue(plain.allSatisfy { $0 == 0 })
        row.selectionHighlightStyle = .regular
        let selected = try pixels(row) { row.drawSelection(in: row.bounds) }
        XCTAssertNotEqual(selected, plain)
        XCTAssertTrue(selected.prefix(4).allSatisfy { $0 == 0 })
        let surface = PanelSurface(frame: frame)
        XCTAssertNotEqual(try pixels(surface), plain)
    }

    @MainActor
    func testPromptPinsToTopUntilItNeedsScrolling() throws {
        _ = NSApplication.shared
        let clip = TopClipView(frame: NSRect(x: 0, y: 0, width: 120, height: 60))
        clip.documentView = FlippedView(frame: NSRect(x: 0, y: 0, width: 120, height: 300))
        let proposed = clip.bounds.offsetBy(dx: 0, dy: 50)
        XCTAssertEqual(clip.constrainBoundsRect(proposed).minY, 0)
        clip.pinTop = false
        XCTAssertEqual(clip.constrainBoundsRect(proposed).minY, 50)
        XCTAssertEqual(clip.constrainBoundsRect(proposed.offsetBy(dx: 0, dy: 500)).maxY, 300)
        let scroller = ThinScroller(frame: NSRect(x: 0, y: 0, width: 8, height: 180))
        scroller.knobProportion = 0.25
        scroller.isEnabled = true
        let track = try pixels(scroller) { scroller.drawKnobSlot(in: scroller.bounds, highlight: true) }
        XCTAssertTrue(track.allSatisfy { $0 == 0 })
        let start = try pixels(scroller)
        XCTAssertNotEqual(start, track)
        scroller.doubleValue = 1
        XCTAssertNotEqual(try pixels(scroller), start)
    }
}

extension MacControlsTests {
    @MainActor
    func testReplyBlockTextAndListAlignment() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(captureDirs: [], initialFolder: "/fixture", replyPasteboard: { board })
        func label(_ block: MarkdownBlock) throws -> NSTextField {
            let field = try XCTUnwrap(owner.blockView(block) as? NSTextField)
            XCTAssertFalse(field.isSelectable)
            XCTAssertEqual(field.maximumNumberOfLines, 0)
            XCTAssertGreaterThan(field.preferredMaxLayoutWidth, 0)
            return field
        }
        let body = try label(.paragraph("**Bold** *italic* `code` [link](https://example.org)"))
        let text = body.attributedStringValue
        XCTAssertEqual(text.string, "Bold italic code link (https://example.org)")
        func font(_ value: NSAttributedString, _ index: Int = 0) throws -> NSFont {
            try XCTUnwrap(value.attribute(.font, at: index, effectiveRange: nil) as? NSFont)
        }
        XCTAssertTrue(NSFontManager.shared.traits(of: try font(text)).contains(.boldFontMask))
        XCTAssertTrue(NSFontManager.shared.traits(of: try font(text, 5)).contains(.italicFontMask))
        XCTAssertNotNil(text.attribute(.backgroundColor, at: 12, effectiveRange: nil))
        XCTAssertNil(text.attribute(.backgroundColor, at: 0, effectiveRange: nil))
        let title = try label(.heading(level: 1, text: "Title"))
        let subtitle = try label(.heading(level: 3, text: "Subtitle"))
        XCTAssertGreaterThan(
            try font(title.attributedStringValue).pointSize, try font(subtitle.attributedStringValue).pointSize)
        func style(_ marker: String, depth: Int) throws -> NSParagraphStyle {
            let line = try label(.listItem(marker: marker, depth: depth, text: "Body")).attributedStringValue
            XCTAssertEqual(line.string, marker + "\tBody")
            let paragraph = try XCTUnwrap(
                line.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertEqual(paragraph.tabStops.first?.location, paragraph.headIndent)
            XCTAssertGreaterThan(paragraph.headIndent, paragraph.firstLineHeadIndent)
            return paragraph
        }
        let first = try style("1.", depth: 0)
        XCTAssertEqual(try style("12.", depth: 0).headIndent, first.headIndent)
        XCTAssertGreaterThan(try style("123.", depth: 0).headIndent, first.headIndent)
        XCTAssertGreaterThan(try style("•", depth: 1).firstLineHeadIndent, first.firstLineHeadIndent)
    }

    @MainActor
    func testReplyBlockCopyAndHistoryControls() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(captureDirs: [], initialFolder: "/fixture", replyPasteboard: { board })
        defer { withExtendedLifetime(owner) {} }
        let source = "let count = 1\nprint(count)"
        let quote = "A **bold** claim"
        let cases: [(MarkdownBlock, String, String, Bool)] = [
            (.code(language: "swift", text: source), source, source, false),
            (.quote(quote), quote, "A bold claim", true),
        ]
        for (block, original, rendered, hasBar) in cases {
            let box = owner.blockView(block)
            let field = try XCTUnwrap(box.subviews.compactMap { $0 as? NSTextField }.first)
            let button = try XCTUnwrap(box.subviews.compactMap { $0 as? CopyButton }.first)
            XCTAssertEqual(field.stringValue, rendered)
            XCTAssertEqual(box.subviews.contains { $0 is NSBox }, hasBar)
            XCTAssertFalse(field.isSelectable)
            XCTAssertTrue(button.sendAction(button.action, to: button.target))
            XCTAssertEqual(board.string(forType: .string), original)
        }
        let prompt = try XCTUnwrap(owner.blockView(.prompt("Follow up")) as? NSStackView)
        XCTAssertTrue(prompt.arrangedSubviews.first is NSBox)
        XCTAssertEqual((prompt.arrangedSubviews.last as? NSTextField)?.stringValue, "You: Follow up")
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 400))
        _ = owner.installReplyControls(in: content, status: nil)
        let scroll = try XCTUnwrap(content.subviews.compactMap { $0 as? NSScrollView }.first)
        let stack = try XCTUnwrap(scroll.documentView?.subviews.compactMap { $0 as? NSStackView }.first)
        for open in [false, true] {
            let block = MarkdownBlock.fold(turn: 3, summary: "Earlier", open: open)
            let button = try XCTUnwrap(owner.blockView(block) as? FoldButton)
            stack.addArrangedSubview(button)
            XCTAssertEqual(button.turn, 3)
            XCTAssertEqual(button.attributedTitle.string, open ? "▾ Earlier" : "▸ Earlier")
            XCTAssertEqual(button.toolTip, open ? "Hide this reply" : "Show this reply")
            XCTAssertTrue(button.target === owner)
            XCTAssertTrue(button.sendAction(button.action, to: button.target))
            XCTAssertEqual(owner.openTurns.contains(3), !open)
            stack.removeArrangedSubview(button)
            button.removeFromSuperview()
            XCTAssertTrue(button.sendAction(button.action, to: button.target))
            XCTAssertEqual(owner.openTurns.contains(3), !open)
        }
    }
}

extension MacControlsTests {
    @MainActor
    func testStreamingReplyKeepsStableBlocksAndCopiesOnlyLatestTurn() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(captureDirs: [], initialFolder: "/fixture", replyPasteboard: { board })
        defer { withExtendedLifetime(owner) {} }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 400))
        let status = NSTextField(labelWithString: "")
        content.addSubview(status)
        let now = Date()
        owner.beginMirror(
            .init(
                threadID: "fixture", url: URL(string: "https://example.org"), toThread: true,
                since: "", prompt: "Next", started: now, shown: now, typed: "Next",
                turns: [MirrorTurn(prompt: "First", markdown: "Old answer")]))
        let copy = owner.installReplyControls(in: content, status: status)
        let scroll = try XCTUnwrap(content.subviews.compactMap { $0 as? NSScrollView }.first)
        let stack = try XCTUnwrap(scroll.documentView?.subviews.compactMap { $0 as? NSStackView }.first)
        let buttons = content.subviews.compactMap { $0 as? NSButton }
        let settle = try XCTUnwrap(buttons.first { $0.title == "Settle" })
        let open = try XCTUnwrap(buttons.first { $0.title == "Open in T3" })
        board.setString("untouched", forType: .string)
        XCTAssertTrue(copy.sendAction(copy.action, to: copy.target))
        XCTAssertEqual(board.string(forType: .string), "untouched")
        func update(_ phase: ReplyPhase, _ text: String, _ message: String) {
            owner.updateReply(
                ReplyView(phase: phase, markdown: text, status: message, polling: phase == .working, offersOpen: false))
        }
        update(.waiting, "", "Waiting")
        XCTAssertTrue(status.stringValue.hasSuffix(" Waiting"))
        update(.stopped, "", "Stopped")
        XCTAssertTrue(status.stringValue.hasSuffix(" Stopped"))
        update(.working, "", "Working")
        XCTAssertTrue(copy.isHidden && settle.isHidden && open.isHidden)
        let ticker = try XCTUnwrap(stack.arrangedSubviews.last as? ActivityView)
        let fold = try XCTUnwrap(stack.arrangedSubviews.first as? FoldButton)
        update(.working, "# Result\n\nPartial", "Working")
        XCTAssertFalse(copy.isHidden)
        XCTAssertTrue(stack.arrangedSubviews.last === ticker)
        let heading = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(heading.stringValue, "Result")
        let final = "# Result\n\n**Complete**"
        update(.done, final, "Done")
        update(.done, final, "Done")
        XCTAssertEqual(status.stringValue, "Done")
        XCTAssertNil(ticker.superview)
        XCTAssertTrue(stack.arrangedSubviews.first === fold)
        XCTAssertTrue(stack.arrangedSubviews.contains { $0 === heading })
        XCTAssertEqual((stack.arrangedSubviews.last as? NSTextField)?.stringValue, "Complete")
        XCTAssertFalse(open.isHidden || copy.isHidden || settle.isHidden)
        XCTAssertLessThanOrEqual(status.frame.maxX, open.frame.minX)
        XCTAssertLessThanOrEqual(open.frame.maxX, copy.frame.minX)
        XCTAssertLessThanOrEqual(copy.frame.maxX, settle.frame.minX)
        XCTAssertTrue(fold.sendAction(fold.action, to: fold.target))
        XCTAssertTrue(stack.arrangedSubviews.contains { ($0 as? NSTextField)?.stringValue == "Old answer" })
        XCTAssertTrue(copy.sendAction(copy.action, to: copy.target))
        XCTAssertEqual(copy.title, "Copied")
        XCTAssertEqual(board.string(forType: .string), final)
    }
}

extension MacControlsTests {
    @MainActor
    func testFollowUpIgnoresLatePollAndKeepsLastKnownAnchor() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(captureDirs: [], initialFolder: "/fixture", replyPasteboard: { board })
        defer { withExtendedLifetime(owner) {} }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 400))
        let status = NSTextField(labelWithString: "")
        content.addSubview(status)
        let field = PromptTextView(frame: .zero)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let start = MirrorStart(threadID: "fixture", url: nil)
        let link = try XCTUnwrap(URL(string: "https://example.org/thread"))
        func follow(_ next: MirrorStart) -> Bool {
            owner.beginFollowUp(next, typed: "Again", prompt: "Again", started: now, shown: now, field: field)
        }
        XCTAssertFalse(follow(start))
        XCTAssertFalse(owner.applyMirrorPoll(nil, generation: owner.mirrorGen, now: now))
        owner.beginMirror(
            .init(
                threadID: start.threadID, url: link, toThread: false,
                since: "", prompt: "First", started: now, shown: now, typed: "First", turns: []))
        let copy = owner.installReplyControls(in: content, status: status)
        let gen = owner.mirrorGen
        let anchor = ReplyAnchor(id: "one", at: "2023-11-14T22:13:20Z")
        let done = ReplySnapshot(
            runStatus: "completed",
            items: [
                ReplyItem(type: "assistant_message", status: "completed", text: "Answer")
            ], anchor: anchor)
        XCTAssertTrue(owner.applyMirrorPoll(done, generation: gen, now: now))
        XCTAssertFalse(copy.isHidden)
        XCTAssertEqual(owner.mirror?.anchor, anchor)
        XCTAssertFalse(
            owner.applyMirrorPoll(done, generation: gen, now: now.addingTimeInterval(mirrorSettleSeconds + 1)))
        field.string = "Again"
        field.isEditable = false
        XCTAssertTrue(follow(start))
        XCTAssertEqual(field.string, "")
        XCTAssertTrue(field.isEditable)
        XCTAssertEqual(field.placeholder, "Type a follow-up")
        XCTAssertTrue(copy.isHidden)
        XCTAssertEqual(owner.mirror?.turns, [MirrorTurn(prompt: "First", markdown: "Answer")])
        XCTAssertEqual(owner.mirror?.url, link)
        XCTAssertEqual(owner.mirror?.after, anchor)
        XCTAssertNil(owner.mirror?.anchor)
        XCTAssertNil(owner.mirror?.steadySince)
        XCTAssertEqual(owner.mirror?.since, mirrorSince(sendStarted: now))
        XCTAssertEqual(owner.mirror?.toThread, true)
        XCTAssertFalse(owner.applyMirrorPoll(done, generation: gen, now: now))
        XCTAssertTrue(copy.isHidden)
        XCTAssertNil(owner.mirror?.anchor)
        let nextLink = try XCTUnwrap(URL(string: "https://example.org/updated"))
        XCTAssertTrue(follow(MirrorStart(threadID: start.threadID, url: nextLink)))
        XCTAssertEqual(owner.mirror?.url, nextLink)
        XCTAssertEqual(owner.mirror?.after, anchor)
        XCTAssertEqual(owner.mirror?.turns.last, MirrorTurn(prompt: "Again", markdown: ""))
        let latest = ReplyAnchor(id: "three", at: "2023-11-14T22:13:22Z")
        let reply = ReplySnapshot(
            runStatus: "completed",
            items: [
                ReplyItem(type: "assistant_message", status: "completed", text: "New answer")
            ], anchor: latest)
        XCTAssertTrue(owner.applyMirrorPoll(reply, generation: owner.mirrorGen, now: now))
        XCTAssertFalse(owner.applyMirrorPoll(done, generation: gen, now: now))
        XCTAssertEqual(owner.mirror?.anchor, latest)
        XCTAssertFalse(copy.isHidden)
        XCTAssertTrue(copy.sendAction(copy.action, to: copy.target))
        XCTAssertEqual(board.string(forType: .string), "New answer")
    }
}

extension MacControlsTests {
    @MainActor
    func testFailureButtonsUsePrivateClipboardAndRouteThreadLinks() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let app = URL(fileURLWithPath: "/fixture/T3.app")
        var installed: URL?
        var launches: [URL] = []
        var destinations: [URL] = []
        var handlers: [URL?] = []
        let workspace = Controller.ReplyWorkspace(
            t3Application: { installed },
            launch: { launches.append($0) },
            open: { url, handler in
                destinations.append(url)
                handlers.append(handler)
            })
        let owner = Controller(
            captureDirs: [], initialFolder: "/fixture", replyPasteboard: { board },
            replyWorkspace: workspace)
        defer { withExtendedLifetime(owner) {} }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 400))
        let status = NSTextField(labelWithString: "Send failed")
        content.addSubview(status)
        _ = owner.installReplyControls(in: content, status: status)
        let open = try XCTUnwrap(content.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Open in T3" })
        func failure(_ output: String) throws -> ChipButton {
            owner.showFailureAction(sendFailure(output: output), output: output)
            let buttons = content.subviews.compactMap { $0 as? ChipButton }
            XCTAssertEqual(buttons.count, 1)
            let button = try XCTUnwrap(buttons.first)
            XCTAssertEqual(button.toolTip, output)
            XCTAssertTrue(button.target === owner)
            XCTAssertTrue(button.acceptsFirstResponder)
            XCTAssertGreaterThan(button.frame.minX, status.frame.maxX)
            return button
        }
        let raw = "Model unavailable.\nDetails"
        let copy = try failure(raw)
        XCTAssertEqual(copy.title, "Copy error")
        board.setString("untouched", forType: .string)
        for code: UInt16 in [51, 117, 124, 48, 0] {
            copy.keyDown(with: try key(code))
            XCTAssertEqual(board.string(forType: .string), "untouched")
            XCTAssertTrue(copy.superview === content)
        }
        copy.keyDown(with: try key(49))
        XCTAssertEqual(board.string(forType: .string), raw)
        XCTAssertNil(copy.superview)
        XCTAssertTrue(status.stringValue.contains("Error copied"))

        let settings = try failure(accessibilityFailure)
        XCTAssertEqual(settings.title, "Open Settings")
        XCTAssertTrue(copy.sendAction(copy.action, to: copy.target))
        copy.keyDown(with: try key(49))
        XCTAssertTrue(destinations.isEmpty)
        XCTAssertTrue(settings.superview === content)
        XCTAssertTrue(settings.sendAction(settings.action, to: settings.target))
        XCTAssertEqual(
            destinations.first?.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        XCTAssertEqual(handlers, [nil])
        let launch = try failure("connection refused")
        XCTAssertTrue(launch.sendAction(launch.action, to: launch.target))
        XCTAssertTrue(launches.isEmpty)
        XCTAssertTrue(launch.superview === content)
        installed = app
        XCTAssertTrue(launch.sendAction(launch.action, to: launch.target))
        XCTAssertEqual(launches, [app])
        XCTAssertNil(launch.superview)

        let link = try XCTUnwrap(URL(string: "https://example.org/thread"))
        let now = Date()
        owner.beginMirror(
            .init(
                threadID: "fixture", url: link, toThread: true, since: "", prompt: "Hi",
                started: now, shown: now, typed: "Hi", turns: []))
        owner.updateReply(ReplyView(phase: .done, markdown: "Answer", status: "Done", polling: false, offersOpen: true))
        XCTAssertFalse(open.isHidden)
        let retry = try failure("T3 not running")
        XCTAssertTrue(open.isHidden)
        XCTAssertTrue(retry.sendAction(retry.action, to: retry.target))
        XCTAssertFalse(open.isHidden)
        XCTAssertEqual(launches, [app])
        installed = nil
        XCTAssertTrue(open.sendAction(open.action, to: open.target))
        XCTAssertEqual(Array(destinations.dropFirst()), [link, link])
        XCTAssertEqual(handlers, [nil, app, nil])
        let oldCopy = try XCTUnwrap(content.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Copy" })
        _ = owner.installReplyControls(in: content, status: status)
        board.setString("unchanged", forType: .string)
        XCTAssertTrue(oldCopy.sendAction(oldCopy.action, to: oldCopy.target))
        XCTAssertTrue(open.sendAction(open.action, to: open.target))
        XCTAssertEqual(board.string(forType: .string), "unchanged")
        XCTAssertEqual(handlers, [nil, app, nil])
    }
}

extension MacControlsTests {
    @MainActor
    func testSettleRefusalRetryAndLateCompletion() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var requests: [[String]] = []
        var replies: [Controller.SettleCompletion] = []
        var resets = 0
        let owner = Controller(
            captureDirs: [], initialFolder: "/fixture", replyPasteboard: { board },
            resetFolder: {
                resets += 1
                return "/fixture"
            },
            settleDispatch: { args, reply in
                requests.append(args)
                replies.append(reply)
            })
        defer { withExtendedLifetime(owner) {} }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 400))
        let status = NSTextField(labelWithString: "")
        content.addSubview(status)
        func present(_ thread: String) throws -> NSButton {
            let now = Date()
            owner.beginMirror(
                .init(
                    threadID: thread, url: nil, toThread: true, since: "",
                    prompt: "Question", started: now, shown: now, typed: "Question", turns: []))
            _ = owner.installReplyControls(in: content, status: status)
            owner.updateReply(
                ReplyView(phase: .done, markdown: "Reply", status: "Done", polling: false, offersOpen: false))
            return try XCTUnwrap(content.subviews.compactMap { $0 as? NSButton }.last { $0.title == "Settle" })
        }
        let first = try present("first")
        let oldClose = owner.installCloseButton(in: content, top: 400)
        XCTAssertFalse(first.isHidden)
        XCTAssertTrue(first.sendAction(first.action, to: first.target))
        XCTAssertTrue(first.isHidden)
        XCTAssertEqual(status.stringValue, "Settling…")
        XCTAssertTrue(first.sendAction(first.action, to: first.target))
        XCTAssertEqual(requests, [["--thread", "first", "--settle"]])
        let refusal = #"{"message":"Thread is still running."}"#
        try XCTUnwrap(replies.first)(false, refusal)
        XCTAssertEqual(status.toolTip, refusal)
        XCTAssertTrue(status.stringValue.hasSuffix("Could not settle: Thread is still running."))
        XCTAssertFalse(first.isHidden)
        XCTAssertTrue(first.sendAction(first.action, to: first.target))
        XCTAssertNil(status.toolTip)
        XCTAssertEqual(replies.count, 2)
        let delayed = try XCTUnwrap(replies.last)
        owner.closeMirror()
        XCTAssertNil(owner.mirror)
        XCTAssertEqual(resets, 1)
        for view in content.subviews where view !== status { view.removeFromSuperview() }
        let second = try present("second")
        _ = owner.installCloseButton(in: content, top: 400)
        XCTAssertTrue(oldClose.sendAction(oldClose.action, to: oldClose.target))
        XCTAssertEqual(owner.mirror?.threadID, "second")
        XCTAssertEqual(resets, 1)
        XCTAssertTrue(first.sendAction(first.action, to: first.target))
        XCTAssertEqual(requests.count, 2)
        XCTAssertFalse(second.isHidden)
        XCTAssertTrue(second.sendAction(second.action, to: second.target))
        delayed(true, "")
        XCTAssertEqual(owner.mirror?.threadID, "second")
        XCTAssertEqual(resets, 1)
        XCTAssertTrue(second.isHidden)
        XCTAssertEqual(requests.last, ["--thread", "second", "--settle"])
        try XCTUnwrap(replies.last)(true, "")
        XCTAssertNil(owner.mirror)
        XCTAssertEqual(resets, 2)
        XCTAssertTrue(second.sendAction(second.action, to: second.target))
        XCTAssertEqual(requests.count, 3)
        let activeClose = owner.installCloseButton(in: content, top: 400)
        XCTAssertTrue(activeClose.sendAction(activeClose.action, to: activeClose.target))
        XCTAssertEqual(resets, 3)
    }
}

extension MacControlsTests {
    @MainActor
    func testOffscreenContextChipsRespectSendLockAndKeyboardRemoval() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let url = root.appendingPathComponent("capture.png")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path })
        defer { owner.closeMirror() }
        let (panel, field) = owner.buildPromptPanel(
            capture: url, anchor: NSRect(x: 700, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .clipboard,
            modelConfiguration: nil
        ) { _ in }
        panel.keyable = false
        let content = try XCTUnwrap(panel.contentView)
        func chips() -> [ChipButton] { content.subviews.compactMap { $0 as? ChipButton } }
        let context = CaptureContext(
            appName: "Editor", windowTitle: "Note.txt", url: "https://example.org/notes",
            file: "/tmp/Note.txt", element: "Save", windowShot: url)
        let images = [root.appendingPathComponent("two.png"), root.appendingPathComponent("three.png")]
        field.isEditable = false
        owner.replaceAttachments(context: context, images: images)
        let locked = chips()
        XCTAssertEqual(locked.count, 7)
        XCTAssertTrue(locked.allSatisfy { !$0.isEnabled && !$0.acceptsFirstResponder })
        let last = try XCTUnwrap(locked.last)
        last.keyDown(with: try key(51))
        XCTAssertEqual(chips().count, locked.count)
        owner.removeExtra(at: 0, matching: images[0])
        XCTAssertEqual(chips().count, locked.count)
        field.isEditable = true
        owner.removeExtra(at: 0, matching: images[1])
        XCTAssertEqual(chips().count, locked.count)
        owner.replaceAttachments(context: context, images: images)
        XCTAssertTrue(locked.allSatisfy { $0.superview == nil })
        let staleFile = try XCTUnwrap(chips().first { $0.identifier?.rawValue == "file+title" })
        let stale = try XCTUnwrap(chips().last)
        owner.replaceAttachments(context: context, images: images)
        stale.keyDown(with: try key(51))
        XCTAssertTrue(staleFile.sendAction(staleFile.action, to: staleFile.target))
        let active = chips()
        XCTAssertEqual(active.count, 7)
        XCTAssertTrue(active.allSatisfy { $0.isEnabled && $0.frame.width > 0 && $0.frame.maxX <= content.bounds.width })
        XCTAssertEqual(active.suffix(2).map(\.tag), [0, 1])
        XCTAssertEqual(active.last?.accessibilityLabel(), "Capture 3. Space to show, Delete to remove")
        let file = try XCTUnwrap(active.first { $0.identifier?.rawValue == "file+title" })
        XCTAssertTrue(file.toolTip?.contains("Window title: Note.txt") == true)
        XCTAssertTrue(panel.makeFirstResponder(file))
        file.keyDown(with: try key(51))
        XCTAssertEqual(chips().count, 6)
        XCTAssertTrue(panel.firstResponder === chips().first { $0.identifier?.rawValue == "element" })
        XCTAssertFalse(chips().contains { $0.identifier?.rawValue == "title" })
        let whole = try XCTUnwrap(chips().first { $0.identifier?.rawValue == "windowShot" })
        XCTAssertTrue(panel.makeFirstResponder(whole))
        whole.keyDown(with: try key(117))
        XCTAssertEqual(chips().count, 5)
        let second = try XCTUnwrap(chips().first { $0.accessibilityLabel()?.hasPrefix("Capture 2.") == true })
        XCTAssertTrue(panel.makeFirstResponder(second))
        second.keyDown(with: try key(51))
        XCTAssertEqual(chips().count, 4)
        XCTAssertEqual(chips().last?.tag, 0)
        XCTAssertEqual(chips().last?.accessibilityLabel(), "Capture 2. Space to show, Delete to remove")
        owner.removeExtra(at: 0, matching: images[1])
        XCTAssertEqual(chips().count, 3)
        owner.replaceAttachments(context: CaptureContext(), images: [])
        XCTAssertTrue(chips().isEmpty)
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(panel.isKeyWindow)
    }
}

extension MacControlsTests {
    @MainActor
    func testProjectChooserKeepsSelectionOrderAndRespectsStartFolderSettings() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let config = Config(environment: [:], home: root)
        let suite = "ShotPromptTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folders = ["First", "Second", "Other"].map { root.appendingPathComponent($0) }
        for url in folders { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        XCTAssertTrue(recentFolders(in: defaults).isEmpty)
        defaults.set([folders[1].path, folders[2].path], forKey: recentFoldersKey)
        let selected = chooseProjectFolders(defaults: defaults) { panel in
            XCTAssertTrue(panel.canChooseDirectories)
            XCTAssertFalse(panel.canChooseFiles)
            XCTAssertTrue(panel.allowsMultipleSelection)
            XCTAssertEqual(panel.prompt, "Add")
            return Array(folders.prefix(2))
        }
        XCTAssertEqual(selected, folders.prefix(2).map(\.path))
        XCTAssertTrue(chooseProjectFolders(defaults: defaults, present: { _ in [] }).isEmpty)
        let paths = folders.map { ($0.path as NSString).standardizingPath }
        XCTAssertEqual(recentFolders(in: defaults), paths)
        XCTAssertEqual(allProjects(configuration: config, defaults: defaults).map(\.root), paths)
        XCTAssertEqual(defaultFolder(configuration: config, defaults: defaults), paths[0])
        defaults.set(0, forKey: lastTargetMinutesKey)
        XCTAssertEqual(defaultFolder(configuration: config, defaults: defaults), root.path)
        let override = Config(environment: ["SHOT_PROMPT_CWD": paths[2]], home: root)
        XCTAssertEqual(defaultFolder(configuration: override, defaults: defaults), paths[2])
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.t3Database))
    }

    @MainActor
    func testPromptPanelRoutesSettleAndSelectAllToLocalEditor() throws {
        _ = NSApplication.shared
        let panel = PromptPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        defer { panel.contentView = nil }
        let editor = NSTextView(frame: panel.contentView!.bounds)
        editor.string = "draft"
        panel.contentView?.addSubview(editor)
        XCTAssertTrue(panel.makeFirstResponder(editor))
        func shortcut(_ text: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: modifiers,
                    timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        var settled = 0
        panel.onSettleKey = {
            settled += 1
            return true
        }
        XCTAssertTrue(panel.performKeyEquivalent(with: try shortcut("S", 1, [.command, .shift])))
        XCTAssertTrue(panel.performKeyEquivalent(with: try shortcut("س", 1, [.command, .shift])))
        XCTAssertEqual(settled, 2)
        XCTAssertTrue(panel.performKeyEquivalent(with: try shortcut("a", 0, .command)))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 5))
        XCTAssertFalse(panel.performKeyEquivalent(with: try shortcut("s", 1, [])))
        XCTAssertEqual(settled, 2)
        panel.onSettleKey = { false }
        XCTAssertFalse(panel.performKeyEquivalent(with: try shortcut("S", 1, [.command, .shift])))
        panel.onSettleKey = nil
        XCTAssertFalse(panel.performKeyEquivalent(with: try shortcut("S", 1, [.command, .shift])))
        XCTAssertFalse(panel.isVisible)
    }
}

// Intercept attachment so neither the icon nor the glow enters the window list.
private final class OffscreenCapturePanel: NSPanel {
    var shown = true
    var attached: NSWindow?
    override var isVisible: Bool { shown }
    override func addChildWindow(_ childWin: NSWindow, ordered place: NSWindow.OrderingMode) {
        XCTAssertEqual(place, .below)
        attached = childWin
    }
    override func removeChildWindow(_ childWin: NSWindow) {
        XCTAssertTrue(childWin === attached)
        attached = nil
    }
}

extension MacControlsTests {
    @MainActor
    func testCaptureBounceAndGlowFollowTheVisibleBounds() throws {
        _ = NSApplication.shared
        for room in [28, 29] {
            let panel = OffscreenCapturePanel(
                contentRect: NSRect(x: 100, y: 150, width: 80, height: 80),
                styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
            let rest = panel.frame
            let screen = NSRect(x: 0, y: 0, width: 600, height: rest.maxY + CGFloat(room))
            let time = OSAllocatedUnfairLock(initialState: 0.0)
            let timer = captureTimer(panel, visible: screen) { time.withLock { $0 } }
            defer { timer.invalidate() }
            let glow = try XCTUnwrap(panel.attached)
            XCTAssertFalse(glow.isVisible)
            XCTAssertTrue(glow.ignoresMouseEvents)
            XCTAssertFalse(glow.hasShadow)
            XCTAssertEqual(glow.frame, rest.insetBy(dx: -28, dy: -28))
            XCTAssertEqual(glow.constrainFrameRect(glow.frame, to: nil), glow.frame)
            XCTAssertEqual(glow.alphaValue, 0)
            for (phase, rise) in [(0.22, 29), (0.61, 12), (0.89, 4), (1.0, 0), (1.5, 0)] {
                time.withLock { $0 = phase * 0.8 }
                timer.fire()
                XCTAssertEqual(panel.frame.minY, rest.minY + CGFloat(room == 29 ? rise : -rise))
                XCTAssertEqual(panel.frame.minX, rest.minX)
                XCTAssertEqual(glow.alphaValue, pow(sin(.pi * phase), 2), accuracy: 0.01)
            }
            time.withLock { $0 = 1.6 }
            timer.fire()
            XCTAssertFalse(timer.isValid)
            XCTAssertNil(panel.attached)
            XCTAssertFalse(glow.isVisible)
        }
    }

    @MainActor
    func testInterruptedBounceDetachesAndOnlyRestoresAVisibleIcon() throws {
        _ = NSApplication.shared
        for hidden in [true, false] {
            let panel = OffscreenCapturePanel(
                contentRect: NSRect(x: 50, y: 60, width: 80, height: 80),
                styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
            let rest = panel.frame
            let timer = captureTimer(panel, visible: rest) { 0 }
            let displaced = NSPoint(x: rest.minX, y: rest.minY - 12)
            panel.setFrameOrigin(displaced)
            if hidden { panel.shown = false } else { panel.alphaValue = 0 }
            timer.fire()
            XCTAssertFalse(timer.isValid)
            XCTAssertNil(panel.attached)
            XCTAssertEqual(panel.frame.origin, hidden ? displaced : rest.origin)
        }
    }
}

extension MacControlsTests {
    func testOffscreenDictationOnlyChecksActiveInputsInTheReturnedProcessList() {
        enum Scenario: CaseIterable {
            case sizeFailed, empty, badSize, readFailed, partial, tooLarge, shrank, unrelated, dictating
        }
        for scenario in Scenario.allCases {
            let ids: [AudioObjectID] = [101, 102, 103, 104, 105]
            var inputs: [AudioObjectID] = []
            var bundles: [AudioObjectID] = []
            let detected = Controller.dictationMicLive(
                dataSize: { object, address, _, _, size in
                    XCTAssertEqual(object, AudioObjectID(kAudioObjectSystemObject))
                    XCTAssertEqual(address.pointee.mSelector, kAudioHardwarePropertyProcessObjectList)
                    size.pointee = scenario == .empty ? 0 : UInt32(ids.count * MemoryLayout<AudioObjectID>.stride)
                    if scenario == .badSize { size.pointee -= 1 }
                    return scenario == .sizeFailed ? -1 : noErr
                },
                read: { object, address, _, _, size, output in
                    XCTAssertEqual(address.pointee.mScope, kAudioObjectPropertyScopeGlobal)
                    XCTAssertEqual(address.pointee.mElement, kAudioObjectPropertyElementMain)
                    switch address.pointee.mSelector {
                    case kAudioHardwarePropertyProcessObjectList:
                        XCTAssertEqual(object, AudioObjectID(kAudioObjectSystemObject))
                        if scenario == .readFailed { return -1 }
                        let count = scenario == .shrank ? 2 : ids.count
                        let bytes = UInt32(count * MemoryLayout<AudioObjectID>.stride)
                        guard bytes <= size.pointee else {
                            XCTFail("Unexpected read after invalid process list size")
                            return -1
                        }
                        size.pointee = bytes
                        output.copyMemory(from: ids, byteCount: Int(size.pointee))
                        if scenario == .partial { size.pointee -= 1 }
                        if scenario == .tooLarge { size.pointee += UInt32(MemoryLayout<AudioObjectID>.stride) }
                    case kAudioProcessPropertyIsRunningInput:
                        inputs.append(object)
                        if object == 101 { return -1 }
                        output.storeBytes(of: UInt32(object == 102 ? 0 : 1), as: UInt32.self)
                    case kAudioProcessPropertyBundleID:
                        bundles.append(object)
                        if object == 103 { return -1 }
                        let name = object == 104 && scenario == .dictating ? "com.electron.wispr-flow" : "fixture.other"
                        output.assumingMemoryBound(to: Unmanaged<CFString>?.self).pointee = .passRetained(
                            name as CFString)
                    default:
                        XCTFail("Unexpected audio property")
                        return -1
                    }
                    return noErr
                })
            XCTAssertEqual(detected, scenario == .dictating)
            switch scenario {
            case .sizeFailed, .empty, .badSize, .readFailed, .partial, .tooLarge:
                XCTAssertTrue(inputs.isEmpty)
                XCTAssertTrue(bundles.isEmpty)
            case .shrank:
                XCTAssertEqual(inputs, [101, 102])
                XCTAssertTrue(bundles.isEmpty)
            case .unrelated:
                XCTAssertEqual(inputs, ids)
                XCTAssertEqual(bundles, [103, 104, 105])
            case .dictating:
                XCTAssertEqual(inputs, [101, 102, 103, 104])
                XCTAssertEqual(bundles, [103, 104])
            }
        }
    }
}
