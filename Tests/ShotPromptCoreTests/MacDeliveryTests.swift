import AppKit
import Carbon.HIToolbox
import ShotPromptCore
import XCTest

@testable import ShotPrompt

extension T3PasteTests {
    @MainActor
    func testClipboardPreservesOrderAndAttachesPromptOnlyOnce() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let dir = try makeTempDir(self)
        let bad = dir.appendingPathComponent("invalid.png")
        let first = dir.appendingPathComponent("first.png")
        let last = dir.appendingPathComponent("last.jpg")
        try Data("invalid".utf8).write(to: bad)
        writeImage(.png, to: first)
        writeImage(.jpeg, to: last, width: 8)
        board.clearContents()
        XCTAssertTrue(board.setString("original", forType: .string))
        XCTAssertFalse(copyToClipboard(images: [bad], prompt: "ignored", pasteboard: board))
        XCTAssertEqual(board.string(forType: .string), "original")

        let prompt = "Compare\nthese captures"
        XCTAssertTrue(copyToClipboard(images: [bad, first, last], prompt: prompt, pasteboard: board))
        let items = try XCTUnwrap(board.pasteboardItems)
        XCTAssertEqual(items.count, 2)
        let a = try XCTUnwrap(items.first)
        let b = try XCTUnwrap(items.last)
        XCTAssertEqual(a.string(forType: .string), prompt)
        XCTAssertNil(b.string(forType: .string))
        XCTAssertEqual(a.data(forType: .png), try Data(contentsOf: first))
        let converted = try XCTUnwrap(b.data(forType: .png))
        XCTAssertEqual(size(of: converted).width, 8)
        XCTAssertEqual(size(of: converted).type, "public.png")
    }
}

final class TraceTests: XCTestCase {
    @MainActor
    func testDisabledTraceWritesNothingAndSkipsClock() throws {
        let pipe = Pipe()
        let output = pipe.fileHandleForWriting
        trace("now", enabled: false, output: output)
        traceWhenIdle("later", enabled: false, output: output)
        var drained = false
        DispatchQueue.main.async { drained = true }
        spin(until: { drained })
        try output.close()
        XCTAssertTrue(pipe.fileHandleForReading.readDataToEndOfFile().isEmpty)
        XCTAssertNil(
            watchHitches(
                enabled: false,
                clock: {
                    XCTFail("Read a disabled clock")
                    return 0
                }))
    }

    @MainActor
    func testIdleTraceWaitsForCurrentWork() throws {
        let pipe = Pipe()
        let output = pipe.fileHandleForWriting
        traceWhenIdle("idle", enabled: true, output: output)
        trace("busy", enabled: true, output: output)
        var drained = false
        DispatchQueue.main.async { drained = true }
        spin(until: { drained })
        try output.close()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(text.split(separator: "\n").map { $0.split(separator: " ").last }, ["busy", "idle"])
    }

    @MainActor
    func testOnlyLongGapsAreReportedAndEachTickResetsTheClock() throws {
        let pipe = Pipe()
        let output = pipe.fileHandleForWriting
        var now: CFTimeInterval = 0
        let timer = try XCTUnwrap(watchHitches(enabled: true, clock: { now }, output: output))
        XCTAssertEqual(timer.timeInterval, 0.008, accuracy: 0.000001)
        for instant in [0.020, 0.050, 0.059, 0.075, 0.100] {
            now = instant
            timer.fire()
        }
        timer.invalidate()
        try output.close()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        XCTAssertEqual(
            lines.map { $0.split(separator: " ").suffix(2).joined(separator: " ") }, ["hitch 30.0", "hitch 25.0"])
        for line in lines {
            XCTAssertTrue(line.hasPrefix("trace "))
            XCTAssertNotNil(Double(line.split(separator: " ").dropFirst().first ?? ""))
        }
    }
}

func isolatedDelivery(_ root: URL, configuration: Config? = nil) -> Controller.DeliveryServices {
    Controller.DeliveryServices(
        configuration: configuration ?? Config(environment: ["SHOT_PROMPT_DISPATCH": "/bin/echo"], home: root),
        staging: root.appendingPathComponent("staging"),
        copy: { _, _ in
            XCTFail("Unexpected clipboard access")
            return false
        },
        canPaste: {
            XCTFail("Unexpected permission check")
            return false
        },
        application: { _ in
            XCTFail("Unexpected app lookup")
            return nil
        },
        paste: { _, _, _ in XCTFail("Unexpected chat paste") },
        executable: { _ in
            XCTFail("Unexpected CLI lookup")
            return nil
        },
        openTerminal: { _ in
            XCTFail("Unexpected terminal launch")
            return false
        })
}

extension T3PasteTests {
    @MainActor
    func testDirectDeliveryUsesOriginalCapturesAndNeverStages() throws {
        let root = try makeTempDir(self)
        let image = root.appendingPathComponent("test capture.png")
        writeImage(.png, to: image)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var services = isolatedDelivery(root)
        services.copy = { copyToClipboard(images: $0, prompt: $1, pasteboard: board) }
        let result = Controller.deliver(
            .clipboard, prompt: "hello", images: [image], cwd: root.path, thread: nil, services: services)
        XCTAssertTrue(result.ok)
        XCTAssertEqual(board.string(forType: .string), "hello")
        XCTAssertEqual(board.data(forType: .png), try Data(contentsOf: image))
        let missing = Controller.deliver(
            .clipboard, prompt: "lost", images: [], cwd: root.path, thread: nil, services: services)
        XCTAssertFalse(missing.ok)
        XCTAssertEqual(missing.output, "cannot read the screenshot")
        XCTAssertEqual(board.string(forType: .string), "hello")
        let dispatched = Controller.deliver(
            .command, prompt: "explain this", images: [image], cwd: root.path, thread: "abc", threadEnvironment: "peer",
            services: services)
        XCTAssertTrue(dispatched.ok)
        XCTAssertEqual(
            dispatched.output, "--thread abc --environment peer --cwd \(root.path) --image \(image.path) explain this")
        XCTAssertFalse(FileManager.default.fileExists(atPath: services.staging.path))
    }

    func testChatDeliveryChecksPermissionBeforeStagingAndPreservesImageOrder() throws {
        let root = try makeTempDir(self)
        var services = isolatedDelivery(root)
        let first = root.appendingPathComponent("first.png")
        let second = root.appendingPathComponent("second.jpg")
        writeImage(.png, to: first)
        writeImage(.jpeg, to: second, width: 10)
        func send(_ target: Target) -> (ok: Bool, output: String) {
            Controller.deliver(
                target, prompt: "compare", images: [first, second], cwd: root.path, thread: nil, services: services)
        }
        services.canPaste = { false }
        let denied = send(.chatGPT)
        XCTAssertFalse(denied.ok)
        XCTAssertEqual(denied.output, accessibilityFailure)
        XCTAssertFalse(FileManager.default.fileExists(atPath: services.staging.path))
        services.canPaste = { true }
        services.application = { _ in nil }
        let absent = send(.claudeApp)
        XCTAssertFalse(absent.ok)
        XCTAssertEqual(absent.output, Target.claudeApp.title + " is not installed")
        let app = root.appendingPathComponent("Fixture.app")
        services.application = { target in
            XCTAssertEqual(target, .chatGPT)
            return app
        }
        var copied: [URL] = []
        services.paste = { images, prompt, destination in
            XCTAssertEqual(destination, app)
            XCTAssertEqual(prompt, "compare")
            copied = images
        }
        XCTAssertTrue(send(.chatGPT).ok)
        XCTAssertEqual(copied.map(\.lastPathComponent), ["shot-1.png", "shot-2.jpg"])
        XCTAssertEqual(
            try copied.map { try Data(contentsOf: $0) }, try [first, second].map { try Data(contentsOf: $0) })
        XCTAssertEqual(
            copied.first?.deletingLastPathComponent().deletingLastPathComponent().path, services.staging.path)
    }

    func testTerminalDeliveryWritesExecutableScriptAndPropagatesFailures() throws {
        let root = try makeTempDir(self)
        var services = isolatedDelivery(root)
        let image = root.appendingPathComponent("capture.png")
        func send(_ target: Target) -> (ok: Bool, output: String) {
            Controller.deliver(
                target, prompt: "what's here?", images: [image], cwd: root.path, thread: nil, services: services)
        }
        let missing = send(.codex)
        XCTAssertFalse(missing.ok)
        XCTAssertFalse(missing.output.isEmpty)
        writeImage(.png, to: image)
        services.executable = { "/fixture bin/" + $0 }
        var scripts: [URL] = []
        services.openTerminal = {
            scripts.append($0)
            return scripts.count > 1
        }
        for target in [Target.codex, .claudeCode, .cursorAgent] {
            let result = send(target)
            XCTAssertEqual(result.ok, target != .codex)
            XCTAssertEqual(result.output, target == .codex ? "could not open a terminal" : "")
            let script = try XCTUnwrap(scripts.last)
            XCTAssertEqual(script.lastPathComponent, "ShotPrompt.command")
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: script.path))
            let staged = script.deletingLastPathComponent().appendingPathComponent("shot-1.png")
            XCTAssertEqual(try Data(contentsOf: staged), try Data(contentsOf: image))
            let executable = try XCTUnwrap(target.executable)
            XCTAssertEqual(
                try String(contentsOf: script, encoding: .utf8),
                terminalScript(
                    target, executable: "/fixture bin/" + executable, prompt: "what's here?", images: [staged],
                    cwd: root.path))
        }
        XCTAssertEqual(Set(scripts).count, 3)
    }
}

extension T3PasteTests {
    @MainActor
    func testChatOpeningRequiresBothPermissionAndAnAppBeforeSchedulingKeys() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = try makeTempDir(self).appendingPathComponent("capture.png")
        writeImage(.png, to: image)
        let png = try Data(contentsOf: image)
        for trusted in [false, true] {
            for app in [nil, "chat"] {
                board.clearContents()
                board.setString("unchanged", forType: .string)
                var reports: [String] = []
                var checks: [String] = []
                var queue: [() -> Void] = []
                var keys: [Int] = []
                ChatPaster.finishOpening(
                    app, trusted: trusted, images: [image], prompt: "compare", board: board,
                    active: {
                        checks.append($0)
                        return true
                    },
                    schedule: { _, step in queue.append(step) },
                    press: { code, target in
                        XCTAssertEqual(target, "chat")
                        keys.append(code)
                    },
                    reportFallback: { reports.append($0) })
                XCTAssertTrue(keys.isEmpty)
                if trusted && app != nil {
                    XCTAssertTrue(reports.isEmpty)
                    XCTAssertEqual(checks, ["chat"])
                    XCTAssertEqual(board.string(forType: .string), "unchanged")
                    for step in queue { step() }
                    XCTAssertEqual(keys, [kVK_ANSI_N, kVK_ANSI_V, kVK_ANSI_V])
                    XCTAssertNil(board.data(forType: .png))
                } else {
                    XCTAssertTrue(checks.isEmpty)
                    XCTAssertTrue(queue.isEmpty)
                    XCTAssertEqual(reports, ["the screenshots and prompt are on the clipboard"])
                    XCTAssertEqual(board.data(forType: .png), png)
                }
                XCTAssertEqual(board.string(forType: .string), "compare")
            }
        }
    }

    @MainActor
    func testChatFallbackKeepsPromptEvenIfCapturesDisappear() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = try makeTempDir(self).appendingPathComponent("capture.png")
        let prompt = "Explain this\nسلام"
        board.clearContents()
        board.setString("old", forType: .string)
        XCTAssertEqual(
            ChatPaster.saveFallback(images: [image], prompt: prompt, board: board),
            "only the prompt is on the clipboard")
        XCTAssertEqual(board.string(forType: .string), prompt)
        XCTAssertNil(board.data(forType: .png))
        writeImage(.png, to: image)
        XCTAssertEqual(
            ChatPaster.saveFallback(images: [image], prompt: prompt, board: board),
            "the screenshots and prompt are on the clipboard")
        XCTAssertEqual(board.string(forType: .string), prompt)
        XCTAssertEqual(board.data(forType: .png), try Data(contentsOf: image))
    }
}

extension T3PasteTests {
    @MainActor
    func testChatPasteWaitsForActivationThenPastesCapturesBeforeText() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("unchanged", forType: .string)
        let root = try makeTempDir(self)
        let first = root.appendingPathComponent("first.png")
        let last = root.appendingPathComponent("last.jpg")
        writeImage(.png, to: first)
        writeImage(.jpeg, to: last, width: 12)
        var active = false
        var queue: [(TimeInterval, () -> Void)] = []
        var keys: [Int] = []
        ChatPaster.enqueue(
            images: [first, root.appendingPathComponent("missing"), last], prompt: "compare", board: board,
            active: { active }, schedule: { queue.append(($0, $1)) }, press: { keys.append($0) })
        XCTAssertEqual(queue.map(\.0), [0.1])
        XCTAssertTrue(keys.isEmpty)
        active = true
        let retry = try XCTUnwrap(queue.first?.1)
        queue.removeAll()
        retry()
        XCTAssertEqual(queue.count, 4)
        for (index, entry) in queue.enumerated() {
            XCTAssertEqual(entry.0, 0.4 + 0.5 * Double(index), accuracy: 0.00001)
            entry.1()
            switch index {
            case 0: XCTAssertEqual(board.string(forType: .string), "unchanged")
            case 1: XCTAssertEqual(board.data(forType: .png), try Data(contentsOf: first))
            case 2:
                let converted = try XCTUnwrap(board.data(forType: .png))
                XCTAssertEqual(size(of: converted).width, 12)
                XCTAssertEqual(size(of: converted).type, "public.png")
            default:
                XCTAssertNil(board.data(forType: .png))
                XCTAssertEqual(board.string(forType: .string), "compare")
            }
        }
        XCTAssertEqual(keys, [kVK_ANSI_N, kVK_ANSI_V, kVK_ANSI_V, kVK_ANSI_V])
    }

    @MainActor
    func testChatPasteStopsWaitingAfterStartupDeadline() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var clock = Date(timeIntervalSince1970: 1)
        var queue: [(TimeInterval, () -> Void)] = []
        var keys: [Int] = []
        ChatPaster.enqueue(
            images: [], prompt: "text only", board: board, active: { false }, now: { clock },
            schedule: { queue.append(($0, $1)) }, press: { keys.append($0) })
        for elapsed in [5.0, 0.1] {
            XCTAssertEqual(queue.map(\.0), [0.1])
            let retry = try XCTUnwrap(queue.first?.1)
            queue.removeAll()
            clock.addTimeInterval(elapsed)
            retry()
        }
        XCTAssertEqual(queue.map(\.0), [0.4, 0.9])
        for step in queue { step.1() }
        XCTAssertEqual(keys, [kVK_ANSI_N, kVK_ANSI_V])
        XCTAssertEqual(board.string(forType: .string), "text only")
    }
}

extension T3PasteTests {
    @MainActor
    func testWarmUpPanelPreparesEditorWithoutTakingFocus() throws {
        let app = NSApplication.shared
        let previous = app.keyWindow
        let panel = Controller.makeWarmUpPanel()
        defer { panel.orderOut(nil) }
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(panel.alphaValue, 0)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertTrue(app.keyWindow === previous)
        let surface = try XCTUnwrap(panel.contentView as? PanelSurface)
        let thumb = try XCTUnwrap(surface.subviews.compactMap { $0 as? ThumbView }.first)
        XCTAssertNotNil(thumb.image)
        XCTAssertTrue(thumb.shadowView.superview === surface)
        XCTAssertEqual(thumb.shadowView.frame, thumb.frame)
        let scroll = try XCTUnwrap(surface.subviews.compactMap { $0 as? NSScrollView }.first)
        XCTAssertTrue(scroll.contentView is TopClipView)
        XCTAssertTrue(scroll.contentView.layer?.mask is CAGradientLayer)
        let editor = try XCTUnwrap(scroll.documentView as? PromptTextView)
        let layout = try XCTUnwrap(editor.layoutManager)
        let container = try XCTUnwrap(editor.textContainer)
        XCTAssertFalse(editor.string.isEmpty)
        XCTAssertFalse(layout.usedRect(for: container).isEmpty)
        let buttons = surface.subviews.compactMap { $0 as? NSButton }
        XCTAssertTrue(buttons.contains { $0.image != nil })
        XCTAssertTrue(buttons.contains { !$0.attributedTitle.string.isEmpty })
        let hint = try XCTUnwrap(surface.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertFalse(hint.stringValue.isEmpty)
    }

    @MainActor
    func testOffscreenPromptPanelControlsAndEditing() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let url = root.appendingPathComponent("capture.png")
        writeImage(.png, to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        for destination in [Target.clipboard, .chatGPT, .codex, .command] {
            let owner = Controller(
                captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path })
            defer { owner.closeMirror() }
            var prepared: PromptTextView?
            let (panel, field) = owner.buildPromptPanel(
                capture: url, anchor: NSRect(x: 700, y: 500, width: 40, height: 40),
                visible: screen, destination: destination, modelConfiguration: nil
            ) { prepared = $0 }
            XCTAssertTrue(prepared === field)
            XCTAssertFalse(panel.isVisible)
            XCTAssertFalse(panel.isKeyWindow)
            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
            XCTAssertTrue(screen.contains(panel.frame))
            let content = try XCTUnwrap(panel.contentView)
            let thumb = try XCTUnwrap(content.subviews.compactMap { $0 as? ThumbView }.first)
            XCTAssertEqual(thumb.accessibilityLabel(), "Capture 1, always sent. Space to show")
            XCTAssertTrue(thumb.frame.width > 0)
            let buttons = content.subviews.compactMap { $0 as? NSButton }
            XCTAssertEqual(buttons.count, destination.usesProject ? 3 : 2)
            let send = try XCTUnwrap(buttons.first { $0 is FirstMouseButton })
            XCTAssertEqual(send.accessibilityLabel(), destination == .clipboard ? "Copy to clipboard" : "Send prompt")
            XCTAssertFalse(send.isEnabled)
            XCTAssertFalse(field.isRichText)
            XCTAssertFalse(field.isAutomaticQuoteSubstitutionEnabled)
            XCTAssertFalse(field.isAutomaticDashSubstitutionEnabled)
            XCTAssertTrue(field.allowsUndo)
            let scroll = try XCTUnwrap(field.enclosingScrollView)
            XCTAssertTrue(scroll.contentView is TopClipView)
            XCTAssertFalse(scroll.automaticallyAdjustsContentInsets)
            func edit(_ value: String) {
                field.string = value
                owner.textDidChange(Notification(name: NSText.didChangeNotification, object: field))
            }
            edit("   ")
            XCTAssertFalse(send.isEnabled)
            edit(String(repeating: "A line of text\n", count: 15))
            XCTAssertTrue(send.isEnabled)
            XCTAssertTrue(scroll.hasVerticalScroller)
            edit("Review this")
            XCTAssertFalse(scroll.hasVerticalScroller)
            XCTAssertTrue(send.isEnabled)
            XCTAssertFalse(panel.isVisible)
            XCTAssertNil(board.string(forType: .string))
        }
    }
}

extension T3PasteTests {
    @MainActor
    func testPreviewRemovalTracksCurrentAttachments() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let first = root.appendingPathComponent("one.png")
        let second = root.appendingPathComponent("two.png")
        let whole = root.appendingPathComponent("window.png")
        for url in [first, second, whole] { writeImage(.png, to: url) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var shown: NSPopover?
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path },
            presentPreview: { pop, _ in shown = pop })
        defer { owner.closeMirror() }
        let (panel, field) = owner.buildPromptPanel(
            capture: first, anchor: NSRect(x: 700, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .clipboard,
            modelConfiguration: nil
        ) { _ in }
        panel.keyable = false
        let content = try XCTUnwrap(panel.contentView)
        func chips() -> [ChipButton] { content.subviews.compactMap { $0 as? ChipButton } }
        func preview(_ chip: ChipButton) throws -> (NSPopover, NSButton) {
            shown = nil
            chip.performClick(nil)
            let pop = try XCTUnwrap(shown)
            XCTAssertFalse(pop.isShown)
            XCTAssertEqual(pop.behavior, .transient)
            let box = try XCTUnwrap(pop.contentViewController?.view)
            let image = try XCTUnwrap(box.subviews.compactMap { $0 as? NSImageView }.first)
            XCTAssertNotNil(image.image)
            XCTAssertEqual(image.accessibilityLabel(), "Capture preview")
            let remove = try XCTUnwrap(box.subviews.compactMap { $0 as? NSButton }.first)
            XCTAssertEqual(remove.title, "Remove")
            return (pop, remove)
        }
        func close(_ pop: NSPopover) {
            owner.popoverDidClose(Notification(name: NSPopover.didCloseNotification, object: pop))
        }
        let context = CaptureContext(windowShot: whole)
        owner.replaceAttachments(context: context, images: [second])
        let retired = chips()
        owner.replaceAttachments(context: context, images: [second])
        for button in retired {
            XCTAssertTrue(button.sendAction(button.action, to: owner))
            XCTAssertNil(shown)
        }
        let (old, stale) = try preview(XCTUnwrap(chips().first))
        let (current, remove) = try preview(XCTUnwrap(chips().last))
        close(old)
        stale.performClick(nil)
        XCTAssertEqual(chips().count, 2)
        field.isEditable = false
        remove.performClick(nil)
        XCTAssertEqual(chips().count, 2)
        field.isEditable = true
        remove.performClick(nil)
        XCTAssertEqual(chips().count, 1)
        XCTAssertEqual(chips().first?.identifier?.rawValue, "windowShot")
        close(current)

        let (changed, wrong) = try preview(XCTUnwrap(chips().first))
        owner.replaceAttachments(context: CaptureContext(windowShot: first), images: [])
        wrong.performClick(nil)
        XCTAssertEqual(chips().count, 1)
        close(changed)
        let (rebuilt, same) = try autoreleasepool {
            owner.replaceAttachments(context: context, images: [])
            let result = try preview(XCTUnwrap(chips().first))
            owner.replaceAttachments(context: context, images: [])
            return result
        }
        same.performClick(nil)
        XCTAssertTrue(chips().isEmpty)
        close(rebuilt)

        owner.replaceAttachments(context: CaptureContext(), images: [whole, second])
        let (shifted, removeSecond) = try preview(XCTUnwrap(chips().last))
        owner.removeExtra(at: 0, matching: whole)
        removeSecond.performClick(nil)
        XCTAssertTrue(chips().isEmpty)
        close(shifted)

        for (before, after) in [([second, second], [second]), ([second], [second, second]), ([second], [whole])] {
            owner.replaceAttachments(context: CaptureContext(), images: before)
            let (ambiguous, button) = try preview(XCTUnwrap(chips().last))
            owner.replaceAttachments(context: CaptureContext(), images: after)
            button.performClick(nil)
            XCTAssertEqual(chips().count, after.count)
            close(ambiguous)
        }
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertNil(board.string(forType: .string))
    }
}

extension T3PasteTests {
    @MainActor
    func testPickerRefreshPreservesDraftAndIgnoresRetiredComposer() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let url = root.appendingPathComponent("capture.png")
        writeImage(.png, to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var folder = root.appendingPathComponent("First").path
        let owner = Controller(
            captureDirs: [], initialFolder: folder, replyPasteboard: { board }, resetFolder: { folder })
        defer { owner.closeMirror() }
        func open() -> (PromptPanel, PromptTextView) {
            owner.buildPromptPanel(
                capture: url, anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
                visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .command, modelConfiguration: nil
            ) { _ in }
        }
        let (panel, field) = open()
        let local = OpenThread(id: "local", title: "Draft", project: "Second")
        folder = root.appendingPathComponent("Second").path
        let project = Project(title: "Second", root: folder)
        owner.pickerDataArrived(projects: [project], threads: [local], for: field)
        let expected = SendTarget.newThread(root: folder)
        XCTAssertEqual(owner.target, expected)
        XCTAssertEqual(owner.threads, [local])
        let chip = try XCTUnwrap(
            panel.contentView?.subviews.compactMap { $0 as? NSButton }.first {
                $0.toolTip?.contains("New thread in") == true
            })
        XCTAssertTrue(chip.title.contains("Second"))
        XCTAssertEqual(chip.accessibilityLabel(), chip.toolTip)
        let listing = LinkedThreadListing(
            ok: true,
            output:
                #"[{"environmentId":"other","environment":"Other Mac","id":"remote","title":"Review","project":"Remote","updatedAt":"2026-10-01T12:00:00Z"}]"#
        )
        XCTAssertTrue(listing.complete)
        owner.linkedThreadsArrived(listing, for: field, lastAtStart: nil)
        XCTAssertEqual(Set(owner.threads.map(\.id)), ["local", "remote"])
        field.string = "Keep this destination"
        folder = root.appendingPathComponent("Third").path
        owner.pickerDataArrived(projects: [], threads: [], for: field)
        XCTAssertEqual(owner.threads, listing.rows)
        owner.linkedThreadsArrived(LinkedThreadListing(ok: false, output: ""), for: field, lastAtStart: nil)
        XCTAssertEqual(owner.threads, listing.rows)
        owner.linkedThreadsArrived(LinkedThreadListing(ok: true, output: "[]"), for: field, lastAtStart: nil)
        XCTAssertTrue(owner.threads.isEmpty)
        XCTAssertEqual(owner.target, expected)
        XCTAssertTrue(chip.title.contains("Second"))
        XCTAssertFalse(panel.isVisible)
        owner.closeMirror()
        let (next, current) = open()
        owner.pickerDataArrived(projects: [project], threads: [local], for: current)
        owner.pickerDataArrived(projects: [], threads: [], for: field)
        owner.linkedThreadsArrived(listing, for: field, lastAtStart: nil)
        XCTAssertEqual(owner.threads, [local])
        XCTAssertEqual(owner.target, .newThread(root: folder))
        XCTAssertFalse(next.isVisible)
    }
}

extension T3PasteTests {
    @MainActor
    func testLatestCatalogReadWinsWithoutRedirectingTheDraft() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let url = root.appendingPathComponent("capture.png")
        writeImage(.png, to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board },
            resetFolder: { root.path }, validateLocalThread: { _ in .current })
        defer { owner.closeMirror() }
        XCTAssertNil(owner.beginRecentRead())
        let (panel, field) = owner.buildPromptPanel(
            capture: url, anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .command, modelConfiguration: nil
        ) { _ in }
        let original = OpenThread(id: "first", title: "Review", project: "Demo")
        let replacement = OpenThread(id: "second", title: "Review", project: "Demo")
        let initial = try XCTUnwrap(owner.beginRecentRead())
        XCTAssertEqual(initial.app, .command)
        XCTAssertNil(initial.selectedID)
        initial.apply([], [original])
        let popup = try XCTUnwrap(owner.preparePopup())
        popup.onPick(.target(original.target))
        field.string = "Keep this draft"
        let slow = try XCTUnwrap(owner.beginRecentRead())
        let latest = try XCTUnwrap(owner.beginRecentRead())
        XCTAssertEqual(latest.selectedID, original.id)
        latest.apply([], [replacement])
        XCTAssertEqual(owner.threads, [replacement])
        slow.apply([], [original])
        XCTAssertEqual(owner.threads, [replacement])
        XCTAssertEqual(owner.target, original.target)
        XCTAssertEqual(field.string, "Keep this draft")
        XCTAssertFalse(panel.isVisible)
        let pending = try XCTUnwrap(owner.beginRecentRead())
        owner.closeMirror()
        let afterClose = owner.threads
        pending.apply([], [original])
        XCTAssertEqual(owner.threads, afterClose)
        XCTAssertNil(owner.beginRecentRead())
    }

    @MainActor
    func testRetiredPickerCannotRedirectDraftOrDismissCurrentPicker() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let url = root.appendingPathComponent("capture.png")
        writeImage(.png, to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var checks: [OpenThread] = []
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board },
            resetFolder: { root.path },
            validateLocalThread: { thread in
                checks.append(thread)
                return checks.count == 1 ? .unavailable : .current
            })
        defer { owner.closeMirror() }
        let (panel, field) = owner.buildPromptPanel(
            capture: url,
            anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .command, modelConfiguration: nil
        ) { _ in }
        let local = OpenThread(id: "review", title: "Review notes", project: "Demo")
        let folder = Project(title: "Other", root: root.appendingPathComponent("Other").path)
        owner.pickerDataArrived(projects: [folder], threads: [local], for: field)
        field.string = "Review the draft"
        let initial = owner.target
        let first = try XCTUnwrap(owner.preparePopup())
        XCTAssertFalse(first.window.isVisible)
        XCTAssertTrue(first.rows.indices.contains { popupChoice(first.rows, at: $0) == .target(local.target) })
        first.onPick(.target(local.target))
        XCTAssertEqual(owner.target, initial)
        XCTAssertNil(owner.preparePopup())
        first.onPick(.target(local.target))
        XCTAssertEqual(checks, [local, local])
        XCTAssertEqual(owner.target, local.target)
        let second = try XCTUnwrap(owner.preparePopup())
        first.onClose()
        XCTAssertNil(owner.preparePopup())
        let other = SendTarget.newThread(root: folder.root)
        first.onPick(.target(other))
        XCTAssertEqual(owner.target, local.target)
        second.onPick(.target(other))
        XCTAssertEqual(owner.target, other)
        XCTAssertEqual(field.string, "Review the draft")
        XCTAssertFalse(panel.isVisible)
    }
}

extension T3PasteTests {
    @MainActor
    func testRetiredEditorCannotSubmitNewCaptureAndFailedCopyCanRetry() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let first = root.appendingPathComponent("first.png")
        let second = root.appendingPathComponent("second.png")
        writeImage(.png, to: first)
        writeImage(.png, to: second)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var attempts: [([URL], String)] = []
        var services = isolatedDelivery(root)
        services.copy = { images, text in
            DispatchQueue.main.sync {
                attempts.append((images, text))
                return attempts.count > 1
            }
        }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board },
            resetFolder: { root.path }, deliveryServices: { services })
        defer { owner.closeMirror() }
        func open(_ url: URL) -> (PromptPanel, PromptTextView) {
            owner.buildPromptPanel(
                capture: url, anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
                visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .clipboard, modelConfiguration: nil
            ) { _ in }
        }
        let (oldPanel, retired) = open(first)
        let oldButton = try XCTUnwrap(oldPanel.contentView?.subviews.compactMap { $0 as? FirstMouseButton }.first)
        owner.closeMirror()
        let (panel, field) = open(second)
        let content = try XCTUnwrap(panel.contentView)
        let button = try XCTUnwrap(content.subviews.compactMap { $0 as? FirstMouseButton }.first)
        let enter = #selector(NSResponder.insertNewline(_:))
        field.string = "  My draft  "
        owner.textDidChange(Notification(name: NSText.didChangeNotification, object: field))
        XCTAssertFalse(owner.textView(retired, doCommandBy: enter))
        XCTAssertTrue(oldButton.sendAction(oldButton.action, to: owner))
        XCTAssertTrue(field.isEditable)
        XCTAssertTrue(owner.textView(field, doCommandBy: enter))
        XCTAssertFalse(field.isEditable)
        XCTAssertFalse(button.isEnabled)
        XCTAssertTrue(owner.textView(field, doCommandBy: enter))
        spin(until: { field.isEditable })
        XCTAssertTrue(field.isEditable)
        XCTAssertTrue(button.isEnabled)
        XCTAssertEqual(field.string, "  My draft  ")
        XCTAssertEqual(attempts.count, 1)
        XCTAssertEqual(attempts.first?.0, [second])
        XCTAssertEqual(attempts.first?.1, "My draft")
        let failure = try XCTUnwrap(content.subviews.compactMap { $0 as? ChipButton }.first)
        XCTAssertEqual(failure.toolTip, "cannot read the screenshot")
        field.string = "Retry"
        XCTAssertTrue(button.sendAction(button.action, to: owner))
        XCTAssertNil(failure.superview)
        spin(until: { owner.field == nil })
        XCTAssertNil(owner.field)
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.last?.1, "Retry")
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(board.string(forType: .string))
    }
}

extension T3PasteTests {
    @MainActor
    func testConfirmationIdentifiesLinkedThreadAndHidesSendingControls() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let url = root.appendingPathComponent("capture.png")
        writeImage(.png, to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path })
        defer { owner.closeMirror() }
        let (panel, field) = owner.buildPromptPanel(
            capture: url, anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .command, modelConfiguration: nil
        ) { _ in }
        let listing = LinkedThreadListing(
            ok: true,
            output:
                #"[{"environmentId":"other","environment":"Other Mac","id":"remote","title":"Review","project":"Demo","updatedAt":"2026-10-01T12:00:00Z"}]"#
        )
        owner.linkedThreadsArrived(listing, for: field, lastAtStart: nil)
        let target = try XCTUnwrap(listing.rows.first?.target)
        let content = try XCTUnwrap(panel.contentView)
        let buttons = content.subviews.compactMap { $0 as? NSButton }
        XCTAssertEqual(buttons.count, 3)
        var announcement: String?
        var reordered = false
        owner.showNotice(
            "✓ Added to thread", sentTo: target, announce: { announcement = $0 },
            reorder: { shown in
                XCTAssertNotNil(announcement)
                XCTAssertTrue(shown === panel)
                XCTAssertFalse(shown.keyable)
                XCTAssertEqual(shown.animationBehavior, .none)
                reordered = true
            })
        XCTAssertTrue(reordered)
        XCTAssertEqual(announcement, "Added to Review · Demo on Other Mac")
        let status = try XCTUnwrap(
            content.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("✓") })
        XCTAssertEqual(status.stringValue, "✓ Added to Review · Demo")
        XCTAssertEqual(status.toolTip, announcement)
        XCTAssertTrue(buttons.allSatisfy { $0.isHidden })
        XCTAssertLessThanOrEqual(status.frame.maxX, content.bounds.width)
        XCTAssertEqual(
            status.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
            .systemGreen)
        XCTAssertEqual(
            status.attributedStringValue.attribute(.foregroundColor, at: 2, effectiveRange: nil) as? NSColor,
            .labelColor)
        XCTAssertFalse(panel.isVisible)
        let timer = try XCTUnwrap(owner.noticeTimer)
        XCTAssertTrue(timer.isValid)
        XCTAssertTrue(owner.field === field)
        timer.fire()
        XCTAssertFalse(timer.isValid)
        XCTAssertNil(owner.noticeTimer)
        XCTAssertNil(owner.field)
    }

    @MainActor
    func testFollowUpConfirmationWrapsAndRejectsLatePoll() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: "/fixture", replyPasteboard: { board }, resetFolder: { "/fixture" })
        defer { owner.closeMirror() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        let status = NSTextField(labelWithString: "")
        content.addSubview(status)
        let now = Date()
        owner.beginMirror(
            .init(
                threadID: "gone", toThread: true, since: "", prompt: "Next", started: now, shown: now, typed: "Next",
                turns: []))
        let generation = owner.mirrorGen
        _ = owner.installReplyControls(in: content, status: status)
        let buttons = content.subviews.compactMap { $0 as? NSButton }
        XCTAssertEqual(buttons.count, 3)
        for button in buttons { button.isHidden = false }
        let fallback = "✓ Added to a long thread title that needs more than a single line"
        XCTAssertEqual(owner.prepareNotice(fallback, sentTo: .thread(id: "gone")), fallback)
        XCTAssertTrue(buttons.allSatisfy { $0.isHidden })
        XCTAssertTrue(status.cell?.wraps == true)
        XCTAssertEqual(status.maximumNumberOfLines, 2)
        XCTAssertEqual(status.cell?.lineBreakMode, .byWordWrapping)
        XCTAssertFalse(owner.applyMirrorPoll(nil, generation: generation, now: now))
        XCTAssertEqual(status.stringValue, fallback)
        XCTAssertNil(status.toolTip)
    }
}

extension T3PasteTests {
    @MainActor
    func testWindowContextRespectsDraftTargetAndRemovedChipsAcrossRefreshes() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let image = root.appendingPathComponent("capture.png")
        let stale = root.appendingPathComponent("discard.png")
        writeImage(.png, to: image)
        writeImage(.png, to: stale)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for typing in [true, false] {
            let owner = Controller(
                captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path })
            defer { owner.closeMirror() }
            let (panel, field) = owner.buildPromptPanel(
                capture: image, anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
                visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .command, modelConfiguration: nil
            ) { _ in }
            let content = try XCTUnwrap(panel.contentView)
            func chips() -> [ChipButton] { content.subviews.compactMap { $0 as? ChipButton } }
            let project = Project(title: "Fixture", root: root.appendingPathComponent("Fixture").path)
            owner.pickerDataArrived(projects: [project], threads: [], for: field)
            let original = owner.target
            let match = SendTarget.newThread(root: project.root)
            XCTAssertNotEqual(original, match)
            var settings = ContextSettings.defaults
            let superseded = owner.beginContextRead(settings: settings)
            let read = owner.beginContextRead(settings: settings)
            if typing { field.string = "Keep the original destination" }
            let source = WindowInfo(
                appName: "Browser", bundleID: "org.example.fixture", title: "Issue 42",
                webURL: "https://example.org/issues?private=hidden")
            owner.finishContextRead(read, window: source, serverFolder: project.root, settings: settings)
            let obsolete = root.appendingPathComponent("obsolete.png")
            writeImage(.png, to: obsolete)
            owner.finishContextRead(
                superseded, window: WindowInfo(title: "Old", windowShot: obsolete), serverFolder: nil,
                settings: settings)
            XCTAssertFalse(FileManager.default.fileExists(atPath: obsolete.path))
            XCTAssertTrue(owner.field === field)
            XCTAssertEqual(owner.target, typing ? original : match)
            let url = try XCTUnwrap(chips().first { $0.identifier?.rawValue == "url" })
            XCTAssertFalse(try XCTUnwrap(url.toolTip).contains("hidden"))
            XCTAssertTrue(url.sendAction(url.action, to: owner))
            settings.urlQuery = true
            owner.refreshContext(settings: settings)
            XCTAssertEqual(Set(chips().compactMap { $0.identifier?.rawValue }), ["app", "title"])
            settings.excludedApps = ["org.example.fixture"]
            owner.refreshContext(settings: settings)
            XCTAssertTrue(chips().isEmpty)
            XCTAssertEqual(owner.target, original)
            let late = owner.beginContextRead(settings: .defaults)
            owner.finishContextRead(late, window: source, serverFolder: project.root, settings: settings)
            XCTAssertTrue(chips().isEmpty)
            XCTAssertEqual(owner.target, original)
            settings.excludedApps = []
            owner.refreshContext(settings: settings)
            XCTAssertEqual(owner.target, typing ? original : match)
            XCTAssertFalse(panel.isVisible)
            owner.closeMirror()
            if typing {
                owner.finishContextRead(
                    late, window: WindowInfo(windowShot: stale), serverFolder: nil, settings: settings)
                XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
                XCTAssertTrue(FileManager.default.fileExists(atPath: image.path))
                XCTAssertNil(owner.field)
            }
        }
    }
}

extension T3PasteTests {
    func testContextReadsOnlyEnabledAndPermittedDetails() {
        let source = WindowInfo(appName: "Fixture", bundleID: "org.example.fixture", title: "Sample")
        let region = CGRect(x: 10, y: 20, width: 30, height: 40)
        let shot = URL(fileURLWithPath: "/fixture/window.png")
        for includeElement in [false, true] {
            for hasRegion in [false, true] {
                for includeWindow in [false, true] {
                    for allowed in [false, true] {
                        for match in [false, true] {
                            var settings = ContextSettings.defaults
                            settings.element = includeElement
                            settings.windowShot = includeWindow
                            settings.autoProject = match
                            var calls: [String] = []
                            let (window, server) = Controller.captureDetails(
                                window: source, settings: settings, region: hasRegion ? region : nil,
                                element: { point in
                                    XCTAssertEqual(point, CGPoint(x: 25, y: 40))
                                    calls.append("element")
                                    return "Button"
                                },
                                screenAccess: {
                                    calls.append("permission")
                                    return allowed
                                },
                                windowShot: {
                                    calls.append("shot")
                                    return shot
                                },
                                serverFolder: { info in
                                    XCTAssertEqual(info.title, source.title)
                                    calls.append("server")
                                    return "/fixture"
                                })
                            var expected = source
                            var reads: [String] = []
                            if includeElement && hasRegion {
                                reads.append("element")
                                expected.element = "Button"
                            }
                            if includeWindow {
                                reads.append("permission")
                                if allowed {
                                    reads.append("shot")
                                    expected.windowShot = shot
                                }
                            }
                            if match { reads.append("server") }
                            XCTAssertEqual(calls, reads)
                            XCTAssertEqual(window, expected)
                            XCTAssertEqual(server, match ? "/fixture" : nil)
                        }
                    }
                }
            }
        }
    }
}

extension T3PasteTests {
    @MainActor
    func testExplicitLinkedPickSurvivesExclusionsAndSameIDCatalogChanges() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let image = root.appendingPathComponent("fixture.png")
        writeImage(.png, to: image)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var validated: [OpenThread] = []
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board },
            resetFolder: { root.path },
            validateLocalThread: {
                validated.append($0)
                return .current
            })
        defer { owner.closeMirror() }
        let (panel, field) = owner.buildPromptPanel(
            capture: image, anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .command, modelConfiguration: nil
        ) { _ in }
        let content = try XCTUnwrap(panel.contentView)
        let local = OpenThread(id: "shared", title: "Local review", project: "Local")
        let project = Project(title: "Detected", root: root.appendingPathComponent("Detected").path)
        owner.pickerDataArrived(projects: [project], threads: [local], for: field)
        let listing = LinkedThreadListing(
            ok: true,
            output:
                #"[{"environmentId":"other","environment":"Other Mac","id":"shared","title":"Remote review","project":"Remote","updatedAt":"2026-10-01T12:00:00Z"}]"#
        )
        let remote = try XCTUnwrap(listing.rows.first)
        owner.linkedThreadsArrived(listing, for: field, lastAtStart: nil)
        let popup = try XCTUnwrap(owner.preparePopup())
        for thread in [remote, local] {
            XCTAssertTrue(popup.rows.indices.contains { popupChoice(popup.rows, at: $0) == .target(thread.target) })
        }
        popup.onPick(.target(remote.target))
        XCTAssertEqual(owner.target, remote.target)
        XCTAssertTrue(validated.isEmpty)
        let chip = try XCTUnwrap(
            content.subviews.compactMap { $0 as? NSButton }.first {
                $0.toolTip?.contains("Remote review") == true
            })
        let destination = try XCTUnwrap(chip.toolTip)
        XCTAssertTrue(destination.contains("Other Mac"))
        var settings = ContextSettings.defaults
        let read = owner.beginContextRead(settings: settings)
        settings.excludedApps = ["org.example.fixture"]
        owner.finishContextRead(
            read, window: WindowInfo(appName: "Fixture", bundleID: "org.example.fixture", title: "Private"),
            serverFolder: project.root, settings: settings)
        XCTAssertTrue(content.subviews.compactMap { $0 as? ChipButton }.isEmpty)
        XCTAssertEqual(owner.target, remote.target)
        owner.linkedThreadsArrived(LinkedThreadListing(ok: true, output: "[]"), for: field, lastAtStart: nil)
        settings.excludedApps = []
        owner.refreshContext(settings: settings)
        XCTAssertEqual(owner.target, remote.target)
        XCTAssertEqual(chip.accessibilityLabel(), destination)
        XCTAssertTrue(field.string.isEmpty)
        let next = try XCTUnwrap(owner.preparePopup())
        next.onPick(.target(local.target))
        XCTAssertEqual(validated, [local])
        XCTAssertEqual(owner.target, local.target)
        XCTAssertTrue(try XCTUnwrap(chip.toolTip).contains("Local review"))
        XCTAssertFalse(panel.isVisible)
    }
}

extension T3PasteTests {
    @MainActor
    func testComposerBecomesReplyAndRejectsEarlierTurnResults() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let image = root.appendingPathComponent("capture.png")
        writeImage(.png, to: image)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for title in [nil, "Review", String(repeating: "Long title ", count: 12)] as [String?] {
            let owner = Controller(
                captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path })
            defer { owner.closeMirror() }
            let now = Date()
            let thread = OpenThread(id: "fixture", title: title ?? "New", project: "Demo")
            let destination = title == nil ? SendTarget.newThread(root: root.path) : thread.target
            let start = try XCTUnwrap(
                mirrorStart(ok: true, output: "http://127.0.0.1:3773/e/fixture", target: destination, mirrors: true))
            let typed = "Question\nsecond line"
            let prompt = typed + "\nprivate context"
            func prepare() -> Bool {
                owner.prepareMirror(
                    start, typed: typed, prompt: prompt, started: now,
                    toThread: title != nil, sentTo: destination)
            }
            XCTAssertFalse(prepare())
            let (panel, field) = owner.buildPromptPanel(
                capture: image, anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
                visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .command, modelConfiguration: nil
            ) { _ in }
            let content = try XCTUnwrap(panel.contentView)
            owner.pickerDataArrived(projects: [], threads: title == nil ? [] : [thread], for: field)
            owner.replaceAttachments(context: CaptureContext(appName: "Fixture"), images: [])
            XCTAssertTrue(content.subviews.contains { $0 is ChipButton })
            field.string = typed
            field.isEditable = false
            XCTAssertTrue(prepare())
            XCTAssertEqual(owner.target, thread.target)
            XCTAssertEqual(owner.mirror?.prompt, prompt)
            XCTAssertEqual(owner.mirror?.toThread, title != nil)
            XCTAssertTrue(field.isEditable)
            XCTAssertEqual(field.string, "")
            XCTAssertEqual(field.placeholder, "Type a follow-up")
            XCTAssertFalse(content.subviews.contains { $0 is ChipButton })
            let header = try XCTUnwrap(
                content.subviews.compactMap { $0 as? NSTextField }.first {
                    $0.toolTip?.hasPrefix(typed) == true
                })
            XCTAssertTrue(header.stringValue.hasPrefix("Question second line\n"))
            XCTAssertFalse(header.stringValue.contains("private context"))
            if let title {
                XCTAssertEqual(header.toolTip, typed + "\nin " + title + " · Demo")
                if title.count > 100 { XCTAssertFalse(header.stringValue.contains(title)) }
            }
            let first = owner.mirrorGen
            let answer = ReplySnapshot(
                runStatus: "completed",
                items: [
                    ReplyItem(type: "assistant_message", status: "completed", text: "First answer")
                ])
            _ = owner.applyMirrorPoll(answer, generation: first, now: now.addingTimeInterval(1))
            field.string = "Next"
            XCTAssertTrue(
                owner.prepareMirror(
                    start, typed: "Next", prompt: "Next", started: now.addingTimeInterval(2),
                    toThread: true, sentTo: thread.target))
            XCTAssertEqual(owner.mirror?.turns.count, 1)
            XCTAssertEqual(owner.mirror?.turns.first?.prompt, typed)
            XCTAssertEqual(owner.mirror?.turns.first?.markdown, "First answer")
            XCTAssertEqual(owner.mirror?.typed, "Next")
            XCTAssertEqual(field.string, "")
            XCTAssertFalse(owner.applyMirrorPoll(answer, generation: first, now: now.addingTimeInterval(3)))
            XCTAssertFalse(panel.isVisible)
            XCTAssertFalse(panel.isKeyWindow)
            let close = try XCTUnwrap(content.subviews.compactMap { $0 as? NSButton }.first { $0.toolTip == "Close" })
            XCTAssertTrue(close.sendAction(close.action, to: owner))
            XCTAssertNil(owner.mirror)
            XCTAssertNil(owner.field)
            XCTAssertNil(panel.onSettleKey)
            XCTAssertNil(panel.onMouseDown)
        }
    }
}

extension T3PasteTests {
    @MainActor
    func testReusedCapturePathIgnoresRetiredIconPressAndThumbnail() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let url = root.appendingPathComponent("fixture.png")
        writeImage(.png, to: url, width: 12)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path })
        defer { owner.closeMirror() }
        var presses: [String] = []
        func parts(_ panel: PromptPanel) throws -> (ClickView, CALayer) {
            let content = try XCTUnwrap(panel.contentView as? NSVisualEffectView)
            XCTAssertNotNil(content.maskImage)
            let button = try XCTUnwrap(content.subviews.compactMap { $0 as? ClickView }.first)
            XCTAssertEqual(button.accessibilityLabel(), "Ask about this capture")
            XCTAssertEqual(button.accessibilityRole(), .button)
            XCTAssertEqual(button.frame, content.bounds)
            XCTAssertFalse(panel.isVisible)
            XCTAssertFalse(panel.isKeyWindow)
            let layer = try XCTUnwrap(content.subviews.first?.layer)
            XCTAssertEqual(layer.contentsGravity, .resizeAspectFill)
            return (button, layer)
        }
        let old = owner.prepareIcon(url, typeToOpen: false) { presses.append("old") }
        let (retired, previous) = try parts(old)
        XCTAssertEqual(retired.toolTip, "Click to ask about this capture")
        let latest = owner.prepareIcon(url, typeToOpen: true) { presses.append("new") }
        let (current, picture) = try parts(latest)
        defer { withExtendedLifetime((old, latest)) {} }
        XCTAssertEqual(current.toolTip, "Type or click to ask about this capture")
        _ = retired.accessibilityPerformPress()
        XCTAssertTrue(presses.isEmpty)
        XCTAssertTrue(current.accessibilityPerformPress())
        XCTAssertEqual(presses, ["new"])
        spin(until: { picture.contents != nil }, timeout: 5)
        XCTAssertNil(previous.contents)
        let decoded = try XCTUnwrap(picture.contents as? NSImage)
        XCTAssertEqual(decoded.size, NSSize(width: 12, height: 3))
        owner.closeMirror()
        _ = current.accessibilityPerformPress()
        XCTAssertEqual(presses, ["new"])
        XCTAssertNil(owner.field)
        XCTAssertNil(board.string(forType: .string))
    }
}

extension T3PasteTests {
    func testFnAndMicHoldIndependentlyAndExpireAfterLastActivity() {
        var state = Controller.Dictation()
        let start = Date(timeIntervalSince1970: 100)
        let later = start.addingTimeInterval(dictationGraceSeconds)
        XCTAssertEqual(state.handle(.none, now: start, hasText: false), .none)
        XCTAssertFalse(state.holds(liveFn: false, now: start))
        XCTAssertTrue(state.holds(liveFn: true, now: start))
        XCTAssertEqual(state.handle(.expandAndHold, now: start, hasText: false), .expand)
        XCTAssertTrue(state.holds(liveFn: false, now: later))
        XCTAssertTrue(state.sample(live: true, now: later, onIcon: true, typeToOpen: true))
        XCTAssertEqual(state.handle(.release, now: later, hasText: false), .armIdle(dictationGraceSeconds))
        let expiry = later.addingTimeInterval(dictationGraceSeconds)
        XCTAssertTrue(state.holds(liveFn: false, now: expiry))
        XCTAssertFalse(state.sample(live: false, now: expiry, onIcon: true, typeToOpen: true))
        XCTAssertFalse(state.holds(liveFn: false, now: expiry))
        XCTAssertEqual(state.handle(.hold, now: expiry, hasText: true), .none)
        XCTAssertTrue(state.holds(liveFn: false, now: expiry))
        XCTAssertEqual(state.handle(.release, now: expiry, hasText: true), .none)
        XCTAssertTrue(state.holds(liveFn: false, now: expiry.addingTimeInterval(1)))
        XCTAssertFalse(state.holds(liveFn: false, now: expiry.addingTimeInterval(dictationGraceSeconds)))
    }

    func testHandsFreeDictationDoesNotExpandWhenDisabledOrAlreadyOpen() {
        var state = Controller.Dictation()
        let now = Date(timeIntervalSince1970: 200)
        XCTAssertFalse(state.sample(live: true, now: now, onIcon: true, typeToOpen: false))
        XCTAssertFalse(state.sample(live: true, now: now, onIcon: false, typeToOpen: true))
        XCTAssertFalse(state.sample(live: false, now: now.addingTimeInterval(1), onIcon: true, typeToOpen: true))
        XCTAssertTrue(state.holds(liveFn: false, now: now.addingTimeInterval(2)))
        XCTAssertFalse(state.holds(liveFn: false, now: now.addingTimeInterval(dictationGraceSeconds)))
    }
}

extension T3PasteTests {
    @MainActor
    func testQueuedCaptureRechecksOwnershipAndFocusedComposerBeforePaste() throws {
        for scenario in ["superseded", "inactive", "switched", "blurred", "unwritable", "empty", "text"] {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.setString("original", forType: .string)
            var pending: [() -> Void] = []
            var keys: [Int] = []
            var flags: [CGEventFlags] = []
            var fallbacks = 0
            var current = true
            var target: Int? = 1
            var focused = false
            let png = Data([1, 2, 3])
            Controller.queueCapturePaste(
                png: png, board: board, current: { current }, composer: { target },
                focus: { id in
                    focused = id == 1
                    return focused
                }, focused: { _ in focused },
                selection: { _ in
                    // A slow read must not leave the clipboard open to another copy before Cmd+V.
                    XCTAssertEqual(board.string(forType: .string), "original")
                    return (scenario == "text" ? "note" : "", nil)
                },
                write: { board, png in
                    if scenario != "unwritable" { return board.setData(png, forType: .png) }
                    board.setString("original", forType: .string)
                    return false
                },
                schedule: { pending.append($0) },
                press: {
                    keys.append($0)
                    flags.append($1)
                },
                fallback: { fallbacks += 1 })
            XCTAssertTrue(focused)
            XCTAssertTrue(keys.isEmpty)
            XCTAssertEqual(board.string(forType: .string), "original")
            switch scenario {
            case "superseded": current = false
            case "inactive": target = nil
            case "switched": target = 2
            case "blurred": focused = false
            default: break
            }
            try XCTUnwrap(pending.first)()
            if scenario == "text" || scenario == "empty" {
                XCTAssertEqual(board.data(forType: .png), png)
                XCTAssertEqual(keys, scenario == "text" ? [kVK_Return, kVK_ANSI_V] : [kVK_ANSI_V])
                XCTAssertEqual(flags, scenario == "text" ? [.maskShift, .maskCommand] : [.maskCommand])
                XCTAssertEqual(fallbacks, 0)
            } else {
                XCTAssertEqual(board.string(forType: .string), "original", scenario)
                XCTAssertTrue(keys.isEmpty, scenario)
                XCTAssertEqual(fallbacks, scenario == "superseded" ? 0 : 1, scenario)
            }
        }
    }

    @MainActor
    func testCaptureFocusWaitStopsAtDeadlineOrNextCapture() throws {
        for superseded in [false, true] {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            var pending: [() -> Void] = []
            var clock = Date(timeIntervalSince1970: 100)
            var target: Int?
            var current = true
            var attempts = 0
            var fallbacks = 0
            Controller.queueCapturePaste(
                png: Data(), board: board, current: { current }, composer: { target },
                focus: { _ in
                    attempts += 1
                    return false
                }, focused: { _ in false },
                selection: { _ in
                    XCTFail()
                    return (nil, nil)
                }, now: { clock },
                schedule: { pending.append($0) }, press: { _, _ in XCTFail() }, fallback: { fallbacks += 1 })
            target = 1
            try XCTUnwrap(pending.popLast())()
            XCTAssertEqual(attempts, 1)
            current = !superseded
            clock.addTimeInterval(pasteWaitSeconds)
            try XCTUnwrap(pending.popLast())()
            XCTAssertEqual(fallbacks, superseded ? 0 : 1)
            XCTAssertEqual(attempts, superseded ? 1 : 2)
            XCTAssertTrue(pending.isEmpty)
        }
    }
}

extension T3PasteTests {
    @MainActor
    func testOffscreenCaptureRoutingProtectsDraftAndPreservesAttachmentLimit() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path })
        defer { owner.closeMirror() }
        let images = (0...maxCaptures).map { root.appendingPathComponent("capture-\($0).png") }
        for url in images { writeImage(.png, to: url) }
        var presented: [URL] = []
        var pasted: [URL] = []
        func receive(_ url: URL, inT3: Bool = true) {
            owner.routeCapture(
                url, pasteIntoT3: inT3,
                paste: {
                    XCTAssertNil(owner.field)
                    pasted.append(url)
                }, present: { presented.append(url) })
        }
        receive(images[0], inT3: false)
        XCTAssertEqual(presented, [images[0]])
        let (panel, field) = owner.buildPromptPanel(
            capture: images[0], anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .clipboard, modelConfiguration: nil
        ) { _ in }
        let content = try XCTUnwrap(panel.contentView)
        func chips() -> [ChipButton] { content.subviews.compactMap { $0 as? ChipButton } }
        field.string = "Keep this draft"
        field.isEditable = false
        receive(images[1])
        XCTAssertTrue(chips().isEmpty)
        field.isEditable = true
        for index in 1..<maxCaptures {
            receive(images[index])
            XCTAssertEqual(chips().count, index)
        }
        receive(images[maxCaptures])
        XCTAssertEqual(chips().count, maxCaptures - 1)
        XCTAssertTrue(
            content.subviews.compactMap { $0 as? NSTextField }.contains {
                $0.stringValue.contains("captures at most")
            })
        XCTAssertEqual(field.string, "Keep this draft")
        XCTAssertTrue(pasted.isEmpty)
        XCTAssertEqual(presented.count, 1)
        field.string = ""
        receive(images[1])
        XCTAssertEqual(pasted, [images[1]])
        XCTAssertNil(owner.field)
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(board.string(forType: .string))
    }

    @MainActor
    func testOffscreenIconRoutesKeysOnlyToItsOwnCapture() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let url = root.appendingPathComponent("capture.png")
        writeImage(.png, to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path })
        defer { owner.closeMirror() }
        var expansions = 0
        var forwarded: [UInt16] = []
        func key(_ window: NSWindow, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "a", charactersIgnoringModifiers: "a",
                    isARepeat: false, keyCode: code))
        }
        func deliver(_ event: NSEvent) -> NSEvent? {
            owner.handleKey(event, expand: { expansions += 1 }, forward: { forwarded.append($0.keyCode) })
        }
        let old = owner.prepareIcon(url, typeToOpen: true) {}
        let icon = owner.prepareIcon(url, typeToOpen: true) {}
        let retired = try key(old, 53)
        XCTAssertTrue(deliver(retired) === retired)
        XCTAssertNil(deliver(try key(icon, 0)))
        XCTAssertEqual(expansions, 1)
        XCTAssertNil(deliver(try key(icon, 9, .command)))
        XCTAssertEqual(forwarded, [9])
        let stale = try key(icon, 0)
        XCTAssertTrue(deliver(stale) === stale)
        let next = owner.prepareIcon(url, typeToOpen: true) {}
        XCTAssertNil(deliver(try key(next, 53)))
        XCTAssertEqual(forwarded, [9])
        XCTAssertEqual(expansions, 1)
        XCTAssertFalse(icon.isVisible)
        XCTAssertFalse(next.isVisible)
        XCTAssertNil(board.string(forType: .string))
    }
}

extension T3PasteTests {
    @MainActor
    func testOffscreenCaptureEscapeClosesPickerBeforeDraft() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let image = root.appendingPathComponent("fixture.png")
        writeImage(.png, to: image)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path })
        defer { owner.closeMirror() }
        let (panel, field) = owner.buildPromptPanel(
            capture: image, anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .command, modelConfiguration: nil
        ) { _ in }
        field.string = "Keep my question"
        func escape(_ window: NSWindow) throws -> NSEvent {
            try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false,
                    keyCode: 53))
        }
        func deliver(_ event: NSEvent) -> NSEvent? {
            owner.handleKey(
                event, expand: { XCTFail("Unexpected expansion") }, forward: { _ in XCTFail("Forwarded Esc") })
        }
        let popup = try XCTUnwrap(owner.preparePopup())
        let first = try escape(popup.window)
        XCTAssertNil(deliver(first))
        XCTAssertTrue(owner.field === field)
        XCTAssertEqual(field.string, "Keep my question")
        XCTAssertTrue(deliver(first) === first)
        XCTAssertNil(deliver(try escape(panel)))
        XCTAssertNil(owner.field)
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(popup.window.isVisible)
    }

    @MainActor
    func testOffscreenCaptureLimitSurvivesReplyPollUntilTyping() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path })
        defer { owner.closeMirror() }
        let images = (0...maxCaptures).map { root.appendingPathComponent("fixture-\($0).png") }
        for url in images { writeImage(.png, to: url) }
        let (panel, field) = owner.buildPromptPanel(
            capture: images[0], anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .command, modelConfiguration: nil
        ) { _ in }
        let target = SendTarget.newThread(root: root.path)
        let start = try XCTUnwrap(
            mirrorStart(ok: true, output: "http://127.0.0.1:3773/e/fixture", target: target, mirrors: true))
        field.string = "Question"
        field.isEditable = false
        XCTAssertTrue(
            owner.prepareMirror(
                start, typed: "Question", prompt: "Question", started: Date(), toThread: false, sentTo: target))
        let content = try XCTUnwrap(panel.contentView)
        func hasWarning() -> Bool {
            content.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("captures at most") }
        }
        for url in images.dropFirst() {
            owner.routeCapture(
                url, pasteIntoT3: true, paste: { XCTFail("Pasted") }, present: { XCTFail("Replaced draft") })
        }
        XCTAssertEqual(content.subviews.filter { $0 is ChipButton }.count, maxCaptures)
        XCTAssertFalse(hasWarning())
        owner.routeCapture(
            images[0], pasteIntoT3: false, paste: { XCTFail("Pasted") }, present: { XCTFail("Replaced") })
        XCTAssertTrue(hasWarning())
        let reply = ReplySnapshot(
            runStatus: "completed",
            items: [ReplyItem(type: "assistant_message", status: "completed", text: "Here is the answer")])
        _ = owner.applyMirrorPoll(reply, generation: owner.mirrorGen, now: Date())
        XCTAssertTrue(hasWarning())
        field.string = "Follow up"
        owner.textDidChange(Notification(name: NSText.didChangeNotification, object: field))
        XCTAssertFalse(hasWarning())
        XCTAssertEqual(content.subviews.filter { $0 is ChipButton }.count, maxCaptures)
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(panel.isKeyWindow)
    }
}

extension T3PasteTests {
    @MainActor
    func testIconHandoffKeepsTypedDraftThroughFocusChanges() throws {
        let app = NSApplication.shared
        let original = app.keyWindow
        let root = try makeTempDir(self)
        let url = root.appendingPathComponent("capture.png")
        writeImage(.png, to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path },
            liveFn: { false })
        defer { owner.closeMirror() }
        var presented: [PromptPanel] = []
        func expand() {
            owner.expandPanel(destination: .clipboard) { presented.append($0) }
        }
        expand()
        XCTAssertTrue(presented.isEmpty)
        let icon = owner.prepareIcon(url, typeToOpen: true, onExpand: expand)
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: icon.windowNumber,
                context: nil, characters: "h", charactersIgnoringModifiers: "h", isARepeat: false, keyCode: 4))
        XCTAssertNil(owner.handleKey(event, expand: expand, forward: { _ in XCTFail("Forwarded draft input") }))
        let panel = try XCTUnwrap(presented.first)
        let field = try XCTUnwrap(owner.field)
        XCTAssertTrue(panel.firstResponder === field)
        XCTAssertEqual(field.string, "h")
        XCTAssertTrue(icon.ignoresMouseEvents)
        XCTAssertFalse(icon.canBecomeKey)
        XCTAssertEqual(icon.alphaValue, 0)
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(app.keyWindow === original)
        expand()
        XCTAssertEqual(presented.count, 1)
        // A queued key for a hidden icon cannot type into a panel that never became key.
        XCTAssertTrue(
            owner.handleKey(event, expand: expand, forward: { _ in XCTFail("Forwarded stale input") }) === event)
        XCTAssertEqual(field.string, "h")
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
        owner.handleActivation(pid: nil, bundleID: "fixture.app", holding: false)
        XCTAssertTrue(owner.field === field)
        field.string = ""
        owner.textDidChange(Notification(name: NSText.didChangeNotification, object: field))
        let timer = try XCTUnwrap(owner.idleTimer)
        XCTAssertTrue(timer.isValid)
        owner.handleActivation(pid: ProcessInfo.processInfo.processIdentifier, bundleID: nil, holding: false)
        owner.handleActivation(pid: nil, bundleID: "fixture.app", holding: true)
        XCTAssertTrue(owner.field === field)
        owner.handleActivation(pid: nil, bundleID: "fixture.app", holding: false)
        XCTAssertNil(owner.field)
        XCTAssertFalse(timer.isValid)
        XCTAssertNil(board.string(forType: .string))
    }

    @MainActor
    func testDictationHandoffHoldsEmptyPanelAndRespectsClickOnlyMode() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let url = root.appendingPathComponent("dictation.png")
        writeImage(.png, to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path },
            liveFn: { false })
        defer { owner.closeMirror() }
        var panels: [PromptPanel] = []
        func expand() {
            owner.expandPanel(destination: .clipboard) { panels.append($0) }
        }
        let now = Date()
        let icon = owner.prepareIcon(url, typeToOpen: false, onExpand: expand)
        owner.handleFn(keyCode: fnKeyCode, down: true, now: now, typeToOpen: false, expand: expand)
        owner.handleMic(live: true, now: now, typeToOpen: false, expand: expand)
        XCTAssertTrue(panels.isEmpty)
        owner.handleFn(keyCode: fnKeyCode, down: false, now: now, typeToOpen: false, expand: expand)
        let grace = try XCTUnwrap(owner.idleTimer)
        XCTAssertTrue(grace.isValid)
        owner.handleActivation(pid: nil, bundleID: "fixture.other", holding: true)
        XCTAssertTrue(owner.idleTimer === grace)
        owner.handleMic(live: false, now: now, typeToOpen: false, expand: expand)
        owner.handleActivation(pid: nil, bundleID: "fixture.other", holding: false)
        XCTAssertFalse(grace.isValid)
        let shortened = try XCTUnwrap(owner.idleTimer)
        XCTAssertLessThanOrEqual(shortened.fireDate.timeIntervalSinceNow, iconAwaySeconds)
        XCTAssertFalse(icon.isVisible)

        _ = owner.prepareIcon(url, typeToOpen: true, onExpand: expand)
        XCTAssertFalse(shortened.isValid)
        owner.handleFn(keyCode: 0, down: true, now: now, typeToOpen: true, expand: expand)
        XCTAssertTrue(panels.isEmpty)
        owner.handleFn(keyCode: fnKeyCode, down: true, now: now, typeToOpen: true, expand: expand)
        XCTAssertEqual(panels.count, 1)
        let field = try XCTUnwrap(owner.field)
        let idle = try XCTUnwrap(owner.idleTimer)
        idle.fire()
        XCTAssertTrue(owner.field === field)
        XCTAssertFalse(owner.idleTimer === idle)
        owner.handleFn(keyCode: fnKeyCode, down: false, now: now, typeToOpen: true, expand: expand)
        let release = try XCTUnwrap(owner.idleTimer)
        XCTAssertGreaterThan(release.fireDate.timeIntervalSinceNow, idleSeconds)
        field.string = "Dictated words"
        owner.textDidChange(Notification(name: NSText.didChangeNotification, object: field))
        XCTAssertFalse(release.isValid)
        XCTAssertTrue(owner.field === field)
        _ = owner.prepareIcon(url, typeToOpen: true, onExpand: expand)
        owner.handleMic(live: true, now: now, typeToOpen: true, expand: expand)
        owner.handleMic(live: true, now: now, typeToOpen: true, expand: expand)
        XCTAssertEqual(panels.count, 2)
        XCTAssertTrue(panels.allSatisfy { !$0.isVisible && !$0.isKeyWindow })
        XCTAssertNil(board.string(forType: .string))
    }
}

extension T3PasteTests {
    @MainActor
    func testIconHandoffDelayedPickerDismissalCannotCloseNewCapture() async throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let url = root.appendingPathComponent("same-path.png")
        writeImage(.png, to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board },
            resetFolder: { root.path }, liveFn: { false })
        defer { owner.closeMirror() }
        func draft() -> PromptTextView {
            let (panel, field) = owner.buildPromptPanel(
                capture: url, anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
                visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .command, modelConfiguration: nil
            ) { _ in }
            XCTAssertFalse(panel.isVisible)
            return field
        }
        func losePickerFocus() throws {
            let popup = try XCTUnwrap(owner.preparePopup())
            owner.observePopupFocus(popup)
            XCTAssertFalse(popup.window.isVisible)
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: popup.window)
        }
        func drain() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        let old = draft()
        let previousPanel = try XCTUnwrap(old.window)
        defer { withExtendedLifetime(previousPanel) {} }
        try losePickerFocus()
        XCTAssertTrue(owner.field === old)
        owner.closeMirror()
        let current = draft()
        await drain()
        XCTAssertTrue(owner.field === current, "A retired picker closed the replacement capture")
        current.string = "Keep my draft"
        try losePickerFocus()
        await drain()
        XCTAssertTrue(owner.field === current)
        current.string = ""
        try losePickerFocus()
        await drain()
        XCTAssertNil(owner.field)
    }
}

extension T3PasteTests {
    @MainActor
    func testIconHandoffPrefersScreenshotMetadataThenMatchingDragThenMouse() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let visible = screen.visibleFrame
        let root = try makeTempDir(self)
        let url = root.appendingPathComponent("capture.png")
        writeImage(.png, to: url, width: 80)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path })
        defer { owner.closeMirror() }
        let icon = owner.prepareIcon(url, typeToOpen: false) { XCTFail("Unexpected expansion") }
        let mouse = CGPoint(x: visible.midX, y: visible.midY)
        let start = CGPoint(x: visible.midX - 110, y: visible.midY + 80)
        let end = CGPoint(x: start.x + 80 / screen.backingScaleFactor, y: start.y - 2)
        func check(_ corner: CGPoint, file: StaticString = #filePath, line: UInt = #line) {
            let selected = owner.positionIcon(icon, for: url, mouse: mouse)
            XCTAssertEqual(selected.frame, screen.frame, file: file, line: line)
            XCTAssertEqual(icon.frame.minX, corner.x + 8, accuracy: 1, file: file, line: line)
            XCTAssertEqual(icon.frame.maxY, corner.y - 8, accuracy: 1, file: file, line: line)
            XCTAssertFalse(icon.isVisible, file: file, line: line)
        }
        check(mouse)
        owner.recordMouse(down: true, point: start, now: Date())
        owner.recordMouse(down: false, point: end, now: Date().addingTimeInterval(-captureRegionMaxAge - 1))
        check(mouse)
        owner.recordMouse(down: true, point: end, now: Date())
        owner.recordMouse(down: false, point: start, now: Date())
        check(start)
        let native = CGPoint(x: visible.midX + 100, y: visible.midY - 60)
        let metadata = try PropertyListSerialization.data(
            fromPropertyList: [Double(native.x), Double(screen.frame.height - native.y), 80.0, 3.0],
            format: .binary, options: 0)
        let result = metadata.withUnsafeBytes {
            setxattr(url.path, screenCaptureRectAttribute, $0.baseAddress, metadata.count, 0, 0)
        }
        XCTAssertEqual(result, 0)
        check(native)
    }
}

extension ReplyDBTests {
    @MainActor
    private func commandDraft(database: String, board: NSPasteboard) throws -> (
        Controller, PromptPanel, PromptTextView, UserDefaults
    ) {
        _ = NSApplication.shared
        let root = try XCTUnwrap(dir)
        let executable = root.appendingPathComponent("fixture-dispatch")
        let script = #"""
            #!/bin/sh
            printf '%s\n' "$@" >> "$RECORD"
            for argument in "$@"; do
                if [ "$argument" = "reject" ]; then
                    echo "fixture refused follow-up" >&2
                    exit 1
                fi
            done
            echo 'http://127.0.0.1:3773/fixture/t'
            """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let configuration = Config(
            environment: [
                "SHOT_PROMPT_DISPATCH": executable.path, "SHOT_PROMPT_T3_DB": database,
                "RECORD": root.appendingPathComponent("arguments").path,
            ], home: root)
        let services = isolatedDelivery(root, configuration: configuration)
        let suite = "ShotPromptTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: mirrorRepliesKey)
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path },
            pickerSource: .init(configuration: { configuration }, defaults: defaults),
            deliveryServices: { services },
            settleDispatch: { _, _ in XCTFail("Unexpected settle") })
        let (panel, field) = owner.buildPromptPanel(
            capture: root.appendingPathComponent("first.png"),
            anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .command, modelConfiguration: nil
        ) { _ in }
        return (owner, panel, field, defaults)
    }

    private func recordedArguments() throws -> [String] {
        try String(contentsOf: dir.appendingPathComponent("arguments"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
    }

    @MainActor
    func testCommandPollsReplyAndRetriesFollowUpWithoutResendingOriginalCapture() throws {
        let first = t3Timestamp(Date().addingTimeInterval(60))
        let next = t3Timestamp(Date().addingTimeInterval(61))
        let path = try makeDB(
            schema + [
                message("u1", run: "r1", at: first), run("r1", status: "completed"),
                item(
                    "a1", run: "r1", ordinal: 1, type: "assistant_message", status: "completed",
                    payload: #"{"text":"First **answer**"}"#),
                message("u2", run: "r2", at: next), run("r2", status: "completed"),
                item(
                    "a2", run: "r2", ordinal: 2, type: "assistant_message", status: "completed",
                    payload: #"{"text":"Second answer"}"#),
            ])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let (owner, panel, field, defaults) = try commandDraft(database: path, board: board)
        defer { owner.closeMirror() }
        func submit(_ prompt: String) {
            field.string = prompt
            owner.textDidChange(Notification(name: NSText.didChangeNotification, object: field))
            owner.send(shift: false) { _, _, _ in XCTFail("Unexpected notice") }
            XCTAssertFalse(field.isEditable)
        }
        submit("  ask  ")
        spin(until: { owner.mirror?.anchor?.id == "u1" }, timeout: 5)
        let initial = try XCTUnwrap(owner.mirror)
        XCTAssertEqual(initial.anchor?.id, "u1")
        XCTAssertEqual(initial.threadID, "t")
        XCTAssertFalse(initial.toThread)
        XCTAssertEqual(initial.url?.absoluteString, "http://127.0.0.1:3773/fixture/t")
        XCTAssertEqual(recentFolders(in: defaults), [(dir.path as NSString).standardizingPath])
        XCTAssertEqual(owner.target, .thread(id: "t"))
        let buttons = try XCTUnwrap(panel.contentView).subviews.compactMap { $0 as? NSButton }
        let copy = try XCTUnwrap(buttons.first { $0.title == "Copy" })
        let settle = try XCTUnwrap(buttons.first { $0.title == "Settle" })
        XCTAssertFalse(settle.isHidden)
        let extra = dir.appendingPathComponent("extra.png")
        owner.replaceAttachments(context: CaptureContext(), images: [extra])
        submit("reject")
        XCTAssertTrue(settle.isHidden)
        spin(until: { field.isEditable }, timeout: 5)
        XCTAssertTrue(field.isEditable)
        XCTAssertFalse(settle.isHidden)
        XCTAssertEqual(field.string, "reject")
        XCTAssertEqual(owner.mirror?.anchor, initial.anchor)
        XCTAssertEqual(owner.mirror?.turns, [])
        submit("ask")
        spin(until: { owner.mirror?.anchor?.id == "u2" }, timeout: 5)
        XCTAssertEqual(owner.mirror?.anchor?.id, "u2")
        XCTAssertEqual(owner.mirror?.after, initial.anchor)
        XCTAssertEqual(owner.mirror?.turns, [MirrorTurn(prompt: "ask", markdown: "First **answer**")])
        XCTAssertTrue(field.isEditable)
        XCTAssertEqual(field.string, "")
        XCTAssertFalse(copy.isHidden)
        XCTAssertTrue(copy.sendAction(copy.action, to: owner))
        XCTAssertEqual(board.string(forType: .string), "Second answer")
        let original = ["--cwd", dir.path, "--image", dir.appendingPathComponent("first.png").path, "ask"]
        let follow = ["--thread", "t", "--cwd", dir.path, "--image", extra.path]
        let expected = original + follow + ["reject"] + follow + ["ask"]
        XCTAssertEqual(try recordedArguments(), expected)
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(panel.isKeyWindow)
    }

    @MainActor
    func testCommandPollPicksUpCompletionAfterFirstRead() throws {
        let path = try makeDB(
            ["PRAGMA journal_mode=WAL"] + schema + [
                message("pending", run: "run", at: t3Timestamp(Date().addingTimeInterval(60))),
                run("run", status: "running"),
            ])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let (owner, panel, field, defaults) = try commandDraft(database: path, board: board)
        defer { owner.closeMirror() }
        defaults.set(false, forKey: mirrorRepliesKey)
        field.string = "ask"
        owner.send(shift: true) { _, _, _ in XCTFail("Unexpected notice") }
        spin(until: { owner.mirror?.anchor?.id == "pending" }, timeout: 5)
        XCTAssertEqual(owner.mirror?.anchor?.id, "pending")
        let buttons = try XCTUnwrap(panel.contentView).subviews.compactMap { $0 as? NSButton }
        let copy = try XCTUnwrap(buttons.first { $0.title == "Copy" })
        let settle = try XCTUnwrap(buttons.first { $0.title == "Settle" })
        XCTAssertTrue(copy.isHidden)
        XCTAssertTrue(settle.isHidden)
        _ = try makeDB([
            "PRAGMA busy_timeout=2000", "BEGIN",
            item(
                "finished", run: "run", ordinal: 1, type: "assistant_message", status: "completed",
                payload: #"{"text":"Late reply"}"#),
            "UPDATE orchestration_v2_projection_runs SET status = 'completed' WHERE run_id = 'run'", "COMMIT",
        ])
        spin(until: { !settle.isHidden }, timeout: 5)
        XCTAssertFalse(settle.isHidden)
        XCTAssertFalse(copy.isHidden)
        XCTAssertTrue(copy.sendAction(copy.action, to: owner))
        XCTAssertEqual(board.string(forType: .string), "Late reply")
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testCommandLinkedSelectionSendsEnvironmentAndShowsNoticeWithoutPollingLocalReply() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let (owner, panel, field, defaults) = try commandDraft(database: makeDB(schema), board: board)
        defer { owner.closeMirror() }
        let remote = try selectLinkedResult(owner)
        field.string = "Review this"
        var announcement: String?
        owner.send(shift: false) { controller, text, target in
            XCTAssertEqual(target, remote.target)
            controller.showNotice(text, sentTo: target, announce: { announcement = $0 }, reorder: { _ in })
        }
        spin(until: { owner.noticeTimer != nil }, timeout: 5)
        XCTAssertEqual(announcement, "Added to Review · Demo on Other Mac")
        XCTAssertNil(owner.mirror)
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(recentFolders(in: defaults).isEmpty)
        XCTAssertEqual(
            try recordedArguments(),
            [
                "--thread", "t", "--environment", "peer", "--cwd", dir.path, "--image",
                dir.appendingPathComponent("first.png").path, "Review this",
            ])
        owner.noticeTimer?.fire()
        XCTAssertNil(owner.field)
    }

    @MainActor
    private func selectLinkedResult(_ owner: Controller) throws -> OpenThread {
        let listing = LinkedThreadListing(
            ok: true,
            output:
                #"[{"environmentId":"peer","environment":"Other Mac","id":"t","title":"Review","project":"Demo","updatedAt":""}]"#
        )
        let remote = try XCTUnwrap(listing.rows.first)
        let popup = try XCTUnwrap(owner.preparePopup())
        popup.results = [remote]
        popup.onPick(.target(remote.target))
        XCTAssertEqual(owner.target, remote.target)
        return remote
    }

    @MainActor
    func testCommandLateSuccessRemembersLinkedHitWithoutTouchingReplacementDraft() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let (owner, _, field, defaults) = try commandDraft(database: makeDB(schema), board: board)
        defer { owner.closeMirror() }
        defaults.set(10, forKey: lastTargetMinutesKey)
        let remote = try selectLinkedResult(owner)
        field.string = "Send original"
        owner.send(shift: false) { _, _, _ in XCTFail("Retired editor displayed a notice") }
        // Replace the editor before the asynchronous delivery can return to the main queue.
        owner.closeMirror()
        func reopen() -> PromptTextView {
            owner.buildPromptPanel(
                capture: dir.appendingPathComponent("first.png"),
                anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
                visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .command, modelConfiguration: nil
            ) { _ in }.1
        }
        let replacement = reopen()
        replacement.string = "Leave this alone"
        let popup = try XCTUnwrap(owner.preparePopup())
        spin(until: { popup.cachedLinked().contains(remote) }, timeout: 5)
        XCTAssertEqual(popup.cachedLinked(), [remote])
        XCTAssertTrue(owner.field === replacement)
        XCTAssertEqual(replacement.string, "Leave this alone")
        XCTAssertTrue(replacement.isEditable)
        XCTAssertEqual(owner.target, .newThread(root: dir.path))
        XCTAssertNil(owner.noticeTimer)
        XCTAssertNil(owner.mirror)
        owner.closeMirror()
        let fresh = reopen()
        owner.linkedThreadsArrived(LinkedThreadListing(ok: true, output: "[]"), for: fresh, lastAtStart: nil)
        XCTAssertEqual(owner.threads, [remote])
        XCTAssertEqual(owner.target, remote.target)
        owner.closeMirror()
        defaults.set(0, forKey: lastTargetMinutesKey)
        let unremembered = reopen()
        owner.linkedThreadsArrived(LinkedThreadListing(ok: true, output: "[]"), for: unremembered, lastAtStart: nil)
        XCTAssertEqual(owner.threads, [remote])
        XCTAssertEqual(owner.target, .newThread(root: dir.path))
        XCTAssertEqual(try recordedArguments().last, "Send original")
    }

    @MainActor
    func testCommandNewThreadClosesWhenShiftMatchesMirrorSetting() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let path = try makeDB(schema)
        for enabled in [true, false] {
            let (owner, panel, field, defaults) = try commandDraft(database: path, board: board)
            defer { owner.closeMirror() }
            defaults.set(enabled, forKey: mirrorRepliesKey)
            field.string = enabled ? "Shift to open separately" : "Open separately"
            let typed = field.string
            owner.send(shift: enabled) { _, _, _ in XCTFail("Unexpected notice") }
            spin(until: { owner.field == nil }, timeout: 5)
            XCTAssertNil(owner.field)
            XCTAssertNil(owner.mirror)
            XCTAssertEqual(defaults.bool(forKey: mirrorRepliesKey), enabled)
            XCTAssertEqual(try recordedArguments().last, typed)
            XCTAssertFalse(panel.isVisible)
        }
    }
}

extension ReceiverHandleTests {
    func testMacReceiverFreezesRoutingButLooksUpProjectsForEachShot() throws {
        let root = try makeTempDir(self)
        let suite = "ShotPromptTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let executable = root.appendingPathComponent("record-arguments")
        let record = root.appendingPathComponent("arguments")
        let script = #"""
            #!/bin/sh
            printf '%s\n' "$@" > "$RECORD"
            echo 'http://127.0.0.1:3773/fixture/thread'
            """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let config = Config(
            environment: [
                "SHOT_PROMPT_DISPATCH": executable.path, "RECORD": record.path,
            ], home: root)
        let images = root.appendingPathComponent("images")
        var probes: [String] = []
        func endpoint() -> MacReceiver? {
            MacReceiver(config: config, defaults: defaults, imageDirectory: images) { url, token in
                XCTAssertEqual(token, "secret")
                probes.append(url)
                return url == "https://second.invalid"
            }
        }
        XCTAssertNil(endpoint())
        defaults.set(8877, forKey: receiverPortKey)
        XCTAssertNil(endpoint())
        defaults.set("secret", forKey: receiverTokenKey)
        defaults.set(
            [" / ", " https://first.invalid/ ", "https://second.invalid///", "https://third.invalid"],
            forKey: receiverPeersKey)
        let receiver = try XCTUnwrap(endpoint())
        defaults.set(0, forKey: receiverPortKey)
        defaults.set("changed", forKey: receiverTokenKey)
        defaults.set([String](), forKey: receiverPeersKey)
        XCTAssertNil(endpoint())
        XCTAssertEqual(receiver.port, 8877)
        XCTAssertEqual(receiver.respond(request("GET", "/route", token: "changed")).status, 401)
        XCTAssertTrue(probes.isEmpty)
        let route = receiver.respond(request("GET", "/route"))
        XCTAssertEqual(json(route)["url"], "https://second.invalid")
        XCTAssertEqual(probes, ["https://first.invalid", "https://second.invalid"])
        func projects() throws -> [String] {
            let response = receiver.respond(request("GET", "/projects"))
            XCTAssertEqual(response.status, 200)
            return try JSONDecoder().decode([String].self, from: response.body)
        }
        XCTAssertFalse(try projects().contains("Example"))
        let project = root.appendingPathComponent("Example")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        defaults.set([project.path], forKey: recentFoldersKey)
        XCTAssertTrue(try projects().contains("Example"))
        let body = form([("prompt", nil, Data("@Example explain".utf8)), ("image", "capture.png", png)])
        XCTAssertEqual(receiver.respond(request(token: nil, body: body)).status, 401)
        XCTAssertFalse(FileManager.default.fileExists(atPath: images.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
        let result = receiver.respond(request(body: body))
        XCTAssertEqual(result.status, 200)
        XCTAssertEqual(json(result)["appLink"], "t3code://threads/fixture/thread")
        let files = try FileManager.default.contentsOfDirectory(at: images, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let saved = try XCTUnwrap(files.first)
        XCTAssertEqual(try Data(contentsOf: saved), png)
        let args = try String(contentsOf: record, encoding: .utf8).split(separator: "\n").map(String.init)
        // Directory enumeration can resolve /var to /private/var.
        let expectedImage = images.appendingPathComponent(saved.lastPathComponent)
        XCTAssertEqual(expectedImage.resolvingSymlinksInPath(), saved.resolvingSymlinksInPath())
        XCTAssertEqual(
            args, ["--cwd", (project.path as NSString).standardizingPath, "--image", expectedImage.path, "explain"])
    }
}

extension T3PasteTests {
    @MainActor
    private func press(_ code: UInt16, on view: NSView, text: String = "") throws {
        let window = try XCTUnwrap(view.window)
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(window.firstResponder === view)
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        view.keyDown(with: event)
    }

    @MainActor
    func testCaptureKeysRestoreFocusOnlyToCurrentPreviewOrigin() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let urls = ["main", "window", "extra"].map { root.appendingPathComponent($0 + ".png") }
        for url in urls { writeImage(.png, to: url) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var presented: (NSPopover, NSView)?
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path },
            presentPreview: { presented = ($0, $1) })
        defer { owner.closeMirror() }
        let (panel, field) = owner.buildPromptPanel(
            capture: urls[0], anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .clipboard,
            modelConfiguration: nil
        ) { _ in }
        panel.keyable = false
        let content = try XCTUnwrap(panel.contentView)
        let thumb = try XCTUnwrap(content.subviews.compactMap { $0 as? ThumbView }.first)
        owner.replaceAttachments(context: CaptureContext(windowShot: urls[1]), images: [urls[2]])
        let chips = content.subviews.compactMap { $0 as? ChipButton }
        let whole = try XCTUnwrap(chips.first)
        let extra = try XCTUnwrap(chips.last)
        XCTAssertEqual(chips.count, 2)
        XCTAssertEqual(whole.identifier?.rawValue, "windowShot")
        func closePreview(from origin: NSView, returningTo expected: NSView) throws {
            let (pop, anchor) = try XCTUnwrap(presented)
            presented = nil
            XCTAssertTrue(anchor === origin)
            XCTAssertFalse(pop.isShown)
            let box = try XCTUnwrap(pop.contentViewController?.view)
            XCTAssertEqual(box.subviews.compactMap { ($0 as? NSButton)?.title }, origin === thumb ? [] : ["Remove"])
            XCTAssertTrue(panel.makeFirstResponder(field))
            owner.popoverDidClose(Notification(name: NSPopover.didCloseNotification, object: pop))
            XCTAssertTrue(panel.firstResponder === expected)
        }
        field.string = "draft"
        XCTAssertTrue(panel.makeFirstResponder(field))
        XCTAssertFalse(owner.textView(field, doCommandBy: #selector(NSResponder.moveLeft(_:))))
        XCTAssertTrue(owner.textView(field, doCommandBy: #selector(NSResponder.insertBacktab(_:))))
        try press(123, on: thumb)
        try press(49, on: thumb)
        try closePreview(from: thumb, returningTo: thumb)
        try press(124, on: thumb)
        try press(49, on: whole)
        try closePreview(from: whole, returningTo: whole)
        try press(124, on: whole)
        try press(124, on: extra)
        try press(123, on: extra)
        try press(123, on: whole)
        try press(48, on: thumb)
        XCTAssertTrue(panel.firstResponder === field)
        XCTAssertTrue(thumb.accessibilityPerformPress())
        try closePreview(from: thumb, returningTo: field)
        XCTAssertTrue(panel.makeFirstResponder(extra))
        try press(36, on: extra)
        XCTAssertTrue(panel.firstResponder === field)
        field.setSelectedRange(NSRange(location: field.string.utf16.count, length: 0))
        XCTAssertTrue(panel.makeFirstResponder(thumb))
        try press(7, on: thumb, text: "x")
        XCTAssertTrue(panel.firstResponder === field)
        XCTAssertEqual(field.string, "draftx")
        XCTAssertTrue(panel.makeFirstResponder(whole))
        try press(8, on: whole, text: "c")
        XCTAssertTrue(panel.firstResponder === field)
        XCTAssertEqual(field.string, "draftxc")
        XCTAssertTrue(panel.makeFirstResponder(extra))
        try press(49, on: extra)
        owner.replaceAttachments(context: CaptureContext(), images: [urls[2]])
        XCTAssertNil(extra.window)
        try closePreview(from: extra, returningTo: field)
        XCTAssertEqual(field.string, "draftxc")
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(panel.isKeyWindow)
    }

    @MainActor
    func testWrappedThreadReservesSpaceForFailureAndRestoresCompactFooter() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let url = root.appendingPathComponent("capture.png")
        writeImage(.png, to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board },
            resetFolder: { root.path }, validateLocalThread: { _ in .current })
        defer { owner.closeMirror() }
        let (panel, field) = owner.buildPromptPanel(
            capture: url, anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .command,
            modelConfiguration: nil
        ) { _ in }
        panel.keyable = false
        let content = try XCTUnwrap(panel.contentView)
        let folder = Project(title: "Demo", root: root.appendingPathComponent("Demo").path)
        let thread = OpenThread(
            id: "review", title: "Review notes", project: String(repeating: "Design team ", count: 12) + "West")
        owner.pickerDataArrived(projects: [folder], threads: [thread], for: field)
        field.string = "Draft notes"
        // Leave too little room beside the hint even for the shortest project label.
        panel.setContentSize(NSSize(width: 270, height: content.frame.height))
        owner.replaceAttachments(context: CaptureContext(windowShot: url), images: [])
        let attachment = try XCTUnwrap(content.subviews.compactMap { $0 as? ChipButton }.first)
        let divider = try XCTUnwrap(content.subviews.compactMap { $0 as? NSBox }.first)
        let baseline = attachment.frame
        let compact = divider.frame
        let picker = try XCTUnwrap(owner.preparePopup())
        picker.onPick(.target(thread.target))
        XCTAssertEqual(owner.target, thread.target)
        let destination = try XCTUnwrap(
            content.subviews.compactMap { $0 as? NSButton }.first { $0.toolTip?.contains(thread.title) == true })
        XCTAssertTrue(destination.attributedTitle.string.contains(thread.project))
        XCTAssertTrue(destination.cell?.wraps == true)
        XCTAssertEqual(destination.frame.minY, PanelMetrics.footerHeight)
        XCTAssertLessThan(destination.frame.maxY, divider.frame.minY)
        XCTAssertGreaterThan(attachment.frame.minY, divider.frame.maxY)
        XCTAssertEqual(attachment.frame.minY - baseline.minY, divider.frame.minY - compact.minY)
        let error = "Fixture dispatch failed"
        owner.showFailureAction(sendFailure(output: error), output: error)
        let failure = try XCTUnwrap(content.subviews.compactMap { $0 as? ChipButton }.first { $0.toolTip == error })
        XCTAssertLessThanOrEqual(failure.frame.maxY, destination.frame.minY)
        XCTAssertTrue(owner.textView(field, doCommandBy: #selector(NSResponder.insertBacktab(_:))))
        try press(51, on: failure)
        XCTAssertNil(board.string(forType: .string))
        try press(124, on: failure)
        XCTAssertTrue(panel.firstResponder is ThumbView)
        XCTAssertTrue(owner.textView(field, doCommandBy: #selector(NSResponder.insertBacktab(_:))))
        try press(49, on: failure)
        XCTAssertEqual(board.string(forType: .string), error)
        XCTAssertNil(failure.superview)
        XCTAssertTrue(panel.firstResponder === field)
        let next = try XCTUnwrap(owner.preparePopup())
        next.onPick(.target(.newThread(root: folder.root)))
        XCTAssertEqual(owner.target, .newThread(root: folder.root))
        XCTAssertFalse(destination.cell?.wraps ?? true)
        XCTAssertEqual(divider.frame, compact)
        XCTAssertEqual(attachment.frame, baseline)
        XCTAssertEqual(field.string, "Draft notes")
        XCTAssertFalse(panel.isVisible)
    }
}

extension T3PasteTests {
    @MainActor func testOffscreenWatchedCaptureJoinsDraftAcrossFolderRestart() throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let missing = root.appendingPathComponent("missing")
        let old = root.appendingPathComponent("SCR-old.png")
        writeImage(.png, to: old)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [missing, root], initialFolder: root.path, replyPasteboard: { board },
            resetFolder: { root.path })
        defer {
            owner.stopWatching()
            owner.closeMirror()
        }
        let center = NotificationCenter()
        var presented: [URL] = []
        var checks = 0
        let input = Controller.CaptureInput(
            activations: center, frontmost: { .current },
            pasteEnabled: {
                checks += 1
                return true
            },
            paste: { _, _, _ in XCTFail("A capture of this process must not paste") },
            present: { _, url, app in
                XCTAssertNil(app)
                presented.append(url)
            })
        owner.startWatching(input)
        center.post(
            name: NSWorkspace.didActivateApplicationNotification, object: nil,
            userInfo: [NSWorkspace.applicationUserInfoKey: NSRunningApplication.current])
        let first = root.appendingPathComponent("SCR-first.png")
        writeImage(.png, to: first)
        spin(until: { !presented.isEmpty }, timeout: 5)
        XCTAssertEqual(presented, [first])
        let (panel, field) = owner.buildPromptPanel(
            capture: first, anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .clipboard,
            modelConfiguration: nil
        ) { _ in }
        panel.keyable = false
        field.string = "Keep this prompt"
        owner.stopWatching()
        writeImage(.png, to: root.appendingPathComponent("SCR-stopped.png"))
        owner.startWatching(input)
        let next = root.appendingPathComponent("SCR-next.png")
        writeImage(.png, to: next)
        let content = try XCTUnwrap(panel.contentView)
        func chips() -> [ChipButton] { content.subviews.compactMap { $0 as? ChipButton } }
        spin(until: { !chips().isEmpty }, timeout: 5)
        XCTAssertEqual(chips().count, 1)
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(presented, [first])
        XCTAssertEqual(field.string, "Keep this prompt")
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(board.string(forType: .string))
    }
}
