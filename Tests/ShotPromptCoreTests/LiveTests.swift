import AppKit
import XCTest

@testable import ShotPrompt
@testable import ShotPromptCore

// These use the real screen, clipboard, keyboard events, Accessibility and System Settings. They run
// only on GitHub's throwaway Macs and are skipped everywhere else, so they never touch your Mac.
final class LiveTests: XCTestCase {
    private var root: URL!
    private let editor = URL(fileURLWithPath: "/System/Applications/TextEdit.app")

    override func setUpWithError() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(
            environment["GITHUB_ACTIONS"] == "true" && environment["RUNNER_ENVIRONMENT"] == "github-hosted",
            "Live system tests run only on GitHub-hosted runners")
        root = try makeTempDir(self)
        // A dialog nobody answers must fail the run, not hold it until the job times out.
        let name = self.name
        let stuck = DispatchWorkItem { fatalError("\(name) is stuck") }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: stuck)
        addTeardownBlock { @MainActor in
            stuck.cancel()
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit") {
                app.terminate()
            }
            for window in NSApp.windows where window.isVisible { window.orderOut(nil) }
        }
        DispatchQueue.main.async { _ = NSApplication.shared }
    }

    private func note(_ text: String) { FileHandle.standardError.write(Data("live: \(text)\n".utf8)) }

    // Runs AppKit's own event loop, which a plain run loop does not, until the condition holds.
    @MainActor
    private func pump(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() && Date() < deadline {
            let next = NSApp.nextEvent(
                matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true)
            if let next { NSApp.sendEvent(next) }
        }
    }

    // Answers every dialog and menu with cancel while the body runs.
    @MainActor
    private func cancelling(_ body: () -> Void) {
        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                for case let panel as NSSavePanel in NSApp.windows where panel.isVisible { panel.cancel(nil) }
                if NSApp.modalWindow != nil { NSApp.abortModal() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        body()
        timer.invalidate()
    }

    private func preferences(_ values: [String: Any]) {
        let standard = UserDefaults.standard
        let original = standard.volatileDomain(forName: UserDefaults.argumentDomain)
        standard.setVolatileDomain(original.merging(values) { $1 }, forName: UserDefaults.argumentDomain)
        addTeardownBlock { standard.setVolatileDomain(original, forName: UserDefaults.argumentDomain) }
    }

    private func document() throws -> URL {
        let url = root.appendingPathComponent("note.txt")
        try "A note".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @MainActor
    private func panel() -> PromptPanel {
        PromptPanel(
            contentRect: NSRect(x: 300, y: 300, width: 120, height: 80), styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered, defer: false)
    }

    @MainActor
    private func find<View: NSView>(_ type: View.Type) -> View? {
        NSApp.windows.filter(\.isVisible).lazy.compactMap {
            $0.contentView?.subviews.lazy.compactMap { $0 as? View }.first
        }.first
    }

    @MainActor
    func testRunnerGrantsWhatTheseTestsNeed() {
        _ = NSApplication.shared
        note(
            "trusted=\(AXIsProcessTrusted()) screen=\(CGPreflightScreenCaptureAccess()) "
                + "post=\(CGPreflightPostEventAccess()) active=\(NSApp.isActive) "
                + "front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none") "
                + "motion=\(Motion.reduced()) screens=\(NSScreen.screens.map(\.frame))")
        XCTAssertTrue(AXIsProcessTrusted())
        XCTAssertFalse(NSScreen.screens.isEmpty)
    }

    @MainActor
    func testIconPanelMenuAndForwardedKeyReachTheScreen() throws {
        _ = NSApplication.shared
        let display = Controller.Display.system
        let visible = try XCTUnwrap(NSScreen.main).visibleFrame
        let original = Motion.reduced
        defer { Motion.reduced = original }
        for (still, takesKeys) in [(true, true), (false, false)] {
            Motion.reduced = { still }
            let icon = panel()
            display.icon(icon, visible, takesKeys)
            XCTAssertTrue(icon.isVisible)
            XCTAssertEqual(icon.childWindows?.count ?? 0, still ? 0 : 1)
            pump(still ? 0.1 : 1.8)
            XCTAssertEqual(icon.childWindows?.count ?? 0, 0)
        }
        let prompt = panel()
        display.panel(prompt)
        XCTAssertTrue(prompt.isVisible)
        pump(0.3)
        note("panel key=\(prompt.isKeyWindow)")
        let menu = NSMenu()
        menu.addItem(withTitle: "One", action: nil, keyEquivalent: "")
        let close = Timer(
            timeInterval: 0.5, target: menu, selector: #selector(NSMenu.cancelTracking), userInfo: nil, repeats: true)
        RunLoop.main.add(close, forMode: .common)
        display.menu(menu, 4, try XCTUnwrap(prompt.contentView))
        close.invalidate()
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0,
                windowNumber: prompt.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: 63))
        // The system reports nothing back for these two, so this only shows that both calls return.
        display.forward(event)
        display.beep()
    }

    // The app as it really starts: watch a folder, take a capture, ask, and copy the prompt.
    @MainActor
    func testCaptureBecomesAPromptOnTheClipboard() throws {
        _ = NSApplication.shared
        preferences([
            targetKey: Target.clipboard.rawValue, typeToOpenKey: true, ContextSettingKey.element: true,
            ContextSettingKey.windowShot: true, ContextSettingKey.title: true, ContextSettingKey.autoProject: true,
            ContextSettingKey.excludedApps: [String](),
        ])
        weak var released: Controller?
        try autoreleasepool {
            let owner = Controller(
                captureDirs: [root], initialFolder: root.path, replyPasteboard: { NSPasteboard.withUniqueName() })
            released = owner
            owner.start()
            let projects = owner.prefetchPicker(for: .claudeCode)
            pump(1.5)
            XCTAssertNotNil(projects.data)
            for (type, x) in [(CGEventType.leftMouseDown, 900.0), (.leftMouseUp, 940.0)] {
                CGEvent(
                    mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: x, y: 600),
                    mouseButton: .left)?.post(tap: .cghidEventTap)
                pump(0.3)
            }
            NotificationCenter.default.post(name: settingsChangedNotification, object: nil)
            // A drag the size of the capture says where the capture was.
            let scale = try XCTUnwrap(NSScreen.main).backingScaleFactor
            owner.recordMouse(down: true, point: CGPoint(x: 900, y: 500), now: Date())
            owner.recordMouse(down: false, point: CGPoint(x: 940, y: 530), now: Date())
            let bitmap = try XCTUnwrap(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(40 * scale), pixelsHigh: Int(30 * scale), bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                    bitsPerPixel: 0))
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: root.appendingPathComponent("SCR-live.png"), options: .atomic)
            pump(8, until: { find(ClickView.self) != nil })
            let icon = try XCTUnwrap(find(ClickView.self))
            pump(2)
            XCTAssertTrue(icon.accessibilityPerformPress())
            let field = try XCTUnwrap(owner.field)
            let window = try XCTUnwrap(field.window)
            XCTAssertTrue(window.isVisible)
            field.string = "Line\nafter\nline"
            owner.textDidChange(Notification(name: NSText.didChangeNotification, object: field))
            find(ThumbView.self)?.onPress?()
            pump(0.5)
            let board = NSPasteboard.general
            board.clearContents()
            owner.send(shift: false)
            pump(5, until: { owner.field == nil })
            XCTAssertNil(owner.field)
            XCTAssertTrue(board.string(forType: .string)?.hasPrefix("Line\nafter\nline") == true)

            // An empty draft that loses the keys closes, unless Fn is held for dictation.
            let input = Controller.CaptureInput.system
            let url = root.appendingPathComponent("SCR-live.png")
            input.present(owner, url, nil)
            try XCTUnwrap(find(ClickView.self)).onClick()
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: owner.field?.window)
            pump(0.2)
            XCTAssertNil(owner.field)
            input.paste(owner, url, try XCTUnwrap(NSWorkspace.shared.frontmostApplication))
            pump(0.3)
            owner.closeMirror()
            pump(pasteWaitSeconds + 1)
            owner.closeMirror()
            owner.stopWatching()
        }
        pump(3, until: { released == nil })
        XCTAssertNil(released)
    }

    @MainActor
    func testVisiblePanelGrowsAndItsPickerReturnsTheKeys() throws {
        _ = NSApplication.shared
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "live." + UUID().uuidString))
        defaults.set(false, forKey: mirrorRepliesKey)
        let configuration = Config(
            environment: ["SHOT_PROMPT_DISPATCH": "/bin/echo", "SHOT_PROMPT_T3_DB": root.path + "/missing.db"],
            home: root)
        let services = isolatedDelivery(root, configuration: configuration)
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { NSPasteboard.withUniqueName() },
            pickerSource: .init(configuration: { configuration }, defaults: defaults), deliveryServices: { services },
            validateLocalThread: { _ in .current })
        let url = root.appendingPathComponent("capture.png")
        writeImage(.png, to: url)
        _ = owner.prepareIcon(url, typeToOpen: true) {}
        owner.expandPanel(destination: .command, present: owner.display.panel)
        let field = try XCTUnwrap(owner.field)
        field.string = "Ask\nabout\nthis"
        owner.textDidChange(Notification(name: NSText.didChangeNotification, object: field))
        for _ in 0..<2 { XCTAssertTrue(owner.textView(field, doCommandBy: #selector(NSResponder.insertTab(_:)))) }
        XCTAssertTrue(field.window?.firstResponder === field)
        let thread = OpenThread(id: "t", title: "Notes", project: "Demo")
        owner.pickerDataArrived(projects: [], threads: [thread], for: field)
        try XCTUnwrap(owner.preparePopup()).onPick(.target(thread.target))
        owner.send(shift: false)
        pump(5, until: { owner.noticeTimer != nil })
        XCTAssertNotNil(owner.noticeTimer)
        owner.closeMirror()

        // Settling through the installed dispatcher, which a runner does not have.
        _ = owner.prepareIcon(url, typeToOpen: true) {}
        owner.expandPanel(destination: .command, present: owner.display.panel)
        let start = try XCTUnwrap(mirrorStart(ok: true, output: "", target: thread.target, mirrors: true))
        XCTAssertTrue(
            owner.prepareMirror(
                start, typed: "Ask", prompt: "Ask", started: Date(), toThread: true, sentTo: thread.target))
        owner.updateReply(
            ReplyView(phase: .done, markdown: "Reply", status: "Done", polling: false, offersOpen: false))
        let reply = try XCTUnwrap(owner.field?.window as? PromptPanel)
        XCTAssertTrue(try XCTUnwrap(reply.onSettleKey)())
        func failed() -> Bool {
            reply.contentView?.subviews.contains {
                ($0 as? NSTextField)?.stringValue.contains("Could not settle") == true
            }
                == true
        }
        pump(10, until: failed)
        XCTAssertTrue(failed())
        XCTAssertEqual(controller.replyPasteboard(), .general)
    }

    // Another process answers Accessibility off the main thread, as it does for a real capture.
    @MainActor
    func testAccessibilityReadsFinder() throws {
        _ = NSApplication.shared
        let finder = try XCTUnwrap(
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first)
        NSWorkspace.shared.open(root)
        pump(3)
        var described: String?
        for point in [(960, 540), (300, 700), (1500, 900), (700, 400), (960, 12)] {
            described =
                described ?? Controller.element(at: CGPoint(x: point.0, y: point.1), appPID: finder.processIdentifier)
        }
        note("element=\(described ?? "none")")
        XCTAssertNotNil(described)
        let read = Controller.readWindow(finder, settings: ContextSettings(value: { _ in true }))
        note("window=\(read.title ?? "none")")
        XCTAssertNotNil(Controller.axValue(AXUIElementCreateApplication(finder.processIdentifier), kAXRoleAttribute))
    }

    @MainActor
    func testAppsAndLinksOpen() throws {
        _ = NSApplication.shared
        let file = try document()
        let workspace = Controller.ReplyWorkspace.system
        XCTAssertNil(workspace.t3Application())
        workspace.launch(editor)
        workspace.open(file, editor)
        workspace.open(file, nil)
        pump(3)
        XCTAssertFalse(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").isEmpty)
    }

    @MainActor
    func testChatPasteReachesTheAppOrTheClipboard() throws {
        _ = NSApplication.shared
        let services = Controller.DeliveryServices.system
        XCTAssertTrue(services.canPaste())
        XCTAssertTrue(services.openTerminal(try document()))
        let image = root.appendingPathComponent("capture.png")
        writeImage(.png, to: image)
        var copied: Bool?
        DispatchQueue.global().async {
            let result = services.copy([image], "Ask")
            DispatchQueue.main.async { copied = result }
        }
        pump(5, until: { copied != nil })
        XCTAssertEqual(copied, true)
        let board = NSPasteboard.general
        board.clearContents()
        services.paste([image], "Missing app", root.appendingPathComponent("Missing.app"))
        pump(10, until: { board.string(forType: .string) == "Missing app" })
        XCTAssertEqual(board.string(forType: .string), "Missing app")
        services.paste([image], "Pasted", editor)
        pump(15, until: { board.string(forType: .string) == "Pasted" })
        XCTAssertEqual(board.string(forType: .string), "Pasted")
        pump(0.5)
    }

    @MainActor
    func testMenuBarIconSettingsWindowAndDialogs() throws {
        _ = NSApplication.shared
        let suite = "live." + UUID().uuidString
        let menu = SettingsMenu(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        menu.start()
        XCTAssertTrue(NSApp.sendAction(NSSelectorFromString("openSettingsWindow"), to: menu, from: nil))
        let window = try XCTUnwrap(NSApp.windows.first { $0 is SettingsPanel && $0.isVisible })
        func button(_ view: NSView) -> NSButton? {
            (view as? NSButton).flatMap { $0.title == "App name" ? $0 : nil }
                ?? view.subviews.lazy.compactMap(button).first
        }
        let box = try XCTUnwrap(button(try XCTUnwrap(window.contentView)))
        let before = ContextSettings(value: { UserDefaults.standard.object(forKey: $0) }).app
        box.performClick(nil)
        XCTAssertNotEqual(ContextSettings(value: { UserDefaults.standard.object(forKey: $0) }).app, before)
        box.performClick(nil)
        window.close()
        cancelling {
            menu.addFolder()
            LaunchServices.system.welcome("Hello")
            pump(3)
        }
        XCTAssertNil(NSApp.modalWindow)
        menu.openAccessibility()
        menu.openScreenRecording()
        pump(1)
        let login = LoginItem.system
        note("login item=\(login.enabled())")
        for change in [login.register, login.unregister] {
            do { try change() } catch { note("login item: \(error.localizedDescription)") }
        }
    }
}
