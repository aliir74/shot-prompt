import AppKit
import Carbon.HIToolbox
import XCTest

@testable import ShotPrompt
@testable import ShotPromptCore

// Real controls and menus on panels that are never ordered in.
final class MacPanelTests: XCTestCase {
    private var root: URL!
    private var board: NSPasteboard!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = try makeTempDir(self)
        board = NSPasteboard.withUniqueName()
        let suite = "ShotPromptTests." + UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { [board, defaults] in
            board?.releaseGlobally()
            defaults?.removePersistentDomain(forName: suite)
        }
    }

    @MainActor
    private func controller(
        frontmost: @escaping () -> NSRunningApplication? = { nil }, choose: @escaping () -> [String] = { [] },
        settle: @escaping Controller.SettleDispatch = { _, _ in XCTFail("Unexpected settle") }
    ) -> Controller {
        _ = NSApplication.shared
        let (folder, board, services) = (root.path, board!, isolatedDelivery(root))
        let configuration = Config(
            environment: ["SHOT_PROMPT_DISPATCH": "/bin/echo", "SHOT_PROMPT_T3_DB": folder + "/missing.db"], home: root)
        let owner = Controller(
            captureDirs: [], initialFolder: folder, replyPasteboard: { board }, resetFolder: { folder },
            pickerSource: .init(
                configuration: { configuration }, defaults: defaults, frontmost: frontmost, choose: { _ in choose() }),
            deliveryServices: { services }, settleDispatch: settle)
        owner.display = .init(
            icon: { _, _, _ in XCTFail("Unexpected icon") }, panel: { _ in XCTFail("Unexpected panel") },
            menu: { _, _, _ in XCTFail("Unexpected menu") }, forward: { _ in XCTFail("Unexpected key") })
        addTeardownBlock { @MainActor in owner.closeMirror() }
        return owner
    }

    private func capture(_ name: String = "capture.png") -> URL {
        let url = root.appendingPathComponent(name)
        writeImage(.png, to: url)
        return url
    }

    @MainActor
    private func open(_ owner: Controller, _ app: Target = .command) -> (PromptPanel, PromptTextView) {
        owner.buildPromptPanel(
            capture: capture(), anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: app, modelConfiguration: nil
        ) { _ in }
    }

    @MainActor
    private func buttons(_ panel: NSPanel, _ action: String) -> [NSButton] {
        panel.contentView?.subviews.compactMap { $0 as? NSButton }.filter { $0.action == NSSelectorFromString(action) }
            ?? []
    }

    @MainActor
    private func key(
        _ window: NSWindow, _ code: Int, _ text: String = "a", _ flags: NSEvent.ModifierFlags = [],
        type: NSEvent.EventType = .keyDown
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false,
                keyCode: UInt16(code)))
    }

    private func mouse(_ window: NSWindow, _ point: NSPoint) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @MainActor
    func testChipClickOpensAndClosesOnePickerWithoutShowingIt() throws {
        let owner = controller()
        let (panel, field) = open(owner)
        let chip = try XCTUnwrap(buttons(panel, "chipClicked:").first)
        XCTAssertTrue(chip.sendAction(chip.action, to: owner))
        let popup = try XCTUnwrap(panel.childWindows?.first)
        XCTAssertFalse(popup.isVisible)
        XCTAssertTrue(chip.sendAction(chip.action, to: owner))
        XCTAssertTrue(panel.childWindows?.isEmpty != false)
        XCTAssertTrue(owner.textView(field, doCommandBy: #selector(NSResponder.insertTab(_:))))
        let reopened = try XCTUnwrap(panel.childWindows?.first)
        // A click on the chip first takes the keys from the picker. That same click must not reopen it.
        field.string = "Not yet"
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: reopened)
        XCTAssertTrue(panel.childWindows?.isEmpty != false)
        XCTAssertTrue(chip.sendAction(chip.action, to: owner))
        XCTAssertTrue(panel.childWindows?.isEmpty != false)
        XCTAssertTrue(owner.textView(field, doCommandBy: #selector(NSResponder.insertTab(_:))))
        XCTAssertEqual(panel.childWindows?.count, 1)
        // While the picker is open, Return belongs to it.
        owner.send(shift: false) { _, _, _ in XCTFail("Sent behind the picker") }
        XCTAssertTrue(field.isEditable)
        XCTAssertTrue(owner.textView(field, doCommandBy: #selector(NSResponder.insertTab(_:))))
        let retired = NSButton()
        XCTAssertTrue(NSApp.sendAction(NSSelectorFromString("chipClicked:"), to: owner, from: retired))
        XCTAssertTrue(panel.childWindows?.isEmpty != false)
        XCTAssertTrue(owner.textView(field, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertNil(owner.field)
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testClosedPickerIsReplacedByABlankSpare() throws {
        let owner = controller()
        _ = open(owner)
        let first = try XCTUnwrap(owner.preparePopup())
        first.search.stringValue = "old query"
        XCTAssertTrue(owner.textView(try XCTUnwrap(owner.field), doCommandBy: #selector(NSResponder.insertTab(_:))))
        var waited = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { waited = true }
        spin(until: { waited })
        let spare = try XCTUnwrap(owner.sparePopup)
        let next = try XCTUnwrap(owner.preparePopup())
        XCTAssertTrue(next === spare)
        XCTAssertFalse(next === first)
        XCTAssertNil(owner.sparePopup)
        XCTAssertEqual(next.search.stringValue, "")
    }

    @MainActor
    func testGearMenuKeepsAnEmptyDraftOpenUntilItCloses() throws {
        let owner = controller()
        // Through the icon, which starts the idle timer and the focus observer.
        _ = owner.prepareIcon(capture(), typeToOpen: true) {}
        var opened: PromptPanel?
        owner.expandPanel(destination: .command) { opened = $0 }
        let panel = try XCTUnwrap(opened)
        XCTAssertTrue(owner.idleTimer?.isValid == true)
        // The fixture's dispatcher lists no models. The installed one would add a model bar here.
        XCTAssertFalse(panel.contentView!.subviews.contains { $0 is ModelBar })
        var menus: [NSMenu] = []
        owner.display.menu = { menu, gap, view in
            XCTAssertEqual(gap, 4)
            XCTAssertTrue(view.window === panel)
            menus.append(menu)
        }
        let gear = try XCTUnwrap(buttons(panel, "openSettings:").first)
        XCTAssertTrue(gear.sendAction(gear.action, to: owner))
        XCTAssertTrue(NSApp.sendAction(NSSelectorFromString("openSettings:"), to: owner, from: NSButton()))
        XCTAssertEqual(menus.count, 1)
        let menu = try XCTUnwrap(menus.first)
        let center = NotificationCenter.default
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        XCTAssertFalse(owner.idleTimer?.isValid == true)
        center.post(name: NSWindow.didResignKeyNotification, object: panel)
        XCTAssertNotNil(owner.field)
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
        XCTAssertTrue(owner.idleTimer?.isValid == true)
        XCTAssertTrue(panel.firstResponder === owner.field)
        // With the menu gone, losing the keys closes the empty draft again.
        center.post(name: NSWindow.didResignKeyNotification, object: panel)
        XCTAssertNil(owner.field)
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testIconKeysFollowSettingsAndEscapeDropsTheCapture() throws {
        let owner = controller()
        // The icon reads the app's own preferences. Override them for this process only.
        let standard = UserDefaults.standard
        let original = standard.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { standard.setVolatileDomain(original, forName: UserDefaults.argumentDomain) }
        func typing(_ on: Bool) {
            standard.setVolatileDomain(
                original.merging([typeToOpenKey: on, targetKey: Target.clipboard.rawValue]) { $1 },
                forName: UserDefaults.argumentDomain)
        }
        var icons: [(panel: PromptPanel, takesKeys: Bool)] = []
        var panels: [PromptPanel] = []
        var forwarded: [UInt16] = []
        owner.display = .init(
            icon: { p, visible, takesKeys in
                XCTAssertTrue(visible.contains(p.frame))
                icons.append((p, takesKeys))
            },
            panel: { panels.append($0) }, menu: { _, _, _ in XCTFail("Unexpected menu") },
            forward: { forwarded.append($0.keyCode) })
        typing(false)
        owner.showIcon(capture())
        NSApp.sendEvent(try key(icons[0].panel, kVK_Shift, "", .shift, type: .flagsChanged))
        let activated = NSWorkspace.didActivateApplicationNotification
        NSWorkspace.shared.notificationCenter.post(
            name: activated, object: nil, userInfo: [NSWorkspace.applicationUserInfoKey: NSRunningApplication.current])
        NSApp.sendEvent(try key(icons[0].panel, kVK_ANSI_V, "v", .command))
        XCTAssertEqual(forwarded, [UInt16(kVK_ANSI_V)])
        XCTAssertTrue(panels.isEmpty)

        typing(true)
        owner.showIcon(capture("second.png"))
        XCTAssertEqual(icons.map(\.takesKeys), [false, true])
        NSApp.sendEvent(try key(icons[1].panel, kVK_ANSI_A))
        XCTAssertEqual(panels.count, 1)
        XCTAssertEqual(owner.field?.string, "a")
        XCTAssertFalse(panels[0].isVisible)
        owner.closeMirror()

        owner.showIcon(capture("third.png"))
        NSApp.sendEvent(try key(icons[2].panel, kVK_Escape, "\u{1b}"))
        NSApp.sendEvent(try key(icons[2].panel, kVK_ANSI_A))
        XCTAssertEqual(panels.count, 1)
        XCTAssertEqual(forwarded.count, 1)
        XCTAssertTrue(icons.allSatisfy { !$0.panel.isVisible })
    }

    @MainActor
    func testReplyPanelTakesKeysOnBackgroundClickAndSettlesByShortcut() throws {
        var settled: [[String]] = []
        let owner = controller(settle: { arguments, _ in settled.append(arguments) })
        let (panel, field) = open(owner)
        field.string = "Question"
        let now = Date()
        let target = SendTarget.thread(id: "one")
        let start = try XCTUnwrap(mirrorStart(ok: true, output: "", target: target, mirrors: true))
        XCTAssertTrue(
            owner.prepareMirror(
                start, typed: "Question", prompt: "Question", started: now, toThread: true, sentTo: target))
        XCTAssertFalse(panel.keyable)
        XCTAssertFalse(try XCTUnwrap(panel.onSettleKey)())
        panel.sendEvent(try mouse(panel, NSPoint(x: 3, y: 3)))
        XCTAssertTrue(panel.keyable)
        XCTAssertTrue(panel.firstResponder === owner.field)
        owner.updateReply(
            ReplyView(phase: .done, markdown: "Reply", status: "Done", polling: false, offersOpen: false))
        XCTAssertTrue(try XCTUnwrap(panel.onSettleKey)())
        XCTAssertEqual(settled, [["--thread", "one", "--settle"]])
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testRetiredControlsLeaveTheCurrentDraftAlone() throws {
        let owner = controller()
        let (panel, field) = open(owner)
        field.string = "Keep"
        for action in ["chipClicked:", "openSettings:", "sendClicked:"] {
            XCTAssertTrue(NSApp.sendAction(NSSelectorFromString(action), to: owner, from: NSButton()), action)
        }
        owner.textDidChange(Notification(name: NSText.didChangeNotification, object: NSTextView()))
        XCTAssertEqual(owner.field?.string, "Keep")
        XCTAssertFalse(panel.isVisible)
        owner.closeMirror()
        owner.refreshRecents()
        XCTAssertNil(owner.preparePopup())
        owner.send(shift: false) { _, _, _ in XCTFail("Sent without a capture") }
    }

    @MainActor
    func testControlsPassModifiedKeysOnAndIgnoreTheMouseForFocus() throws {
        _ = NSApplication.shared
        final class Sink: NSView {
            var codes: [UInt16] = []
            override func keyDown(with event: NSEvent) { codes.append(event.keyCode) }
        }
        let window = PromptPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 80), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        let sink = Sink(frame: window.contentView!.bounds)
        window.contentView = sink
        let chip = ChipButton(frame: NSRect(x: 0, y: 0, width: 60, height: 20))
        let thumb = ThumbView(frame: NSRect(x: 80, y: 0, width: 40, height: 40))
        var handled: [String] = []
        chip.onKey = { _, _ in handled.append("chip") }
        thumb.onKey = { _, _ in handled.append("thumb") }
        for view in [chip, thumb] as [NSView] {
            sink.addSubview(view)
            view.keyDown(with: try key(window, kVK_Delete, "\u{7f}"))
            view.keyDown(with: try key(window, kVK_ANSI_C, "c", .command))
            view.resetCursorRects()
        }
        XCTAssertEqual(handled, ["chip", "thumb"])
        XCTAssertEqual(sink.codes, [UInt16(kVK_ANSI_C), UInt16(kVK_ANSI_C)])
        let fold = FoldButton(frame: chip.frame)
        sink.addSubview(fold)
        fold.resetCursorRects()

        // The current event decides whether a click is asking for focus.
        NSApp.postEvent(try mouse(window, .zero), atStart: true)
        XCTAssertNotNil(NSApp.nextEvent(matching: .leftMouseDown, until: .distantPast, inMode: .default, dequeue: true))
        XCTAssertFalse(chip.becomeFirstResponder())
        XCTAssertFalse(thumb.becomeFirstResponder())
        NSApp.postEvent(try key(window, kVK_Tab, "\t"), atStart: true)
        XCTAssertNotNil(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true))
        XCTAssertTrue(thumb.becomeFirstResponder())
    }

    @MainActor
    func testDecodedButtonNeverTakesTheKeyboard() throws {
        let button = FirstMouseButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        button.title = "Copy"
        let data = try NSKeyedArchiver.archivedData(withRootObject: button, requiringSecureCoding: false)
        let decoder = try NSKeyedUnarchiver(forReadingFrom: data)
        decoder.requiresSecureCoding = false
        let decoded = try XCTUnwrap(
            decoder.decodeObject(of: [FirstMouseButton.self], forKey: NSKeyedArchiveRootObjectKey) as? FirstMouseButton)
        XCTAssertEqual(decoded.title, "Copy")
        XCTAssertTrue(decoded.refusesFirstResponder)
    }

    @MainActor
    func testComposerSearchStaysInTheFocusedWindow() throws {
        // Opaque handles only: every attribute comes from the fixture.
        let ids = (1...6).map { AXUIElementCreateApplication(pid_t($0)) }
        let (app, front, back, frontInput, backInput) = (ids[0], ids[1], ids[2], ids[3], ids[4])
        let role = composerRole
        var focusedWindow: CFTypeRef? = front
        var roots: [AXUIElement]? = [front, back]
        func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            switch (name, element) {
            case (kAXWindowsAttribute, app): return roots as CFTypeRef?
            case (kAXFocusedWindowAttribute, app): return focusedWindow
            case (kAXChildrenAttribute, front): return [frontInput] as CFTypeRef
            case (kAXChildrenAttribute, back): return [backInput] as CFTypeRef
            case (kAXRoleAttribute, frontInput), (kAXRoleAttribute, backInput): return role as CFTypeRef
            case ("AXDOMClassList", frontInput), ("AXDOMClassList", backInput):
                return [composerClass] as CFTypeRef
            default: return nil
            }
        }
        XCTAssertEqual(Controller.composer(in: app, attribute: read), frontInput)
        focusedWindow = "not a window" as CFTypeRef
        roots = [back]
        XCTAssertEqual(Controller.composer(in: app, attribute: read), backInput)
        roots = nil
        XCTAssertNil(Controller.composer(in: app, attribute: read))

        var range = CFRange(location: 7, length: 2)
        var point = CGPoint(x: 1, y: 2)
        let selection = AXValueCreate(.cfRange, &range)
        let wrong = AXValueCreate(.cgPoint, &point)
        XCTAssertEqual(Controller.caret(in: app) { _, _ in selection }, 7)
        XCTAssertNil(Controller.caret(in: app) { _, _ in wrong })
        XCTAssertNil(Controller.caret(in: app) { _, _ in "text" as CFTypeRef })
        XCTAssertNil(Controller.caret(in: app) { _, _ in nil })
    }

    @MainActor
    func testMenuBarIconPreferenceAcceptsLaunchArgumentText() {
        let owner = SettingsMenu(defaults: defaults)
        XCTAssertTrue(owner.showsMenuBarIcon)
        for (value, shown) in [(false, false), (true, true), ("NO", false), ("YES", true), ("0", false)]
            as [(Any, Bool)]
        {
            defaults.set(value, forKey: showMenuBarIconKey)
            XCTAssertEqual(owner.showsMenuBarIcon, shown, "\(value)")
        }
    }

    @MainActor
    func testInstalledTargetsAndMenusUseThisMacWithoutChangingIt() throws {
        _ = NSApplication.shared
        XCTAssertTrue(isInstalled(.clipboard))
        for target in Target.allCases {
            if let cli = target.executable {
                XCTAssertEqual(isInstalled(target), cliPath(cli) != nil)
            } else if target.isChatApp {
                let found = target.bundleIDs.contains {
                    NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
                }
                XCTAssertEqual(isInstalled(target), found)
            }
        }
        XCTAssertNil(cliPath("shot-prompt-no-such-command"))
        XCTAssertEqual(Controller.DeliveryServices.system.staging, stagedRoot)
        _ = Controller.ReplyWorkspace.system.t3Application()

        var reads = 0
        let login = LoginItem(
            enabled: {
                reads += 1
                return true
            }, register: { XCTFail("Registered") }, unregister: { XCTFail("Unregistered") })
        let owner = SettingsMenu(defaults: defaults, login: login)
        defaults.set(["com.apple.finder", "test.not.installed"], forKey: ContextSettingKey.excludedApps)
        let menu = owner.newMenu()
        owner.menuNeedsUpdate(menu)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(menu.item(withTitle: "Open at login")?.state, .on)
        let apps = owner.appsMenu(["com.apple.finder", "test.not.installed"])
        XCTAssertTrue(apps.items.contains { $0.title == "Finder" && $0.state == .on })
        XCTAssertTrue(apps.items.contains { $0.title == "test.not.installed" && $0.state == .on })
    }
}
