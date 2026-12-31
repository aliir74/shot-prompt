import AppKit
import Carbon.HIToolbox
import XCTest

@testable import ShotPrompt
@testable import ShotPromptCore

// The paths around one capture: which app it came from, the icon, the keys and the front app.
final class MacCaptureTests: PanelTestCase {
    private func image(_ name: String, width: Int, height: Int) throws -> URL {
        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let url = root.appendingPathComponent(name)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url, options: .atomic)
        return url
    }

    // The icon reads the app's own preferences. Override them for this process only.
    private func preferences(_ values: [String: Any]) {
        let standard = UserDefaults.standard
        let original = standard.volatileDomain(forName: UserDefaults.argumentDomain)
        standard.setVolatileDomain(original.merging(values) { $1 }, forName: UserDefaults.argumentDomain)
        addTeardownBlock { standard.setVolatileDomain(original, forName: UserDefaults.argumentDomain) }
    }

    // An empty script named like T3's dispatcher, for the paths that only it takes.
    private func dispatcher(_ body: String) throws -> Config {
        let url = root.appendingPathComponent("t3-dispatch")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return Config(
            environment: ["SHOT_PROMPT_DISPATCH": url.path, "SHOT_PROMPT_T3_DB": root.path + "/missing.db"],
            home: root)
    }

    @MainActor
    func testCaptureTakenInT3IsPastedAndDatedByItsDrag() throws {
        let owner = Controller(captureDirs: [root], initialFolder: root.path, replyPasteboard: { [board] in board! })
        defer { owner.stopWatching() }
        let center = NotificationCenter()
        let t3 = FakeApp(bundle: t3BundleID)
        var pasted: [(URL, NSRunningApplication)] = []
        owner.startWatching(
            .init(
                activations: center, frontmost: { nil }, pasteEnabled: { true },
                paste: { pasted.append(($1, $2)) }, present: { _, _, _ in XCTFail("Shown instead of pasted") }))
        center.post(
            name: NSWorkspace.didActivateApplicationNotification, object: nil,
            userInfo: [NSWorkspace.applicationUserInfoKey: t3])
        // The drag ends off every screen, so the first screen's scale applies.
        let scale = try XCTUnwrap(NSScreen.screens.first).backingScaleFactor
        owner.recordMouse(down: true, point: CGPoint(x: -90000, y: -90000), now: Date())
        owner.recordMouse(down: false, point: CGPoint(x: -89960, y: -89970), now: Date())
        let url = try image("SCR-drag.png", width: Int(40 * scale), height: Int(30 * scale))
        spin(until: { !pasted.isEmpty }, timeout: 5)
        XCTAssertEqual(pasted.map(\.0), [url])
        XCTAssertTrue(pasted.first?.1 === t3)
    }

    @MainActor
    func testUnreadableCapturesStayAttachedWithoutAPreview() throws {
        var previews = 0
        let owner = controller(preview: { _, _ in previews += 1 })
        let broken = root.appendingPathComponent("broken.png")
        try Data("not an image".utf8).write(to: broken)
        let (panel, field) = open(owner, capture: broken)
        field.string = "Look"
        let thumb = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? ThumbView }.first)
        owner.loadThumbnail(broken)
        for name in ["second.png", "third.png"] {
            owner.routeCapture(capture(name), pasteIntoT3: false, paste: {}, present: {})
            pause(0.2)
        }
        XCTAssertNil(thumb.image)
        XCTAssertEqual(panel.contentView?.subviews.compactMap { $0 as? ChipButton }.count, 2)
        let gesture = try XCTUnwrap(thumb.gestureRecognizers.first)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(gesture.action), to: owner, from: gesture))
        XCTAssertEqual(previews, 0)
        XCTAssertTrue(
            NSApp.sendAction(NSSelectorFromString("thumbnailClicked:"), to: owner, from: NSClickGestureRecognizer()))
        XCTAssertTrue(NSApp.sendAction(NSSelectorFromString("removeImage:"), to: owner, from: NSButton()))
        XCTAssertEqual(panel.contentView?.subviews.compactMap { $0 as? ChipButton }.count, 2)
    }

    @MainActor
    func testEscapeClosesOnlyThePreview() throws {
        var shown: NSPopover?
        let owner = controller(preview: { pop, _ in shown = pop })
        let (panel, _) = open(owner)
        let thumb = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? ThumbView }.first)
        thumb.onPress?()
        XCTAssertNotNil(shown)
        let escape = try key(panel, kVK_Escape, "\u{1b}")
        XCTAssertNil(owner.handleKey(escape, expand: {}, forward: { _ in }))
        XCTAssertNotNil(owner.field)
        var beeps = 0
        owner.display.beep = { beeps += 1 }
        thumb.onKey?(.remove, try key(panel, kVK_Delete, "\u{7f}"))
        XCTAssertEqual(beeps, 1)
        // A press queued for an earlier capture's thumbnail changes nothing.
        owner.closeMirror()
        _ = open(owner)
        thumb.onKey?(.next, try key(panel, kVK_RightArrow))
        XCTAssertEqual(beeps, 1)
    }

    @MainActor
    func testIconOpensByPressMicOrQueuedKeysAndRetiresAfterThem() throws {
        preferences([typeToOpenKey: true, targetKey: Target.command.rawValue])
        let owner = controller()
        var icons: [PromptPanel] = []
        var panels: [PromptPanel] = []
        owner.display.icon = { p, _, _ in icons.append(p) }
        owner.display.panel = { panels.append($0) }
        owner.showIcon(capture())
        let icon = try XCTUnwrap(icons.first)
        let glow = NSPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        icon.addChildWindow(glow, ordered: .below)
        // Long enough for the spare panel, one microphone check and the picker's own read.
        spin(until: { owner.prefetch?.data != nil })
        pause(0.7)
        let click = try XCTUnwrap(icon.contentView?.subviews.compactMap { $0 as? ClickView }.first)
        click.resetCursorRects()
        XCTAssertTrue(click.accessibilityPerformPress())
        let panel = try XCTUnwrap(panels.first)
        XCTAssertEqual(icon.alphaValue, 0)
        XCTAssertEqual(glow.alphaValue, 0)

        // Keys still queued for the icon keep it registered and go to the prompt, then to the picker.
        NSApp.postEvent(try key(icon, kVK_ANSI_B, "b"), atStart: true)
        pause(0.3)
        XCTAssertEqual(icon.childWindows?.count, 1)
        var drained = 0
        while NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true) != nil {
            drained += 1
        }
        XCTAssertGreaterThan(drained, 0)
        owner.display.hasKeys = { _ in true }
        let queued = try key(icon, kVK_ANSI_C, "c")
        XCTAssertNil(owner.handleKey(queued, expand: {}, forward: { _ in }))
        XCTAssertEqual(owner.field?.string, "c")
        let popup = try XCTUnwrap(owner.preparePopup())
        XCTAssertTrue(popup.window.makeFirstResponder(popup.search))
        XCTAssertNil(owner.handleKey(queued, expand: {}, forward: { _ in }))
        XCTAssertEqual(popup.search.currentEditor()?.string, "c")
        spin(until: { icon.childWindows?.isEmpty != false })
        XCTAssertNotNil(owner.handleKey(queued, expand: {}, forward: { _ in }))
        XCTAssertFalse(panel.isVisible)
        owner.closeMirror()

        owner.showIcon(capture("dictated.png"))
        owner.sampleMic(live: true)
        XCTAssertEqual(panels.count, 2)
        // While a menu is open, Fn belongs to it.
        let menu = NSMenu()
        owner.display.menu = { opened, _, _ in
            NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: opened)
        }
        _ = menu
        let gear = try XCTUnwrap(buttons(panels[1], "openSettings:").first)
        XCTAssertTrue(gear.sendAction(gear.action, to: owner))
        NSApp.sendEvent(try key(panels[1], kVK_Function, "", .function, type: .flagsChanged))
        XCTAssertNotNil(owner.field)
    }

    @MainActor
    func testKeysPassThroughOnceTheirControllerIsGone() throws {
        preferences([typeToOpenKey: true, targetKey: Target.clipboard.rawValue])
        weak var released: Controller?
        var icon: PromptPanel?
        try autoreleasepool {
            let folder = root.path
            var owner: Controller? = Controller(
                captureDirs: [], initialFolder: folder, replyPasteboard: { [board] in board! },
                resetFolder: { folder })
            owner?.display = hidden
            owner?.display.icon = { p, _, _ in icon = p }
            owner?.showIcon(capture())
            released = owner
            owner = nil
            NSApp.sendEvent(try key(try XCTUnwrap(icon), kVK_ANSI_A))
        }
        XCTAssertNil(released)
        XCTAssertFalse(try XCTUnwrap(icon).isVisible)
        pause(0.6)
    }

    @MainActor
    func testActivationWithoutATimerLeavesAnIdleControllerAlone() {
        let owner = controller()
        owner.handleActivation(pid: 1, bundleID: nil, holding: false)
        XCTAssertNil(owner.idleTimer)
        XCTAssertNil(owner.prepareNotice("Nothing open", sentTo: .thread(id: "gone")))
    }

    @MainActor
    func testPanelAndIconOffEveryScreenFallBackToTheMainScreen() throws {
        let owner = controller()
        let off = CGPoint(x: -90000, y: -90000)
        let icon = owner.prepareIcon(capture(), typeToOpen: true) {}
        XCTAssertEqual(owner.positionIcon(icon, for: capture(), mouse: off), NSScreen.main)
        icon.setFrameOrigin(off)
        var opened: PromptPanel?
        owner.expandPanel(destination: .command) { opened = $0 }
        XCTAssertNotNil(opened)
    }

    @MainActor
    func testFolderDialogReturnsTheFrontAndTheKeys() throws {
        let app = FakeApp(bundle: "com.example.editor", pid: 71)
        var during: () -> Void = {}
        let owner = controller(
            frontmost: { app },
            choose: {
                during()
                return []
            })
        owner.display.isActive = { true }
        let center = NotificationCenter.default
        let resigned = NSApplication.didResignActiveNotification
        var (panel, _) = open(owner)
        XCTAssertTrue(owner.addFolderToOpenPanel())
        XCTAssertEqual(app.activations, 1)
        // The app coming forward is the hand back, not a switch away.
        owner.handleActivation(pid: 71, bundleID: app.bundle, holding: false)
        XCTAssertNotNil(owner.field)
        center.post(name: resigned, object: nil)
        XCTAssertTrue(owner.idleTimer?.isValid == true)

        // Closed while it waits: the late step finds nothing to do.
        XCTAssertTrue(owner.addFolderToOpenPanel())
        owner.closeMirror()
        (panel, _) = open(owner, capture: capture("newer.png"))
        pause(1.1)
        XCTAssertNil(owner.idleTimer?.isValid == true ? owner.idleTimer : nil)

        // An app that refuses the front gives the keys back at once.
        app.comesForward = false
        XCTAssertTrue(owner.addFolderToOpenPanel())
        XCTAssertTrue(owner.idleTimer?.isValid == true)

        // The panel closed during the dialog: only the front goes back.
        during = { owner.closeMirror() }
        XCTAssertTrue(owner.addFolderToOpenPanel())
        XCTAssertNil(owner.field)
        XCTAssertEqual(app.activations, 4)
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testForwardedShortcutNeedsPermissionAndAnotherApp() throws {
        _ = NSApplication.shared
        let window = PromptPanel(
            contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: .borderless, backing: .buffered,
            defer: true)
        let event = try key(window, kVK_ANSI_V, "v", .command)
        let editor = FakeApp(bundle: "com.example.editor", pid: 71)
        var sent: [(Int, CGEventFlags, pid_t)] = []
        for (app, trusted) in [(editor, false), (nil, true), (NSRunningApplication.current, true), (editor, true)] {
            Controller.forward(
                event, to: app, trusted: { trusted }, press: { sent.append(($0, $1, $2.processIdentifier)) })
        }
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.0, kVK_ANSI_V)
        XCTAssertTrue(sent.first?.1.contains(.maskCommand) == true)
        XCTAssertEqual(sent.first?.2, 71)
    }

    @MainActor
    func testPasteDrivesTheComposerAndFallsBackToTheIcon() throws {
        preferences([typeToOpenKey: false, targetKey: Target.clipboard.rawValue])
        let owner = controller()
        var icons = 0
        owner.display.icon = { _, _, _ in icons += 1 }
        let t3 = FakeApp(bundle: t3BundleID, pid: 71)
        let window = AXUIElementCreateApplication(72)
        let input = AXUIElementCreateApplication(73)
        let other = AXUIElementCreateApplication(74)
        var changed: [String] = []
        var pressed: [Int] = []
        var access = Controller.PasteAccess(
            trusted: { false },
            attribute: { element, name in
                switch name {
                case kAXWindowsAttribute: return [window] as CFTypeRef
                case kAXChildrenAttribute where element == window: return [other, input] as CFTypeRef
                case kAXRoleAttribute: return composerRole as CFTypeRef
                case "AXDOMClassList" where element == input: return [composerClass] as CFTypeRef
                case kAXFocusedAttribute where element == input:
                    return changed.contains(kAXFocusedAttribute) as CFTypeRef
                case kAXValueAttribute: return "Draft" as CFTypeRef
                default: return nil
                }
            },
            set: { _, name in
                changed.append(name)
                return true
            },
            board: board,
            press: { code, _, app in
                XCTAssertTrue(app === t3)
                pressed.append(code)
            })
        owner.paste(capture(), into: t3, access: access)
        XCTAssertEqual(icons, 1)
        access.trusted = { true }
        owner.paste(root.appendingPathComponent("missing.png"), into: t3, access: access)
        XCTAssertEqual(icons, 2)
        owner.closeMirror()

        owner.paste(capture(), into: t3, access: access)
        XCTAssertEqual(changed, ["AXManualAccessibility", kAXFrontmostAttribute])
        t3.front = true
        spin(until: { pressed.last == kVK_ANSI_V }, timeout: 5)
        XCTAssertEqual(pressed, [kVK_Return, kVK_ANSI_V])
        XCTAssertEqual(changed.last, kAXFocusedAttribute)
        XCTAssertNotNil(board.data(forType: .png))
        XCTAssertEqual(icons, 2)

        t3.front = false
        owner.paste(capture(), into: t3, access: access)
        spin(until: { icons == 3 }, timeout: 10)
        XCTAssertEqual(icons, 3)
    }

    func testPasteFailuresNameTheirCause() {
        XCTAssertEqual(ChatPaster.promptNote(saved: false), "could not save to the clipboard")
        XCTAssertEqual(ChatPaster.openFailure(nil), "no Accessibility")
        let missing = CocoaError(.fileNoSuchFile)
        XCTAssertEqual(ChatPaster.openFailure(missing), missing.localizedDescription)
    }

    @MainActor
    func testModelsMenuKeepsTheDraftOpen() throws {
        let models = try dispatcher(
            #"echo '{"instance":"a","model":"x","models":[{"instance":"a","provider":"A","id":"x","name":"Chat","efforts":[]}]}'"#
        )
        let owner = controller(configuration: models)
        let (panel, _) = open(owner, models: models)
        let bar = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? ModelBar }.first)
        owner.pickerDataArrived(
            projects: [], threads: [OpenThread(id: "t", title: "T", project: "P")], for: owner.field!)
        let button = try XCTUnwrap(bar.subviews.first as? NSButton)
        spin(until: { bar.catalog != nil }, timeout: 5)
        var opened = 0
        owner.display.menu = { menu, gap, _ in
            XCTAssertEqual(gap, 3)
            opened += 1
            NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
            XCTAssertFalse(owner.idleTimer?.isValid == true)
            NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        }
        button.performClick(nil)
        XCTAssertEqual(opened, 1)
        XCTAssertTrue(owner.idleTimer?.isValid == true)
    }

    @MainActor
    func testOnlyTheOpenPickerAnswers() throws {
        var validation = ThreadValidation.current
        let configuration = try dispatcher("echo '[]'")
        let owner = controller(configuration: configuration, validate: { _ in validation })
        let icon = owner.prepareIcon(capture(), typeToOpen: true) {}
        owner.expandPanel(destination: .command) { _ in }
        // The first listing arrives after a second panel has asked again.
        owner.closeMirror()
        _ = owner.prepareIcon(capture(), typeToOpen: true) {}
        owner.expandPanel(destination: .command) { _ in }
        pause(0.6)
        let field = try XCTUnwrap(owner.field)
        let thread = OpenThread(id: "t", title: "Notes", project: "Demo")
        owner.pickerDataArrived(projects: [], threads: [thread], for: field)
        let stale = try XCTUnwrap(owner.preparePopup())
        stale.onPick(.target(.thread(id: "gone")))
        XCTAssertTrue(stale.search.stringValue.isEmpty)
        validation = .unavailable
        stale.onPick(.target(thread.target))
        XCTAssertNotEqual(owner.target, thread.target)
        validation = .current
        stale.onPick(.target(thread.target))
        XCTAssertEqual(owner.target, thread.target)
        XCTAssertTrue(stale.cachedLinked().isEmpty)
        XCTAssertTrue(stale.rowsFor("").isEmpty)
        stale.onSearch?("notes")
        XCTAssertNil(stale.results)
        stale.onPick(.addFolder)
        stale.onClose()
        XCTAssertFalse(icon.isVisible)
    }

    @MainActor
    func testTerminalTargetsListProjectsWithoutThreads() throws {
        let owner = controller()
        let (_, field) = open(owner, .claudeCode)
        let project = Project(title: "Demo", root: root.path)
        owner.pickerDataArrived(projects: [project], threads: [], for: field)
        XCTAssertTrue(owner.threads.isEmpty)
        owner.refreshRecents()
        pause(0.2)
        XCTAssertTrue(owner.threads.isEmpty)
    }

    @MainActor
    func testReplyPanelGivesUpTheKeysForGood() throws {
        let owner = controller()
        _ = owner.prepareIcon(capture(), typeToOpen: true) {}
        var opened: PromptPanel?
        owner.expandPanel(destination: .command) { opened = $0 }
        let panel = try XCTUnwrap(opened)
        owner.display.hasKeys = { _ in true }
        let target = SendTarget.thread(id: "one")
        let start = try XCTUnwrap(mirrorStart(ok: true, output: "", target: target, mirrors: true))
        XCTAssertTrue(
            owner.prepareMirror(start, typed: "Q", prompt: "Q", started: Date(), toThread: true, sentTo: target))
        XCTAssertTrue(panel.keyable)
        XCTAssertTrue(panel.firstResponder === owner.field)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
        XCTAssertFalse(panel.keyable)
        XCTAssertNotNil(owner.mirror)
        XCTAssertNotNil(owner.prepareNotice("✓ Added to thread", sentTo: target))
        panel.sendEvent(try mouse(panel, NSPoint(x: 3, y: 3)))
        XCTAssertFalse(panel.keyable)
        for action in ["closeReplyClicked:", "settleThread:", "openThreadClicked:", "runFailureAction:"] {
            XCTAssertTrue(NSApp.sendAction(NSSelectorFromString(action), to: owner, from: NSButton()), action)
        }
        XCTAssertNotNil(owner.mirror)
    }

    @MainActor
    func testLongNoticeForThisMacsThreadTakesTheWholeFooter() throws {
        let owner = controller()
        let (panel, field) = open(owner)
        let thread = OpenThread(
            id: "t", title: String(repeating: "Long title ", count: 14), project: String(repeating: "Team ", count: 20))
        owner.pickerDataArrived(projects: [], threads: [thread], for: field)
        // Too narrow for even the shortest label, so the destination has its own row until the notice.
        panel.setContentSize(NSSize(width: 270, height: panel.frame.height))
        try XCTUnwrap(owner.preparePopup()).onPick(.target(thread.target))
        XCTAssertEqual(
            owner.prepareNotice("✓ Added to thread", sentTo: thread.target),
            "Added to \(thread.title) · \(thread.project)")
        owner.replaceAttachments(context: CaptureContext(windowShot: capture()), images: [])
        let wrapped = String(repeating: "Copied to the thread ", count: 8)
        XCTAssertEqual(owner.prepareNotice(wrapped, sentTo: .thread(id: "gone")), wrapped)
        let chip = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? ChipButton }.first)
        XCTAssertTrue(chip.isHidden)
    }

    @MainActor
    func testTerminalScriptFailureIsReported() throws {
        var services = isolatedDelivery(root)
        let staging = services.staging
        services.executable = { _ in
            try? FileManager.default.removeItem(at: staging)
            return nil
        }
        let result = Controller.deliver(
            .codex, prompt: "Ask", images: [capture()], cwd: root.path, thread: nil, services: services)
        XCTAssertFalse(result.ok)
        XCTAssertFalse(result.output.isEmpty)
    }

    func testWindowListsWithoutDetailsAndServersWithoutFolders() throws {
        XCTAssertNil(
            Controller.windowShot(info: nil, pid: 1, region: nil, capture: root, directory: root) { _ in true })
        let bounds = CGRect(x: 0, y: 0, width: 10, height: 10).dictionaryRepresentation
        let info: [[String: Any]] = [
            [kCGWindowNumber as String: 7, kCGWindowOwnerPID as String: Int32(1), kCGWindowBounds as String: bounds]
        ]
        XCTAssertNil(
            Controller.windowShot(info: info, pid: 1, region: nil, capture: root, directory: root) { task in
                XCTAssertTrue(task.arguments?.contains("7") == true)
                return false
            })
        for (path, expected) in [("/usr/bin/true", true), ("/usr/bin/false", false)] {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: path)
            XCTAssertEqual(try Controller.succeeds(task), expected)
        }
        var window = WindowInfo(appName: "Browser", bundleID: "com.example.browser")
        window.document = "http://localhost:1/"
        XCTAssertNil(Controller.serverFolder(window))
        XCTAssertEqual(pickedFolders(.OK, [root]), [root])
        XCTAssertEqual(pickedFolders(.cancel, [root]), [])
    }

    @MainActor
    func testReducedMotionStopsTheSpinnerAndTheSlides() throws {
        _ = NSApplication.shared
        let original = Motion.reduced
        defer { Motion.reduced = original }
        XCTAssertNil(ActivityView(coder: NSCoder()))
        XCTAssertNil(ModelBar(coder: NSCoder()))
        XCTAssertNil(PopupCell(coder: NSCoder()))
        final class Spinner: NSProgressIndicator {
            var spins = false
            override func startAnimation(_ sender: Any?) { spins = true }
            override func stopAnimation(_ sender: Any?) { spins = false }
        }
        for still in [true, false] {
            Motion.reduced = { still }
            let spinner = Spinner()
            let view = ActivityView(spinner: spinner)
            let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
            window.contentView = view
            XCTAssertEqual(spinner.spins, !still)
            view.update([ToolLine(id: 1, label: "Build", state: .running)])
            let line = try XCTUnwrap(view.subviews.last?.subviews.first)
            // A new line lands at once, or starts one row lower and rises.
            XCTAssertEqual(line.alphaValue, still ? 1 : 0)
            XCTAssertEqual(line.frame.minY, still ? 0 : ActivityView.lineHeight)
            view.update([])
            // The setting can change while T3 works.
            Motion.reduced = { !still }
            NSWorkspace.shared.notificationCenter.post(
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
            XCTAssertEqual(spinner.spins, still)
            window.contentView = nil
            XCTAssertFalse(spinner.spins)
        }
    }

    @MainActor
    func testSendToAThreadWaitsForConfirmationAndStopsPollingOnceClosed() throws {
        var validation = ThreadValidation.changed
        var reads = 0
        var reading: () -> Void = {}
        let owner = controller(
            validate: { _ in validation },
            configured: {
                reads += 1
                reading()
            })
        let thread = OpenThread(id: "t", title: "Notes", project: "Demo")
        // A stalled Mac can miss the gap between two reads, so close there three times.
        for (mirrors, duringRead) in [(false, false), (true, false), (true, false), (true, false), (true, true)] {
            defaults.set(mirrors, forKey: mirrorRepliesKey)
            let (_, field) = open(owner)
            field.string = "Ask"
            owner.pickerDataArrived(projects: [], threads: [thread], for: field)
            validation = .current
            try XCTUnwrap(owner.preparePopup()).onPick(.target(thread.target))
            validation = .changed
            owner.send(shift: false) { _, _, _ in XCTFail("Sent to a changed thread") }
            XCTAssertTrue(field.isEditable)
            validation = .current
            var notice: String?
            owner.send(shift: false) { _, text, _ in notice = text }
            XCTAssertFalse(field.isEditable)
            // The picker stays shut while the prompt is on its way.
            XCTAssertTrue(owner.textView(field, doCommandBy: #selector(NSResponder.insertTab(_:))))
            XCTAssertNil(owner.preparePopup())
            spin(until: { notice != nil || owner.mirror != nil }, timeout: 5)
            XCTAssertEqual(notice != nil, !mirrors)
            // Each poll reads the configuration for T3's database.
            let sent = reads
            if mirrors { spin(until: { reads > sent + 2 }) }
            XCTAssertEqual(reads > sent + 2, mirrors)
            if duringRead {
                // Queued ahead of the read's own result.
                reading = { DispatchQueue.main.async { owner.closeMirror() } }
                spin(until: { owner.mirror == nil })
                reading = {}
            } else {
                // Let that read finish, so the panel closes while the next one is due.
                spin(until: { false }, timeout: 0.03)
                owner.closeMirror()
            }
            let closed = reads
            pause(5 * mirrorPollSeconds)
            XCTAssertEqual(reads, closed)
            XCTAssertNil(owner.mirror)
        }
        let now = Date()
        owner.beginMirror(
            .init(threadID: "t", toThread: true, since: "", prompt: "", started: now, shown: now, typed: "", turns: []))
        owner.updateReply(ReplyView(phase: .done, markdown: "", status: "", polling: false, offersOpen: false))
        // Without a panel, a late reply opens nothing and keeps the thread.
        XCTAssertNil(owner.field)
        XCTAssertEqual(owner.mirror?.threadID, "t")
    }

    @MainActor
    func testSettingsIgnoreRetiredControlsAndNameMissingApps() throws {
        _ = NSApplication.shared
        XCTAssertNil(LoginItem.system.shown(launchAgent: true))
        let menu = SettingsMenu(defaults: defaults)
        let names = menu.appsMenu(["com.apple.BluetoothFileExchange", "com.example.none"]).items.map(\.title)
        XCTAssertTrue(names.contains("com.example.none"))
        XCTAssertFalse(names.contains("com.apple.BluetoothFileExchange"))
        defaults.set(7, forKey: lastTargetMinutesKey)
        let owner = SettingsWindow(defaults: defaults) { _, _, _, _ in XCTFail("Unexpected write") }
        func build() -> NSWindow {
            owner.build(
                menuOwner: menu, applications: { _ in NSMenu() }, target: { .clipboard }, installed: { _ in true },
                loginEnabled: nil, accessibility: { true }, screenAccess: { true })
        }
        let window = build()
        XCTAssertTrue(build() === window)
        XCTAssertTrue(NSApp.sendAction(NSSelectorFromString("flipped:"), to: owner, from: NSButton()))
        XCTAssertTrue(NSApp.sendAction(NSSelectorFromString("pickMinutes:"), to: owner, from: NSPopUpButton()))
        XCTAssertEqual(defaults.integer(forKey: lastTargetMinutesKey), 7)
    }

    func testLateDispatchIsLoggedOnOneLine() throws {
        XCTAssertEqual(lateDispatchLine(ok: true, output: "a\n\nb"), "late dispatch finished: a | b")
        XCTAssertEqual(lateDispatchLine(ok: false, output: ""), "late dispatch failed: ")
        defaults.set(4001, forKey: receiverPortKey)
        defaults.set("secret", forKey: receiverTokenKey)
        let receiver = try XCTUnwrap(
            MacReceiver(
                config: Config(environment: ["SHOT_PROMPT_DISPATCH": "/bin/echo"], home: root), defaults: defaults,
                imageDirectory: root, probe: { _, _ in false }))
        receiver.context.onLateDispatch(true, "done")
        XCTAssertFalse(LaunchServices.system.probe("http://127.0.0.1:1", "secret"))
    }
}
