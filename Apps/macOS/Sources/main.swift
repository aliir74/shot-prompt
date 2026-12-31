// ShotPrompt: take a screenshot (macOS's own or Shottr's), start typing, and the screenshot plus
// your words open as a new T3 Code thread. The todo board's "hover a card and
// type" launcher, for screenshots.
//
// macOS saves its captures to the Desktop (or the screencapture "location"),
// Shottr to ~/Pictures as SCR-*.png ("Save after capture" on); both tag the
// file as a screen capture. A new one in either folder pops a small thumbnail icon at the capture's
// top-left corner (by the mouse when the region is unknown). Typing, or clicking the icon, opens the prompt
// panel. Both are non-activating: they take the keyboard without bringing this
// app forward, so no Accessibility or Input Monitoring permission is needed.
// Enter sends the prompt through `t3-dispatch --image`. The icon stays when you
// switch apps and goes on Esc, a Cmd/Ctrl shortcut, or 20 seconds idle. While
// the prompt is empty, Esc, switching apps, or 5 seconds idle closes the
// panel; once you have typed, only Esc does. Cmd shortcuts in the panel edit
// the prompt. Dictation (holding Fn, or Wispr Flow using the microphone with
// any hotkey or hands-free) opens the prompt from the icon and keeps an empty
// prompt open while you talk and a little after. A chip at the bottom right
// names where Enter sends: blue for one of T3's open threads, grey for a new
// thread in a project. Tab or a click on it opens a search popup under the
// panel (open threads, then projects); it takes the keys without bringing
// this app forward, and Esc closes it before the panel.
// With the pasteIntoT3 setting on, a capture taken in T3 Code skips all of
// that and lands in the chat open there, as if you pressed Cmd+V in it,
// on a new line when text comes before the caret.
// Each capture also reads the window it was taken in (app, title, page
// address or file). The panel shows that as chips you can remove, the prompt
// carries it in a <capture-context> block, and it picks the T3 project. The
// menu bar menu holds the privacy settings for it. With the drag that made
// the capture known, it also names the UI element under it and can add a
// shot of the whole window with the capture outlined. A capture taken while
// you type adds to the prompt's screenshots.
// After a send to T3 Code (the Custom command target) the panel stays open:
// it hands the keys back to the app in front, shows the thread's reply as it
// arrives (read from T3's database), takes follow-ups into that thread and
// captures that join them, and closes only on Esc while focused or its ×.
// The "Show T3 replies" setting turns this off; Shift+Enter inverts it for one send.

// This file is the AppKit shell: windows, views, event monitors, timers and
// observers. Every decision it acts on lives in ShotPromptCore, which has the tests.

import AppKit
import Carbon.HIToolbox
import CoreAudio
import ServiceManagement
import ShotPromptCore
import ShotPromptPresentation

// Posted by the settings menu after each change, so an open panel follows it.
var settingsChangedNotification: Notification.Name { Notification.Name("ShotPromptSettingsChanged") }

let config = Config(
    environment: ProcessInfo.processInfo.environment,
    home: FileManager.default.homeDirectoryForCurrentUser,
    screenshotLocation: UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"))

// Where Enter sends: read at every use, so a change in the menu applies at once.
func currentTarget() -> Target {
    currentTarget(
        stored: UserDefaults.standard.string(forKey: targetKey),
        dispatchFromEnvironment: config.dispatchFromEnvironment, isInstalled: isInstalled)
}

func isInstalled(_ t: Target) -> Bool {
    if let cli = t.executable { return cliPath(cli) != nil }
    if t.isChatApp { return appURL(t) != nil }
    if t == .clipboard { return true }
    return FileManager.default.isExecutableFile(atPath: config.dispatchBin)
}

// The chat app's bundle, by the first of its bundle IDs found.
func appURL(_ t: Target) -> URL? {
    t.bundleIDs.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
}

// The screenshots and prompt on the clipboard: the first image and the
// prompt in one item (a chat box takes the image, a text field the prompt),
// then one item per other image. Main thread.
func copyToClipboard(images: [URL], prompt: String, pasteboard: NSPasteboard = .general) -> Bool {
    let pngs = images.compactMap(pngData(of:))
    guard let first = pngs.first else { return false }
    let item = NSPasteboardItem()
    item.setData(first, forType: .png)
    item.setString(prompt, forType: .string)
    let rest = pngs.dropFirst().map { png -> NSPasteboardItem in
        let i = NSPasteboardItem()
        i.setData(png, forType: .png)
        return i
    }
    pasteboard.clearContents()
    return pasteboard.writeObjects([item] + rest)
}

func cliPath(_ name: String) -> String? {
    findExecutable(name, in: cliSearchPath(home: config.home))
}

func recentFolders(in defaults: UserDefaults = .standard) -> [String] {
    defaults.stringArray(forKey: recentFoldersKey) ?? []
}

// Only t3-dispatch knows --list-threads: another command might take it for a prompt.
func refreshLinkedThreads(
    configuration: Config, worker: DispatchQueue = .global(), timeout: TimeInterval = 6,
    then done: @escaping (LinkedThreadListing) -> Void
) {
    guard listsLinkedThreads(dispatchBin: configuration.dispatchBin) else { return }
    // The process can leave an output pipe open after termination. Bound
    // the picker's wait too. Only the first result reaches this composer.
    var receive: ((LinkedThreadListing) -> Void)? = done
    func finish(_ listing: LinkedThreadListing) {
        receive?(listing)
        receive = nil
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
        finish(LinkedThreadListing(ok: false, output: ""))
    }
    worker.async {
        let (ok, out) = runDispatcher(
            executable: configuration.dispatchBin, arguments: listThreadsArguments,
            environment: configuration.environment, home: configuration.home, search: SearchRequest())
        let listing = LinkedThreadListing(ok: ok, output: out)
        DispatchQueue.main.async { finish(listing) }
    }
}

// T3's projects (when T3 is there) and the folders you sent to.
func allProjects(configuration: Config = config, defaults: UserDefaults = .standard) -> [Project] {
    mergeProjects(t3: loadProjects(databasePath: configuration.t3Database), recent: recentFolders(in: defaults))
}

// The folder dialog behind "Add project folder…", in the menu bar menu and
// the panel's popup: the folders you choose join the recent ones. Returns
// them, first chosen first; empty when you cancel.
func chooseProjectFolders(
    defaults: UserDefaults = .standard,
    present: (NSOpenPanel) -> [URL] = { panel in
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.urls : []
    }
) -> [String] {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = true
    panel.prompt = "Add"
    let paths = present(panel).map(\.path)
    guard !paths.isEmpty else { return [] }
    var list = recentFolders(in: defaults)
    for path in paths.reversed() { list = rememberFolder(path, in: list) }
    defaults.set(list, forKey: recentFoldersKey)
    return paths
}

func defaultFolder(configuration: Config = config, defaults: UserDefaults = .standard) -> String {
    startFolder(
        environment: configuration.cwdFromEnvironment, recent: recentFolders(in: defaults), home: configuration.home,
        lastTargetMinutes: lastTargetMinutes(defaults.object(forKey: lastTargetMinutesKey)))
}

// Screenshots copied for a CLI or chat app to read after the panel is gone; kept a day.
let stagedRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("ShotPrompt/sent")

final class PromptPanel: NSPanel {
    // Off while "✓ Added to" shows, so the keys go back to the app in front,
    // and on a reply panel once you leave it, until a click takes them back.
    var keyable = true
    override var canBecomeKey: Bool { keyable }
    // A reply panel hears each click first, to take the keys back on a click.
    var onMouseDown: ((NSEvent) -> Void)?
    // A reply panel settles its thread on Cmd+Shift+S; true when it did.
    var onSettleKey: (() -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown { onMouseDown?(event) }
        super.sendEvent(event)
    }

    // Cmd+A, Cmd+V and the other edit shortcuts, which a menu bar would map.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let m = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if settleShortcut(
            characters: event.charactersIgnoringModifiers, keyCode: event.keyCode,
            command: m.contains(.command), shift: m.contains(.shift),
            option: m.contains(.option), control: m.contains(.control)),
            onSettleKey?() == true
        {
            return true
        }
        if let name = editCommand(
            characters: event.charactersIgnoringModifiers, keyCode: event.keyCode,
            command: m.contains(.command), shift: m.contains(.shift),
            option: m.contains(.option), control: m.contains(.control)),
            let responder = firstResponder, responder.tryToPerform(Selector(name), with: self)
        {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// Only the transparent shadow padding may extend past the menu bar.
// AppKit would otherwise shift the whole glow away from the thumbnail.
private final class CaptureGlowPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

// Keep the glow outside the clickable panel so it never intercepts a click.
private func animateCapture(_ panel: NSPanel, visible: NSRect) {
    RunLoop.main.add(captureTimer(panel, visible: visible, clock: { CACurrentMediaTime() }), forMode: .common)
}

func captureTimer(_ panel: NSPanel, visible: NSRect, clock: @escaping @Sendable () -> CFTimeInterval) -> Timer {
    let rest = panel.frame
    let glow = CaptureGlowPanel(
        contentRect: rest.insetBy(dx: -28, dy: -28),
        styleMask: [.nonactivatingPanel, .borderless],
        backing: .buffered, defer: false)
    glow.hidesOnDeactivate = false
    glow.level = panel.level
    glow.collectionBehavior = panel.collectionBehavior
    glow.isOpaque = false
    glow.backgroundColor = .clear
    glow.hasShadow = false
    glow.ignoresMouseEvents = true
    let halo = NSView(frame: glow.contentView!.bounds)
    halo.wantsLayer = true
    let layer = CALayer()
    layer.frame = halo.bounds.insetBy(dx: 26, dy: 26)
    layer.cornerRadius = 14
    layer.backgroundColor = NSColor.systemBlue.cgColor
    layer.shadowColor = NSColor.systemBlue.cgColor
    layer.shadowOffset = .zero
    layer.shadowOpacity = 1
    layer.shadowRadius = 12
    halo.layer?.addSublayer(layer)
    glow.contentView = halo
    glow.alphaValue = 0
    panel.addChildWindow(glow, ordered: .below)

    // Bounce down instead when there isn't room above the capture.
    let direction: CGFloat = visible.maxY - rest.maxY >= 29 ? 1 : -1
    let start = clock()
    let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak panel] timer in
        let t = clock() - start
        guard let panel, panel.isVisible, panel.alphaValue > 0, t < 1.6 else {
            timer.invalidate()
            if let panel, panel.isVisible, panel.frame.origin != rest.origin {
                panel.setFrameOrigin(rest.origin)
            }
            panel?.removeChildWindow(glow)
            glow.orderOut(nil)
            return
        }
        if t < 0.8 {
            let phase = t / 0.8
            let rise =
                max(0, 1 - pow((phase - 0.22) / 0.22, 2)) * 29
                + max(0, 1 - pow((phase - 0.61) / 0.17, 2)) * 12
                + max(0, 1 - pow((phase - 0.89) / 0.11, 2)) * 4
            panel.setFrameOrigin(NSPoint(x: rest.minX, y: rest.minY + direction * rise.rounded()))
        } else if panel.frame.origin != rest.origin {
            panel.setFrameOrigin(rest.origin)
        }
        glow.alphaValue = pow(sin(.pi * t / 0.8), 2)
    }
    return timer
}

// The capture icon. It handles the click itself, so the click opens the
// prompt instead of moving the window, and works before the icon is key.
final class ClickView: NSView {
    var onClick: () -> Void = {}

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { onClick() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    // VoiceOver's press opens the prompt too.
    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }
}

// A button that works on the first click while its panel does not have the
// keys, and never takes them: a reply panel hands the keys back to your app.
class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        refusesFirstResponder = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        refusesFirstResponder = true
    }
}

// A copy button on a code block or quote: it carries the text it copies.
// A context chip. A click removes it, as before; with Shift+Tab from the
// prompt it also takes the keyboard, so chips can be removed without a mouse.
final class ChipButton: FirstMouseButton {
    private static let inset: CGFloat = 6
    var chipWidth: CGFloat { fittingSize.width + 2 * Self.inset }

    override func draw(_ dirtyRect: NSRect) {
        // The failure action shares keyboard handling but uses a native push bezel.
        guard !isBordered, let cell else { return super.draw(dirtyRect) }
        NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.14 : 0.06).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        // Inset the actual drawing area even when the label hits the width cap.
        cell.draw(withFrame: bounds.insetBy(dx: Self.inset, dy: 0), in: self)
    }

    var onKey: ((ChipKey, NSEvent) -> Void)?
    override var acceptsFirstResponder: Bool { isEnabled && onKey != nil }
    override var canBecomeKeyView: Bool { isEnabled && onKey != nil }
    override func keyDown(with event: NSEvent) {
        guard let onKey, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        onKey(chipKey(keyCode: event.keyCode), event)
    }
    // A click removes the chip; it must not leave the keys on a chip about to go.
    override func becomeFirstResponder() -> Bool {
        NSApp.currentEvent?.type == .leftMouseDown ? false : super.becomeFirstResponder()
    }
}

// The panel's capture thumbnail. Shift+Tab can reach it, Space shows the
// capture; a click shows it too (by its gesture) without taking the keys.
final class ThumbView: NSImageView {
    var onKey: ((ChipKey, NSEvent) -> Void)?
    var onPress: (() -> Void)?
    // A soft shadow under the capture, in a view of its own behind it: the
    // image view clips to its rounded corners, which would clip a shadow too.
    let shadowView = NSView()
    private var focused = false

    // Rounded, with a hairline edge and a shadow, so the capture reads as a
    // picture on any background. `radius` is smaller in the reply header.
    func frameCapture(radius: CGFloat) {
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.masksToBounds = true
        shadowView.wantsLayer = true
        shadowView.layer?.cornerRadius = radius
        shadowView.layer?.shadowOpacity = 0.22
        shadowView.layer?.shadowRadius = 2
        shadowView.layer?.shadowOffset = CGSize(width: 0, height: -1)
        shadowView.autoresizingMask = autoresizingMask
        if let sup = superview, shadowView.superview !== sup {
            sup.addSubview(shadowView, positioned: .below, relativeTo: self)
        }
        shadowView.frame = frame
        paintEdge()
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        shadowView.frame = frame
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        shadowView.frame = frame
    }

    override func removeFromSuperview() {
        shadowView.removeFromSuperview()
        super.removeFromSuperview()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paintEdge()
    }

    private func paintEdge() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderWidth = focused ? 2 : 0.5
            layer?.borderColor =
                (focused
                ? NSColor.keyboardFocusIndicatorColor
                : NSColor.labelColor.withAlphaComponent(0.22)).cgColor
            // The shadow needs a filled shape to fall from; the image covers it.
            shadowView.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            shadowView.layer?.shadowColor = NSColor.black.cgColor
        }
    }

    override var acceptsFirstResponder: Bool { onKey != nil }
    override var canBecomeKeyView: Bool { onKey != nil }
    override func becomeFirstResponder() -> Bool {
        guard NSApp.currentEvent?.type != .leftMouseDown, super.becomeFirstResponder() else { return false }
        focused = true
        paintEdge()
        return true
    }
    override func resignFirstResponder() -> Bool {
        focused = false
        paintEdge()
        return super.resignFirstResponder()
    }
    override func keyDown(with event: NSEvent) {
        guard let onKey, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        onKey(chipKey(keyCode: event.keyCode), event)
    }
    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return onPress != nil
    }
}

final class CopyButton: FirstMouseButton {
    var text = ""
}

// An earlier reply's one line: a click opens or closes it.
final class FoldButton: FirstMouseButton {
    var turn = 0
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

// The reply's document view: its blocks stack down from the top.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

// While T3 works: the system spinner fixed at the top, and under it the
// latest tool calls. A new call slides in at the bottom and pushes the older ones up.
final class ActivityView: NSView {
    static let dotsHeight: CGFloat = 16
    static let lineHeight: CGFloat = 18
    static let gap: CGFloat = 2

    private let spinner = NSProgressIndicator()
    private let clip = FlippedView()
    private var labels: [Int: NSTextField] = [:]
    private var lines: [ToolLine] = []

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: Self.dotsHeight))
        wantsLayer = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = true
        spinner.frame = NSRect(x: 0, y: 1, width: 14, height: 14)
        addSubview(spinner)
        clip.wantsLayer = true
        clip.layer?.masksToBounds = true
        clip.frame = NSRect(
            x: 0, y: Self.dotsHeight + Self.gap, width: bounds.width,
            height: CGFloat(tickerLineCount) * Self.lineHeight)
        clip.autoresizingMask = [.width]
        addSubview(clip)
        setContentHuggingPriority(.required, for: .vertical)
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel("T3 is working")
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(motionSettingChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    deinit { NSWorkspace.shared.notificationCenter.removeObserver(self) }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        NSSize(
            width: NSView.noIntrinsicMetric,
            height: Self.dotsHeight + (lines.isEmpty ? 0 : Self.gap + clip.frame.height))
    }

    // The animation stops when the view leaves the window, so it starts on each arrival.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        startSpinner()
    }

    // Reduce Motion turned on or off mid-reply.
    @objc private func motionSettingChanged() {
        startSpinner()
    }

    // With Reduce Motion on, the spinner stands still.
    private func startSpinner() {
        guard window != nil else { return spinner.stopAnimation(nil) }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            spinner.stopAnimation(nil)
        } else {
            spinner.startAnimation(nil)
        }
    }

    // Lines that stay move to their new row, new ones rise in from below the
    // last row, and ones that drop off slide up out of the top.
    func update(_ new: [ToolLine]) {
        guard new != lines else { return }
        let grew = lines.isEmpty != new.isEmpty
        lines = new
        if grew { invalidateIntrinsicContentSize() }
        let h = Self.lineHeight
        let width = clip.bounds.width
        let ids = Set(new.map(\.id))
        let leaving = labels.filter { !ids.contains($0.key) }.map(\.value)
        for (id, _) in labels where !ids.contains(id) { labels[id] = nil }
        var moves: [(NSTextField, NSRect)] = []
        for (i, line) in new.enumerated() {
            let target = NSRect(x: 0, y: CGFloat(i) * h, width: width, height: h)
            let l =
                labels[line.id]
                ?? {
                    let l = NSTextField(labelWithString: "")
                    l.lineBreakMode = .byTruncatingTail
                    l.maximumNumberOfLines = 1
                    l.cell?.usesSingleLineMode = true
                    l.isSelectable = false
                    l.autoresizingMask = [.width]
                    l.frame = target.offsetBy(dx: 0, dy: h)
                    l.alphaValue = 0
                    clip.addSubview(l)
                    labels[line.id] = l
                    return l
                }()
            style(l, line)
            moves.append((l, target))
        }
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup(
            { ctx in
                ctx.duration = still ? 0 : 0.35
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for (l, target) in moves {
                    l.animator().frame = target
                    l.animator().alphaValue = 1
                }
                for l in leaving {
                    l.animator().frame = l.frame.offsetBy(dx: 0, dy: -h)
                    l.animator().alphaValue = 0
                }
            }, completionHandler: { for view in leaving { view.removeFromSuperview() } })
    }

    private func style(_ l: NSTextField, _ line: ToolLine) {
        let mark: String
        let color: NSColor
        var markColor: NSColor?
        switch line.state {
        case .running:
            mark = "›"
            color = .labelColor
        case .done:
            mark = "✓"
            color = .tertiaryLabelColor
        // A failed call stands out from the finished ones by its red mark.
        case .failed:
            mark = "✕"
            color = .tertiaryLabelColor
            markColor = .systemRed
        }
        // A tab stop lines the labels up, whatever the mark's width.
        let para = NSMutableParagraphStyle()
        para.tabStops = [NSTextTab(textAlignment: .left, location: 14)]
        para.lineBreakMode = .byTruncatingTail
        let text = NSMutableAttributedString(
            string: mark + "\t",
            attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: markColor ?? color,
                .paragraphStyle: para,
            ])
        text.append(
            NSAttributedString(
                string: line.label,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11), .foregroundColor: color, .paragraphStyle: para,
                ]))
        l.attributedStringValue = text
        l.toolTip = line.label
    }
}

final class PanelSurface: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
}

// NSTextView has no placeholder of its own.
final class PromptTextView: NSTextView {
    var placeholder = ""

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, let font else { return }
        let x = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0)
        (placeholder as NSString).draw(
            at: NSPoint(x: x, y: textContainerInset.height),
            withAttributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])
    }
}

// A thin rounded knob with no track, like an overlay scroller, whichever
// scroller style the system picks.
final class ThinScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override class func scrollerWidth(
        for controlSize: NSControl.ControlSize,
        scrollerStyle: NSScroller.Style
    ) -> CGFloat { 8 }

    override func draw(_ dirtyRect: NSRect) { drawKnob() }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}

    override func drawKnob() {
        let r = rect(for: .knob).insetBy(dx: 2, dy: 2)
        NSColor.labelColor.withAlphaComponent(0.3).setFill()
        NSBezierPath(roundedRect: r, xRadius: r.width / 2, yRadius: r.width / 2).fill()
    }
}

// While the text fits, stay at the top: the text view scrolls to the caret on
// a new line before the panel has grown to show it.
final class TopClipView: NSClipView {
    var pinTop = true

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposedBounds)
        if pinTop { r.origin.y = 0 }
        return r
    }
}

// The popup's list never takes the keys: they stay in the search field.
final class PopupTable: NSTableView {
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// Draws the selection in the accent colour although the table is not the
// first responder.
final class PopupRowView: NSTableRowView {
    override var isEmphasized: Bool {
        get { true }
        set {}
    }

    // A rounded selection inset from the edges, as in Spotlight and menus.
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        NSColor.selectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 6, yRadius: 6).fill()
    }
}

// One row: a thread's title above its project, state and time, a
// project's name, a section header, or the add-folder row. A table cell view passes the selected
// row's style to its labels, so they turn light on the accent colour.
final class PopupCell: NSTableCellView {
    private let title: NSTextField
    private let detail: NSTextField?
    private let icon: NSImageView?

    // Every pickable row leads with what it is: a speech bubble for an open
    // thread, a folder for a project, a plus for adding a folder.
    private static func icon(_ name: String) -> NSImageView {
        let v = NSImageView()
        v.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        v.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        v.imageScaling = .scaleNone
        return v
    }

    init(_ row: PopupRow) {
        switch row {
        case .header(let text):
            title = NSTextField(labelWithString: text)
            title.font = .systemFont(ofSize: 11, weight: .semibold)
            title.textColor = .secondaryLabelColor
            detail = nil
            icon = nil
        case .item(let item):
            title = NSTextField(labelWithString: item.title)
            title.font = .systemFont(ofSize: 13, weight: .medium)
            if item.detail.isEmpty {
                detail = nil
            } else {
                let d = NSTextField(labelWithString: item.detail)
                d.font = .systemFont(ofSize: 11)
                d.textColor = .secondaryLabelColor
                d.lineBreakMode = .byTruncatingTail
                detail = d
            }
            switch item.target {
            case .newThread: icon = Self.icon("folder.badge.plus")
            case .thread:
                switch item.state {
                case .settled: icon = Self.icon("checkmark.circle")
                case .snoozed: icon = Self.icon("moon.zzz")
                case .active: icon = Self.icon(item.linked ? "desktopcomputer" : "bubble.left.and.bubble.right")
                }
            }
        case .addFolder:
            title = NSTextField(labelWithString: addFolderTitle)
            title.font = .systemFont(ofSize: 13, weight: .medium)
            title.textColor = .secondaryLabelColor
            detail = nil
            icon = Self.icon("plus.circle")
        }
        title.lineBreakMode = .byTruncatingTail
        super.init(frame: .zero)
        addSubview(title)
        textField = title
        if let i = icon {
            i.contentTintColor = .controlAccentColor
            addSubview(i)
            // As the cell's image view it turns white on the selected row, like the text.
            imageView = i
        }
        if let d = detail { addSubview(d) }
        if case .item(let item) = row { toolTip = item.toolTip }
        if case .addFolder = row { toolTip = addFolderToolTip }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let h = bounds.height
        let x: CGFloat = icon == nil ? 18 : 48
        let width = max(0, bounds.width - x - 18)
        icon?.frame = NSRect(x: 17, y: (h - 22) / 2, width: 22, height: 22)
        let th = title.fittingSize.height
        title.frame = NSRect(x: x, y: detail == nil ? (h - th) / 2 : h - th - 7, width: width, height: th)
        if let detail {
            detail.frame = NSRect(x: x, y: 7, width: width, height: detail.fittingSize.height)
        }
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            icon?.contentTintColor =
                backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .controlAccentColor
        }
    }
}

// Prepare the local index alongside the thumbnail and recent destinations.
// All access to SQLite and the index stays on this capture's serial worker.
final class TitleLookup {
    let worker = DispatchQueue(label: "ShotPrompt.titles", qos: .userInitiated)
    private let databasePath: String
    private(set) var catalog: ThreadCatalog

    init(databasePath: String) {
        self.databasePath = databasePath
        catalog = ThreadCatalog(databasePath: databasePath)
        worker.async { [weak self] in _ = self?.index() }
    }

    func index() -> ThreadSearchIndex? {
        let index = catalog.index()
        if index == nil { reset() }
        return index
    }

    // On macOS a failed lock can leave later readers reporting
    // SQLITE_IOERR_LOCK until the last connection to this file closes.
    // Drop the connection and its data version together, on their owner queue.
    func reset() {
        catalog = ThreadCatalog(databasePath: databasePath)
    }
}

// The target popup under the panel: a search field over a list of open
// threads and projects. It is a non-activating panel too, so it takes the
// keys without bringing this app forward. Every decision is in Core
// (popupRows, popupCommand, movedSelection); this only shows the rows.
final class TargetPopup: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let window: PromptPanel
    let search: NSTextField
    private let table = PopupTable()
    var rowsFor: (String) -> [PopupRow] = { _ in [] }
    var onPick: (PopupChoice) -> Void = { _ in }
    var onClose: () -> Void = {}
    var onResize: () -> Void = {}
    private(set) var rows: [PopupRow] = []
    private var selected: Int?
    private var selection = PickerSearch()
    private let spinner = NSProgressIndicator()
    var onSearch: ((String) -> Void)?
    var results: [OpenThread]?
    private var generation = 0
    private var pending: Int { selection.pending }
    private var requests: [SearchRequest] = []
    private var ranking: DispatchWorkItem?
    private var matches: ThreadMatches?
    private var messageIDs: [String] = []
    private var remoteHits: [OpenThread] = []
    var listingComplete: Bool? {
        didSet {
            guard let listingComplete, selection.finish(.listing, failed: !listingComplete) else { return }
            searchPartArrived(search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func destinationsChanged(current: SendTarget) {
        // Background recent-list refreshes do not own the typed search.
        // Restarting it here can lose a Return or reset a deliberate choice.
        refresh(current: current)
    }

    func cancelSearch() {
        generation += 1
        ranking?.cancel()
        ranking = nil
        for request in requests { request.cancel() }
        requests.removeAll()
        selection = PickerSearch()
        spinner.stopAnimation(nil)
    }

    // Local titles never wait for a subprocess. Only the latest query may
    // update this popup, whichever order the three sources complete in.
    func searchT3(
        _ query: String, recent: [OpenThread], lookup: TitleLookup,
        supportsSearch: Bool,
        searchQueue: DispatchQueue = .global(qos: .userInitiated),
        searchTimeout: TimeInterval = 6,
        fetch: @escaping @Sendable ([String], SearchRequest) -> (ok: Bool, output: String)
    ) {
        cancelSearch()
        let request = generation
        matches = nil
        messageIDs = []
        remoteHits = []
        let previous = Array((results ?? []).prefix(maxThreads))
        results = nil
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        // An instant preview is never evidence that ranking has finished.
        let live = (2...200).contains(term.unicodeScalars.count) && supportsSearch
        selection = PickerSearch(live: live, listingComplete: listingComplete)
        let preview = previous + recent.prefix(maxThreads)
        results = localSearchResults(query: term, catalog: preview.filter { !live || $0.environment == nil }, ids: [])
        spinner.startAnimation(nil)
        let work = DispatchWorkItem { [weak self] in
            let local = lookup.index()?.search(term)
            let linked =
                live ? [] : localSearchResults(query: term, catalog: recent.filter { $0.environment != nil }, ids: [])
            DispatchQueue.main.async {
                guard let self, self.generation == request else { return }
                self.matches = local ?? ThreadSearchIndex([]).search(term)
                if !live { self.remoteHits = linked }
                self.selection.finish(.titles, directMatch: local?.hasDirectMatch == true, failed: local == nil)
                self.searchPartArrived(term)
            }
        }
        ranking = work
        // One short burst should rank the final text once. The preview
        // and arrow keys are already live, and Return belongs to this edit.
        lookup.worker.asyncAfter(deadline: .now() + .milliseconds(10), execute: work)

        // Keep the debounce and length limits for queries sent to T3.
        guard live else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self, self.generation == request else { return }
            for linked in [false, true] {
                let source: PickerSearch.Source = linked ? .linked : .messages
                let lookup = SearchRequest(timeout: searchTimeout)
                self.requests.append(lookup)
                // A child can ignore termination or leave a pipe open. Bound
                // the UI wait independently, and accept each completion once.
                DispatchQueue.main.asyncAfter(deadline: .now() + searchTimeout) { [weak self] in
                    guard let self, self.generation == request,
                        self.selection.finish(source, failed: true)
                    else { return }
                    self.searchPartArrived(term)
                }
                searchQueue.async { [weak self] in
                    let args = (linked ? listThreadsArguments : []) + ["--search-threads=" + term]
                    let response = fetch(args, lookup)
                    let output = response.ok ? response.output : ""
                    let remote = linked ? LinkedThreadListing(ok: response.ok, output: output) : nil
                    let ids = linked ? [] : try? JSONDecoder().decode([String].self, from: Data(output.utf8))
                    DispatchQueue.main.async {
                        guard let self, self.generation == request,
                            self.selection.finish(source, failed: remote?.complete == false || ids == nil)
                        else { return }
                        if let remote { self.remoteHits = remote.rows } else { self.messageIDs = ids ?? [] }
                        self.searchPartArrived(term)
                    }
                }
            }
        }
    }

    var cachedLinked: () -> [OpenThread] = { [] }

    private func searchPartArrived(_ term: String) {
        if pending == 0 { spinner.stopAnimation(nil) }
        guard let matches else { return }
        let local = matches.results(ids: messageIDs, limit: 50)
        results = combinedSearchResults(local: local, remote: remoteHits, query: term, cachedLinked: cachedLinked())
        refresh(current: nil)
        if selection.takePick() { choose(selected) }
    }

    override init() {
        let width = PanelMetrics.width
        let height: CGFloat = 200
        window = PromptPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true

        let content = PanelSurface(frame: NSRect(x: 0, y: 0, width: width, height: height))
        content.wantsLayer = true
        content.layer?.cornerRadius = 14
        content.layer?.masksToBounds = true
        window.contentView = content

        let sh = PopupMetrics.searchHeight
        // A rounded field with a magnifier, like Spotlight's. It is a plain
        // text field inside, so Esc and the arrows still reach the delegate.
        let well = NSView(frame: NSRect(x: 8, y: height - 10 - 36, width: width - 16, height: 36))
        well.wantsLayer = true
        well.layer?.cornerRadius = 10
        well.autoresizingMask = [.width, .minYMargin]
        content.addSubview(well)
        searchWell = well
        let glass = NSImageView(frame: NSRect(x: 11, y: 9, width: 18, height: 18))
        glass.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        glass.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        glass.contentTintColor = .secondaryLabelColor
        well.addSubview(glass)
        search = NSTextField(frame: NSRect(x: 36, y: 7, width: well.bounds.width - 70, height: 22))
        search.isBordered = false
        search.drawsBackground = false
        search.focusRingType = .none
        search.font = .systemFont(ofSize: 15)
        search.cell?.isScrollable = true
        search.cell?.wraps = false
        search.autoresizingMask = [.width]
        well.addSubview(search)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.frame = NSRect(x: well.bounds.width - 26, y: 10, width: 16, height: 16)
        spinner.autoresizingMask = [.minXMargin]
        well.addSubview(spinner)

        let pad = PopupMetrics.padding
        let sv = NSScrollView(frame: NSRect(x: 0, y: pad / 2, width: width, height: height - sh - pad))
        sv.drawsBackground = false
        sv.borderType = .noBorder
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.automaticallyAdjustsContentInsets = false
        sv.verticalScroller = ThinScroller()
        sv.autoresizingMask = [.width, .height]
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        // Plain, so its rows are exactly their heights; PopupRowView draws
        // the rounded, inset selection.
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = .zero
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.selectionHighlightStyle = .regular
        sv.documentView = table
        column.width = sv.contentSize.width
        content.addSubview(sv)
        super.init()
        search.delegate = self
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        paintWell()
        appearanceObservation = content.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.paintWell() }
        }
    }

    private var searchWell: NSView?
    private var appearanceObservation: NSKeyValueObservation?

    private func paintWell() {
        guard let well = searchWell else { return }
        well.effectiveAppearance.performAsCurrentDrawingAppearance {
            window.contentView?.layer?.borderColor = NSColor.separatorColor.cgColor
            window.contentView?.layer?.borderWidth = 0.75
            well.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
            well.layer?.borderWidth = 0.5
            well.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.1).cgColor
        }
    }

    // The first rows, with the current target selected.
    func show(_ rows: [PopupRow], selected: Int?) {
        self.rows = rows
        self.selected = selected
        table.reloadData()
        onResize()
        window.contentView?.layoutSubtreeIfNeeded()
        select()
    }

    private func select() {
        guard let i = selected else { return table.deselectAll(nil) }
        table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        table.scrollRowToVisible(i)
    }

    // The rows again for the same search, as when the list behind them grew.
    func refresh(current: SendTarget?) {
        var r = rowsFor(search.stringValue)
        if pending > 0, r.first == .header("No match") { r[0] = .header("Searching…") }
        if pending == 0, selection.incomplete, !r.isEmpty {
            r[0] = .header("Search incomplete · Check the destination")
        }
        let current = search.stringValue.isEmpty ? current : nil
        let next = selection.selection(in: r, current: current)
        if rows != r {
            show(r, selected: next)
        } else if selected != next {
            selected = next
            select()
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        selection = PickerSearch()
        onSearch?(search.stringValue)
        refresh(current: nil)
    }

    private func choose(_ index: Int?) {
        guard let choice = popupChoice(rows, at: index) else { return }
        onPick(choice)
    }

    func keepChoice(_ choice: SendTarget, reload: Bool) {
        if reload { onSearch?(search.stringValue) }
        // A failed confirmation does not authorize another default.
        // Only a fresh Return can retry this exact row.
        selection.navigate(to: .target(choice))
        refresh(current: nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let command = popupCommand(NSStringFromSelector(selector))
        switch command {
        case .up, .down:
            selected = movedSelection(rows, from: selected, by: command == .up ? -1 : 1)
            selection.navigate(to: popupChoice(rows, at: selected))
            select()
        case .pick:
            if selected == nil { selection.requestPick() } else { choose(selected) }
        case .close:
            onClose()
        case .none:
            return false
        }
        return true
    }

    @objc private func rowClicked() {
        selection.navigate(to: popupChoice(rows, at: table.clickedRow))
        choose(table.clickedRow)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        PopupCell(rows[row])
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { PopupRowView() }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        PopupMetrics.height(of: rows[row])
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        popupChoice(rows, at: row) != nil
    }
}

final class Controller: NSObject, NSTextViewDelegate, NSPopoverDelegate {
    private let watchers: [CaptureWatcher]
    private let replyPasteboard: () -> NSPasteboard

    struct ReplyWorkspace {
        let t3Application: () -> URL?
        let launch: (URL) -> Void
        let open: (URL, URL?) -> Void

        static var system: Self {
            Self(
                t3Application: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: t3BundleID) },
                launch: { app in
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = false
                    NSWorkspace.shared.openApplication(at: app, configuration: config)
                },
                open: { url, app in
                    if let app {
                        NSWorkspace.shared.open(
                            [url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
                    } else {
                        NSWorkspace.shared.open(url)
                    }
                })
        }
    }

    typealias SettleCompletion = @MainActor (Bool, String) -> Void
    typealias SettleDispatch = ([String], @escaping SettleCompletion) -> Void

    private static func dispatchSettle(_ arguments: [String], completion: @escaping SettleCompletion) {
        DispatchQueue.global().async {
            let (ok, out) = runDispatcher(
                executable: config.dispatchBin, arguments: arguments,
                environment: config.environment, home: config.home)
            DispatchQueue.main.async { completion(ok, out) }
        }
    }

    private let liveFn: () -> Bool
    private let settleDispatch: SettleDispatch
    private let deliveryServices: () -> DeliveryServices
    private let validateLocalThread: (OpenThread) -> ThreadValidation
    private let pickerSource: PickerSource
    private let resetFolder: () -> String
    private let replyWorkspace: ReplyWorkspace
    private let presentPreview: (NSPopover, NSView) -> Void

    init(
        captureDirs: [URL], initialFolder: String, replyPasteboard: @escaping () -> NSPasteboard,
        replyWorkspace: ReplyWorkspace = .system,
        resetFolder: @escaping () -> String = { defaultFolder() },
        pickerSource: PickerSource = PickerSource(configuration: { config }, defaults: .standard),
        deliveryServices: @escaping () -> DeliveryServices = { .system },
        validateLocalThread: ((OpenThread) -> ThreadValidation)? = nil,
        presentPreview: @escaping (NSPopover, NSView) -> Void = { pop, view in
            pop.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
        },
        liveFn: @escaping () -> Bool = { NSEvent.modifierFlags.contains(.function) },
        settleDispatch: @escaping SettleDispatch = Controller.dispatchSettle
    ) {
        self.liveFn = liveFn
        self.settleDispatch = settleDispatch
        self.deliveryServices = deliveryServices
        self.validateLocalThread =
            validateLocalThread ?? {
                validateThread($0, databasePath: pickerSource.configuration().t3Database)
            }
        self.pickerSource = pickerSource
        self.resetFolder = resetFolder
        self.replyWorkspace = replyWorkspace
        self.presentPreview = presentPreview
        watchers = captureDirs.map { CaptureWatcher(directory: $0) }
        target = .newThread(root: initialFolder)
        self.replyPasteboard = replyPasteboard
        super.init()
    }

    private var iconAnchor = NSRect.zero
    private var icon: PromptPanel?
    private weak var retiredIcon: PromptPanel?
    private var panel: PromptPanel?
    private(set) var field: PromptTextView?
    private var scroll: NSScrollView?
    private var clipObservers: [NSObjectProtocol] = []
    private var thumbnail: ThumbView?
    private var thumbnailToken: UUID?
    private var status: NSTextField?
    private var gear: NSButton?
    private weak var sendButton: NSButton?
    private weak var divider: NSBox?
    private weak var modelBar: ModelBar?

    @objc private func sendClicked(_ sender: NSButton) {
        guard sender === sendButton else { return }
        send(shift: NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
    }

    private func updateSendButton() {
        guard let button = sendButton, let field else { return }
        button.isEnabled = field.isEditable && sendablePrompt(field.string) != nil
        button.contentTintColor = button.isEnabled ? .controlAccentColor : .disabledControlTextColor
    }
    // The chip at the bottom right that names where Enter sends.
    private var chip: NSButton?
    // T3's open threads and the projects, read once when the panel opens.
    private(set) var threads: [OpenThread] = []
    // The open threads of the other Macs linked to T3, from the last
    // `t3-dispatch --list-threads`. The picker shows these at once and asks again
    // in the background, so a slow or offline Mac never holds the panel up.
    private var linkedThreadCache: [OpenThread] = []

    // This Mac's part of `threads`, kept to merge the other Macs' in when they arrive.
    private var localThreads: [OpenThread] = []
    // Small copies of the captures on screen, decoded off the main thread.
    private var thumbs: [URL: NSImage] = [:]
    private let thumbQueue = DispatchQueue(label: "ShotPrompt.thumbs", qos: .userInteractive)
    // Owned by one capture. A late read cannot update a newer icon.
    private var prefetch: PickerPrefetch?
    private var titles: TitleLookup?
    private var entries: [PickerEntry] = []
    // Where Enter sends; retarget() works it out from what you picked and
    // the project the captured window belongs to.
    private(set) var target: SendTarget
    private var picked: SendTarget? {
        didSet {
            if let hit = searchPick, picked != hit.target {
                searchPick = nil
                threads = recentDestinations(local: localThreads, linked: linkedThreadCache)
            }
        }
    }
    private var detectedRoot: String?
    // Where the last send went. It outlives the panel, in memory only.
    private var lastTarget: LastTarget?
    // A send into an open thread worked: "✓ Added to" shows until the timer closes the panel.
    private(set) var noticeTimer: Timer?
    private var sent = false
    // The search popup Tab or a chip click opens, and when it last lost the keys.
    private var popup: TargetPopup?
    private var sparePopup: TargetPopup?
    private var popupObserver: NSObjectProtocol?
    private var popupClosedAt: Date?
    private var menuOpen = false
    private var menuObservers: [NSObjectProtocol] = []
    private var image: URL?
    private(set) var idleTimer: Timer?
    private var keyMonitor: Any?
    private var fnMonitor: Any?
    struct Dictation {
        enum Effect: Equatable {
            case none, expand
            case armIdle(TimeInterval)
        }
        private var fnHeld = false
        private var micLive = false
        private var lastActivity: Date?

        func holds(liveFn: Bool, now: Date) -> Bool {
            dictationHolds(active: fnHeld || micLive || liveFn, endedAt: lastActivity, now: now)
        }

        mutating func handle(_ action: FnAction, now: Date, hasText: @autoclosure () -> Bool) -> Effect {

            switch action {
            case .none: break
            case .expandAndHold:
                fnHeld = true
                return .expand
            case .hold:
                fnHeld = true
            case .release:
                fnHeld = false
                lastActivity = now
                if !hasText() { return .armIdle(dictationGraceSeconds) }
            }
            return .none
        }

        mutating func sample(live: Bool, now: Date, onIcon: Bool, typeToOpen: @autoclosure () -> Bool) -> Bool {
            micLive = live
            guard live else { return false }
            lastActivity = now
            return expandsForDictation(micLive: live, onIcon: onIcon, typeToOpen: typeToOpen())
        }
    }
    private var dictation = Dictation()
    private var micTimer: Timer?
    private var activationObserver: NSObjectProtocol?
    private var resignObserver: NSObjectProtocol?
    // The app the folder dialog took the front from, while the front goes back to it.
    private var returnTo: NSRunningApplication?
    // Waits for ShotPrompt to step back after the folder dialog, then gives the panel the keys.
    private var handBackObserver: NSObjectProtocol?
    // The last app to come forward that is neither Shottr nor this one: the
    // app a capture is taken in, while Shottr is in front for the capture.
    private var lastApp: NSRunningApplication?
    // The apps that came forward and when, to find the one in front at the capture.
    private var appHistory: [(app: NSRunningApplication, since: Date)] = []
    private var lastAppObserver: (center: NotificationCenter, token: NSObjectProtocol)?
    private var settingsObserver: NSObjectProtocol?
    // Counts captures, so a paste still waiting for T3 gives way to a newer one.
    private var captures = 0
    // Counts context reads. Only a new first capture or a dismiss makes a
    // pending read stale; a capture added to the prompt does not.
    private var contextReads = 0
    // The captured window as read (it stays on this Mac), the context the
    // prompt carries (after the settings and any chip you removed), and its chips.
    private var window: WindowInfo?
    private var serverFolder: String?
    private var context = CaptureContext()
    private var autoProject = false
    private var chipViews: [ChipButton] = []
    private var chipsHeight: CGFloat = 0
    // The height the panel is animating to. Its frame mid-animation is not
    // the target, and two fits in a row (the chips clearing, then coming
    // back) would otherwise skip the second and leave the first's height.
    private var panelTarget: CGFloat = 0
    private var projects: [Project] = []
    // The Send to target the open panel was built for: its hint and chip say
    // so, so Enter sends there even if the menu changes it meanwhile.
    private var app: Target?
    // Chips you removed, kept out when a settings change rebuilds the context.
    private var removedKinds = Set<ContextKind>()
    // Captures added while typing, after the first; each shows as a thumbnail chip.
    private var extraImages: [URL] = []
    private var extraChips: [NSButton] = []
    // The last mouse down anywhere, and the last drag (a down and up apart),
    // in AppKit screen points: a capture's drag, which says where and when it
    // was. A click after it does not replace it. Mouse events need no permission.
    private var mouseDown: CGPoint?
    private var drag: (down: CGPoint, up: CGPoint, at: Date)?
    private var mouseMonitor: Any?
    // The reply panel: after a send to T3 the panel stays, shows the thread's
    // reply as it arrives and takes follow-ups into that thread.
    struct MirrorState {
        let threadID: String
        var url: URL?
        var toThread: Bool
        // The send's time as T3 stores it, less the clock skew, and the prompt
        // as sent: they find the message this send made.
        var since: String
        var prompt: String
        var started: Date
        // When the send finished: the 20 s "not shown yet" wait counts from here.
        var shown: Date
        // This turn's message once found, and the earlier turn's, which this
        // turn's lookup must pass over (a follow-up may repeat its text).
        var anchor: ReplyAnchor?
        var after: ReplyAnchor?
        // Since when the view has been settled and unchanged.
        var steadySince: Date?
        // What you typed for the turn on screen, and the earlier turns.
        var typed: String
        var turns: [MirrorTurn]
    }
    private(set) var mirror: MirrorState?
    // Bumped when a turn ends or the panel closes, so a late poll is dropped.
    private(set) var mirrorGen = 0
    private var mirrorView: ReplyView?
    private let mirrorQueue = DispatchQueue(label: "ShotPrompt.mirror", qos: .utility)
    private var sentLabel: NSTextField?
    private var closeButton: NSButton?
    private var replyScroll: NSScrollView?
    private var replyStack: NSStackView?
    private var copyButton: NSButton?
    private var openButton: NSButton?
    private var settleButton: NSButton?
    // The rounded field the follow-up is typed in.
    private var followUpBox: NSView?
    // A settle is running: the panel closes when it lands.
    private var settling = false
    private var shownBlocks: [MarkdownBlock] = []
    // The earlier replies you opened. A follow-up folds them all again.
    private(set) var openTurns: Set<Int> = []
    // The working dots and tool ticker under the reply, while T3 works on this turn.
    private var activity: ActivityView?
    private var followUpSending = false
    // A failed follow-up, or a capture past the limit, keeps its status line
    // until you type, remove a capture or send.
    private var statusNoted = false
    private var actedSinceNote = false
    // What the status line says, as plain text, and its tone. The label shows
    // it styled (keycaps, a coloured sign for a problem); code reads these.
    private var statusText = ""
    private var statusTone = StatusTone.normal

    private func setStatus(_ text: String, tone: StatusTone = .normal) {
        statusText = text
        statusTone = tone
        guard let s = status else { return }
        s.attributedStringValue = styledStatus(text, tone: tone, font: s.font ?? .systemFont(ofSize: 11))
        s.setAccessibilityValue(spokenStatus(text))
    }

    struct CaptureInput {
        let activations: NotificationCenter
        let frontmost: () -> NSRunningApplication?
        let pasteEnabled: () -> Bool
        let paste: (Controller, URL, NSRunningApplication) -> Void
        let present: (Controller, URL, NSRunningApplication?) -> Void

        static var system: Self {
            Self(
                activations: NSWorkspace.shared.notificationCenter,
                frontmost: { NSWorkspace.shared.frontmostApplication },
                pasteEnabled: { UserDefaults.standard.bool(forKey: pasteIntoT3Key) },
                paste: { $0.paste($1, into: $2) },
                present: { controller, url, app in
                    controller.showIcon(url)
                    controller.readContext(app, image: url)
                })
        }
    }

    deinit {
        stopWatching()
        if let settingsObserver { NotificationCenter.default.removeObserver(settingsObserver) }
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
    }

    func stopWatching() {
        if let observer = lastAppObserver { observer.center.removeObserver(observer.token) }
        lastAppObserver = nil
        lastApp = nil
        appHistory = []
        for watcher in watchers { watcher.stop() }
    }

    func startWatching(_ input: CaptureInput) {
        stopWatching()
        for watcher in watchers {
            watcher.onCapture = { [weak self] url in
                trace("file written")
                self?.show(url, input: input)
            }
            // A folder that is missing, or that macOS keeps from this app, is skipped.
            do { try watcher.start() } catch { NSLog("ShotPrompt: cannot watch %@", watcher.directory.path) }
        }
        lastApp = input.frontmost().flatMap { Self.bystander($0) ? nil : $0 }
        if let a = lastApp { appHistory = [(a, .distantPast)] }
        let token = input.activations.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                !Self.bystander(app)
            else { return }
            guard let self else { return }
            self.lastApp = app
            self.appHistory = Array((self.appHistory + [(app, Date())]).suffix(appHistoryLimit))
        }
        lastAppObserver = (input.activations, token)
    }

    func start() {
        startWatching(.system)
        settingsObserver = NotificationCenter.default.addObserver(
            forName: settingsChangedNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.refreshContext() }
        // At launch, not on the first capture: the warm-up, then a panel window ready for it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            Self.warmUp()
            if self?.spare == nil { self?.spare = Self.panelShell() }
            // The first CoreAudio query loads its driver (60-100 ms); the
            // dictation check would otherwise pay that 0.5 s after the first icon.
            _ = Self.dictationMicLive()
        }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] e in
            self?.recordMouse(down: e.type == .leftMouseDown, point: NSEvent.mouseLocation, now: Date())
        }
    }

    func recordMouse(down: Bool, point: CGPoint, now: Date) {
        if down {
            mouseDown = point
            return
        }
        if let start = mouseDown, hypot(point.x - start.x, point.y - start.y) >= 2 {
            drag = (start, point, now)
        }
    }

    // Register complete files in watcher order, so a slow decode cannot
    // attach a screenshot to a later draft. The icon takes keys immediately.
    func loadThumbnail(_ url: URL, iconView: NSView? = nil) {
        let token = thumbnailToken
        thumbQueue.async { [weak self, weak iconView] in
            let cg = captureThumbnail(of: url)
            DispatchQueue.main.async {
                guard let self, self.thumbnailToken == token,
                    self.image == url || self.extraImages.contains(url)
                else { return }
                let picture =
                    cg.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
                    ?? NSImage(contentsOf: url)
                self.thumbs[url] = picture
                if url == self.image {
                    iconView?.layer?.contents = picture
                    self.thumbnail?.image = picture
                } else {
                    let focused = self.chipViews.firstIndex { self.panel?.firstResponder === $0 }
                    self.layoutChips()
                    if let focused { self.refocusAfterRemoving(focused) }
                }
            }
        }
    }

    // The icon, editor, search and subsequent refreshes use the same catalog.
    struct PickerSource {
        let configuration: () -> Config
        let defaults: UserDefaults
        var frontmost: () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication }
        var choose: (UserDefaults) -> [String] = { chooseProjectFolders(defaults: $0) }

        func projects(for app: Target) -> [Project] {
            app.usesProject ? allProjects(configuration: configuration(), defaults: defaults) : []
        }

        func initialRows(for app: Target) -> (projects: [Project], threads: [OpenThread]) {
            (projects(for: app), pickerThreads(app: app) { loadThreads(databasePath: configuration().t3Database) })
        }
    }

    final class PickerPrefetch {
        let app: Target
        let titles: TitleLookup?
        private(set) var data: (projects: [Project], threads: [OpenThread])?

        init(app: Target, source: PickerSource) {
            self.app = app
            titles = app.addsToThreads ? TitleLookup(databasePath: source.configuration().t3Database) : nil
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let rows = source.initialRows(for: app)
                DispatchQueue.main.async {
                    trace("prefetch arrived")
                    self?.data = rows
                }
            }
        }
    }

    @discardableResult
    func prefetchPicker(for app: Target) -> PickerPrefetch {
        let read = PickerPrefetch(app: app, source: pickerSource)
        prefetch = read
        return read
    }

    // The first panel after launch was three times slower than the next:
    // AppKit's text system, the blur view and this code all load on first
    // use. Building one invisible panel at launch moves that wait off the
    // first capture.
    private static func warmUp() {
        let panel = makeWarmUpPanel()
        panel.orderFrontRegardless()
        panel.displayIfNeeded()
        panel.orderOut(nil)
    }

    static func makeWarmUpPanel() -> PromptPanel {
        let p = PromptPanel(
            contentRect: NSRect(x: -10000, y: -10000, width: PanelMetrics.width, height: 84),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered, defer: false)
        p.alphaValue = 0
        p.keyable = false
        let content = PanelSurface(frame: p.contentView!.bounds)
        p.contentView = content
        // The same kinds of views the real panel has, each drawn once.
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.standardWindowButton(.closeButton)?.isHidden = true
        let iv = ThumbView(frame: NSRect(x: 10, y: 10, width: 64, height: 64))
        iv.image = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
        content.addSubview(iv)
        iv.frameCapture(radius: 6)
        let sv = NSScrollView(frame: NSRect(x: 84, y: 42, width: 200, height: 18))
        sv.drawsBackground = false
        sv.verticalScroller = ThinScroller()
        let clip = TopClipView()
        clip.drawsBackground = false
        sv.contentView = clip
        let f = PromptTextView(frame: NSRect(origin: .zero, size: sv.contentSize))
        f.font = .systemFont(ofSize: 16)
        f.string = "warm"
        sv.documentView = f
        content.addSubview(sv)
        clip.wantsLayer = true
        clip.layer?.mask = CAGradientLayer()
        f.layoutManager?.ensureLayout(for: f.textContainer!)
        let gear = NSButton(
            image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)!,
            target: nil, action: nil)
        gear.isBordered = false
        gear.frame = NSRect(x: 84, y: 10, width: 18, height: 18)
        content.addSubview(gear)
        let font = NSFont.systemFont(ofSize: 11)
        let s = NSTextField(labelWithString: "")
        s.frame = NSRect(x: 104, y: 12, width: 200, height: 16)
        s.attributedStringValue = styledStatus(targetHint(hasPicker: true), tone: .normal, font: font)
        content.addSubview(s)
        let b = NSButton(title: "", target: nil, action: nil)
        b.isBordered = false
        b.wantsLayer = true
        b.attributedTitle = destinationTitle("warm", font: .systemFont(ofSize: 11, weight: .medium))
        b.frame = NSRect(x: 310, y: 10, width: 100, height: 18)
        content.addSubview(b)
        content.layoutSubtreeIfNeeded()
        return p
    }

    private static func bystander(_ app: NSRunningApplication) -> Bool {
        isBystander(
            bundleID: app.bundleIdentifier,
            isSelf: app.processIdentifier == ProcessInfo.processInfo.processIdentifier)
    }

    private var hasText: Bool { !(field?.string.isEmpty ?? true) }

    private func show(_ url: URL, input: CaptureInput = .system) {
        trace("show start")
        defer {
            trace("show end")
            if tracing { DispatchQueue.main.async { trace("show runloop free") } }
        }
        captures += 1
        // A drag that made this capture dates it; macOS may save it seconds later.
        let dragged = dragRegion(of: url) != nil ? drag?.at : nil
        let moment = captureMoment(fileCreated: creationDate(url), mouseUp: dragged, now: Date())
        // The app in front when the capture was taken, not when its file came.
        let app =
            appInFront(at: moment, history: appHistory)
            ?? capturedApp(
                front: input.frontmost(), previous: lastApp,
                isBystander: Self.bystander)
        let toT3 = pastesIntoT3(
            enabled: input.pasteEnabled(),
            capturedBundleID: app?.bundleIdentifier)
        routeCapture(
            url, pasteIntoT3: toT3,
            paste: { if let app { input.paste(self, url, app) } },
            present: { input.present(self, url, app) })
    }

    func routeCapture(_ url: URL, pasteIntoT3 toT3: Bool, paste: () -> Void, present: () -> Void) {
        // A new capture while typing joins the prompt's screenshots. While a
        // send is running, the sent screenshots stay.
        switch captureAction(
            hasText: hasText && !sent, editable: field?.isEditable ?? true,
            count: mirrorCaptureCount(mirroring: mirror != nil, extra: extraImages.count),
            pasteIntoT3: toT3, mirroring: mirrorTakesInput(mirroring: mirror != nil, noticeShowing: sent))
        {
        case .ignore:
            return
        case .addImage:
            extraImages.append(url)
            thumbs = thumbs.filter { $0.key == image || extraImages.contains($0.key) }
            layoutChips()
            loadThumbnail(url)
        case .full:
            showFailureAction(nil)
            status?.toolTip = nil
            setStatus("\(maxCaptures) captures at most; remove one to add another")
            layoutStatus()
            // In a reply panel the next poll must not write over it.
            if mirror != nil {
                statusNoted = true
                actedSinceNote = false
                fitMirrorStatus()
            }
        case .pasteIntoT3:
            dismiss()
            paste()
        case .showIcon:
            present()
        }
    }

    // Where the capture was on screen (top-left coordinates): macOS's captures
    // say so; for others, the last drag when its size matches the image. Nil
    // for other window and fullscreen captures.
    private func captureRegion(of url: URL) -> CGRect? {
        captureRect(attribute: extendedAttribute(screenCaptureRectAttribute, of: url)) ?? dragRegion(of: url)
    }

    // The last drag's rectangle (top-left coordinates), when its size matches the image.
    private func dragRegion(of url: URL) -> CGRect? {
        guard let d = drag, let pixels = pixelSize(of: url), let primary = NSScreen.screens.first else { return nil }
        let screen = NSScreen.screens.first { $0.frame.contains(d.up) } ?? primary
        return ShotPromptCore.captureRegion(
            down: d.down, up: d.up, upAge: Date().timeIntervalSince(d.at),
            imagePixels: pixels, scale: screen.backingScaleFactor
        )
        .map { topLeft($0, primaryHeight: primary.frame.height) }
    }

    func beginContextRead(settings: ContextSettings) -> Int {
        contextReads += 1
        window = nil
        serverFolder = nil
        context = CaptureContext()
        removedKinds = []
        autoProject = settings.autoProject
        applyContext()
        return contextReads
    }

    // Reads the captured window off the main thread (Accessibility calls can
    // take a moment), then shows its chips and picks its project. A newer
    // capture makes the result stale. An excluded app is not read at all.
    private func readContext(_ app: NSRunningApplication?, image: URL) {
        let settings = ContextSettings(value: { UserDefaults.standard.object(forKey: $0) })
        let read = beginContextRead(settings: settings)
        guard let app, !settings.excludes(app.bundleIdentifier) else { return }
        let region = captureRegion(of: image)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (w, server) = Self.captureDetails(
                window: Self.readWindow(app, settings: settings), settings: settings, region: region,
                element: { Self.element(at: $0, appPID: app.processIdentifier) },
                screenAccess: CGPreflightScreenCaptureAccess,
                windowShot: { Self.windowShot(of: app, region: region, capture: image) },
                serverFolder: { Self.serverFolder($0) })
            trace("context read done")
            DispatchQueue.main.async {
                guard let self else { return Self.discard(w.windowShot) }
                self.finishContextRead(read, window: w, serverFolder: server)
            }
        }
    }

    // Keep optional reads lazy: even the permission check is unnecessary
    // when whole-window context is off.
    static func captureDetails(
        window: WindowInfo, settings: ContextSettings, region: CGRect?,
        element: (CGPoint) -> String?, screenAccess: () -> Bool,
        windowShot: () -> URL?, serverFolder: (WindowInfo) -> String?
    ) -> (WindowInfo, String?) {
        var result = window
        if settings.element, let region { result.element = element(center(region)) }
        if settings.windowShot, screenAccess() { result.windowShot = windowShot() }
        return (result, settings.autoProject ? serverFolder(result) : nil)
    }

    func finishContextRead(_ read: Int, window: WindowInfo, serverFolder: String?, settings: ContextSettings? = nil) {
        guard read == contextReads else { return Self.discard(window.windowShot) }
        trace("context applied start")
        defer { trace("context applied end") }
        self.window = window
        self.serverFolder = serverFolder
        refreshContext(settings: settings)
    }

    // The app, and through Accessibility its focused window's title and
    // AXDocument (a browser's page address, a document app's file), else the
    // address of the page in its web area (Electron apps). Safari shows its
    // address to neither. Without the Accessibility grant, only the app.
    static func readWindow(
        _ app: NSRunningApplication, settings: ContextSettings,
        trusted: () -> Bool = AXIsProcessTrusted,
        now: () -> TimeInterval = CFAbsoluteTimeGetCurrent,
        attribute: (AXUIElement, String) -> CFTypeRef? = axValue
    ) -> WindowInfo {
        var w = WindowInfo(appName: app.localizedName, bundleID: app.bundleIdentifier)
        guard settings.needsAccessibility, trusted() else { return w }
        let a = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(a, 0.5)
        guard let focused = attribute(a, kAXFocusedWindowAttribute),
            CFGetTypeID(focused) == AXUIElementGetTypeID()
        else { return w }
        let win = focused as! AXUIElement
        w.title = attribute(win, kAXTitleAttribute) as? String
        w.document = attribute(win, kAXDocumentAttribute) as? String
        if cleanURL(w.document, keepQuery: true) == nil {
            w.webURL = webAreaURL(in: win, now: now, attribute: attribute)
        }
        return w
    }

    // The element under a point, with its ancestors, when it belongs to the
    // captured app (and not, say, the icon this app shows over the capture).
    static func element(
        at point: CGPoint, appPID: pid_t,
        trusted: () -> Bool = AXIsProcessTrusted,
        hitTest: (AXUIElement, Float, Float, UnsafeMutablePointer<AXUIElement?>) -> AXError =
            AXUIElementCopyElementAtPosition,
        owner: (AXUIElement, UnsafeMutablePointer<pid_t>) -> AXError = AXUIElementGetPid,
        attribute: (AXUIElement, String) throws -> CFTypeRef? = { try readAXAttribute($0, $1) }
    ) -> String? {
        guard appPID > 0, trusted() else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        var node: AXUIElement?
        guard hitTest(system, Float(point.x), Float(point.y), &node) == .success else { return nil }
        var nodes: [ElementInfo] = []
        var elements: [AXUIElement] = []
        var mayReadText = true
        while let e = node, nodes.count < 8 {
            var pid: pid_t = 0
            guard owner(e, &pid) == .success, pid == appPID else { break }
            let role: String?
            let subrole: String?
            do {
                role = try attribute(e, kAXRoleAttribute) as? String
                // Editors can expose typed text as heading and link names as well
                // as static text. Defer all names until the entire path is verified.
                subrole = try attribute(e, kAXSubroleAttribute) as? String
                // Swift 6.1 CI does not import these two AXWebConstants.h names.
                if try role == nil || role == kAXTextAreaRole || role == kAXTextFieldRole || role == kAXComboBoxRole
                    || subrole == kAXSecureTextFieldSubrole
                    || attribute(e, "AXEditableAncestor") != nil
                    || attribute(e, "AXHighestEditableAncestor") != nil
                {
                    mayReadText = false
                }
            } catch {
                // A failed editor check cannot establish that names are safe.
                return nil
            }
            elements.append(e)
            nodes.append(
                ElementInfo(
                    role: role, subrole: subrole,
                    domID: try? attribute(e, "AXDOMIdentifier") as? String,
                    classes: (try? attribute(e, "AXDOMClassList") as? [String]) ?? []))
            if role == kAXWindowRole || role == kAXApplicationRole {
                if mayReadText {
                    for (index, element) in elements.enumerated() {
                        nodes[index].title = try? attribute(element, kAXTitleAttribute) as? String
                        nodes[index].label = try? attribute(element, kAXDescriptionAttribute) as? String
                        if nodes[index].role == kAXStaticTextRole {
                            nodes[index].value = try? attribute(element, kAXValueAttribute) as? String
                        }
                    }
                }
                break
            }
            node = (try? attribute(e, kAXParentAttribute)).flatMap {
                CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil
            }
        }
        return describeElement(nodes)
    }

    // The captured app's window as an image, through `screencapture -l`
    // (Screen Recording), with the capture outlined when its place is known.
    // Nil when the capture already is the whole window.
    private static func windowShot(of app: NSRunningApplication, region: CGRect?, capture: URL) -> URL? {
        let info =
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ShotPrompt-window")
        return windowShot(info: info, pid: app.processIdentifier, region: region, capture: capture, directory: dir) {
            task in
            try runAndDrain(task)
            return task.terminationStatus == 0
        }
    }

    static func windowShot(
        info: [[String: Any]], pid: Int32, region: CGRect?, capture: URL, directory: URL,
        run: (Process) throws -> Bool
    ) -> URL? {
        let windows = info.compactMap { w -> ListedWindow? in
            guard let id = w[kCGWindowNumber as String] as? Int, let pid = w[kCGWindowOwnerPID as String] as? Int32,
                let bounds = (w[kCGWindowBounds as String] as? NSDictionary)
                    .flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) })
            else { return nil }
            return ListedWindow(id: id, pid: pid, layer: w[kCGWindowLayer as String] as? Int ?? 0, bounds: bounds)
        }
        guard let win = pickWindow(windows, pid: pid, at: region.map(center)) else { return nil }
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) } catch {
            return nil
        }
        let out = directory.appendingPathComponent("window-\(UUID().uuidString).png")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", String(win.id), out.path]
        guard (try? run(task)) == true, let shot = pixelSize(of: out) else {
            discard(out)
            return nil
        }
        if let cap = pixelSize(of: capture), !windowShotAdds(capturePixels: cap, shotPixels: shot) {
            discard(out)
            return nil
        }
        if let r = region, let box = outlineRect(region: r, window: win.bounds, shotPixels: shot) {
            drawOutline(on: out, rect: box)
        }
        return out
    }

    // Deletes a window shot: it holds what you cropped out, so it lives only
    // until the prompt is sent (the dispatch has uploaded it by then) or dropped.
    private static func discard(_ url: URL?) {
        if let url { try? FileManager.default.removeItem(at: url) }
    }

    // The first web area's address, breadth first, within a bounded walk.
    private static func webAreaURL(
        in window: AXUIElement, now: () -> TimeInterval, attribute: (AXUIElement, String) -> CFTypeRef?
    ) -> String? {
        var queue = ArraySlice([window])
        var visited = 0
        let deadline = now() + webAreaSearchSeconds
        while let e = queue.popFirst(), visited < webAreaSearchLimit, now() < deadline {
            visited += 1
            if attribute(e, kAXRoleAttribute) as? String == "AXWebArea", let u = attribute(e, "AXURL") {
                return (u as? URL)?.absoluteString ?? u as? String
            }
            let remaining = webAreaSearchLimit - visited - queue.count
            if remaining > 0, let children = attribute(e, kAXChildrenAttribute) as? [AXUIElement] {
                queue.append(contentsOf: children.prefix(remaining))
            }
        }
        return nil
    }

    // The folder of the server behind a localhost page, through lsof.
    static func serverFolder(
        _ w: WindowInfo, run: (Process) throws -> Data = { try runAndDrain($0, output: Pipe()) }
    ) -> String? {
        func lsof(_ arguments: [String]) -> String {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            task.arguments = arguments
            task.standardError = FileHandle.nullDevice
            guard let data = try? run(task) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
        guard let port = localPort(w.document) ?? localPort(w.webURL),
            let pid = lsofField(lsof(["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fp"]), "p")
        else { return nil }
        return lsofField(lsof(["-a", "-p", pid, "-d", "cwd", "-Fn"]), "n")
    }

    // Shows the context in the open panel and lets the window pick the project.
    private func applyContext() {
        layoutChips()
        detectedRoot =
            autoProject
            ? window.flatMap { matchProject($0, serverFolder: serverFolder, projects: projects) } : nil
        // Once you are typing, a match that lands late does not move the target
        // under you; it still leads the popup's project list.
        if lateMatchKeepsTarget(hasText: hasText, picked: picked != nil) { picked = target }
        retarget()
    }

    // Works out where Enter sends and shows it on the chip: blue for an open
    // thread, grey for a new thread in a project. Also runs before the panel
    // exists (from readContext), so the chip may be missing.
    private func retarget() {
        let remembered = lastTarget.flatMap { previous in
            let minutes = lastTargetMinutes(pickerSource.defaults.object(forKey: lastTargetMinutesKey))
            return rememberedTarget(previous, minutes: minutes, now: Date(), threads: threads, entries: entries)
        }
        target = resolveTarget(
            picked: picked, remembered: remembered, detectedRoot: detectedRoot,
            entries: entries, defaultRoot: resetFolder())
        guard let b = chip else { return }
        modelBar?.update(for: target)
        let c = targetChip(target, threads: composerThreads, entries: entries, app: app ?? .command)
        // One look for both kinds; the icon (folder or speech bubble) tells them apart.
        let fill = NSColor.labelColor.withAlphaComponent(0.09)
        b.attributedTitle = destinationTitle(c.label, font: chipFont)
        chipFullTitle = b.attributedTitle
        b.toolTip = c.toolTip
        b.setAccessibilityLabel(c.toolTip)
        b.effectiveAppearance.performAsCurrentDrawingAppearance { b.layer?.backgroundColor = fill.cgColor }
        // The hint says what Enter does there, unless it shows an error or a notice.
        if status != nil, statusTone != .error, !sent, mirror == nil {
            setStatus(targetHint(hasPicker: true, app: app ?? .command, target: target))
        }
        layoutStatus()
    }

    func replaceAttachments(context: CaptureContext, images: [URL]) {
        self.context = context
        removedKinds = []
        extraImages = images
        layoutChips()
    }

    // One removable chip per piece of context, between the prompt and the
    // status row. The prompt moves up to make room.
    private func layoutChips() {
        guard let content = panel?.contentView, scroll != nil else { return }
        for chip in chipViews { chip.removeFromSuperview() }
        chipViews = contextChips(context).map { chip in
            let b = ChipButton(title: "", target: self, action: #selector(removeChip(_:)))
            b.isBordered = false
            b.contentTintColor = .labelColor
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            // A symbol for its kind in front, so two chips never look alike.
            let title = NSMutableAttributedString()
            if let symbol = NSImage(systemSymbolName: chip.kind.symbolName, accessibilityDescription: chip.kind.noun)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .regular))
            {
                let pic = NSTextAttachment()
                pic.image = symbol
                pic.bounds = NSRect(x: 0, y: -1.5, width: symbol.size.width, height: symbol.size.height)
                title.append(NSAttributedString(attachment: pic))
                title.append(NSAttributedString(string: " "))
            }
            title.append(NSAttributedString(string: chip.label, attributes: [.font: NSFont.systemFont(ofSize: 11)]))
            b.attributedTitle = title
            b.setAccessibilityLabel("\(chip.noun): \(chip.label). Remove")
            b.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Remove")
            b.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 7, weight: .bold)
            b.imagePosition = .imageTrailing
            b.lineBreakMode = .byTruncatingTail
            b.refusesFirstResponder = true
            b.identifier = NSUserInterfaceItemIdentifier(chip.kinds.map(\.rawValue).joined(separator: "+"))
            b.toolTip =
                "\(chip.noun): \(chip.detail)\nSent with the prompt. Click (or Shift+Tab, then Delete) to leave it out."
            if chip.kinds == [.windowShot] {
                // Its image is sent too: a click (or Space) shows it, with Remove.
                b.action = #selector(previewWindowShot(_:))
                b.image = NSImage(systemSymbolName: "eye", accessibilityDescription: "Show")
                b.toolTip = "\(chip.noun): \(chip.detail)\nSent with the prompt. Click to see it (and remove it)."
                b.setAccessibilityLabel("\(chip.noun): \(chip.label). Space to show, Delete to remove")
            }
            return b
        }
        for (i, url) in extraImages.enumerated() {
            let small = thumbs[url]
            let thumb = NSImage(size: NSSize(width: 22, height: 12), flipped: false) { r in
                small?.draw(in: r)
                return true
            }
            let n = captureNumber(index: i, hasFirst: mirror == nil)
            let b = ChipButton(title: "", target: self, action: #selector(previewImage(_:)))
            b.isBordered = false
            b.contentTintColor = .labelColor
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            // The thumbnail goes in the title, so the image slot holds the
            // same ✕ as the other chips.
            let pic = NSTextAttachment()
            pic.image = thumb
            pic.bounds = NSRect(x: 0, y: -2, width: 22, height: 12)
            let title = NSMutableAttributedString(attachment: pic)
            title.append(
                NSAttributedString(string: " Capture \(n)", attributes: [.font: NSFont.systemFont(ofSize: 11)]))
            b.attributedTitle = title
            b.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Remove")
            b.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 7, weight: .bold)
            b.imagePosition = .imageTrailing
            b.refusesFirstResponder = true
            b.tag = i
            b.toolTip = "Capture \(n), sent with the prompt. Click to see it (and remove it)."
            b.setAccessibilityLabel("Capture \(n). Space to show, Delete to remove")
            b.image = NSImage(systemSymbolName: "eye", accessibilityDescription: "Show")
            chipViews.append(b)
        }
        for b in chipViews {
            b.imageHugsTitle = true
            b.refusesFirstResponder = false
            b.focusRingType = .exterior
            b.onKey = { [weak self, weak b] key, event in
                guard let self, let b else { return }
                self.chipKeyed(b, key, event)
            }
        }
        let layout = chipLayout(
            widths: chipViews.map(\.chipWidth),
            x: PanelMetrics.inputX(mirroring: mirror != nil), maxX: PanelMetrics.width - 12)
        let bottom = mirror == nil ? PanelMetrics.composeBottom : PanelMetrics.bottom
        for (b, f) in zip(chipViews, layout.frames) {
            b.frame = NSRect(
                x: f.minX, y: bottom - 10 + destRow + layout.height - f.maxY,
                width: f.width, height: f.height)
            content.addSubview(b)
        }
        chipsHeight = layout.height
        // Rebuilt while a send is in flight (the prompt is locked): what is
        // being sent can't be removed, whatever path rebuilt the chips.
        if field?.isEditable == false { for chip in chipViews { chip.isEnabled = false } }
        fitPrompt()
    }

    // A capture at a readable size, under its chip or the thumbnail. A
    // capture chip's preview has its own Remove button.
    private var preview: NSPopover?
    private func isActiveChip(_ sender: NSButton) -> Bool {
        sender.isEnabled && chipViews.contains { $0 === sender }
    }

    @objc private func previewImage(_ sender: NSButton) {
        guard isActiveChip(sender), extraImages.indices.contains(sender.tag) else { return }
        let tag = sender.tag
        let images = extraImages
        let url = images[tag]
        showPreview(url, from: sender) { [weak self] in
            guard let self else { return }
            if self.extraImages == images {
                self.removeExtra(at: tag, matching: url)
                return
            }
            // A prior attachment may have been removed while the preview was open.
            // Only follow a moved image if its URL identifies one chip in both lists.
            guard images.firstIndex(of: url) == images.lastIndex(of: url),
                let index = self.extraImages.firstIndex(of: url), index == self.extraImages.lastIndex(of: url)
            else { return }
            self.removeExtra(at: index, matching: url)
        }
    }

    // The "Whole window" chip shows its image; Remove there leaves it out.
    @objc private func previewWindowShot(_ sender: NSButton) {
        guard isActiveChip(sender), let url = context.windowShot else { return }
        showPreview(url, from: sender) { [weak self] in
            guard let self, self.context.windowShot == url,
                let current = self.chipViews.first(where: { $0.identifier?.rawValue == ContextKind.windowShot.rawValue }
                )
            else { return }
            self.removeChip(current)
        }
    }

    @objc private func thumbnailClicked(_ gesture: NSClickGestureRecognizer) {
        guard let view = gesture.view else { return }
        previewMain(view)
    }

    private func previewMain(_ sender: NSView) {
        guard sender === thumbnail else { return }
        guard let url = image, let t = thumbnail else { return }
        showPreview(url, from: t, onRemove: nil)
    }

    private var previewRemove: (() -> Void)?
    // The chip or thumbnail that had the keys when its preview opened gets
    // them back when it closes; a preview opened by a click returns to the prompt.
    private weak var previewOrigin: NSView?
    private func showPreview(_ url: URL, from view: NSView, onRemove: (() -> Void)?) {
        preview?.close()
        guard let img = NSImage(contentsOf: url) else { return }
        let maxW: CGFloat = 360
        let maxH: CGFloat = 240
        let scale = min(maxW / max(img.size.width, 1), maxH / max(img.size.height, 1), 1)
        let size = NSSize(width: max(img.size.width * scale, 120), height: max(img.size.height * scale, 40))
        let bar: CGFloat = onRemove == nil ? 0 : 32
        let box = NSView(frame: NSRect(x: 0, y: 0, width: size.width + 16, height: size.height + 16 + bar))
        let iv = NSImageView(frame: NSRect(x: 8, y: 8 + bar, width: size.width, height: size.height))
        iv.image = img
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.setAccessibilityLabel("Capture preview")
        box.addSubview(iv)
        previewRemove = onRemove
        if onRemove != nil {
            let remove = FirstMouseButton(title: "Remove", target: self, action: #selector(removeFromPreview(_:)))
            remove.bezelStyle = .rounded
            remove.controlSize = .small
            remove.sizeToFit()
            remove.frame.origin = NSPoint(x: box.frame.width - 8 - remove.frame.width, y: 6)
            box.addSubview(remove)
        }
        let vc = NSViewController()
        vc.view = box
        let pop = NSPopover()
        pop.contentViewController = vc
        pop.behavior = .transient
        pop.delegate = self
        menuOpen = true
        idleTimer?.invalidate()
        previewOrigin = panel?.firstResponder === view ? view : nil
        preview = pop
        presentPreview(pop, view)
    }

    @objc private func removeFromPreview(_ sender: NSButton) {
        guard field?.isEditable == true, let box = preview?.contentViewController?.view,
            sender.superview === box
        else { return }
        let remove = previewRemove
        previewRemove = nil
        previewOrigin = nil
        preview?.close()
        remove?()
        refocus()
    }

    func removeExtra(at index: Int, matching url: URL) {
        guard field?.isEditable == true, extraImages.indices.contains(index), extraImages[index] == url else { return }
        extraImages.remove(at: index)
        layoutChips()
        releaseNote()
    }

    func popoverDidClose(_ notification: Notification) {
        // An older preview closing after a newer one opened changes nothing.
        guard (notification.object as? NSPopover) === preview else { return }
        preview = nil
        previewRemove = nil
        menuOpen = false
        if let o = previewOrigin, o.window != nil {
            panel?.makeFirstResponder(o)
        } else {
            refocus()
        }
        previewOrigin = nil
        if !hasText { armIdle() }
    }

    @objc private func removeImage(_ sender: NSButton) {
        guard isActiveChip(sender), extraImages.indices.contains(sender.tag) else { return }
        let focused = focusedChipIndex(sender)
        removeExtra(at: sender.tag, matching: extraImages[sender.tag])
        refocusAfterRemoving(focused)
    }

    // The chip's place when it had the keys (a keyboard removal), else nil.
    private func focusedChipIndex(_ sender: NSButton) -> Int? {
        guard panel?.firstResponder === sender else { return nil }
        return chipViews.firstIndex { $0 === sender }
    }

    // After a keyboard removal the next chip takes the keys; else the prompt.
    private func refocusAfterRemoving(_ index: Int?) {
        if let i = index, !chipViews.isEmpty {
            panel?.makeFirstResponder(chipViews[min(i, chipViews.count - 1)])
        } else {
            refocus()
        }
    }

    // What Shift+Tab reaches, in order: the failure button, the capture
    // thumbnail, then the chips. The arrows move along it.
    private var keyStops: [NSView] {
        var stops: [NSView] = []
        if let fb = failButton { stops.append(fb) }
        if let t = thumbnail, image != nil { stops.append(t) }
        return stops + chipViews.filter { $0.isEnabled }
    }

    private func focusChips() {
        guard let first = keyStops.first else { return }
        panel?.makeFirstResponder(first)
    }

    private func moveFocus(from view: NSView, by step: Int) {
        let stops = keyStops
        guard let i = stops.firstIndex(where: { $0 === view }) else { return refocus() }
        panel?.makeFirstResponder(stops[min(max(i + step, 0), stops.count - 1)])
    }

    // Keys on the thumbnail: Space shows the capture; the first capture
    // can't be removed (Esc drops the whole panel).
    private func stopKeyed(_ v: NSView, _ key: ChipKey, _ event: NSEvent) {
        guard v === thumbnail else { return }
        if mirror == nil { armIdle() }
        switch key {
        case .remove where event.keyCode == 49: previewMain(v)
        case .remove: NSSound.beep()
        case .previous: moveFocus(from: v, by: -1)
        case .next: moveFocus(from: v, by: 1)
        case .back: refocus()
        case .backAndType:
            refocus()
            field?.keyDown(with: event)
        }
    }

    private func chipKeyed(_ b: ChipButton, _ key: ChipKey, _ event: NSEvent) {
        // A queued key may refer to a chip locked by Send or replaced by a thumbnail refresh.
        guard isActiveChip(b) else { return }
        if mirror == nil { armIdle() }
        let isCapture = b.action == #selector(previewImage(_:))
        let isWindow = b.action == #selector(previewWindowShot(_:))
        switch key {
        case .remove where isCapture && event.keyCode == 49: previewImage(b)
        case .remove where isCapture: removeImage(b)
        case .remove where isWindow && event.keyCode == 49: previewWindowShot(b)
        case .remove where isWindow: removeChip(b)
        case .remove: b.performClick(nil)
        case .previous: moveFocus(from: b, by: -1)
        case .next: moveFocus(from: b, by: 1)
        case .back: refocus()
        case .backAndType:
            refocus()
            field?.keyDown(with: event)
        }
    }

    @objc private func removeChip(_ sender: NSButton) {
        guard isActiveChip(sender), field?.isEditable == true, let raw = sender.identifier?.rawValue else { return }
        let focused = focusedChipIndex(sender)
        for kind in raw.split(separator: "+").compactMap({ ContextKind(rawValue: String($0)) }) {
            removedKinds.insert(kind)
            context = context.removing(kind)
        }
        layoutChips()
        refocusAfterRemoving(focused)
    }

    // The settings menu from the gear in the panel: the same menu as the menu
    // bar icon, which a full menu bar can hide. A change shows at once in the chips.
    @objc private func openSettings(_ sender: NSButton) {
        guard sender === gear else { return }
        let menu = settingsMenu.newMenu()
        menuObservers += holdOpen(while: menu)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    // Builds the context from the window as read with the settings as they are
    // now, not as they were at the capture: a change in either menu, even
    // while the read was still running, shows in the chips and in what Enter sends.
    func refreshContext(settings: ContextSettings? = nil) {
        let settings = settings ?? ContextSettings(value: { UserDefaults.standard.object(forKey: $0) })
        // Excluding an app also revokes project matching for the open panel,
        // including reads that started before the exclusion.
        autoProject = settings.autoProject && !settings.excludes(window?.bundleID)
        if let w = window {
            context = removedKinds.reduce(buildContext(w, settings: settings)) { $0.removing($1) }
        }
        // The start folder follows the remembered-target setting, so the
        // popup's first project and the start target follow a change to it.
        if panel != nil { entries = pickerEntries(projects: projects, defaultRoot: resetFolder()) }
        applyContext()
    }

    // Pastes the capture into the chat open in T3: the image goes on the
    // clipboard, T3's composer takes the focus (also away from a selection in
    // the chat or in an HTML render), Shift+Enter starts a new line after any
    // text, then Cmd+V goes to T3. Driving another
    // app needs the Accessibility permission. Without it, or when T3 shows no
    // chat, the icon shows as usual, so the capture is never lost.
    private func paste(_ url: URL, into app: NSRunningApplication) {
        let ask = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(ask) else {
            NSLog("ShotPrompt: pasting into T3 needs Accessibility (System Settings > Privacy & Security)")
            return showIcon(url)
        }
        guard let png = pngData(of: url) else { return showIcon(url) }
        let t3 = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(t3, 1)
        // Electron builds its accessibility tree only once a client asks for it.
        AXUIElementSetAttributeValue(t3, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        // Shottr can still be in front.
        if !app.isActive { AXUIElementSetAttributeValue(t3, kAXFrontmostAttribute as CFString, kCFBooleanTrue) }
        let capture = captures
        Self.queueCapturePaste(
            png: png, board: .general, current: { self.captures == capture },
            composer: { app.isActive ? Self.composer(in: t3) : nil },
            focus: { AXUIElementSetAttributeValue($0, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success },
            focused: { Self.axValue($0, kAXFocusedAttribute) as? Bool == true },
            selection: { (Self.axValue($0, kAXValueAttribute) as? String, Self.caret(in: $0)) },
            schedule: { DispatchQueue.main.asyncAfter(deadline: .now() + pastePollSeconds, execute: $0) },
            press: { Self.key($0, flags: $1, to: app) },
            fallback: { self.showIcon(url) })
    }

    static func queueCapturePaste<Element: Equatable>(
        png: Data, board: NSPasteboard, current: @escaping () -> Bool,
        composer: @escaping () -> Element?, focus: @escaping (Element) -> Bool,
        focused: @escaping (Element) -> Bool, selection: @escaping (Element) -> (String?, Int?),
        now: @escaping () -> Date = Date.init, schedule: @escaping (@escaping () -> Void) -> Void,
        press: @escaping (Int, CGEventFlags) -> Void, fallback: @escaping () -> Void
    ) {
        let deadline = now().addingTimeInterval(pasteWaitSeconds)
        func attempt() {
            guard current() else { return }
            guard let target = composer(), focused(target) || focus(target) else {
                guard now() < deadline else { return fallback() }
                schedule(attempt)
                return
            }
            // Focus propagates asynchronously. A newer capture owns the clipboard,
            // and a different composer must never receive the queued image.
            schedule {
                guard current() else { return }
                guard composer() == target, focused(target) else { return fallback() }
                let (text, caret) = selection(target)
                board.clearContents()
                guard board.setData(png, forType: .png) else { return fallback() }
                if breaksLineBeforePaste(text: text, caret: caret) { press(kVK_Return, .maskShift) }
                press(kVK_ANSI_V, .maskCommand)
            }
        }
        attempt()
    }

    static func readAXAttribute(
        _ element: AXUIElement, _ name: String,
        copy: (AXUIElement, CFString, UnsafeMutablePointer<CFTypeRef?>) -> AXError = AXUIElementCopyAttributeValue
    ) throws -> CFTypeRef? {
        var value: CFTypeRef?
        let status = copy(element, name as CFString, &value)
        switch status {
        case .success:
            guard let value else { throw CocoaError(.coderValueNotFound) }
            return value
        case .noValue, .attributeUnsupported: return nil
        default: throw NSError(domain: NSOSStatusErrorDomain, code: Int(status.rawValue))
        }
    }

    private static func axValue(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        try? readAXAttribute(element, name)
    }

    // T3's chat composer in its focused window, else in any of its windows.
    private static func composer(in t3: AXUIElement) -> AXUIElement? {
        var roots = axValue(t3, kAXWindowsAttribute) as? [AXUIElement] ?? []
        if let w = axValue(t3, kAXFocusedWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID() {
            roots = [w as! AXUIElement]
        }
        return findComposer(
            roots: roots, limit: composerSearchLimit,
            children: { axValue($0, kAXChildrenAttribute) as? [AXUIElement] ?? [] },
            isComposer: { e in
                isComposer(
                    role: axValue(e, kAXRoleAttribute) as? String,
                    classes: axValue(e, "AXDOMClassList") as? [String] ?? [])
            },
            isFocused: { axValue($0, kAXFocusedAttribute) as? Bool == true })
    }

    // Where the caret sits in the composer, or nil when T3 does not say.
    private static func caret(in composer: AXUIElement) -> Int? {
        guard let value = axValue(composer, kAXSelectedTextRangeAttribute),
            CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange()
        return AXValueGetValue(value as! AXValue, .cfRange, &range) ? range.location : nil
    }

    // A key press (Shift+Enter, Cmd+V), posted to T3 itself so it cannot land in another app.
    // Posts a key the icon took to the app in front. Needs Accessibility;
    // without it the shortcut only removes the icon, as before.
    private static func forward(_ event: NSEvent) {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
            app.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return }
        let flags = event.cgEvent?.flags ?? []
        key(Int(event.keyCode), flags: flags, to: app)
    }

    private static func key(_ code: Int, flags: CGEventFlags, to app: NSRunningApplication) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
            event?.flags = flags
            event?.postToPid(app.processIdentifier)
        }
    }

    // The icon at the top-left corner of a new capture.
    func prepareIcon(_ url: URL, typeToOpen: Bool, onExpand: @escaping () -> Void) -> PromptPanel {
        dismiss()
        image = url
        // Use a capture token as well as the URL. A new screenshot can
        // replace the old one at the same path before decoding finishes.
        thumbnailToken = UUID()
        let size = iconSize
        let p = PromptPanel(
            contentRect: NSRect(x: 0, y: 0, width: size, height: size),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered, defer: false)
        p.level = .floating
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true

        let content = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        content.material = .hudWindow
        content.state = .active
        content.maskImage = roundedMask(size: content.bounds.size, radius: 12)
        p.contentView = content

        // The capture fills the icon edge to edge (the window's mask rounds
        // it), so the icon is the capture, not a tile with a picture on it.
        // A wide or tall one is cropped to the square, its middle kept.
        let iv = NSView(frame: content.bounds)
        iv.wantsLayer = true
        loadThumbnail(url, iconView: iv)
        iv.layer?.contentsGravity = .resizeAspectFill
        iv.layer?.masksToBounds = true
        iv.layer?.cornerRadius = 12
        iv.layer?.borderWidth = 2
        iv.layer?.borderColor = NSColor.systemBlue.cgColor
        let rim = CALayer()
        rim.frame = iv.bounds.insetBy(dx: 2, dy: 2)
        rim.cornerRadius = 10
        rim.borderWidth = 2
        rim.borderColor = NSColor.white.cgColor
        iv.layer?.addSublayer(rim)
        content.addSubview(iv)
        // A small speech bubble on a light disc at the corner says "ask about this".
        let disc = NSView(frame: NSRect(x: size - 22, y: 4, width: 18, height: 18))
        disc.wantsLayer = true
        disc.layer?.cornerRadius = 9
        disc.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.92).cgColor
        disc.layer?.borderWidth = 0.5
        disc.layer?.borderColor = NSColor.black.withAlphaComponent(0.2).cgColor
        disc.layer?.shadowOpacity = 0.2
        disc.layer?.shadowRadius = 1.5
        disc.layer?.shadowOffset = CGSize(width: 0, height: -0.5)
        let badge = NSImageView(frame: disc.bounds.insetBy(dx: 3, dy: 3))
        badge.image = NSImage(systemSymbolName: "bubble.left.fill", accessibilityDescription: nil)
        badge.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            .applying(.init(paletteColors: [.controlAccentColor]))
        disc.addSubview(badge)
        content.addSubview(disc)
        let click = ClickView(frame: content.bounds)
        click.toolTip = typeToOpen ? "Type or click to ask about this capture" : "Click to ask about this capture"
        click.setAccessibilityElement(true)
        click.setAccessibilityRole(.button)
        click.setAccessibilityLabel("Ask about this capture")
        click.onClick = { [weak self, weak p] in
            // A queued press must not open a newer capture, even at the same path.
            guard let self, let p, self.icon === p else { return }
            onExpand()
        }
        content.addSubview(click)

        icon = p
        return p
    }

    func positionIcon(_ p: PromptPanel, for url: URL, mouse: CGPoint) -> NSScreen {
        // The capture's region, back in screen coordinates (topLeft flips both ways).
        let capture = NSScreen.screens.first.flatMap { primary in
            captureRegion(of: url).map { topLeft($0, primaryHeight: primary.frame.height) }
        }
        // The screen with the capture's corner; when the corner is in a gap between
        // screens, the one with the mouse, where the capture ended.
        let corner = capture.map { CGPoint(x: $0.minX, y: $0.maxY - 1) }
        let screen =
            corner.flatMap { c in NSScreen.screens.first { $0.frame.contains(c) } }
            ?? NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main!
        p.setFrameOrigin(iconOrigin(capture: capture, mouse: mouse, visible: screen.visibleFrame))

        iconAnchor = p.frame
        return screen
    }

    private func showIcon(_ url: URL) {
        let typeToOpen = typeToOpenSetting(UserDefaults.standard.object(forKey: typeToOpenKey))
        let p = prepareIcon(url, typeToOpen: typeToOpen) { [weak self] in self?.expand() }
        prefetchPicker(for: currentTarget())
        let screen = positionIcon(p, for: url, mouse: NSEvent.mouseLocation)
        p.orderFrontRegardless()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            animateCapture(p, visible: screen.visibleFrame)
        }
        // With "Type on the icon" off, the keys stay with your app.
        if typeToOpen { p.makeKey() }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKey(event, expand: self.expand, forward: Self.forward)
        }
        fnMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self, !self.menuOpen else { return event }
            self.handleFn(
                keyCode: event.keyCode, down: event.modifierFlags.contains(.function), now: Date(),
                typeToOpen: typeToOpenSetting(UserDefaults.standard.object(forKey: typeToOpenKey)),
                expand: self.expand)
            return event
        }
        micTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.handleMic(
                live: Self.dictationMicLive(), now: Date(),
                typeToOpen: typeToOpenSetting(UserDefaults.standard.object(forKey: typeToOpenKey)),
                expand: self.expand)
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self.handleActivation(
                pid: app?.processIdentifier, bundleID: app?.bundleIdentifier, holding: self.dictating)
        }
        armIdle(iconSeconds)
        // After the icon is drawn, so it does not wait for this.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.icon === p, self.spare == nil else { return }
            trace("spare start")
            defer { trace("spare end") }
            self.spare = Self.panelShell()
        }
    }

    func handleFn(keyCode: UInt16, down: Bool, now: Date, typeToOpen: Bool, expand: () -> Void) {
        let action = fnAction(keyCode: keyCode, fnDown: down, onIcon: icon != nil, typeToOpen: typeToOpen)
        switch dictation.handle(action, now: now, hasText: hasText) {
        case .none: break
        case .expand: expand()
        case .armIdle(let delay): armIdle(delay)
        }
    }

    func handleMic(live: Bool, now: Date, typeToOpen: @autoclosure () -> Bool, expand: () -> Void) {
        if dictation.sample(live: live, now: now, onIcon: icon != nil, typeToOpen: typeToOpen()) {
            expand()
        }
    }

    func handleActivation(pid: Int32?, bundleID: String?, holding: Bool) {
        switch activationAction(
            activatedPID: pid, activatedBundleID: bundleID, ownPID: ProcessInfo.processInfo.processIdentifier,
            returnToPID: returnTo?.processIdentifier, panelOpen: panel != nil, iconOpen: icon != nil,
            iconTimeLeft: idleTimer?.fireDate.timeIntervalSinceNow ?? 0, dictating: holding)
        {
        case .none: break
        case .clearReturn: returnTo = nil
        case .dismissIfEmpty:
            closePopup(refocus: false)
            dismissIfEmpty()
        case .shortenIcon(let seconds): armIdle(seconds)
        }
    }

    func handleKey(_ event: NSEvent, expand: () -> Void, forward: (NSEvent) -> Void) -> NSEvent? {
        // Esc on a capture preview closes only the preview.
        if let pop = preview, event.keyCode == 53 {
            pop.close()
            return nil
        }
        let w = event.window
        // A queued Tab can move input from the prompt to this capture's
        // search editor before the last icon event leaves the queue.
        if let retired = retiredIcon, w === retired,
            !menuOpen, preview == nil,
            event.modifierFlags.intersection([.command, .control]).isEmpty
        {
            if let pop = popup, pop.window.isKeyWindow, let editor = pop.search.currentEditor(),
                pop.window.firstResponder === editor
            {
                editor.keyDown(with: event)
                return nil
            }
            if popup == nil, let p = panel, p.isKeyWindow, let f = field,
                p.firstResponder === f, f.isEditable
            {
                f.keyDown(with: event)
                return nil
            }
        }
        let ours =
            !menuOpen && w != nil
            && (w === panel || w === icon || w === popup?.window)
        switch keyAction(
            isOurs: ours, isEscape: event.keyCode == 53,
            commandOrControl: !event.modifierFlags.intersection([.command, .control]).isEmpty,
            onIcon: w === icon, popupOpen: popup != nil)
        {
        case .pass:
            return event
        case .dismiss:
            let onIcon = w === icon
            dismiss()
            // A Cmd or Ctrl shortcut on the icon was meant for the app in
            // front (Cmd+V after Shottr copied the capture): pass it on.
            if onIcon, event.keyCode != 53 { forward(event) }
            return nil
        case .expandAndType:
            trace("key on icon")
            expand()
            field?.keyDown(with: event)
            trace("panel shown with key")
            if tracing { DispatchQueue.main.async { trace("panel runloop free") } }
            return nil
        case .closePopup:
            closePopup(refocus: true)
            return nil
        }
    }

    // The panel's empty window and background. Making a window costs about
    // 25 ms, so one is made while the icon shows, ready for the first key.
    private var spare: (PromptPanel, PanelSurface)?
    private static func panelShell() -> (PromptPanel, PanelSurface) {
        let p = PromptPanel(
            contentRect: NSRect(x: 0, y: 0, width: PanelMetrics.width, height: PanelMetrics.minHeight),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered, defer: false)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isMovableByWindowBackground = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.standardWindowButton(.closeButton)?.isHidden = true
        p.standardWindowButton(.miniaturizeButton)?.isHidden = true
        p.standardWindowButton(.zoomButton)?.isHidden = true

        let content = PanelSurface(frame: p.contentView!.bounds)
        content.autoresizingMask = [.width, .height]
        p.contentView = content
        return (p, content)
    }

    // Opens the prompt panel where the icon was.
    private func expand() {
        expandPanel(destination: currentTarget()) { p in
            p.orderFrontRegardless()
            p.makeKey()
        }
    }

    func expandPanel(destination: @autoclosure () -> Target, present: (PromptPanel) -> Void) {
        guard let i = icon, let url = image else { return }
        let anchor = iconAnchor
        // Already queued key events refer to the icon by window number.
        // Keep that exact window registered while AppKit drains them.
        icon = nil
        retiredIcon = i
        i.keyable = false
        i.ignoresMouseEvents = true
        for window in (i.childWindows ?? []) + [i] { window.alphaValue = 0 }
        let app = destination()
        var usedPrefetch = false
        let (p, f) = buildPromptPanel(
            capture: url, anchor: anchor, visible: (i.screen ?? NSScreen.main!).visibleFrame,
            destination: app, modelConfiguration: app == .command ? config : nil
        ) { field in
            usedPrefetch = self.loadPickerData(for: app, field: field)
        }
        applyContext()
        if usedPrefetch { refreshRecents() }
        trace("expand laid out")
        present(p)
        p.makeFirstResponder(f)
        finishHandoff(i)

        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: p, queue: .main
        ) { [weak self] _ in
            // A reply panel gives the keys back for good: a later click on a
            // button must not take them from your app.
            // A capture preview open on a reply panel keeps the keys coming back.
            if self?.mirror != nil, self?.menuOpen != true { self?.panel?.keyable = false }
            self?.dismissIfEmpty()
        }
        armIdle()
    }

    func loadPickerData(for app: Target, field f: PromptTextView) -> Bool {
        let source = pickerSource
        let cached = prefetch?.app == app ? prefetch : nil
        let usedPrefetch = cached?.data != nil
        (projects, localThreads) = cached?.data ?? source.initialRows(for: app)
        titles =
            app.addsToThreads ? cached?.titles ?? TitleLookup(databasePath: source.configuration().t3Database) : nil
        prefetch = nil
        threads = app.addsToThreads ? recentDestinations(local: localThreads, linked: linkedThreadCache) : []
        entries = pickerEntries(projects: projects, defaultRoot: resetFolder())
        if app.addsToThreads {
            let opened = f
            linkedListingComplete = nil
            linkedRead += 1
            let request = linkedRead
            let prior = lastTarget
            refreshLinkedThreads(configuration: source.configuration()) { [weak self] listing in
                guard let self, request == self.linkedRead else { return }
                self.linkedThreadsArrived(listing, for: opened, lastAtStart: prior)
            }
        }
        return usedPrefetch
    }

    // Assemble the controls without ordering a window in or changing keyboard focus.
    func buildPromptPanel(
        capture url: URL, anchor: NSRect, visible: NSRect, destination app: Target,
        modelConfiguration: Config?, preparePicker: (PromptTextView) -> Void
    ) -> (PromptPanel, PromptTextView) {
        self.app = app
        image = url
        let width = PanelMetrics.width
        let thumb = PanelMetrics.thumb
        // Made while the icon showed, when there was time; else now.
        let (p, content) = spare ?? Self.panelShell()
        spare = nil

        trace("expand window built")
        let picture = thumbs[url]
        let iv = ThumbView(
            frame: thumbFrame(
                image: picture?.size ?? pixelSize(of: url) ?? .zero,
                in: NSRect(x: 14, y: PanelMetrics.minHeight - thumb - 12, width: thumb, height: thumb), alignTop: true))
        iv.image = picture
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.autoresizingMask = [.minYMargin]
        iv.toolTip = "Click to see the capture"
        iv.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(thumbnailClicked(_:))))
        iv.setAccessibilityElement(true)
        iv.setAccessibilityRole(.button)
        iv.setAccessibilityLabel("Capture 1, always sent. Space to show")
        iv.onPress = { [weak self, weak iv] in if let iv { self?.previewMain(iv) } }
        iv.onKey = { [weak self, weak iv] key, event in
            guard let self, let iv else { return }
            self.stopKeyed(iv, key, event)
        }
        content.addSubview(iv)
        iv.frameCapture(radius: 6)
        trace("expand thumb built")

        let x = PanelMetrics.inputX(mirroring: false)
        let w = width - x - 12
        let sv = NSScrollView(frame: NSRect(x: x, y: PanelMetrics.composeBottom, width: w, height: 18))
        sv.drawsBackground = false
        sv.borderType = .noBorder
        sv.autohidesScrollers = true
        // It sits under the transparent title bar; without this AppKit insets
        // its top and the last line hides behind a scroller.
        sv.automaticallyAdjustsContentInsets = false
        sv.verticalScroller = ThinScroller()
        let clip = TopClipView()
        clip.drawsBackground = false
        sv.contentView = clip
        // fitPrompt sets its frame: its height, and its bottom above the chips.
        sv.autoresizingMask = []
        let f = PromptTextView(frame: NSRect(origin: .zero, size: sv.contentSize))
        f.placeholder = "Ask about this capture"
        f.font = .systemFont(ofSize: 16)
        f.drawsBackground = false
        f.isRichText = false
        f.allowsUndo = true
        f.isAutomaticQuoteSubstitutionEnabled = false
        f.isAutomaticDashSubstitutionEnabled = false
        f.focusRingType = .none
        f.textContainerInset = .zero
        f.textContainer?.lineFragmentPadding = 0
        f.textContainer?.widthTracksTextView = true
        f.isVerticallyResizable = true
        f.isHorizontallyResizable = false
        f.autoresizingMask = [.width]
        f.minSize = NSSize(width: 0, height: 0)
        f.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        f.delegate = self
        sv.documentView = f
        content.addSubview(sv)
        clip.wantsLayer = true
        clip.layer?.mask = CAGradientLayer()
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            clipObservers.append(
                NotificationCenter.default.addObserver(
                    forName: name, object: clip, queue: .main
                ) { [weak self] _ in self?.updateFade() })
        }

        trace("expand text built")
        preparePicker(f)
        trace("expand data loaded")
        let hasPicker = app.usesProject
        let gear = NSButton(
            image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")!,
            target: self, action: #selector(openSettings(_:)))
        gear.isBordered = false
        gear.refusesFirstResponder = true
        gear.contentTintColor = .secondaryLabelColor
        gear.frame = NSRect(x: 10, y: 11, width: 24, height: 24)
        gear.toolTip = "What each capture sends, and other settings"
        content.addSubview(gear)

        let line = NSBox(frame: NSRect(x: 14, y: PanelMetrics.footerHeight, width: width - 28, height: 1))
        line.boxType = .separator
        content.addSubview(line)
        divider = line

        if app == .command, let config = modelConfiguration, listsLinkedThreads(dispatchBin: config.dispatchBin) {
            let bar = ModelBar(width: width, configuration: config)
            bar.present = { [weak self] menu, sender in
                guard let self else { return }
                let observers = self.holdOpen(while: menu)
                menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 3), in: sender)
                for observer in observers { NotificationCenter.default.removeObserver(observer) }
            }
            content.addSubview(bar)
            modelBar = bar
        }

        let label = app == .clipboard ? "Copy to clipboard" : "Send prompt"
        let symbol = app == .clipboard ? "doc.on.doc.fill" : "arrow.up.circle.fill"
        let button = FirstMouseButton(
            image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!,
            target: self, action: #selector(sendClicked))
        button.isBordered = false
        button.imageScaling = .scaleProportionallyUpOrDown
        button.symbolConfiguration = .init(pointSize: 26, weight: .medium)
        let size = PanelMetrics.sendSize
        button.frame = NSRect(x: width - size - 12, y: 8, width: size, height: size)
        button.toolTip = label + " (Return)"
        button.setAccessibilityLabel(label)
        content.addSubview(button)
        sendButton = button

        let s = NSTextField(labelWithString: targetHint(hasPicker: hasPicker, app: app))
        s.frame = NSRect(x: 40, y: 15, width: w - 20, height: 16)
        s.font = .systemFont(ofSize: 11)
        s.textColor = .secondaryLabelColor
        s.lineBreakMode = .byTruncatingTail
        content.addSubview(s)
        var c: NSButton?
        if hasPicker {
            let b = NSButton(title: "", target: self, action: #selector(chipClicked))
            b.isBordered = false
            b.wantsLayer = true
            // A selector, not a tag: the corners of a small control.
            b.layer?.cornerRadius = 6
            b.font = .systemFont(ofSize: 11, weight: .medium)
            b.lineBreakMode = .byTruncatingTail
            b.refusesFirstResponder = true
            content.addSubview(b)
            c = b
        }

        p.setFrameOrigin(panelOrigin(iconFrame: anchor, panelHeight: p.frame.height, visible: visible))

        panel = p
        field = f
        scroll = sv
        thumbnail = iv
        status = s
        chip = c
        self.gear = gear
        updateSendButton()
        setStatus(targetHint(hasPicker: hasPicker, app: app))
        layoutStatus()
        return (p, f)
    }

    // The timer only schedules a check. Under load a queued burst can
    // take longer than a frame (or even 200 ms) to drain. Peek without
    // consuming or reordering input. New keys now address the composer.
    private func finishHandoff(_ retired: PromptPanel) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            if let self, self.retiredIcon === retired {
                if NSApp.nextEvent(
                    matching: .keyDown, until: .distantPast,
                    inMode: .default, dequeue: false)?.window === retired
                {
                    self.finishHandoff(retired)
                    return
                }
                self.retiredIcon = nil
            }
            for child in retired.childWindows ?? [] { child.orderOut(nil) }
            retired.orderOut(nil)
        }
    }

    // While a menu is open, the empty-panel timers and observers must not close the panel.
    private func holdOpen(while menu: NSMenu) -> [NSObjectProtocol] {
        [
            NotificationCenter.default.addObserver(
                forName: NSMenu.didBeginTrackingNotification, object: menu, queue: .main
            ) { [weak self] _ in
                self?.menuOpen = true
                self?.idleTimer?.invalidate()
            },
            NotificationCenter.default.addObserver(
                forName: NSMenu.didEndTrackingNotification, object: menu, queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                self.menuOpen = false
                self.panel?.makeKey()
                if let f = self.field { self.panel?.makeFirstResponder(f) }
                if !self.hasText { self.armIdle() }
            },
        ]
    }

    private func refocus() {
        panel?.makeKey()
        if let f = field { panel?.makeFirstResponder(f) }
    }

    // Tab or a click on the chip opens the target popup; again closes it.
    private func togglePopup() {
        if popup != nil { closePopup(refocus: true) } else { openPopup() }
    }

    // A click on the chip while the popup is open first takes the keys from
    // the popup, which closes it; that same click must not open it again.
    @objc private func chipClicked(_ sender: NSButton) {
        guard sender === chip else { return }
        if chipClickToggles(closedAt: popupClosedAt, now: Date()) { togglePopup() }
    }

    // A fast send may close the panel before the latest listing arrives.
    // Refresh the cache without touching a closed or newer composer.
    private var linkedRead = 0
    private var linkedListingComplete: Bool?
    func linkedThreadsArrived(
        _ listing: LinkedThreadListing, for opened: PromptTextView, lastAtStart: LastTarget?
    ) {
        var refreshed = listing.refreshing(linkedThreadCache)
        if let lastTarget, lastTarget != lastAtStart, lastTarget.target.environmentID != nil {
            // The listing may predate a successful send to a search-only hit.
            retainDestination(linkedThreadCache.first { $0.target == lastTarget.target }, in: &refreshed)
        }
        linkedThreadCache = refreshed
        guard field === opened, mirror == nil else { return }
        linkedListingComplete = listing.complete
        // Finish pending selections only after installing any new rows.
        defer { popup?.listingComplete = listing.complete }
        let updated = recentDestinations(local: localThreads, linked: linkedThreadCache)
        guard updated != threads else { return }
        freezeTypedTarget()
        replaceRecents(updated)
        if picked == nil { retarget() }
        popup?.destinationsChanged(current: target)
    }

    // The picker's data, read again after the panel opened on what was read
    // while the icon showed. Ignored if the panel closed or became a reply.
    func pickerDataArrived(
        projects new: [Project], threads local: [OpenThread], for opened: PromptTextView,
        checking selectedID: String? = nil
    ) {
        guard field === opened, mirror == nil, let app else { return }
        guard new != projects || local != localThreads || searchPick != nil else { return }
        freezeTypedTarget()
        projects = new
        localThreads = local
        let updated = app.addsToThreads ? recentDestinations(local: localThreads, linked: linkedThreadCache) : []
        replaceRecents(updated, checking: selectedID)
        entries = pickerEntries(projects: projects, defaultRoot: resetFolder())
        if picked == nil { retarget() }
        popup?.destinationsChanged(current: target)
    }

    // Only a read that explicitly looked up this local ID can remove a
    // search-only choice. Never revive a removed row from the draft snapshot.
    private func replaceRecents(_ rows: [OpenThread], checking selectedID: String? = nil) {
        let previous = picked.flatMap { t in threads.first { $0.target == t } }
        threads = rows
        if let selectedID, picked == .thread(id: selectedID) { return }
        retainDestination(previous, in: &threads)
    }

    // A capture can sit open for a long time. Only the latest read for
    // this composer may replace its recent rows, never its chosen target.
    private var recentRead = 0
    struct RecentRead {
        let app: Target
        let selectedID: String?
        let apply: @MainActor ([Project], [OpenThread]) -> Void
    }

    func beginRecentRead() -> RecentRead? {
        guard let opened = field, let app else { return nil }
        recentRead += 1
        let request = recentRead
        let selectedID: String?
        if case .thread(let id, nil) = target { selectedID = id } else { selectedID = nil }
        return RecentRead(app: app, selectedID: selectedID) { [weak self, weak opened] projects, threads in
            guard let self, self.recentRead == request, let opened else { return }
            self.pickerDataArrived(projects: projects, threads: threads, for: opened, checking: selectedID)
        }
    }

    func refreshRecents() {
        guard let read = beginRecentRead() else { return }
        let source = pickerSource
        DispatchQueue.global(qos: .userInitiated).async {
            let projects = source.projects(for: read.app)
            guard
                let threads = read.app.addsToThreads
                    ? readCatalogThreads(databasePath: source.configuration().t3Database, including: read.selectedID)
                    : []
            else { return }
            DispatchQueue.main.async { read.apply(projects, threads) }
        }
    }

    // Prepare rows and actions before attaching the popup or starting a catalog read.
    func preparePopup() -> TargetPopup? {
        guard popup == nil, panel != nil, chip != nil, let f = field, f.isEditable, let app else { return nil }
        idleTimer?.invalidate()
        let pop = sparePopup ?? TargetPopup()
        sparePopup = nil
        // Delayed actions belong only to this popup, even if a new one is already open.
        let current = { [weak self, weak pop] () -> Controller? in
            guard let pop, self?.popup === pop else { return nil }
            return self
        }
        pop.cachedLinked = { current()?.linkedThreadCache ?? [] }
        pop.listingComplete = linkedListingComplete
        if let titles {
            pop.onSearch = { [weak pop] query in
                guard let self = current() else { return }
                let configuration = self.pickerSource.configuration()
                pop?.searchT3(
                    query, recent: self.threads, lookup: titles,
                    supportsSearch: listsLinkedThreads(dispatchBin: configuration.dispatchBin)
                ) { args, request in
                    runDispatcher(
                        executable: configuration.dispatchBin, arguments: args,
                        environment: configuration.environment, home: configuration.home, search: request)
                }
            }
        }
        pop.rowsFor = { [weak self, weak pop] query in
            guard let self else { return [] }
            return popupRows(
                threads: self.threads, entries: self.entries, detectedRoot: self.detectedRoot,
                current: self.target, query: query, now: Date(), app: app, results: pop?.results)
        }
        pop.search.placeholderString = popupPlaceholder(app: app)
        pop.onPick = { choice in
            guard let self = current() else { return }
            switch choice {
            case .target(let t): self.pick(t)
            case .addFolder: self.addFolder()
            }
        }
        pop.onClose = { current()?.closePopup(refocus: true) }
        pop.onResize = { current()?.placePopup() }
        let rows = pop.rowsFor("")
        // Before the popup takes the keys: the panel's resign-key observer
        // fires at once, and dismissIfEmpty() must see the popup by then.
        popup = pop
        pop.show(rows, selected: PickerSearch().selection(in: rows, current: target))
        return pop
    }

    private func openPopup() {
        guard let p = panel, let pop = preparePopup() else { return }
        refreshRecents()
        p.addChildWindow(pop.window, ordered: .above)
        pop.window.makeKey()
        pop.window.makeFirstResponder(pop.search)
        observePopupFocus(pop)
    }

    func observePopupFocus(_ pop: TargetPopup) {
        popupObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: pop.window, queue: .main
        ) { [weak self, weak pop] _ in
            guard let pop, self?.popup === pop else { return }
            self?.popupLostKey()
        }
    }

    // Under the panel (or above it near the bottom of the screen), as tall as
    // its rows. `panelFrame` is where the panel is going, when it is animating.
    private func placePopup(panelFrame: CGRect? = nil) {
        guard let pop = popup, let p = panel else { return }
        let visible = (p.screen ?? NSScreen.main!).visibleFrame
        let frame = panelFrame ?? p.frame
        let room = max(visible.maxY - frame.maxY, frame.minY - visible.minY) - PopupMetrics.gap - 8
        let height = min(popupHeight(pop.rows), max(160, room))
        pop.window.setFrame(popupFrame(panel: frame, height: height, visible: visible), display: true)
    }

    private func closePopup(refocus again: Bool) {
        guard let pop = popup else { return }
        if let o = popupObserver { NotificationCenter.default.removeObserver(o) }
        popupObserver = nil
        panel?.removeChildWindow(pop.window)
        pop.cancelSearch()
        pop.window.orderOut(nil)
        popup = nil
        // Build the next blank search field and table between uses. Never
        // retain the old popup, its query or its rows as the spare.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.popup == nil, self.sparePopup == nil else { return }
            self.sparePopup = TargetPopup()
        }
        if again, panel?.isVisible == true { refocus() }
        if !hasText { armIdle() }
    }

    // You clicked somewhere else: the popup goes, and the panel too when it
    // is empty and did not get the keys.
    private func popupLostKey() {
        let opened = panel
        popupClosedAt = Date()
        closePopup(refocus: false)
        // A newer capture can replace the draft before AppKit finishes moving focus.
        DispatchQueue.main.async { [weak self, weak opened] in
            guard let self, let opened, self.panel === opened, self.popup == nil, !opened.isKeyWindow else { return }
            self.dismissIfEmpty()
        }
    }

    // Keep the destination the user saw separate from the picker's live
    // rows. Refreshing a row is never consent to change the draft.
    private var searchPick: OpenThread?
    private var chosenThread: OpenThread? {
        searchPick ?? threads.first { $0.target == target }
    }
    private var composerThreads: [OpenThread] {
        guard let searchPick else { return threads }
        return [searchPick] + threads.filter { $0.target != searchPick.target }
    }
    private func freezeTypedTarget() {
        if hasText, picked == nil { picked = target }
        if let picked, searchPick == nil { searchPick = threads.first { $0.target == picked } }
    }

    private func confirmThread(_ thread: OpenThread?) -> ThreadValidation {
        if thread?.environment != nil { return .current }
        let result = thread.map(validateLocalThread) ?? .changed
        if result == .current { return result }
        if result == .unavailable, let titles { titles.worker.async { titles.reset() } }
        showFailureAction(nil)
        status?.toolTip = nil
        setStatus(result == .changed ? "Thread changed · Choose again" : "Can’t verify thread · Retry", tone: .error)
        layoutStatus()
        return result
    }

    private func pick(_ choice: SendTarget) {
        if case .thread = choice {
            guard let pop = popup else { return }
            let candidate = (pop.results ?? threads).first { $0.target == choice }
            let validation = confirmThread(candidate)
            guard validation == .current, let hit = candidate else {
                // Refresh the same query without carrying Return over to a
                // replacement ID, even when its visible title is identical.
                pop.keepChoice(choice, reload: validation == .changed)
                if validation == .changed { refreshRecents() }
                return
            }
            picked = choice
            searchPick = hit
            if let i = threads.firstIndex(where: { $0.target == choice }) {
                threads[i] = hit
            } else {
                threads.append(hit)
            }
        } else {
            picked = choice
        }
        if let s = status, statusTone == .error {
            showFailureAction(nil)
            setStatus(targetHint(hasPicker: true, app: app ?? .command, target: choice))
            s.toolTip = nil
        }
        retarget()
        closePopup(refocus: true)
    }

    // "Add project folder…" in the popup: the same folder dialog as the menu
    // bar's. The panel stays open meanwhile; a folder you add becomes the
    // target, and choosing none leaves the target as it was. The dialog needs
    // ShotPrompt in front, so afterwards the front goes back to the app you
    // were in and the panel takes the keys again.
    // "Add project folder…" from the gear or menu bar menu while a panel is
    // open (not a reply panel, whose target is fixed). False when there is none.
    func addFolderToOpenPanel() -> Bool {
        guard field != nil, mirror == nil, chip != nil else { return false }
        addFolder()
        return true
    }

    private func addFolder() {
        closePopup(refocus: false)
        let f = field
        let front = pickerSource.frontmost()
        let back =
            appToReturnTo(
                frontmostPID: front?.processIdentifier,
                ownPID: ProcessInfo.processInfo.processIdentifier) == nil ? nil : front
        menuOpen = true
        idleTimer?.invalidate()
        let added = pickerSource.choose(pickerSource.defaults)
        // A newer capture may have replaced the panel meanwhile: it is left as
        // it is, but still gets the front handed back.
        if let f, field === f {
            projects = allProjects(configuration: pickerSource.configuration(), defaults: pickerSource.defaults)
            entries = pickerEntries(projects: projects, defaultRoot: resetFolder())
            if let t = addedFolderTarget(added, entries: entries) { picked = t }
            retarget()
        }
        handFrontBack(to: back)
    }

    // Gives the front back to `app` and the keys to the panel. The panel is
    // non-activating, so it can be key while that app is in front, as when it
    // opens. Until then menuOpen keeps the panel's resign-key and the app
    // switch from closing it.
    private func handFrontBack(to app: NSRunningApplication?) {
        let f = field
        var done = false
        let finish = { [weak self] in
            guard let self, !done else { return }
            done = true
            if let o = self.handBackObserver { NotificationCenter.default.removeObserver(o) }
            self.handBackObserver = nil
            // A newer capture replaced the panel meanwhile: it has its own state.
            guard self.field === f else { return }
            self.menuOpen = false
            guard f != nil else { return }
            self.refocus()
            if !self.hasText { self.armIdle() }
        }
        menuOpen = true
        guard let app, NSApp.isActive else {
            returnTo = nil
            return finish()
        }
        returnTo = app
        // A key panel loses the keys while its app is still giving up the
        // front, so the panel takes them once ShotPrompt has stepped back.
        handBackObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { _ in finish() }
        if !app.activate() {
            returnTo = nil
            return finish()
        }
        // The app may not take the front (it hung or quit): stop waiting.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { finish() }
    }

    // The chip at the right edge as wide as its label, the hint at full width
    // first; a long message takes the room and the chip shrinks to its minimum.
    private func layoutStatus(trimmed: Bool = false) {
        guard mirror == nil else { return }
        guard let s = status, let cell = s.cell else { return }
        // A failure's text starts whole each time; it is cut again only if the row is still short.
        if !trimmed, let full = failureText, failButton != nil, statusText != full, full.hasPrefix(statusText) {
            setStatus(full, tone: statusTone)
        }
        let available = (s.superview?.bounds.width ?? 0) - PanelMetrics.sendSpace
        guard let b = chip else {
            // No target chip (a chat app or the clipboard): the hint, then the failure button.
            let extra = failButton.map { $0.frame.width + 6 } ?? 0
            let room = available - 12 - s.frame.minX - extra
            s.frame.size.width = max(min(cell.cellSize.width, room), 0)
            placeFailureButton(after: s)
            return
        }
        // The cell's size includes the label's inner padding; the bare text
        // width is a few points short and would cut the hint off.
        let extra = failButton.map { $0.frame.width + 6 } ?? 0
        if let full = chipFullTitle { b.attributedTitle = full }
        b.cell?.wraps = false
        b.cell?.lineBreakMode = .byTruncatingTail
        let l = targetLayout(
            containerWidth: available,
            labelWidth: b.attributedTitle.size().width,
            hintMinX: s.frame.minX,
            hintWidth: cell.cellSize.width + extra)
        b.frame = l.chipFrame
        fitThreadChip(b)
        // A thread chip down to its project: "· ↩ retry" goes first (the
        // button and Enter still retry), so the thread's title comes back.
        let retry = " \u{00B7} \u{21A9} retry"
        if case .thread = target, b.cell.map({ $0.cellSize.width + 6 > b.frame.width }) == true,
            statusText.hasSuffix(retry)
        {
            setStatus(String(statusText.dropLast(retry.count)), tone: statusTone)
            return layoutStatus(trimmed: true)
        }
        // The destination outranks the hint: a thread chip keeps a short title
        // and its whole project, and the hint (or failure text) is cut instead.
        var hintWidth = l.hintWidth
        if let t = chosenThread, let bc = b.cell {
            let keep = b.attributedTitle
            b.attributedTitle = destinationTitle(
                minThreadChipLabel(title: t.title, project: t.project, others: otherNames(of: t)),
                font: chipFont)
            // Without a failure the hint keeps its whole width; a chip that
            // would crowd it out takes its own row instead (below).
            // A failure keeps its words and its button whole too: then the
            // destination takes its own row rather than cut the error.
            let keepHint = ceil(cell.cellSize.width) + (failButton == nil ? 0 : extra) + TargetChipMetrics.gap
            let need = min(ceil(bc.cellSize.width) + 6, b.frame.maxX - s.frame.minX - keepHint)
            b.attributedTitle = keep
            if b.frame.width < need {
                b.frame = NSRect(x: b.frame.maxX - need, y: b.frame.minY, width: need, height: b.frame.height)
                hintWidth = max(b.frame.minX - TargetChipMetrics.gap - s.frame.minX, 0)
                fitThreadChip(b)
            }
        }
        // No short label tells this thread apart in the room left: the
        // destination takes its own row above the status, whole and wrapped,
        // and the status keeps the full width for the error and its button.
        var row: CGFloat = modelBar.flatMap { $0.isHidden ? nil : $0.frame.height } ?? 0
        if let t = chosenThread, let bc = b.cell,
            bc.cellSize.width + 6 > b.frame.width, let content = s.superview
        {
            // Lined up with the prompt and the context chips above it.
            let x = PanelMetrics.inputX(mirroring: false)
            let w = content.bounds.width - 12 - x
            // Wrapped, with the selector's own padding on both sides.
            b.attributedTitle = destinationTitle(
                "\u{2192} \(t.title) \u{00B7} \(t.project)", font: chipFont, wraps: true)
            bc.wraps = true
            bc.lineBreakMode = .byWordWrapping
            let h = max(
                ceil(bc.cellSize(forBounds: NSRect(x: 0, y: 0, width: w, height: 400)).height) + 4,
                TargetChipMetrics.height)
            b.frame = NSRect(x: x, y: PanelMetrics.footerHeight, width: w, height: h)
            row = h + 10
            hintWidth = available - 12 - s.frame.minX
            // The status has the row to itself now: the failure's whole text comes back.
            if let full = failureText, failButton != nil { setStatus(full, tone: statusTone) }
        } else if let bc = b.cell {
            bc.wraps = false
            bc.lineBreakMode = .byTruncatingTail
        }
        s.frame.size.width = max(min(hintWidth - extra, cell.cellSize.width), 0)
        placeFailureButton(after: s)
        // Still short of room: "↩ Retry" goes before the error's words are
        // cut (the button and Enter still retry).
        if !trimmed, statusText.hasSuffix(retry), cell.cellSize.width > s.frame.width + 0.5 {
            setStatus(String(statusText.dropLast(retry.count)), tone: statusTone)
            return layoutStatus(trimmed: true)
        }
        if row != destRow { setDestRow(row) }
    }

    // The height of the destination's own row, when it has one (0 when the
    // chip fits beside the status).
    private var destRow: CGFloat = 0

    // Moves the context chips and the prompt for a new destination row. The
    // chip views stay as they are, so chips disabled during a send stay so.
    private func setDestRow(_ row: CGFloat) {
        let delta = row - destRow
        destRow = row
        for chip in chipViews { chip.frame.origin.y += delta }
        divider?.frame.origin.y = PanelMetrics.footerHeight + row
        fitPrompt()
    }

    private func otherNames(of t: OpenThread) -> [ChipName] {
        threads.filter { $0.target != t.target }.map { ChipName(title: $0.title, project: $0.project) }
    }

    // The chip's whole label; a shrunk thread chip shows a shorter one.
    private var chipFullTitle: NSAttributedString?
    private var chipFont: NSFont { chip?.font ?? .systemFont(ofSize: 11, weight: .medium) }
    // A shrunk thread chip keeps its project: the title is cut, not the end.
    private func fitThreadChip(_ b: NSButton) {
        guard let t = chosenThread,
            b.attributedTitle.length > 0
        else { return }
        // The button's own cell says what fits, insets included.
        let label = fitThreadChipLabel(title: t.title, project: t.project, others: otherNames(of: t)) {
            b.attributedTitle = destinationTitle($0, font: chipFont)
            // A label fits only with the selector's padding left around it.
            return (b.cell?.cellSize.width ?? .infinity) + 6 <= b.frame.width
        }
        b.attributedTitle = destinationTitle(label, font: chipFont)
    }

    private func armIdle(_ seconds: TimeInterval = idleSeconds) {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.dismissIfEmpty()
        }
    }

    // The Fn flag is also read live, in case the dictation app keeps the
    // Fn events from reaching this panel.
    private var dictating: Bool {
        dictation.holds(liveFn: liveFn(), now: Date())
    }

    // Whether a dictation app (Wispr Flow) is recording from the microphone.
    // Core Audio lists each process using audio; no permission is needed.
    static func dictationMicLive(
        dataSize: (
            AudioObjectID, UnsafePointer<AudioObjectPropertyAddress>, UInt32, UnsafeRawPointer?,
            UnsafeMutablePointer<UInt32>
        ) -> OSStatus = AudioObjectGetPropertyDataSize,
        read: (
            AudioObjectID, UnsafePointer<AudioObjectPropertyAddress>, UInt32, UnsafeRawPointer?,
            UnsafeMutablePointer<UInt32>, UnsafeMutableRawPointer
        ) -> OSStatus = AudioObjectGetPropertyData
    ) -> Bool {
        func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var list = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
        guard dataSize(system, &list, 0, nil, &size) == noErr, size > 0, size.isMultiple(of: stride) else {
            return false
        }
        let capacity = size
        var processes = [AudioObjectID](repeating: 0, count: Int(capacity / stride))
        // Processes can exit between the size query and the read. Only inspect returned IDs.
        guard read(system, &list, 0, nil, &size, &processes) == noErr,
            size <= capacity, size.isMultiple(of: stride)
        else { return false }
        return processes.prefix(Int(size / stride)).contains { process in
            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            var runningAddress = address(kAudioProcessPropertyIsRunningInput)
            guard read(process, &runningAddress, 0, nil, &runningSize, &running) == noErr,
                running != 0
            else { return false }
            var bundle: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var bundleAddress = address(kAudioProcessPropertyBundleID)
            // A process without a bundle ID leaves it nil, which is no dictation app.
            _ = read(process, &bundleAddress, 0, nil, &bundleSize, &bundle)
            return isDictationApp(bundleID: bundle?.takeRetainedValue() as String?)
        }
    }

    private func dismissIfEmpty() {
        // The panel resigns key when the popup takes the keys.
        guard
            emptyPanelCloses(
                hasText: hasText, menuOpen: menuOpen, popupOpen: popup != nil, sent: sent,
                mirroring: mirror != nil)
        else { return }
        // Still dictating: look again later instead of closing.
        if dictating { return armIdle() }
        dismiss()
    }

    func textDidChange(_ notification: Notification) {
        guard let field, notification.object as? NSTextView === field else { return }
        trace("text change start")
        defer { trace("text change end") }
        // Typing after a failed follow-up brings the reply's own status back.
        releaseNote()
        idleTimer?.invalidate()
        if !hasText { armIdle() }
        field.needsDisplay = true
        updateSendButton()
        fitPrompt()
    }

    // Grow the prompt (and the panel, downward from its top edge) to fit the text.
    private func fitPrompt() {
        guard let p = panel, let f = field, let sv = scroll,
            let lm = f.layoutManager, let tc = f.textContainer, let font = f.font
        else { return }
        // Measure at full width: a legacy scroller narrows the text, and text
        // that fits without one should not keep it.
        sv.hasVerticalScroller = false
        sv.tile()
        lm.ensureLayout(for: tc)
        let fit = ShotPromptCore.fitPrompt(
            usedHeight: lm.usedRect(for: tc).height,
            lineHeight: lm.defaultLineHeight(for: font),
            maxLines: maxPromptLines, chips: chipsHeight,
            destinationRow: destRow)
        // A scroller only past the cap, so it does not flash on each new line.
        sv.hasVerticalScroller = fit.scrolls
        (sv.contentView as? TopClipView)?.pinTop = !fit.scrolls
        let x = PanelMetrics.inputX(mirroring: mirror != nil)
        sv.frame = NSRect(
            x: x, y: fit.promptY,
            width: PanelMetrics.width - x - 12, height: fit.height)
        var height = fit.panelHeight
        if mirror != nil, let box = followUpBox {
            // The follow-up sits in a visible field, the prompt inset inside it.
            let inset = MirrorMetrics.fieldInset
            box.frame = NSRect(
                x: x, y: PanelMetrics.bottom + chipsHeight, width: PanelMetrics.width - x - 12,
                height: fit.height + 2 * inset)
            sv.frame = box.frame.insetBy(dx: 8, dy: inset)
        }
        if mirror != nil {
            let m = fitMirror(
                replyContent: replyScroll?.documentView?.frame.height ?? 0, promptHeight: fit.height,
                chips: chipsHeight, visibleHeight: (p.screen ?? NSScreen.main!).visibleFrame.height)
            height = m.panelHeight
            replyScroll?.frame = NSRect(x: 12, y: m.replyY, width: PanelMetrics.width - 24, height: m.replyHeight)
            replyScroll?.hasVerticalScroller = m.scrolls
        }
        if panelTarget != height {
            panelTarget = height
            let frame = grownFrame(p.frame, height: height, visible: p.screen?.visibleFrame)
            // A child window follows the panel's moves, not its resizes.
            placePopup(panelFrame: frame)
            // The thumbnail keeps to the top edge by autoresizing.
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = p.isVisible ? 0.12 : 0
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                p.animator().setFrame(frame, display: true)
            } completionHandler: {
                f.scrollRangeToVisible(f.selectedRange())
            }
        }
        f.scrollRangeToVisible(f.selectedRange())
        updateFade()
    }

    private func updateFade() {
        guard let sv = scroll, let f = field,
            let mask = sv.contentView.layer?.mask as? CAGradientLayer
        else { return }
        let fd = fade(
            visible: sv.contentView.bounds, documentHeight: f.frame.height,
            scrolls: sv.hasVerticalScroller)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.frame = sv.contentView.layer?.bounds ?? .zero
        mask.colors = [
            fd.top ? NSColor.clear : NSColor.black, NSColor.black, NSColor.black,
            fd.bottom ? NSColor.clear : NSColor.black,
        ].map(\.cgColor)
        mask.locations = [0, NSNumber(value: fd.edge), NSNumber(value: 1 - fd.edge), 1]
        CATransaction.commit()
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard textView === field else { return false }
        switch textCommand(NSStringFromSelector(selector), hasPicker: chip != nil, mirroring: mirror != nil) {
        case .send: send(shift: NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false)
        case .dismiss: dismiss()
        case .openPicker: togglePopup()
        case .focusChips: focusChips()
        case .none: return false
        }
        return true
    }

    func send(
        shift: Bool,
        presentNotice: @escaping @MainActor (Controller, String, SendTarget) -> Void = {
            $0.showNotice($1, sentTo: $2)
        }
    ) {
        trace("send start")
        guard let url = image, let f = field else { return }
        guard f.isEditable, !settling, let typed = sendablePrompt(f.string) else { return }
        guard popup == nil else { return }
        if mirror == nil, case .thread(_, nil) = target {
            // Validate the snapshot the user chose, even if Tab has already
            // refreshed its title and the user dismissed without choosing.
            let chosen = chosenThread
            guard confirmThread(chosen?.target == target ? chosen : nil) == .current else { return }
        }
        // A follow-up in a reply panel carries what you typed and the captures added since.
        let payload = followupPayload(
            typed: typed, context: context,
            images: [url] + [context.windowShot].compactMap { $0 },
            extra: extraImages, mirroring: mirror != nil)
        let prompt = payload.prompt
        let images = payload.images
        followUpSending = mirror != nil
        statusNoted = false
        actedSinceNote = false
        if mirror != nil { settleButton?.isHidden = true }
        let sentTo = target
        let linkedDestination = sentTo.environmentID == nil ? nil : chosenThread
        let app = self.app ?? currentTarget()
        let started = Date()
        // A thread on another Mac: its reply is in that Mac's database, not this one's.
        let otherMac = sentTo.environmentID
        let mirrors =
            app == .command && otherMac == nil
            && mirrorsReply(
                setting: mirrorRepliesSetting(pickerSource.defaults.object(forKey: mirrorRepliesKey)),
                shift: shift, app: app)
        let (cwd, thread) = sendArguments(sentTo, app: app, defaultRoot: resetFolder())
        f.isEditable = false
        updateSendButton()
        let modelChoice = modelBar?.choice
        modelBar?.enabled = false
        chip?.isEnabled = false
        for chip in chipViews { chip.isEnabled = false }
        showFailureAction(nil)
        setStatus(thread == nil ? "Launching…" : "Sending…")
        layoutStatus()
        if case .newThread = sentTo, app.usesProject {
            let defaults = pickerSource.defaults
            defaults.set(rememberFolder(cwd, in: recentFolders(in: defaults)), forKey: recentFoldersKey)
        }
        DispatchQueue.global().async { [deliveryServices] in
            let (ok, out) = Self.deliver(
                app, prompt: prompt, images: images, cwd: cwd, thread: thread,
                threadEnvironment: otherMac, modelChoice: modelChoice, services: deliveryServices())
            trace("deliver done ok=\(ok)")
            DispatchQueue.main.async {
                let outcome = sendOutcome(
                    ok: ok, output: out, target: sentTo, threads: self.threads,
                    t3Installed: NSWorkspace.shared.urlForApplication(withBundleIdentifier: t3BundleID) != nil)
                switch outcome {
                case .close, .notice:
                    if app.usesProject { self.lastTarget = LastTarget(target: sentTo, at: Date()) }
                    // A search-only linked hit may never have appeared in the
                    // last listing. A successful send confirms that identity.
                    retainDestination(linkedDestination, in: &self.linkedThreadCache)
                case .failure: NSLog("ShotPrompt dispatch failed: %@", out)
                }
                // Esc during the send closed this panel, and a newer capture
                // may be on screen: leave it alone.
                guard self.field === f else { return }
                if let m = mirrorStart(ok: ok, output: out, target: sentTo, mirrors: mirrors) {
                    var toThread = false
                    if case .thread = sentTo { toThread = true }
                    if self.prepareMirror(
                        m, typed: typed, prompt: prompt, started: started, toThread: toThread, sentTo: sentTo)
                    {
                        self.pollMirror()
                    }
                    return
                }
                switch outcome {
                case .close:
                    // The thread or terminal is already open; vanish at once, no fade.
                    self.panel?.animationBehavior = .none
                    self.dismiss()
                case .notice(let text):
                    presentNotice(self, text, sentTo)
                case .failure(let failure):
                    self.followUpSending = false
                    self.statusNoted = self.mirror != nil
                    self.actedSinceNote = false
                    f.isEditable = true
                    self.updateSendButton()
                    self.modelBar?.enabled = true
                    self.chip?.isEnabled = true
                    for chip in self.chipViews { chip.isEnabled = true }
                    self.status?.toolTip = out
                    self.setStatus(failure.message, tone: .error)
                    self.showFailureAction(failure, output: out)
                    self.layoutStatus()
                    // Settle comes back with the reply's own buttons.
                    if let v = self.mirrorView { self.applyStatus(v) }
                    self.fitMirrorStatus()
                }
            }
        }
    }

    // The send went to T3 and its reply shows here: the panel stays and
    // keeps the keys, and the prompt box takes a follow-up.
    func beginFollowUp(
        _ m: MirrorStart, typed: String, prompt: String, started: Date, shown: Date, field f: PromptTextView
    ) -> Bool {
        guard var m0 = mirror else { return false }
        // A follow-up: the turn on screen joins the earlier ones, and its
        // polling stops; the new turn's reply shows under it.
        m0.turns.append(MirrorTurn(prompt: m0.typed, markdown: mirrorView?.markdown ?? ""))
        m0.since = mirrorSince(sendStarted: started)
        m0.prompt = prompt
        m0.typed = typed
        m0.started = started
        m0.shown = shown
        m0.after = m0.anchor ?? m0.after
        m0.anchor = nil
        m0.steadySince = nil
        m0.toThread = true
        if let u = m.url { m0.url = u }
        mirror = m0
        mirrorGen += 1
        mirrorView = nil
        openTurns = []
        followUpSending = false
        settleButton?.isHidden = true
        f.string = ""
        f.isEditable = true
        f.placeholder = "Type a follow-up"
        f.needsDisplay = true
        for chip in chipViews { chip.isEnabled = true }
        extraImages = []
        layoutChips()
        showFailureAction(nil)
        setStatus(replyView(nil, waited: 0, toThread: true).status)
        status?.toolTip = nil
        // A new run: its tool calls start a new ticker.
        dropActivity()
        showReply(replyView(nil, waited: 0, toThread: true))
        keepKeys()
        return true
    }

    // Install the turn before starting its first asynchronous database read.
    func prepareMirror(
        _ m: MirrorStart, typed: String, prompt: String, started: Date, toThread: Bool,
        sentTo: SendTarget
    ) -> Bool {
        guard let p = panel, let f = field, let content = p.contentView else { return false }
        if beginFollowUp(m, typed: typed, prompt: prompt, started: started, shown: Date(), field: f) {
            return true
        }
        // First: from now on the resign-key observer makes the panel give the keys up for good.
        beginMirror(
            MirrorState(
                threadID: m.threadID, url: m.url, toThread: toThread,
                since: mirrorSince(sendStarted: started), prompt: prompt, started: started,
                shown: Date(), typed: typed, turns: []))
        // Where this send went, not where the chip points now.
        var subtitle = replySubtitle(sentTo, threads: threads, entries: entries)
        picked = .thread(id: m.threadID)
        target = picked!
        chip?.isHidden = true
        modelBar?.hide()
        gear?.isHidden = true
        sendButton?.isHidden = true
        divider?.isHidden = true
        // The destination's own row goes with the chip.
        destRow = 0
        // What was sent is gone; the thumbnail stays.
        contextReads += 1
        Self.discard(window?.windowShot)
        window = nil
        replaceAttachments(context: CaptureContext(), images: [])

        // One header row: a small thumbnail, the prompt as sent, then ✕.
        // The compose thumbnail keeps to its box's top edge, so its top is the header's.
        let top = thumbnail?.frame.maxY ?? content.bounds.height - 10
        thumbnail?.frame = thumbFrame(
            image: thumbnail?.image?.size ?? .zero,
            in: NSRect(
                x: 12, y: top - MirrorMetrics.thumbHeight,
                width: MirrorMetrics.thumbWidth, height: MirrorMetrics.thumbHeight),
            alignTop: false)
        thumbnail?.frameCapture(radius: 4)
        let x = 12 + MirrorMetrics.thumbWidth + 10
        let close = installCloseButton(in: content, top: top)
        // The prompt as sent on one line, and under it where the reply comes from.
        let label = NSTextField(labelWithString: "")
        let labelWidth = close.frame.minX - 8 - x
        // The thread by its whole name when it fits; else shortened like the
        // chip, keeping what tells it from the other open threads; never tail-cut.
        let subFont = NSFont.systemFont(ofSize: 11)
        var fullSubtitle = subtitle
        if let t = threads.first(where: { $0.target == sentTo }) {
            fullSubtitle = "in \(t.title) \u{00B7} \(t.project)"
            func fits(_ text: String) -> Bool {
                NSAttributedString(string: text, attributes: [.font: subFont]).size().width <= labelWidth - 12
            }
            let others = otherNames(of: t)
            subtitle =
                fits(fullSubtitle)
                ? fullSubtitle
                : "in "
                    + fitThreadChipLabel(
                        title: t.title, project: t.project, others: others,
                        maxTitleChars: t.title.count, fits: { fits("in " + $0.dropFirst(2)) }
                    ).dropFirst(2)
        }
        let oneLine = typed.replacingOccurrences(of: "\n", with: " ")
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        // The question as large as the answer under it, and bolder.
        let header = NSMutableAttributedString(
            string: oneLine + "\n",
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor,
                .paragraphStyle: para,
            ])
        header.append(
            NSAttributedString(
                string: subtitle,
                attributes: [
                    .font: subFont, .foregroundColor: NSColor.secondaryLabelColor,
                    .paragraphStyle: para,
                ]))
        label.attributedStringValue = header
        label.maximumNumberOfLines = 2
        label.usesSingleLineMode = false
        label.cell?.wraps = false
        label.cell?.truncatesLastVisibleLine = true
        label.isSelectable = false
        label.toolTip = typed + "\n" + fullSubtitle
        label.alignment = .left
        label.frame = NSRect(
            x: x, y: top - MirrorMetrics.thumbHeight - 2, width: labelWidth,
            height: MirrorMetrics.thumbHeight + 2)
        label.autoresizingMask = [.minYMargin]
        content.addSubview(label)
        sentLabel = label

        let copy = installReplyControls(in: content, status: status)

        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 8
        content.addSubview(box, positioned: .below, relativeTo: scroll)
        box.effectiveAppearance.performAsCurrentDrawingAppearance {
            box.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
            box.layer?.borderWidth = 0.5
            box.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
        }
        followUpBox = box

        f.string = ""
        f.placeholder = "Type a follow-up"
        // Field text, the size of the reply's.
        f.font = .systemFont(ofSize: 13)
        f.isEditable = true
        f.needsDisplay = true
        for chip in chipViews { chip.isEnabled = true }
        showFailureAction(nil)
        if let s = status {
            setStatus(replyView(nil, waited: 0, toThread: toThread).status)
            s.toolTip = nil
            s.frame.origin = NSPoint(
                x: PanelMetrics.inputX(mirroring: true),
                y: copy.frame.midY - s.frame.height / 2)
            s.frame.size.width = max(content.bounds.width - s.frame.minX - 12, 0)
        }
        keepKeys()
        p.onMouseDown = { [weak self] e in self?.mirrorClicked(e) }
        p.onSettleKey = { [weak self, weak p] in
            guard let self, let p, self.panel === p, let b = self.settleButton, !b.isHidden else { return false }
            self.settleThread(b)
            return true
        }
        fitPrompt()
        showReply(replyView(nil, waited: 0, toThread: toThread))
        return true
    }

    // After a send the keys stay where they are: in the follow-up box when
    // the panel still has them, so you can type on. When you went to another
    // app during the send, they stay there, and a click on the panel takes them.
    private func keepKeys() {
        guard let p = panel, let f = field else { return }
        p.keyable = p.isKeyWindow
        if p.isKeyWindow { p.makeFirstResponder(f) }
    }

    func installCloseButton(in content: NSView, top: CGFloat) -> NSButton {
        let close = FirstMouseButton(
            image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close")!,
            target: self, action: #selector(closeReplyClicked(_:)))
        close.isBordered = false
        close.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        close.contentTintColor = .tertiaryLabelColor
        close.frame = NSRect(x: PanelMetrics.width - 12 - 18, y: top - 24, width: 18, height: 18)
        close.autoresizingMask = [.minYMargin]
        close.toolTip = "Close"
        content.addSubview(close)
        closeButton = close
        return close
    }

    @objc private func closeReplyClicked(_ sender: NSButton) {
        guard sender === closeButton else { return }
        closeMirror()
    }

    func closeMirror() { dismiss() }

    // `Settle` or Cmd+Shift+S: settle the thread in T3, as its own Settle
    // button does, then close the panel. A refusal stays on the status line.
    @objc private func settleThread(_ sender: NSButton) {
        guard sender === settleButton, !sender.isHidden else { return }
        guard let m = mirror, !settling, !followUpSending else { return }
        settling = true
        statusNoted = false
        settleButton?.isHidden = true
        showFailureAction(nil)
        setStatus(settlingStatus)
        status?.toolTip = nil
        fitMirrorStatus()
        let gen = mirrorGen
        settleDispatch(settleArguments(thread: m.threadID)) { [weak self] ok, out in
            // The panel closed, or a follow-up began, while the settle ran.
            guard let self, gen == self.mirrorGen, self.mirror != nil else { return }
            self.settling = false
            if ok {
                self.panel?.animationBehavior = .none
                self.dismiss()
                return
            }
            NSLog("ShotPrompt settle failed: %@", out)
            self.statusNoted = true
            self.actedSinceNote = false
            self.setStatus(settleFailure(out), tone: .error)
            self.status?.toolTip = out
            if let v = self.mirrorView { self.applyStatus(v) }
        }
    }

    // A click on the reply panel (not on a button) takes the keys, for a follow-up.
    private func mirrorClicked(_ e: NSEvent) {
        guard let p = panel, mirrorTakesInput(mirroring: mirror != nil, noticeShowing: sent) else { return }
        let onButton = p.contentView?.hitTest(e.locationInWindow) is NSButton
        if mirrorClickFocuses(hasKeys: p.isKeyWindow, onButton: onButton) {
            p.keyable = true
            refocus()
        }
    }

    // Reads the reply off the main thread, then asks again after the last
    // read returned, until Core says to stop or the turn or panel ends.
    private func pollMirror() {
        guard let m = mirror else { return }
        let gen = mirrorGen
        let thread = m.threadID
        let since = m.since
        let prompt = m.prompt
        let after = m.after
        let db = pickerSource.configuration().t3Database
        mirrorQueue.async { [weak self] in
            let snapshot = loadReply(databasePath: db, threadID: thread, since: since, prompt: prompt, after: after)
            DispatchQueue.main.async {
                guard let self, self.applyMirrorPoll(snapshot, generation: gen, now: Date()) else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + mirrorPollSeconds) { [weak self] in
                    guard let self, gen == self.mirrorGen else { return }
                    self.pollMirror()
                }
            }
        }
    }

    // Return whether this turn still needs another read. Ignore late results from earlier turns.
    func applyMirrorPoll(_ snapshot: ReplySnapshot?, generation: Int, now: Date) -> Bool {
        guard generation == mirrorGen, var m = mirror else { return false }
        let poll = mirrorPoll(
            snapshot, last: mirrorView, steadySince: m.steadySince,
            waited: now.timeIntervalSince(m.shown), toThread: m.toThread, now: now)
        if let a = snapshot?.anchor { m.anchor = a }
        m.steadySince = poll.steadySince
        mirror = m
        updateReply(poll.view)
        return poll.again
    }

    func beginMirror(_ state: MirrorState) {
        mirror = state
        mirrorGen += 1
        mirrorView = nil
        idleTimer?.invalidate()
    }

    func installReplyControls(in content: NSView, status: NSTextField?) -> NSButton {
        self.status = status
        // The reply, between the header and the follow-up box. fitPrompt places it.
        let rs = NSScrollView(
            frame: NSRect(
                x: 12, y: PanelMetrics.bottom, width: PanelMetrics.width - 24,
                height: MirrorMetrics.minReply))
        rs.drawsBackground = false
        rs.borderType = .noBorder
        rs.automaticallyAdjustsContentInsets = false
        rs.verticalScroller = ThinScroller()
        rs.hasVerticalScroller = false
        rs.autohidesScrollers = true
        rs.autoresizingMask = []
        let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: rs.contentSize.width, height: 0))
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
        ])
        rs.documentView = doc
        content.addSubview(rs)
        // One button style for all three, as for a failure's action.
        let copy = FirstMouseButton(title: "Copied", target: self, action: #selector(copyReply(_:)))
        panelButtonStyle(copy)
        copy.toolTip = "Copy the reply's markdown"
        // As wide as "Copied", so the word swapping in does not move it.
        copy.sizeToFit()
        copy.title = "Copy"
        copy.frame.origin = NSPoint(x: PanelMetrics.width - 12 - copy.frame.width, y: 10)
        copy.isHidden = true
        content.addSubview(copy)
        let open = FirstMouseButton(title: "Open in T3", target: self, action: #selector(openThreadClicked(_:)))
        panelButtonStyle(open)
        open.toolTip = "Open this thread in T3 Code"
        open.sizeToFit()
        open.frame.origin = NSPoint(x: copy.frame.minX - 8 - open.frame.width, y: 10)
        open.isHidden = true
        content.addSubview(open)
        let settle = FirstMouseButton(title: "Settle", target: self, action: #selector(settleThread))
        panelButtonStyle(settle)
        settle.toolTip = "Settle this thread in T3 (⌘⇧S)"
        settle.sizeToFit()
        settle.frame.origin = NSPoint(x: PanelMetrics.width - 12 - settle.frame.width, y: 10)
        settle.isHidden = true
        content.addSubview(settle)
        replyScroll = rs
        replyStack = stack
        copyButton = copy
        openButton = open
        settleButton = settle
        return copy
    }

    func updateReply(_ view: ReplyView) {
        guard view != mirrorView else { return }
        mirrorView = view
        showReply(view)
    }

    private func showReply(_ view: ReplyView) {
        trace("reply start")
        defer { trace("reply end") }
        guard let rs = replyScroll, let doc = rs.documentView else { return }
        let stick = followsBottom(visibleMaxY: rs.contentView.bounds.maxY, documentHeight: doc.frame.height)
        if let stack = replyStack { showActivity(view, in: stack) }
        drawBlocks(markdown: view.markdown)
        applyStatus(view)
        fitPrompt()
        if stick {
            rs.contentView.scroll(to: NSPoint(x: 0, y: max(doc.frame.height - rs.contentView.bounds.height, 0)))
            rs.reflectScrolledClipView(rs.contentView)
        }
    }

    // Opens or closes an earlier reply. The line stays where it was on screen.
    @objc private func toggleFold(_ sender: FoldButton) {
        guard replyStack?.arrangedSubviews.contains(where: { $0 === sender }) == true else { return }
        if openTurns.remove(sender.turn) == nil { openTurns.insert(sender.turn) }
        drawBlocks(markdown: mirrorView?.markdown ?? "")
        fitPrompt()
        if let rs = replyScroll, let doc = rs.documentView {
            let y = min(rs.contentView.bounds.minY, max(doc.frame.height - rs.contentView.bounds.height, 0))
            rs.contentView.scroll(to: NSPoint(x: 0, y: y))
            rs.reflectScrolledClipView(rs.contentView)
        }
    }

    // Redraws the reply's blocks from the first one that changed.
    private func drawBlocks(markdown: String) {
        guard let m = mirror, let rs = replyScroll, let stack = replyStack, let doc = rs.documentView else { return }
        let blocks = mirrorBlocks(m.turns + [MirrorTurn(prompt: m.typed, markdown: markdown)], open: openTurns)
        let from = firstChange(shownBlocks, blocks)
        // The ticker stays last and keeps its view, so its animations run on.
        for v in stack.arrangedSubviews.filter({ $0 !== activity }).dropFirst(from) {
            stack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        for block in blocks[from...] {
            let v = blockView(block)
            stack.insertArrangedSubview(v, at: stack.arrangedSubviews.count - (activity == nil ? 0 : 1))
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        shownBlocks = blocks
        stack.layoutSubtreeIfNeeded()
        doc.frame = NSRect(x: 0, y: 0, width: rs.contentSize.width, height: stack.fittingSize.height)
    }

    private func showActivity(_ view: ReplyView, in stack: NSStackView) {
        guard view.busy else {
            dropActivity()
            return
        }
        let a =
            activity
            ?? {
                let a = ActivityView()
                stack.addArrangedSubview(a)
                a.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                // Its real width first: a later resize would cut short the lines' first slide.
                stack.layoutSubtreeIfNeeded()
                activity = a
                return a
            }()
        a.update(view.tools)
    }

    private func dropActivity() {
        guard let a = activity else { return }
        replyStack?.removeArrangedSubview(a)
        a.removeFromSuperview()
        activity = nil
    }

    // The status line, its colour and the buttons beside it, for the reply's view.
    private func applyStatus(_ view: ReplyView) {
        guard let m = mirror, let s = status else { return }
        let chrome = replyChrome(view: view, hasURL: m.url != nil, sending: followUpSending || settling)
        copyButton?.isHidden = !chrome.showsCopy
        settleButton?.isHidden = !chrome.showsSettle
        if !statusHeld(sending: followUpSending || settling, noted: statusNoted, actedSinceNote: actedSinceNote) {
            s.toolTip = nil
            showFailureAction(nil)
            switch chrome.tone {
            case .attention: setStatus(view.status, tone: .attention)
            case .error: setStatus(view.status, tone: .error)
            case .normal: setStatus(view.status)
            }
        }
        lastShowsOpen = chrome.showsOpen
        fitMirrorStatus()
    }

    // The buttons under a reply sit right to left (Settle, Copy, Open in T3),
    // and the status line runs up to the ones that show. They come and go, so
    // both are placed each time.
    private var lastShowsOpen = false
    // An "Added to" notice owns the footer until the panel closes.
    private var noticeShown = false
    private func fitMirrorStatus() {
        guard mirror != nil, !noticeShown, let s = status, let content = s.superview else { return }
        // While "Open T3" offers the way back, "Open in T3" steps aside: one control.
        openButton?.isHidden = !lastShowsOpen || failureAction == .openT3
        let buttons = [settleButton, copyButton, openButton].compactMap { $0 }
        let laid = replyButtonsX(
            widths: buttons.map(\.frame.width), shown: buttons.map { !$0.isHidden },
            right: content.bounds.width - 12)
        for (b, x) in zip(buttons, laid.xs) { if let x { b.frame.origin.x = x } }
        s.frame.size.width = max(laid.statusRight - s.frame.minX, 0)
        // A failed follow-up's action sits right after its message.
        if let fb = failButton, let cell = s.cell {
            s.frame.size.width = max(min(cell.cellSize.width, laid.statusRight - s.frame.minX - fb.frame.width - 6), 0)
            placeFailureButton(after: s)
        }
    }

    // Typing or removing a capture brings the reply's own status back.
    private func releaseNote() {
        guard statusNoted && !actedSinceNote else { return }
        actedSinceNote = true
        if let v = mirrorView { applyStatus(v) }
    }

    // The width a reply label wraps at, after what its box takes on the sides.
    private func replyWidth(less indent: CGFloat) -> CGFloat {
        (replyScroll?.contentSize.width ?? PanelMetrics.width - 24) - indent
    }

    private func wrappingLabel(_ text: NSAttributedString, indent: CGFloat) -> NSTextField {
        let l = NSTextField(labelWithAttributedString: text)
        l.isSelectable = false
        l.lineBreakMode = .byWordWrapping
        l.maximumNumberOfLines = 0
        l.cell?.wraps = true
        l.preferredMaxLayoutWidth = replyWidth(less: indent)
        l.setContentCompressionResistancePriority(.required, for: .vertical)
        return l
    }

    // Bold, italic and code from the inline markdown; a link comes as "text (url)".
    private func inlineText(_ text: String, font: NSFont, color: NSColor = .labelColor) -> NSMutableAttributedString {
        let out = NSMutableAttributedString()
        for span in inlineSpans(text) {
            var f = font
            var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: color]
            if span.code {
                f = .monospacedSystemFont(ofSize: 12, weight: .regular)
                attrs[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.08)
            }
            if span.bold { f = NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
            if span.italic { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
            attrs[.font] = f
            out.append(NSAttributedString(string: span.text, attributes: attrs))
        }
        return out
    }

    // A box with a copy button at its top right, for a code block or a quote.
    private func copyBox(
        _ label: NSTextField, copy text: String, leading: CGFloat, fill: NSColor?,
        bar: Bool
    ) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        if let fill {
            box.effectiveAppearance.performAsCurrentDrawingAppearance { box.layer?.backgroundColor = fill.cgColor }
            box.layer?.cornerRadius = 6
        }
        let b = CopyButton(
            image: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy")!,
            target: self, action: #selector(copyBlock(_:)))
        b.text = text
        b.isBordered = false
        b.contentTintColor = .secondaryLabelColor
        b.toolTip = "Copy"
        for v in [label, b] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(v)
        }
        var constraints = [
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: leading),
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: b.leadingAnchor, constant: -4),
            b.topAnchor.constraint(equalTo: box.topAnchor, constant: 4),
            b.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -4),
            b.widthAnchor.constraint(equalToConstant: 18),
            b.heightAnchor.constraint(equalToConstant: 18),
        ]
        if bar {
            let line = NSBox()
            line.boxType = .custom
            line.borderWidth = 0
            line.fillColor = .tertiaryLabelColor
            line.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(line)
            constraints += [
                line.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                line.topAnchor.constraint(equalTo: box.topAnchor, constant: 2),
                line.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -2),
                line.widthAnchor.constraint(equalToConstant: 3),
            ]
        }
        NSLayoutConstraint.activate(constraints)
        return box
    }

    // One view per markdown block. No label is selectable: a click on the
    // reply leaves the follow-up box as the first responder.
    func blockView(_ block: MarkdownBlock) -> NSView {
        let body = NSFont.systemFont(ofSize: 13)
        switch block {
        case .paragraph(let text):
            return wrappingLabel(inlineText(text, font: body), indent: 0)
        case .heading(let level, let text):
            let font = NSFont.systemFont(ofSize: level <= 2 ? 14 : 13, weight: .semibold)
            return wrappingLabel(inlineText(text, font: font), indent: 0)
        case .listItem(let marker, let depth, let text):
            let indent = CGFloat(depth) * 14
            // The text column clears the marker: a "12." wider than the tab stop sent the
            // text to the next default stop, onto a line the label did not measure (it
            // showed the number alone). Digits are tabular, and a number is measured as at
            // least two digits, so items 1 to 99 of one list share a column.
            let markerFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            let digits = marker.filter(\.isNumber).count
            let sample =
                digits == 0
                ? marker
                : String(repeating: "0", count: max(2, digits)) + marker.filter { !$0.isNumber }
            let gap = max(16, ceil((sample as NSString).size(withAttributes: [.font: markerFont]).width) + 6)
            let para = NSMutableParagraphStyle()
            para.firstLineHeadIndent = indent
            para.headIndent = indent + gap
            para.tabStops = [NSTextTab(textAlignment: .left, location: indent + gap)]
            let line = NSMutableAttributedString(
                string: marker + "\t",
                attributes: [
                    .font: markerFont, .foregroundColor: NSColor.labelColor,
                ])
            line.append(inlineText(text, font: body))
            line.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: line.length))
            return wrappingLabel(line, indent: 0)
        case .code(_, let text):
            let label = wrappingLabel(
                NSAttributedString(
                    string: text,
                    attributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                        .foregroundColor: NSColor.labelColor,
                    ]), indent: 8 + 4 + 18 + 4)
            return copyBox(
                label, copy: copyText(block) ?? text, leading: 8,
                fill: NSColor.labelColor.withAlphaComponent(0.08), bar: false)
        case .quote(let text):
            let label = wrappingLabel(
                inlineText(text, font: body, color: .secondaryLabelColor), indent: 3 + 8 + 4 + 18 + 4)
            return copyBox(label, copy: copyText(block) ?? text, leading: 11, fill: nil, bar: true)
        case .prompt(let text):
            let rule = NSBox()
            rule.boxType = .separator
            let label = wrappingLabel(
                NSAttributedString(
                    string: "You: " + text,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor,
                    ]), indent: 0)
            let v = NSStackView(views: [rule, label])
            v.orientation = .vertical
            v.alignment = .leading
            v.spacing = 6
            rule.widthAnchor.constraint(equalTo: v.widthAnchor).isActive = true
            return v
        case .fold(let turn, let summary, let open):
            let b = FoldButton(title: "", target: self, action: #selector(toggleFold(_:)))
            b.turn = turn
            b.isBordered = false
            b.alignment = .left
            b.lineBreakMode = .byTruncatingTail
            b.cell?.truncatesLastVisibleLine = true
            b.attributedTitle = NSAttributedString(
                string: (open ? "▾ " : "▸ ") + summary,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor,
                ])
            b.toolTip = open ? "Hide this reply" : "Show this reply"
            b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return b
        }
    }

    @objc private func copyBlock(_ sender: CopyButton) {
        let board = replyPasteboard()
        board.clearContents()
        board.setString(sender.text, forType: .string)
        sender.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Copied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak sender] in
            sender?.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy")
        }
    }

    // `Copy`: the latest reply's markdown source.
    @objc private func copyReply(_ sender: NSButton) {
        guard sender === copyButton else { return }
        guard let text = mirrorView?.markdown else { return }
        let board = replyPasteboard()
        board.clearContents()
        board.setString(text, forType: .string)
        sender.title = "Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak sender] in sender?.title = "Copy" }
    }

    // After a failed send, a link button right after the status names the
    // one action that helps (Open T3, Open Settings, Copy error). Shift+Tab
    // reaches it from the prompt. Nil hides it.
    private var failureOutput: String?
    private var failureAction: FailureAction?
    private var failButton: ChipButton?
    private var failureText: String?
    private func placeFailureButton(after status: NSTextField) {
        guard let button = failButton else { return }
        button.frame.origin = NSPoint(x: status.frame.maxX + 6, y: status.frame.midY - button.frame.height / 2)
    }

    func showFailureAction(_ failure: SendFailure?, output: String? = nil) {
        failureOutput = output
        failureAction = failure?.action
        failureText = failure?.message
        guard let failure, let s = status, let content = s.superview else {
            failButton?.removeFromSuperview()
            failButton = nil
            layoutStatus()
            fitMirrorStatus()
            return
        }
        let b = failButton ?? ChipButton(title: "", target: self, action: #selector(runFailureAction))
        // A real button, in the panel's one button style, not a link.
        panelButtonStyle(b)
        b.refusesFirstResponder = false
        b.focusRingType = .exterior
        b.title = failure.action.title
        b.sizeToFit()
        b.toolTip = output
        b.onKey = { [weak self, weak b] key, event in
            guard let b, self?.failButton === b else { return }
            switch key {
            // Space presses it; Delete does nothing here.
            case .remove where event.keyCode == 49: self?.runFailureAction(b)
            case .remove: break
            case .next: if let b = self?.failButton { self?.moveFocus(from: b, by: 1) }
            case .backAndType:
                self?.refocus()
                self?.field?.keyDown(with: event)
            default: self?.refocus()
            }
        }
        if b.superview == nil { content.addSubview(b) }
        failButton = b
        layoutStatus()
        fitMirrorStatus()
    }

    @objc private func runFailureAction(_ sender: NSButton) {
        guard sender === failButton else { return }
        switch failureAction {
        case .openT3? where mirror?.url != nil:
            // Under a reply: the thread itself, which opens T3 too.
            openInT3()
            setStatus("Opening T3\u{2026} \u{00B7} \u{21A9} retry")
        case .openT3?:
            guard let app = replyWorkspace.t3Application() else { return }
            replyWorkspace.launch(app)
            setStatus("Opening T3\u{2026} \u{00B7} \u{21A9} retry")
        case .openAccessibility?:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                replyWorkspace.open(url, nil)
            }
            setStatus("Allow ShotPrompt, then \u{21A9}")
        case .copyError?:
            guard let out = failureOutput else { return }
            let board = replyPasteboard()
            board.clearContents()
            board.setString(out, forType: .string)
            setStatus("Error copied \u{00B7} \u{21A9} retry")
        case nil:
            return
        }
        showFailureAction(nil)
        refocus()
    }

    // `Open in T3`: the thread's link, in the T3 app when it is installed.
    @objc private func openThreadClicked(_ sender: NSButton) {
        guard sender === openButton else { return }
        openInT3()
    }

    private func openInT3() {
        guard let url = mirror?.url else { return }
        replyWorkspace.open(url, replyWorkspace.t3Application())
    }

    // "✓ Added to <thread>" across the status row for a moment, while the
    // keyboard goes back to the app in front; then the panel closes.
    // The notice starts where the prompt and chips start (the gear is gone),
    // and both the name's measuring and the wrap test use this width.
    private var noticeX: CGFloat { PanelMetrics.inputX(mirroring: mirror != nil) }
    // The text's room: the label's frame less the cell's 2pt inset each side.
    private func noticeRoom(_ s: NSTextField, in content: NSView) -> CGFloat {
        max(content.bounds.width - noticeX - 20 - 4, 0)
    }

    // Lay out the confirmation before announcing it or ordering the panel back in.
    func prepareNotice(_ fallback: String, sentTo: SendTarget) -> String? {
        var text = fallback
        // A late poll of the reply must not write over the notice.
        if mirror != nil { mirrorGen += 1 }
        var toolTip: String?
        // The thread's name measured in the status line, not counted.
        if let t = threads.first(where: { $0.target == sentTo }),
            let s = status, let content = s.superview
        {
            let font = s.font ?? NSFont.systemFont(ofSize: 11)
            let room = noticeRoom(s, in: content)
            let name = threadName(t, threads: threads) {
                NSAttributedString(string: "✓ Added to " + $0, attributes: [.font: font]).size().width
                    <= room
            }
            text = "✓ Added to " + name
            toolTip =
                "Added to \(t.title) \u{00B7} \(t.project)"
                + (t.environment.map { " on \($0.label)" } ?? "")
        }
        sent = true
        chip?.isHidden = true
        modelBar?.hide()
        gear?.isHidden = true
        sendButton?.isHidden = true
        divider?.isHidden = true
        // After a reply, the notice takes the whole footer: the reply's
        // buttons step aside so nothing sits over the thread's name.
        for button in [settleButton, copyButton, openButton] { button?.isHidden = true }
        noticeShown = true
        if destRow > 0 { setDestRow(0) }
        if let s = status, let content = s.superview {
            s.frame.origin.x = noticeX
            s.frame.size.width = noticeRoom(s, in: content) + 4
            // Readable body text; only the check mark is green.
            let notice = NSMutableAttributedString(
                string: text,
                attributes: [
                    .foregroundColor: NSColor.labelColor, .font: s.font ?? NSFont.systemFont(ofSize: 11),
                ])
            if text.hasPrefix("✓") {
                notice.addAttribute(
                    .foregroundColor, value: NSColor.systemGreen, range: NSRange(location: 0, length: 1))
            }
            s.attributedStringValue = notice
            statusText = text
            statusTone = .normal
            s.toolTip = toolTip
            // A name that still doesn't fit one line wraps to a second, over
            // the chips (what they named is already sent), never tail-cut.
            if notice.size().width > noticeRoom(s, in: content) {
                for chip in chipViews { chip.isHidden = true }
                s.cell?.wraps = true
                s.cell?.lineBreakMode = .byWordWrapping
                s.maximumNumberOfLines = 2
                s.frame.size.height = 30
                s.frame.origin.y = 8  // a gap under the prompt when no chips sit there
            }
            return toolTip ?? text
        }
        return nil
    }

    func showNotice(
        _ text: String, sentTo: SendTarget,
        announce: (String) -> Void = { announcement in
            NSAccessibility.post(
                element: NSApp as Any, notification: .announcementRequested,
                userInfo: [.announcement: announcement, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        },
        reorder: (PromptPanel) -> Void = { p in
            p.orderOut(nil)
            p.orderFrontRegardless()
        }
    ) {
        if let announcement = prepareNotice(text, sentTo: sentTo) { announce(announcement) }
        if let p = panel {
            p.keyable = false
            // No fade: the notice must not blink.
            p.animationBehavior = .none
            reorder(p)
        }
        noticeTimer = Timer.scheduledTimer(withTimeInterval: addedNoticeSeconds, repeats: false) { [weak self] _ in
            self?.dismiss()
        }
    }

    struct DeliveryServices {
        let configuration: Config
        let staging: URL
        var copy: ([URL], String) -> Bool
        var canPaste: () -> Bool
        var application: (Target) -> URL?
        var paste: ([URL], String, URL) -> Void
        var executable: (String) -> String?
        var openTerminal: (URL) -> Bool

        static var system: Self {
            Self(
                configuration: config, staging: stagedRoot,
                copy: { images, prompt in
                    DispatchQueue.main.sync { copyToClipboard(images: images, prompt: prompt) }
                },
                canPaste: {
                    let ask = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                    return AXIsProcessTrustedWithOptions(ask)
                },
                application: appURL,
                paste: { images, prompt, app in
                    DispatchQueue.main.async { ChatPaster.paste(images: images, prompt: prompt, into: app) }
                },
                executable: cliPath, openTerminal: { NSWorkspace.shared.open($0) })
        }
    }

    // Sends to the target, off the main thread. A terminal or chat app gets
    // copies of the images, since the window shot is deleted when the panel goes.
    static func deliver(
        _ target: Target, prompt: String, images: [URL], cwd: String,
        thread: String?, threadEnvironment: String? = nil, modelChoice: [String: String]? = nil,
        services: DeliveryServices
    )
        -> (ok: Bool, output: String)
    {
        switch target {
        case .command:
            return dispatch(
                executable: services.configuration.dispatchBin, prompt: prompt, images: images, cwd: cwd,
                environment: services.configuration.environment, home: services.configuration.home, thread: thread,
                threadEnvironment: threadEnvironment, modelChoice: modelChoice)
        case .clipboard:
            let copied = services.copy(images, prompt)
            return copied ? (true, "") : (false, "cannot read the screenshot")
        case .claudeApp, .chatGPT:
            // Without Accessibility the keys cannot reach the app: say so and keep what you typed.
            guard services.canPaste() else {
                return (false, accessibilityFailure)
            }
        case .claudeCode, .codex, .cursorAgent:
            break
        }
        pruneStaged(in: services.staging, now: Date(), maxAge: 24 * 3600)
        let folder = services.staging.appendingPathComponent(UUID().uuidString)
        let staged: [URL]
        do { staged = try stageImages(images, in: folder) } catch { return (false, error.localizedDescription) }
        if target.isChatApp {
            guard let app = services.application(target) else {
                return (false, "\(target.title) is not installed")
            }
            services.paste(staged, prompt, app)
            return (true, "")
        }
        let script = folder.appendingPathComponent("ShotPrompt.command")
        let text = terminalScript(
            target, executable: target.executable.flatMap(services.executable), prompt: prompt,
            images: staged, cwd: cwd)
        do {
            try text.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        } catch { return (false, error.localizedDescription) }
        // The default app for .command files: Terminal, or iTerm or another that took them.
        return services.openTerminal(script) ? (true, "") : (false, "could not open a terminal")
    }

    private func dismiss() {
        trace("dismiss")
        mirrorGen += 1
        mirror = nil
        mirrorView = nil
        shownBlocks = []
        openTurns = []
        activity = nil
        lastShowsOpen = false
        noticeShown = false
        followUpSending = false
        statusNoted = false
        actedSinceNote = false
        panel?.onMouseDown = nil
        panel?.onSettleKey = nil
        settling = false
        replyScroll = nil
        replyStack = nil
        copyButton = nil
        openButton = nil
        settleButton = nil
        followUpBox = nil
        sentLabel = nil
        closeButton = nil
        closePopup(refocus: false)
        popupClosedAt = nil
        noticeTimer?.invalidate()
        noticeTimer = nil
        sent = false
        idleTimer?.invalidate()
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
        if let m = fnMonitor { NSEvent.removeMonitor(m) }
        fnMonitor = nil
        micTimer?.invalidate()
        micTimer = nil
        dictation = Dictation()
        if let o = activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        if let o = resignObserver { NotificationCenter.default.removeObserver(o) }
        activationObserver = nil
        resignObserver = nil
        clipObservers.forEach(NotificationCenter.default.removeObserver)
        clipObservers = []
        menuObservers.forEach(NotificationCenter.default.removeObserver)
        menuObservers = []
        menuOpen = false
        returnTo = nil
        if let o = handBackObserver { NotificationCenter.default.removeObserver(o) }
        handBackObserver = nil
        retiredIcon = nil
        icon?.orderOut(nil)
        icon = nil
        preview?.close()
        preview = nil
        previewRemove = nil
        failButton = nil
        failureAction = nil
        failureOutput = nil
        failureText = nil
        panel?.orderOut(nil)
        panel = nil
        field = nil
        scroll = nil
        thumbnail = nil
        status = nil
        gear = nil
        chip = nil
        modelBar = nil
        image = nil
        chipViews = []
        chipsHeight = 0
        panelTarget = 0
        projects = []
        destRow = 0
        prefetch = nil
        titles = nil
        thumbnailToken = nil
        thumbs.removeAll()
        searchPick = nil
        threads = []
        localThreads = []
        entries = []
        picked = nil
        detectedRoot = nil
        target = .newThread(root: resetFolder())
        app = nil
        Self.discard(window?.windowShot)
        contextReads += 1
        window = nil
        serverFolder = nil
        context = CaptureContext()
        removedKinds = []
        extraImages = []
    }
}

// Writes one on/off setting, tells an open panel, and asks for the grant the
// setting needs when it is turned on. The menu and the Settings window share it.
func writeSetting(
    _ key: String, on: Bool, needsAX: Bool, needsScreen: Bool,
    defaults: UserDefaults = .standard, center: NotificationCenter = .default,
    screenGranted: () -> Bool = CGPreflightScreenCaptureAccess,
    requestScreen: () -> Bool = CGRequestScreenCaptureAccess,
    requestAX: (CFDictionary?) -> Bool = AXIsProcessTrustedWithOptions
) {
    defaults.set(on, forKey: key)
    center.post(name: settingsChangedNotification, object: nil)
    if on && needsScreen && !screenGranted() { _ = requestScreen() }
    // Turning on something that reads windows asks for the grant it needs.
    if on && needsAX {
        let ask = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = requestAX(ask)
    }
}

struct LoginItem {
    let enabled: () -> Bool
    let register: () throws -> Void
    let unregister: () throws -> Void

    static let system = LoginItem(
        enabled: { SMAppService.mainApp.status == .enabled },
        register: { try SMAppService.mainApp.register() },
        unregister: { try SMAppService.mainApp.unregister() })

    private static let offeredKey = "loginItemOffered"

    func toggle(defaults: UserDefaults) {
        do {
            if enabled() {
                try unregister()
                // A manual opt-out ends retries after a failed first registration.
                defaults.set(true, forKey: Self.offeredKey)
            } else {
                // A copy in Downloads may still move to Applications.
                try register()
            }
        } catch {
            NSLog("ShotPrompt: open at login: %@", error.localizedDescription)
        }
    }

    func registerOnce(defaults: UserDefaults) {
        guard !defaults.bool(forKey: Self.offeredKey) else { return }
        do {
            try register()
            defaults.set(true, forKey: Self.offeredKey)
        } catch {
            NSLog("ShotPrompt: open at login: %@", error.localizedDescription)
        }
    }
}

func configureFirstLaunch(
    defaults: UserDefaults, launchAgent: Bool, inApplications: Bool, bundled: Bool,
    login: LoginItem, welcome: () -> Void
) {
    guard !launchAgent else { return }
    if inApplications { login.registerOnce(defaults: defaults) }
    let welcomedKey = "welcomed"
    guard bundled, !defaults.bool(forKey: welcomedKey) else { return }
    // From the disk image or Downloads, repeat the reminder until moved.
    if inApplications { defaults.set(true, forKey: welcomedKey) }
    welcome()
}

// The menu bar icon's menu: what each capture sends, and the apps that send
// nothing. Each item writes the same UserDefaults key `defaults write` would,
// and every capture reads them again, so a change applies to the next capture.
final class SettingsMenu: NSObject, NSMenuDelegate {
    private var item: NSStatusItem?
    private let defaults: UserDefaults
    private let center: NotificationCenter
    private let login: LoginItem

    init(defaults: UserDefaults = .standard, center: NotificationCenter = .default, login: LoginItem = .system) {
        self.login = login
        self.defaults = defaults
        self.center = center
    }

    func start() {
        if defaults.object(forKey: showMenuBarIconKey) as? Bool == false { return }
        let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        i.button?.image = NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: "ShotPrompt")
        i.menu = newMenu()
        item = i
    }

    // A menu filled each time it opens. The panel's gear pops up its own copy.
    func newMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        return menu
    }

    // Built each time it opens, so it shows the current settings and apps.
    func menuNeedsUpdate(_ menu: NSMenu) {
        populate(
            menu, target: currentTarget(), dispatcher: config.dispatchBin,
            installed: isInstalled, loginEnabled: runByLaunchAgent ? nil : login.enabled(),
            accessibility: AXIsProcessTrusted, screenAccess: CGPreflightScreenCaptureAccess, applications: appsMenu)
    }

    // Keep permission queries lazy: the menu only needs them when the corresponding option is on.
    func populate(
        _ menu: NSMenu, target: Target, dispatcher: String,
        installed: (Target) -> Bool, loginEnabled: Bool?, accessibility: () -> Bool, screenAccess: () -> Bool,
        applications: ([String]) -> NSMenu
    ) {
        // AppKit otherwise re-enables the query toggle because its target implements flip(_:).
        // Destination submenus keep their own automatic validation.
        menu.autoenablesItems = false
        menu.removeAllItems()
        let s = ContextSettings(value: { self.defaults.object(forKey: $0) })
        let sendTo = NSMenuItem(title: "Send to: \(target.title)", action: nil, keyEquivalent: "")
        sendTo.submenu = targetsMenu(target, dispatcher: dispatcher, isInstalled: installed)
        menu.addItem(sendTo)
        let add = NSMenuItem(title: "Add project folder…", action: #selector(addFolder), keyEquivalent: "")
        add.target = self
        add.toolTip = "Folders show in the panel's project popup; the ones you send to are added on their own."
        menu.addItem(add)
        if let loginEnabled {
            let login = NSMenuItem(title: "Open at login", action: #selector(flipLogin), keyEquivalent: "")
            login.target = self
            login.state = loginEnabled ? .on : .off
            menu.addItem(login)
        }
        menu.addItem(.separator())
        menu.addItem(header("Send with each capture"))
        menu.addItem(toggle("App name", ContextSettingKey.app, s.app))
        menu.addItem(toggle("Window title", ContextSettingKey.title, s.title, needsAX: true))
        menu.addItem(toggle("Page address or file", ContextSettingKey.url, s.url, needsAX: true))
        let query = toggle("Keep ?query and #fragment in addresses", ContextSettingKey.urlQuery, s.urlQuery)
        query.indentationLevel = 1
        query.isEnabled = s.url
        query.toolTip = "They often hold an email address, a token or a search."
        menu.addItem(query)
        menu.addItem(toggle("UI element under the capture", ContextSettingKey.element, s.element, needsAX: true))
        let shot = toggle(
            "Whole window, capture outlined", ContextSettingKey.windowShot, s.windowShot,
            needsScreen: true)
        shot.toolTip = "A second image: everything you cropped out of the window. Needs Screen Recording."
        menu.addItem(shot)
        let excluded = NSMenuItem(title: "Never from these apps", action: nil, keyEquivalent: "")
        excluded.submenu = applications(s.excludedApps)
        menu.addItem(excluded)
        menu.addItem(.separator())
        let pick = toggle(
            "Pick the project from the captured window", ContextSettingKey.autoProject,
            s.autoProject, needsAX: true)
        pick.toolTip = "Reads the window on this Mac only; nothing extra goes into the prompt."
        menu.addItem(pick)
        menu.addItem(
            toggle(
                "Paste captures taken in T3 into its chat", pasteIntoT3Key,
                defaults.bool(forKey: pasteIntoT3Key), needsAX: true))
        let mirrorItem = toggle(
            "Show T3 replies", mirrorRepliesKey,
            mirrorRepliesSetting(defaults.object(forKey: mirrorRepliesKey)))
        mirrorItem.toolTip =
            "After a send to T3 Code the panel stays open and shows the reply. Shift+Enter does the opposite for one send."
        menu.addItem(mirrorItem)
        let typeItem = toggle(
            "Type on the icon to open the prompt", typeToOpenKey,
            typeToOpenSetting(defaults.object(forKey: typeToOpenKey)))
        typeItem.toolTip = "Off: the icon leaves the keyboard with your app; click it to ask."
        menu.addItem(typeItem)
        menu.addItem(.separator())
        menu.addItem(header("Start on the last thread or project used"))
        let minutes = lastTargetMinutes(defaults.object(forKey: lastTargetMinutesKey))
        for m in lastTargetChoices {
            menu.addItem(choice(lastTargetLabel(m), minutes: m, on: m == minutes))
        }
        if (s.needsAccessibility || defaults.bool(forKey: pasteIntoT3Key)) && !accessibility() {
            menu.addItem(.separator())
            let ax = NSMenuItem(
                title: "Allow Accessibility for titles, addresses and projects…",
                action: #selector(openAccessibility), keyEquivalent: "")
            ax.target = self
            menu.addItem(ax)
        }
        if s.windowShot && !screenAccess() {
            let sr = NSMenuItem(
                title: "Allow Screen Recording for the window shot…",
                action: #selector(openScreenRecording), keyEquivalent: "")
            sr.target = self
            menu.addItem(sr)
        }
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettingsWindow), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
    }

    @objc private func openSettingsWindow() { settingsWindow.show() }

    // Every target; one not installed is shown, and disabled, so you know it exists.
    private func targetsMenu(_ current: Target, dispatcher: String, isInstalled: (Target) -> Bool) -> NSMenu {
        let menu = NSMenu()
        for t in Target.allCases {
            let installed = isInstalled(t)
            // A CLI not found here may still be on your shell's PATH (nvm, asdf), so it stays pickable.
            let pickable = installed || t.executable != nil
            let m = NSMenuItem(
                title: installed ? t.title : "\(t.title) (not found)",
                action: pickable ? #selector(pickTarget(_:)) : nil, keyEquivalent: "")
            m.target = self
            m.state = t == current ? .on : .off
            m.representedObject = t.rawValue
            if t == .command { m.toolTip = dispatcher }
            menu.addItem(m)
        }
        return menu
    }

    @objc private func pickTarget(_ m: NSMenuItem) {
        defaults.set(m.representedObject as? String, forKey: targetKey)
    }

    @objc func addFolder() {
        // With a panel open, the panel adds it: the panel stays open behind the
        // dialog, and the new folder becomes its target.
        if controller.addFolderToOpenPanel() { return }
        _ = chooseProjectFolders()
    }

    @objc private func flipLogin() { login.toggle(defaults: defaults) }

    @objc func openScreenRecording() {
        NSWorkspace.shared.open(
            URL(
                string:
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    private func header(_ title: String) -> NSMenuItem {
        let h = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        h.isEnabled = false
        return h
    }

    private struct Toggle {
        let key: String
        let needsAX: Bool
        let needsScreen: Bool
    }

    private func toggle(
        _ title: String, _ key: String, _ on: Bool, needsAX: Bool = false,
        needsScreen: Bool = false
    ) -> NSMenuItem {
        let m = NSMenuItem(title: title, action: #selector(flip(_:)), keyEquivalent: "")
        m.target = self
        m.state = on ? .on : .off
        m.representedObject = Toggle(key: key, needsAX: needsAX, needsScreen: needsScreen)
        return m
    }

    private func choice(_ title: String, minutes: Int, on: Bool) -> NSMenuItem {
        let m = NSMenuItem(title: title, action: #selector(chooseLastTarget(_:)), keyEquivalent: "")
        m.target = self
        m.state = on ? .on : .off
        m.representedObject = minutes
        return m
    }

    @objc private func chooseLastTarget(_ m: NSMenuItem) {
        guard let minutes = m.representedObject as? Int else { return }
        defaults.set(minutes, forKey: lastTargetMinutesKey)
        center.post(name: settingsChangedNotification, object: nil)
    }

    @objc private func flip(_ m: NSMenuItem) {
        guard let toggle = m.representedObject as? Toggle else { return }
        writeSetting(
            toggle.key, on: m.state != .on, needsAX: toggle.needsAX, needsScreen: toggle.needsScreen,
            defaults: defaults, center: center)
    }

    // Excluded apps first (checked), then the other open apps. Clicking one
    // adds it to the list or takes it off.
    func appsMenu(_ excluded: [String]) -> NSMenu {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        var names: [String: String] = [:]
        let ids = running.compactMap { app -> String? in
            guard let id = app.bundleIdentifier else { return nil }
            names[id] = app.localizedName
            return id
        }
        return appsMenu(excluded, running: ids) { id in
            if let n = names[id] { return n }
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            }
            return id
        }
    }

    func appsMenu(_ excluded: [String], running: [String], name: @escaping (String) -> String) -> NSMenu {
        let menu = NSMenu()
        let others = Set(running).subtracting(excluded)
        let byName = { (a: String, b: String) in name(a).localizedCaseInsensitiveCompare(name(b)) == .orderedAscending }
        for id in excluded.sorted(by: byName) + others.sorted(by: byName) {
            let m = NSMenuItem(title: name(id), action: #selector(flipApp(_:)), keyEquivalent: "")
            m.target = self
            m.state = excluded.contains(id) ? .on : .off
            m.representedObject = id
            m.toolTip = id
            menu.addItem(m)
        }
        return menu
    }

    @objc private func flipApp(_ m: NSMenuItem) {
        guard let id = m.representedObject as? String else { return }
        var list = ContextSettings(value: { self.defaults.object(forKey: $0) }).excludedApps
        if let i = list.firstIndex(of: id) { list.remove(at: i) } else { list.append(id) }
        defaults.set(list, forKey: ContextSettingKey.excludedApps)
        center.post(name: settingsChangedNotification, object: nil)
    }

    @objc func openAccessibility() {
        NSWorkspace.shared.open(
            URL(
                string:
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

// The Settings window's own window: with no main menu (ShotPrompt is a menu
// bar app), Cmd+W has to be handled here.
final class SettingsPanel: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let m = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if m == .command, event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// ShotPrompt Settings: the menu's settings as a standard Mac form, labels
// right-aligned on the left, one checkbox or pop-up per setting. Every change
// goes through the same writeSetting as the menu, so either one shows the other's.
final class SettingsWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var refreshers: [() -> Void] = []
    private var keys: [ObjectIdentifier: (key: String, needsAX: Bool, needsScreen: Bool)] = [:]
    private var observers: [NSObjectProtocol] = []

    private let defaults: UserDefaults
    private let center: NotificationCenter
    private let login: LoginItem
    private let write: (String, Bool, Bool, Bool) -> Void

    init(
        defaults: UserDefaults = .standard, center: NotificationCenter = .default,
        login: LoginItem = .system,
        write: @escaping (String, Bool, Bool, Bool) -> Void = {
            writeSetting($0, on: $1, needsAX: $2, needsScreen: $3)
        }
    ) {
        self.defaults = defaults
        self.center = center
        self.login = login
        self.write = write
    }

    deinit { for observer in observers { center.removeObserver(observer) } }

    func show() {
        let w =
            window
            ?? build(
                menuOwner: settingsMenu, applications: settingsMenu.appsMenu, target: currentTarget,
                installed: isInstalled,
                loginEnabled: runByLaunchAgent ? nil : login.enabled,
                accessibility: AXIsProcessTrusted, screenAccess: CGPreflightScreenCaptureAccess)
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    private func settings() -> ContextSettings {
        ContextSettings(value: { [defaults] in defaults.object(forKey: $0) })
    }

    private func refresh() { for refresh in refreshers { refresh() } }

    private func label(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.alignment = .right
        return l
    }

    private func check(
        _ title: String, _ key: String, needsAX: Bool = false, needsScreen: Bool = false,
        tip: String? = nil, isOn: @escaping () -> Bool
    ) -> NSButton {
        let b = NSButton(checkboxWithTitle: title, target: self, action: #selector(flipped(_:)))
        b.toolTip = tip
        keys[ObjectIdentifier(b)] = (key, needsAX, needsScreen)
        refreshers.append { [weak b] in b?.state = isOn() ? .on : .off }
        return b
    }

    @objc private func flipped(_ b: NSButton) {
        guard let k = keys[ObjectIdentifier(b)] else { return }
        write(k.key, b.state == .on, k.needsAX, k.needsScreen)
    }

    private func column(_ views: [NSView]) -> NSStackView {
        let v = NSStackView(views: views)
        v.orientation = .vertical
        v.alignment = .leading
        v.spacing = 6
        return v
    }

    func build(
        menuOwner: SettingsMenu, applications: @escaping ([String]) -> NSMenu, target: @escaping () -> Target,
        installed: (Target) -> Bool, loginEnabled: (() -> Bool)?, accessibility: @escaping () -> Bool,
        screenAccess: @escaping () -> Bool
    ) -> NSWindow {
        if let window { return window }
        let defaults = self.defaults
        let grid = NSGridView()
        grid.rowSpacing = 14
        grid.columnSpacing = 10
        func row(_ title: String, _ views: [NSView]) {
            let r = grid.addRow(with: [label(title), views.count == 1 ? views[0] : column(views)])
            r.yPlacement = .top
        }

        // Where Enter sends.
        let sendTo = NSPopUpButton(frame: .zero, pullsDown: false)
        sendTo.target = self
        sendTo.action = #selector(pickTarget(_:))
        for t in Target.allCases {
            sendTo.addItem(withTitle: installed(t) ? t.title : "\(t.title) (not found)")
            sendTo.lastItem?.representedObject = t.rawValue
            sendTo.lastItem?.isEnabled = installed(t) || t.executable != nil
        }
        sendTo.autoenablesItems = false
        refreshers.append { [weak sendTo] in
            sendTo?.selectItem(at: Target.allCases.firstIndex(of: target()) ?? 0)
        }
        row("Send to:", [sendTo])

        let url = check("Page address or file", ContextSettingKey.url, needsAX: true) { [unowned self] in
            self.settings().url
        }
        let query = check(
            "Keep ?query and #fragment", ContextSettingKey.urlQuery,
            tip: "They often hold an email address, a token or a search."
        ) { [unowned self] in
            self.settings().urlQuery
        }
        refreshers.append { [weak query, unowned self] in query?.isEnabled = self.settings().url }
        // Under the address it belongs to.
        let indented = NSStackView(views: [query])
        indented.edgeInsets = NSEdgeInsets(top: 0, left: 18, bottom: 0, right: 0)
        row(
            "Send with each capture:",
            [
                check("App name", ContextSettingKey.app) { [unowned self] in self.settings().app },
                check("Window title", ContextSettingKey.title, needsAX: true) { [unowned self] in self.settings().title
                },
                url, indented,
                check("UI element under the capture", ContextSettingKey.element, needsAX: true) { [unowned self] in
                    self.settings().element
                },
                check(
                    "Whole window, capture outlined", ContextSettingKey.windowShot, needsScreen: true,
                    tip: "A second image: everything you cropped out of the window. Needs Screen Recording."
                ) { [unowned self] in
                    self.settings().windowShot
                },
            ])

        // The apps that send nothing: the menu's list, in a pull-down.
        let apps = NSPopUpButton(frame: .zero, pullsDown: true)
        refreshers.append { [weak apps] in
            guard let apps else { return }
            let excluded = ContextSettings(value: { defaults.object(forKey: $0) }).excludedApps
            let menu = applications(excluded)
            let title = excluded.isEmpty ? "None" : excluded.count == 1 ? "1 app" : "\(excluded.count) apps"
            menu.insertItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""), at: 0)
            apps.menu = menu
        }
        row("Never send from:", [apps])

        row(
            "Project:",
            [
                check(
                    "Pick it from the captured window", ContextSettingKey.autoProject, needsAX: true,
                    tip: "Reads the window on this Mac only; nothing extra goes into the prompt."
                ) { [unowned self] in
                    self.settings().autoProject
                }
            ])
        row(
            "T3 Code:",
            [
                check(
                    "Show replies", mirrorRepliesKey,
                    tip:
                        "After a send to T3 Code the panel stays open and shows the reply. Shift+Enter does the opposite for one send."
                ) {
                    mirrorRepliesSetting(defaults.object(forKey: mirrorRepliesKey))
                },
                check("Paste captures taken in T3 into its chat", pasteIntoT3Key, needsAX: true) {
                    defaults.bool(forKey: pasteIntoT3Key)
                },
            ])
        row(
            "Capture icon:",
            [
                check(
                    "Type on it to open the prompt", typeToOpenKey,
                    tip: "Off: the icon leaves the keyboard with your app; click it to ask."
                ) {
                    typeToOpenSetting(defaults.object(forKey: typeToOpenKey))
                }
            ])

        let reuse = NSPopUpButton(frame: .zero, pullsDown: false)
        reuse.target = self
        reuse.action = #selector(pickMinutes(_:))
        for m in lastTargetChoices {
            reuse.addItem(withTitle: lastTargetLabel(m))
            reuse.lastItem?.representedObject = m
        }
        refreshers.append { [weak reuse] in
            let minutes = lastTargetMinutes(defaults.object(forKey: lastTargetMinutesKey))
            reuse?.selectItem(at: lastTargetChoices.firstIndex(of: minutes) ?? 0)
        }
        row("Reuse last destination:", [reuse])

        if let loginEnabled {
            let login = NSButton(checkboxWithTitle: "Open at login", target: self, action: #selector(flipLogin(_:)))
            refreshers.append { [weak login] in login?.state = loginEnabled() ? .on : .off }
            row("Startup:", [login])
        }

        // The grants a setting is waiting for, while they are missing.
        let ax = NSButton(
            title: "Allow Accessibility…", target: menuOwner, action: #selector(SettingsMenu.openAccessibility))
        let screen = NSButton(
            title: "Allow Screen Recording…", target: menuOwner,
            action: #selector(SettingsMenu.openScreenRecording))
        let grants = column([ax, screen])
        let grantsRow = grid.addRow(with: [label("Permissions:"), grants])
        grantsRow.yPlacement = .top
        refreshers.append { [weak ax, weak screen, weak grantsRow, unowned self] in
            let s = self.settings()
            ax?.isHidden =
                !((s.needsAccessibility || defaults.bool(forKey: pasteIntoT3Key)) && !accessibility())
            screen?.isHidden = !(s.windowShot && !screenAccess())
            grantsRow?.isHidden = ax?.isHidden != false && screen?.isHidden != false
        }

        grid.column(at: 0).xPlacement = .trailing
        // A label lines up with the first control beside it.
        grid.rowAlignment = .firstBaseline

        let content = NSView()
        grid.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
        ])
        let w = SettingsPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 400),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "ShotPrompt Settings"
        w.isReleasedWhenClosed = false
        w.contentView = content
        w.delegate = self
        refresh()
        content.layoutSubtreeIfNeeded()
        w.setContentSize(content.fittingSize)
        w.center()
        // The menu (or a grant given in System Settings) may change a setting meanwhile.
        observers = [
            center.addObserver(forName: settingsChangedNotification, object: nil, queue: .main) {
                [weak self] _ in self?.refresh()
            },
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: w, queue: .main) {
                [weak self] _ in self?.refresh()
            },
        ]
        window = w
        return w
    }

    @objc private func pickTarget(_ p: NSPopUpButton) {
        defaults.set(p.selectedItem?.representedObject as? String, forKey: targetKey)
    }

    @objc private func pickMinutes(_ p: NSPopUpButton) {
        guard let minutes = p.selectedItem?.representedObject as? Int else { return }
        defaults.set(minutes, forKey: lastTargetMinutesKey)
        center.post(name: settingsChangedNotification, object: nil)
    }

    @objc private func flipLogin(_ b: NSButton) {
        login.toggle(defaults: defaults)
        refresh()
    }
}

// Pastes screenshots and a prompt into a desktop chat app: it comes
// forward, Cmd+N opens a new chat, then each image and the prompt go in
// through the clipboard and Cmd+V. You read it over and press Enter there.
// Posting keys needs Accessibility, which the send checks first. Should the
// app not open, or the grant go in between, everything goes on the clipboard.
enum ChatPaster {
    static func paste(images: [URL], prompt: String, into appURL: URL) {
        let trusted = AXIsProcessTrusted()
        let pb = NSPasteboard.general
        let open = NSWorkspace.OpenConfiguration()
        open.activates = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: open) { app, error in
            DispatchQueue.main.async {
                finishOpening(
                    app, trusted: trusted, images: images, prompt: prompt, board: pb,
                    active: { $0.isActive },
                    schedule: { delay, action in
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
                    },
                    press: { key($0, to: $1) },
                    reportFallback: { saved in
                        NSLog(
                            "ShotPrompt: could not paste into %@ (%@); %@",
                            appURL.lastPathComponent, error?.localizedDescription ?? "no Accessibility", saved)
                    })
            }
        }
    }

    static func finishOpening<App>(
        _ app: App?, trusted: Bool, images: [URL], prompt: String, board: NSPasteboard,
        active: @escaping (App) -> Bool, schedule: @escaping Schedule, press: @escaping (Int, App) -> Void,
        reportFallback: (String) -> Void
    ) {
        // The panel is gone by now, so nothing you typed may be lost.
        guard trusted, let app else {
            reportFallback(saveFallback(images: images, prompt: prompt, board: board))
            return
        }
        enqueue(
            images: images, prompt: prompt, board: board, active: { active(app) },
            schedule: schedule, press: { press($0, app) })
    }

    static func saveFallback(images: [URL], prompt: String, board: NSPasteboard) -> String {
        if copyToClipboard(images: images, prompt: prompt, pasteboard: board) {
            return "the screenshots and prompt are on the clipboard"
        }
        board.clearContents()
        return board.setString(prompt, forType: .string)
            ? "only the prompt is on the clipboard" : "could not save to the clipboard"
    }

    typealias Schedule = (TimeInterval, @escaping () -> Void) -> Void

    static func enqueue(
        images: [URL], prompt: String, board: NSPasteboard,
        active: @escaping () -> Bool, now: @escaping () -> Date = Date.init, schedule: @escaping Schedule,
        press: @escaping (Int) -> Void
    ) {
        var steps: [() -> Void] = [{ press(kVK_ANSI_N) }]
        for url in images {
            guard let png = pngData(of: url) else { continue }
            steps.append {
                board.clearContents()
                board.setData(png, forType: .png)
                press(kVK_ANSI_V)
            }
        }
        steps.append {
            board.clearContents()
            board.setString(prompt, forType: .string)
            press(kVK_ANSI_V)
        }
        let deadline = now().addingTimeInterval(5)
        run(steps, ready: { active() || now() > deadline }, schedule: schedule)
    }

    // Wait for activation or the startup deadline, then space out the pastes.
    private static func run(_ steps: [() -> Void], ready: @escaping () -> Bool, schedule: @escaping Schedule) {
        guard ready() else {
            schedule(0.1) { run(steps, ready: ready, schedule: schedule) }
            return
        }
        for (i, step) in steps.enumerated() {
            schedule(0.4 + Double(i) * 0.5, step)
        }
    }

    private static func key(_ code: Int, to app: NSRunningApplication) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
            event?.flags = .maskCommand
            event?.postToPid(app.processIdentifier)
        }
    }
}

// Freeze receiver settings at launch, but resolve the current project list per request.
struct MacReceiver {
    let port: UInt16
    private let context: ReceiverContext
    private let phone: PhoneReceiver?

    init?(config: Config, defaults: UserDefaults, imageDirectory: URL, probe: @escaping (String, String) -> Bool) {
        guard
            let settings = receiverSettings(
                port: defaults.integer(forKey: receiverPortKey), token: defaults.string(forKey: receiverTokenKey))
        else { return nil }
        port = settings.port
        phone = makePhoneReceiver(config)
        context = ReceiverContext(
            token: settings.token, defaultRoot: config.threadCwd,
            projects: { allProjects(configuration: config, defaults: defaults) },
            saveImage: imageSaver(dir: imageDirectory),
            dispatch: { prompt, image, cwd in
                dispatch(
                    executable: config.dispatchBin, prompt: prompt, images: [image], cwd: cwd,
                    environment: config.environment, home: config.home)
            },
            peers: (defaults.stringArray(forKey: receiverPeersKey) ?? [])
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) }.filter { !$0.isEmpty },
            probe: { probe($0, settings.token) },
            onLateDispatch: { ok, output in
                NSLog(
                    "ShotPrompt receiver: late dispatch %@: %@", ok ? "finished" : "failed",
                    output.split(whereSeparator: \.isNewline).joined(separator: " | "))
            })
    }

    func respond(_ request: HTTPRequest) -> HTTPResponse {
        // Log arrival even when a dispatch hangs.
        if request.path == "/shot" { NSLog("ShotPrompt receiver: %@ %@ arrived", request.method, request.path) }
        return handle(request, context, phone: phone)
    }
}

// build.sh's LaunchAgent starts this app and restarts it; it needs no login item.
let runByLaunchAgent = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == "io.github.aliir74.shot-prompt"

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
// One copy at a time: a login item and the LaunchAgent could both start one.
if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
    .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier })
{
    NSLog("ShotPrompt is already running")
    exit(0)
}
pruneStaged(in: stagedRoot, now: Date(), maxAge: 24 * 3600)
let inApplications = isInApplicationsFolder(Bundle.main.bundlePath, home: config.home)
// Screenshots sent to a CLI or chat app go after a day, also while the app keeps running.
let pruneTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
    pruneStaged(in: stagedRoot, now: Date(), maxAge: 24 * 3600)
}
configureFirstLaunch(
    defaults: .standard, launchAgent: runByLaunchAgent, inApplications: inApplications,
    bundled: Bundle.main.bundleIdentifier != nil, login: .system
) {
    // Once the run loop is up, so the alert comes forward like any app's.
    DispatchQueue.main.async {
        let alert = NSAlert()
        alert.messageText = "ShotPrompt is running"
        alert.informativeText = welcomeText(target: currentTarget(), inApplications: inApplications)
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
let controller = Controller(
    captureDirs: config.captureDirs, initialFolder: defaultFolder(), replyPasteboard: { .general })
watchHitches()
let settingsMenu = SettingsMenu()
// receiverOnly: a stand-in Mac serves the phone and nothing else.
if !UserDefaults.standard.bool(forKey: receiverOnlyKey) {
    controller.start()
    settingsMenu.start()
}
let settingsWindow = SettingsWindow()

// The phone receiver (ios/README.md): on only when receiverPort and
// receiverToken are set. Read once at launch; restart the agent after a change.
var receiver: ReceiverServer?
if let endpoint = MacReceiver(
    config: config, defaults: .standard,
    imageDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("ShotPrompt-phone"),
    probe: { probeReceiver($0, token: $1) })
{
    do {
        receiver = try ReceiverServer(
            port: endpoint.port,
            onReply: { request, response in
                NSLog("ShotPrompt receiver: %@", replyLogLine(request, response))
            },
            handler: endpoint.respond)
        receiver?.start { error in
            NSLog("ShotPrompt receiver on 127.0.0.1:%d: %@", Int(endpoint.port), error ?? "listening")
        }
    } catch {
        NSLog("ShotPrompt receiver could not start: %@", error.localizedDescription)
    }
}
app.run()
