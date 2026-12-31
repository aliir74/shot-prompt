import AppKit
import XCTest

@testable import ShotPrompt
@testable import ShotPromptCore

// A controller whose clipboard, dispatcher, windows and keys all stay inside the test.
class PanelTestCase: XCTestCase {
    var root: URL!
    var board: NSPasteboard!
    var defaults: UserDefaults!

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

    // Nothing reaches the screen, the keyboard or the speaker unless a test replaces that part.
    var hidden: Controller.Display {
        .init(
            icon: { _, _, _ in XCTFail("Unexpected icon") }, panel: { _ in XCTFail("Unexpected panel") },
            menu: { _, _, _ in XCTFail("Unexpected menu") }, forward: { _ in XCTFail("Unexpected key") },
            beep: { XCTFail("Unexpected beep") })
    }

    @MainActor
    func controller(
        frontmost: @escaping () -> NSRunningApplication? = { nil }, choose: @escaping () -> [String] = { [] },
        configuration: Config? = nil, delivery: Controller.DeliveryServices? = nil,
        workspace: Controller.ReplyWorkspace = .init(
            t3Application: { nil }, launch: { _ in XCTFail("Unexpected launch") },
            open: { _, _ in XCTFail("Unexpected link") }),
        validate: @escaping (OpenThread) -> ThreadValidation = { _ in .current },
        preview: @escaping (NSPopover, NSView) -> Void = { _, _ in XCTFail("Unexpected preview") },
        settle: @escaping Controller.SettleDispatch = { _, _ in XCTFail("Unexpected settle") },
        configured: @escaping () -> Void = {}
    ) -> Controller {
        _ = NSApplication.shared
        let (folder, board, services) = (root.path, board!, delivery ?? isolatedDelivery(root))
        let configuration =
            configuration
            ?? Config(
                environment: ["SHOT_PROMPT_DISPATCH": "/bin/echo", "SHOT_PROMPT_T3_DB": folder + "/missing.db"],
                home: root)
        let owner = Controller(
            captureDirs: [], initialFolder: folder, replyPasteboard: { board }, replyWorkspace: workspace,
            resetFolder: { folder },
            pickerSource: .init(
                configuration: {
                    configured()
                    return configuration
                }, defaults: defaults, frontmost: frontmost, choose: { _ in choose() }),
            deliveryServices: { services }, validateLocalThread: validate, presentPreview: preview, liveFn: { false },
            settleDispatch: settle)
        owner.display = hidden
        addTeardownBlock { @MainActor in owner.closeMirror() }
        return owner
    }

    func capture(_ name: String = "capture.png") -> URL {
        let url = root.appendingPathComponent(name)
        writeImage(.png, to: url)
        return url
    }

    @MainActor
    func open(
        _ owner: Controller, _ app: Target = .command, capture url: URL? = nil, models: Config? = nil
    ) -> (PromptPanel, PromptTextView) {
        owner.buildPromptPanel(
            capture: url ?? capture(), anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: app, modelConfiguration: models
        ) { _ in }
    }

    @MainActor
    func buttons(_ panel: NSPanel, _ action: String) -> [NSButton] {
        panel.contentView?.subviews.compactMap { $0 as? NSButton }.filter { $0.action == NSSelectorFromString(action) }
            ?? []
    }

    @MainActor
    func key(
        _ window: NSWindow, _ code: Int, _ text: String = "a", _ flags: NSEvent.ModifierFlags = [],
        type: NSEvent.EventType = .keyDown
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false,
                keyCode: UInt16(code)))
    }

    func mouse(_ window: NSWindow, _ point: NSPoint) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @MainActor
    func fields(_ panel: NSPanel) -> [NSTextField] {
        panel.contentView?.subviews.compactMap { $0 as? NSTextField } ?? []
    }
}

// An app that is running only as far as the test is concerned.
final class FakeApp: NSRunningApplication, @unchecked Sendable {
    let bundle: String
    let pid: pid_t
    var front: Bool
    var comesForward = true
    var activations = 0

    init(bundle: String, pid: pid_t = 1, front: Bool = false) {
        (self.bundle, self.pid, self.front) = (bundle, pid, front)
        super.init()
    }

    override var bundleIdentifier: String? { bundle }
    override var processIdentifier: pid_t { pid }
    override var localizedName: String? { "Fixture" }
    override var isActive: Bool { front }
    override func activate(options: NSApplication.ActivationOptions = []) -> Bool {
        activations += 1
        return comesForward
    }
}
