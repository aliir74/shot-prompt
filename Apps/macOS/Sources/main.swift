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

// Posted by the settings menu after each change, so an open panel follows it.
let settingsChangedNotification = Notification.Name("ShotPromptSettingsChanged")

let config = Config(environment: ProcessInfo.processInfo.environment,
                    home: FileManager.default.homeDirectoryForCurrentUser,
                    screenshotLocation: UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"))

// Where Enter sends: read at every use, so a change in the menu applies at once.
func currentTarget() -> Target {
    currentTarget(stored: UserDefaults.standard.string(forKey: targetKey),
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
func copyToClipboard(images: [URL], prompt: String) -> Bool {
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
    NSPasteboard.general.clearContents()
    return NSPasteboard.general.writeObjects([item] + rest)
}

func cliPath(_ name: String) -> String? {
    findExecutable(name, in: cliSearchPath(home: config.home))
}

var recentFolders: [String] { UserDefaults.standard.stringArray(forKey: recentFoldersKey) ?? [] }

// The open threads of the other Macs linked to T3, from the last
// `t3-dispatch --list-threads`. The picker shows these at once and asks again
// in the background, so a slow or offline Mac never holds the panel up.
var linkedThreadCache: [OpenThread] = []

// Only t3-dispatch knows --list-threads: another command might take it for a prompt.
func refreshLinkedThreads(then done: @escaping () -> Void) {
    guard listsLinkedThreads(dispatchBin: config.dispatchBin) else { return }
    DispatchQueue.global().async {
        let (ok, out) = runDispatcher(executable: config.dispatchBin, arguments: listThreadsArguments,
                                      environment: config.environment, home: config.home)
        let found = ok ? linkedThreads(dispatchOutput: out) : []
        if !ok { NSLog("ShotPrompt: listing other Macs' threads failed: %@", out) }
        DispatchQueue.main.async {
            // A failed ask keeps the last list rather than dropping every other Mac.
            if ok { linkedThreadCache = found }
            done()
        }
    }
}

// T3's projects (when T3 is there) and the folders you sent to.
func allProjects() -> [Project] {
    mergeProjects(t3: loadProjects(databasePath: config.t3Database), recent: recentFolders)
}

// The folder dialog behind "Add project folder…", in the menu bar menu and
// the panel's popup: the folders you choose join the recent ones. Returns
// them, first chosen first; empty when you cancel.
func chooseProjectFolders() -> [String] {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = true
    panel.prompt = "Add"
    NSApp.activate(ignoringOtherApps: true)
    guard panel.runModal() == .OK else { return [] }
    let paths = panel.urls.map(\.path)
    var list = recentFolders
    for path in paths.reversed() { list = rememberFolder(path, in: list) }
    UserDefaults.standard.set(list, forKey: recentFoldersKey)
    return paths
}

func defaultFolder() -> String {
    startFolder(environment: config.cwdFromEnvironment, recent: recentFolders, home: config.home,
                lastTargetMinutes: lastTargetMinutes(UserDefaults.standard.object(forKey: lastTargetMinutesKey)))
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
        if settleShortcut(characters: event.charactersIgnoringModifiers, keyCode: event.keyCode,
                          command: m.contains(.command), shift: m.contains(.shift),
                          option: m.contains(.option), control: m.contains(.control)),
           onSettleKey?() == true {
            return true
        }
        if let name = editCommand(characters: event.charactersIgnoringModifiers, keyCode: event.keyCode,
                                  command: m.contains(.command), shift: m.contains(.shift),
                                  option: m.contains(.option), control: m.contains(.control)),
           let responder = firstResponder, responder.tryToPerform(Selector(name), with: self) {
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
// Reuse one borderless CaptureGlowPanel across captures to avoid ~10 ms window creation.
private var sharedGlowPanel: CaptureGlowPanel?
private func makeOrReuseGlowPanel(frame: NSRect, matching panel: NSPanel) -> CaptureGlowPanel {
    if let existing = sharedGlowPanel {
        if let parent = existing.parent { parent.removeChildWindow(existing) }
        existing.setFrame(frame, display: false)
        existing.level = panel.level
        existing.collectionBehavior = panel.collectionBehavior
        existing.alphaValue = 0
        return existing
    }
    let glow = CaptureGlowPanel(contentRect: frame,
                                styleMask: [.nonactivatingPanel, .borderless],
                                backing: .buffered, defer: false)
    glow.animationBehavior = .none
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
    sharedGlowPanel = glow
    return glow
}

@discardableResult
private func animateCapture(_ panel: NSPanel, visible: NSRect) -> () -> Void {
    let rest = panel.frame
    let glow = makeOrReuseGlowPanel(frame: rest.insetBy(dx: -28, dy: -28), matching: panel)
    panel.addChildWindow(glow, ordered: .below)

    // Bounce down instead when there isn't room above the capture.
    let direction: CGFloat = visible.maxY - rest.maxY >= 29 ? 1 : -1
    let start = CACurrentMediaTime()
    var stopped = false
    var timerRef: Timer?
    let stop: (Bool) -> Void = { [weak panel] restoreOrigin in
        guard !stopped else { return }
        stopped = true
        timerRef?.invalidate()
        timerRef = nil
        glow.alphaValue = 0
        if restoreOrigin, let panel, panel.isVisible, panel.frame.origin != rest.origin {
            panel.setFrameOrigin(rest.origin)
        }
        panel?.removeChildWindow(glow)
        glow.orderOut(nil)
    }
    let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak panel] _ in
        let t = CACurrentMediaTime() - start
        guard let panel, panel.isVisible, t < 1.6 else {
            stop(true)
            return
        }
        if t < 0.8 {
            let phase = t / 0.8
            let rise = max(0, 1 - pow((phase - 0.22) / 0.22, 2)) * 29
                + max(0, 1 - pow((phase - 0.61) / 0.17, 2)) * 12
                + max(0, 1 - pow((phase - 0.89) / 0.11, 2)) * 4
            panel.setFrameOrigin(NSPoint(x: rest.minX, y: rest.minY + direction * rise.rounded()))
        } else if panel.frame.origin != rest.origin {
            panel.setFrameOrigin(rest.origin)
        }
        glow.alphaValue = pow(sin(.pi * t / 0.8), 2)
    }
    timerRef = timer
    RunLoop.main.add(timer, forMode: .common)
    return { stop(false) }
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
    override func accessibilityPerformPress() -> Bool { onClick(); return true }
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
            layer?.borderColor = (focused ? NSColor.keyboardFocusIndicatorColor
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
        clip.frame = NSRect(x: 0, y: Self.dotsHeight + Self.gap, width: bounds.width,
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
        NSSize(width: NSView.noIntrinsicMetric,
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
        let h = Self.lineHeight, width = clip.bounds.width
        let ids = Set(new.map(\.id))
        let leaving = labels.filter { !ids.contains($0.key) }.map(\.value)
        for (id, _) in labels where !ids.contains(id) { labels[id] = nil }
        var moves: [(NSTextField, NSRect)] = []
        for (i, line) in new.enumerated() {
            let target = NSRect(x: 0, y: CGFloat(i) * h, width: width, height: h)
            let l = labels[line.id] ?? {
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
        NSAnimationContext.runAnimationGroup({ ctx in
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
        }, completionHandler: { leaving.forEach { $0.removeFromSuperview() } })
    }

    private func style(_ l: NSTextField, _ line: ToolLine) {
        let mark: String, color: NSColor
        var markColor: NSColor?
        switch line.state {
        case .running: mark = "›"; color = .labelColor
        case .done: mark = "✓"; color = .tertiaryLabelColor
        // A failed call stands out from the finished ones by its red mark.
        case .failed: mark = "✕"; color = .tertiaryLabelColor; markColor = .systemRed
        }
        // A tab stop lines the labels up, whatever the mark's width.
        let para = NSMutableParagraphStyle()
        para.tabStops = [NSTextTab(textAlignment: .left, location: 14)]
        para.lineBreakMode = .byTruncatingTail
        let text = NSMutableAttributedString(string: mark + "\t", attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: markColor ?? color,
            .paragraphStyle: para,
        ])
        text.append(NSAttributedString(string: line.label, attributes: [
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

    override class func scrollerWidth(for controlSize: NSControl.ControlSize,
                                      scrollerStyle: NSScroller.Style) -> CGFloat { 8 }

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

// A layer cornerRadius leaves the blur's square corners drawn as white; a
// mask image clips the material itself and the window shadow follows it. The
// corners are cap insets, so the mask stretches when the window resizes.
private var roundedMaskCache: [String: NSImage] = [:]
func roundedMask(size: NSSize, radius: CGFloat) -> NSImage {
    let key = "\(Int(size.width))x\(Int(size.height))-\(radius)"
    if let cached = roundedMaskCache[key] { return cached }
    let image = NSImage(size: size, flipped: false) { r in
        NSColor.black.setFill()
        NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
        return true
    }
    image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
    image.resizingMode = .stretch
    roundedMaskCache[key] = image
    return image
}

// The keys the status line names, drawn as keycaps.
let statusKeys: Set<String> = ["\u{21A9}", "\u{21E5}", "esc"]

// A key drawn as a keycap: its glyph in a small rounded box. The image draws
// at display time, so it follows light and dark mode.
private var keycapImageCache: [String: NSImage] = [:]
func keycap(_ glyph: String, beside font: NSFont) -> NSAttributedString {
    let image: NSImage
    if let cached = keycapImageCache[glyph] {
        image = cached
    } else {
        let glyphFont = NSFont.systemFont(ofSize: glyph.count > 1 ? 9 : 10, weight: .medium)
        let width = ceil(NSAttributedString(string: glyph, attributes: [.font: glyphFont]).size().width)
        let size = NSSize(width: max(16, width + 8), height: 14)
        let drawn = NSImage(size: size, flipped: false) { r in
            let box = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
            NSColor.labelColor.withAlphaComponent(0.1).setFill()
            box.fill()
            NSColor.labelColor.withAlphaComponent(0.28).setStroke()
            box.lineWidth = 0.5
            box.stroke()
            let text = NSAttributedString(string: glyph, attributes: [
                .font: glyphFont, .foregroundColor: NSColor.labelColor.withAlphaComponent(0.8)])
            let t = text.size()
            text.draw(at: NSPoint(x: (r.width - t.width) / 2, y: (r.height - t.height) / 2 + 0.5))
            return true
        }
        keycapImageCache[glyph] = drawn
        image = drawn
    }
    let pic = NSTextAttachment()
    pic.image = image
    pic.bounds = NSRect(x: 0, y: round((font.capHeight - image.size.height) / 2), width: image.size.width, height: image.size.height)
    return NSAttributedString(attachment: pic)
}

// An SF Symbol inline in a line of text, in one colour.
private var inlineSymbolCache: [String: NSImage] = [:]
func inlineSymbol(_ name: String, color: NSColor, beside font: NSFont, size: CGFloat? = nil,
                  weight: NSFont.Weight = .semibold) -> NSAttributedString {
    let pt = size ?? font.pointSize
    let key = "\(name)|\(pt)|\(weight.rawValue)|\(color.description)"
    let symbol: NSImage
    if let cached = inlineSymbolCache[key] {
        symbol = cached
    } else {
        guard let created = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pt, weight: weight)
                .applying(.init(paletteColors: [color]))) else { return NSAttributedString() }
        inlineSymbolCache[key] = created
        symbol = created
    }
    let pic = NSTextAttachment()
    pic.image = symbol
    pic.bounds = NSRect(x: 0, y: round((font.capHeight - symbol.size.height) / 2),
                        width: symbol.size.width, height: symbol.size.height)
    return NSAttributedString(attachment: pic)
}

enum StatusTone: Int { case normal, attention, error }

// The status line as shown. Core writes it as plain text ("↩ new thread ·
// ⇥ change", "T3 isn't running · ↩ retry"); here each named key becomes a
// keycap with its action after it ("New thread"), and a problem gets a
// coloured sign in front while its words stay in the normal text colour.
private var styledStatusCache: [String: NSAttributedString] = [:]
func styledStatus(_ text: String, tone: StatusTone, font: NSFont) -> NSAttributedString {
    let cacheKey = "\(tone.rawValue)|\(font.pointSize)|\(text)"
    if let cached = styledStatusCache[cacheKey] { return cached }
    let out = NSMutableAttributedString()
    let color: NSColor = tone == .normal ? .secondaryLabelColor : .labelColor
    let plain: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    switch tone {
    case .error: out.append(inlineSymbol("exclamationmark.triangle.fill", color: .systemRed, beside: font))
    case .attention: out.append(inlineSymbol("exclamationmark.circle.fill", color: .systemOrange, beside: font))
    case .normal: break
    }
    if tone != .normal { out.append(NSAttributedString(string: " ", attributes: plain)) }
    let parts = text.components(separatedBy: " \u{00B7} ")
    for (i, part) in parts.enumerated() {
        let words = part.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        if i > 0 {
            // A key after text gets a gap, not a dot: the keycap separates them.
            let next = words.first.map { statusKeys.contains($0) } ?? false
            out.append(NSAttributedString(string: next ? "   " : " \u{00B7} ", attributes: plain))
        }
        var capitalizeNext = false
        for (j, w) in words.enumerated() {
            if j > 0 { out.append(NSAttributedString(string: " ", attributes: plain)) }
            if statusKeys.contains(w) {
                out.append(keycap(w, beside: font))
                capitalizeNext = j == 0
                continue
            }
            // An action after its key, and the line's first word, start with a capital.
            let first = i == 0 && j == 0
            let shown = capitalizeNext || first ? w.prefix(1).uppercased() + w.dropFirst() : w
            capitalizeNext = false
            out.append(NSAttributedString(string: shown, attributes: plain))
        }
    }
    let para = NSMutableParagraphStyle()
    para.lineBreakMode = .byTruncatingTail
    out.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: out.length))
    if styledStatusCache.count >= 64 { styledStatusCache.removeAll(keepingCapacity: true) }
    styledStatusCache[cacheKey] = out
    return out
}

// The status as VoiceOver reads it: the keys by name.
func spokenStatus(_ text: String) -> String {
    text.replacingOccurrences(of: "\u{21A9}", with: "Return")
        .replacingOccurrences(of: "\u{21E5}", with: "Tab")
        .replacingOccurrences(of: "esc ", with: "Escape ")
}

// The destination selector's title. Core names it "+ project" for a new
// thread or "→ title · project" for an open one; here the sign becomes a
// folder or a speech bubble, the project is quieter than the thread, and a
// chevron says it opens a list.
func destinationTitle(_ label: String, font: NSFont, wraps: Bool = false) -> NSAttributedString {
    var text = label
    var symbol = "folder"
    var tint = NSColor.secondaryLabelColor
    if text.hasPrefix("\u{2192} ") {
        text.removeFirst(2)
        symbol = "bubble.left.fill"
        tint = .controlAccentColor
    } else if text.hasPrefix("+ ") {
        text.removeFirst(2)
    }
    let para = NSMutableParagraphStyle()
    para.alignment = wraps ? .left : .center
    para.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
    if wraps {
        para.firstLineHeadIndent = TargetChipMetrics.padding / 2
        para.headIndent = TargetChipMetrics.padding / 2
        para.tailIndent = -TargetChipMetrics.padding / 2
    }
    let main: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: para]
    let quiet: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: font.pointSize),
                                                 .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: para]
    let out = NSMutableAttributedString()
    out.append(inlineSymbol(symbol, color: tint, beside: font, size: font.pointSize - 1, weight: .regular))
    out.append(NSAttributedString(string: " ", attributes: main))
    if let dot = text.range(of: " \u{00B7} ", options: .backwards) {
        out.append(NSAttributedString(string: String(text[..<dot.lowerBound]), attributes: main))
        out.append(NSAttributedString(string: String(text[dot.lowerBound...]), attributes: quiet))
    } else {
        out.append(NSAttributedString(string: text, attributes: main))
    }
    out.append(NSAttributedString(string: "  ", attributes: main))
    out.append(inlineSymbol("chevron.up.chevron.down", color: .secondaryLabelColor, beside: font,
                            size: font.pointSize - 3, weight: .semibold))
    out.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: out.length))
    return out
}

// The panel's one button style: a small push button. The failure's action,
// Open in T3, Copy and Settle all use it.
func panelButtonStyle(_ b: NSButton) {
    b.isBordered = true
    b.bezelStyle = .push
    b.controlSize = .small
    b.font = .systemFont(ofSize: 11)
}

// The popup's list never takes the keys: they stay in the search field.
final class PopupTable: NSTableView {
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// Draws the selection in the accent colour although the table is not the
// first responder.
final class PopupRowView: NSTableRowView {
    static let reuseID = NSUserInterfaceItemIdentifier("PopupRowView")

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
    enum Kind: String {
        case header, itemWithDetail, itemPlain, addFolder
        var id: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier("PopupCell.\(rawValue)") }
    }

    private static let symbolConfig = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
    private static var iconCache: [String: NSImage] = [:]
    private static let headerTextHeight: CGFloat = {
        let f = NSTextField(labelWithString: "Ag"); f.font = .systemFont(ofSize: 11, weight: .semibold); return f.fittingSize.height
    }()
    private static let itemTextHeight: CGFloat = {
        let f = NSTextField(labelWithString: "Ag"); f.font = .systemFont(ofSize: 13, weight: .medium); return f.fittingSize.height
    }()
    private static let detailTextHeight: CGFloat = {
        let f = NSTextField(labelWithString: "Ag"); f.font = .systemFont(ofSize: 11); return f.fittingSize.height
    }()
    private static func cachedSymbol(_ name: String) -> NSImage? {
        if let img = iconCache[name] { return img }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        if let img { iconCache[name] = img }
        return img
    }
    static func warmSymbols() {
        for name in ["folder.badge.plus", "checkmark.circle", "moon.zzz", "desktopcomputer",
                     "bubble.left.and.bubble.right", "plus.circle"] {
            _ = cachedSymbol(name)
        }
    }

    private let kind: Kind
    private let title: NSTextField
    private let detail: NSTextField?
    private let icon: NSImageView?

    static func kind(for row: PopupRow) -> Kind {
        switch row {
        case .header: return .header
        case .item(let item): return item.detail.isEmpty ? .itemPlain : .itemWithDetail
        case .addFolder: return .addFolder
        }
    }

    init(kind: Kind) {
        self.kind = kind
        title = NSTextField(labelWithString: "")
        title.lineBreakMode = .byTruncatingTail
        switch kind {
        case .header:
            title.font = .systemFont(ofSize: 11, weight: .semibold)
            title.textColor = .secondaryLabelColor
            detail = nil
            icon = nil
        case .itemWithDetail:
            title.font = .systemFont(ofSize: 13, weight: .medium)
            let d = NSTextField(labelWithString: "")
            d.font = .systemFont(ofSize: 11)
            d.textColor = .secondaryLabelColor
            d.lineBreakMode = .byTruncatingTail
            detail = d
            let v = NSImageView()
            v.symbolConfiguration = Self.symbolConfig
            v.imageScaling = .scaleNone
            icon = v
        case .itemPlain:
            title.font = .systemFont(ofSize: 13, weight: .medium)
            detail = nil
            let v = NSImageView()
            v.symbolConfiguration = Self.symbolConfig
            v.imageScaling = .scaleNone
            icon = v
        case .addFolder:
            title.font = .systemFont(ofSize: 13, weight: .medium)
            title.textColor = .secondaryLabelColor
            detail = nil
            let v = NSImageView()
            v.symbolConfiguration = Self.symbolConfig
            v.imageScaling = .scaleNone
            v.image = Self.cachedSymbol("plus.circle")
            icon = v
        }
        super.init(frame: .zero)
        identifier = kind.id
        addSubview(title)
        textField = title
        if let i = icon {
            i.contentTintColor = .controlAccentColor
            addSubview(i)
            // As the cell's image view it turns white on the selected row, like the text.
            imageView = i
        }
        if let d = detail { addSubview(d) }
    }

    func configure(_ row: PopupRow) {
        switch row {
        case .header(let text):
            title.stringValue = text
            toolTip = nil
        case .item(let item):
            title.stringValue = item.title
            detail?.stringValue = item.detail
            let symbolName: String
            switch item.target {
            case .newThread: symbolName = "folder.badge.plus"
            case .thread:
                switch item.state {
                case .settled: symbolName = "checkmark.circle"
                case .snoozed: symbolName = "moon.zzz"
                case .active: symbolName = item.linked ? "desktopcomputer" : "bubble.left.and.bubble.right"
                }
            }
            icon?.image = Self.cachedSymbol(symbolName)
            toolTip = item.toolTip
        case .addFolder:
            title.stringValue = addFolderTitle
            toolTip = addFolderToolTip
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let h = bounds.height
        let x: CGFloat = icon == nil ? 18 : 48
        let width = max(0, bounds.width - x - 18)
        icon?.frame = NSRect(x: 17, y: (h - 22) / 2, width: 22, height: 22)
        let th = kind == .header ? Self.headerTextHeight : Self.itemTextHeight
        title.frame = NSRect(x: x, y: detail == nil ? (h - th) / 2 : h - th - 7, width: width, height: th)
        if let detail {
            detail.frame = NSRect(x: x, y: 7, width: width, height: Self.detailTextHeight)
        }
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            icon?.contentTintColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .controlAccentColor
        }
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
    var fullCatalogProvider: (() -> (catalog: [OpenThread], index: SearchIndex<OpenThread>)?)?
    private(set) var rows: [PopupRow] = []
    private var selected: Int?
    private var navigated = false
    private let spinner = NSProgressIndicator()
    var onSearch: ((String) -> Void)?
    var results: [OpenThread]?
    private var generation = 0
    private var pending = 0
    private var requests: [SearchRequest] = []
    private var catalog: [OpenThread]?
    private var catalogIndex: SearchIndex<OpenThread>?
    private var localHits: [OpenThread]?
    private var remoteHits: [OpenThread] = []

    func reset() {
        cancelSearch()
        search.stringValue = ""
        navigated = false
        results = nil
        localHits = nil
        remoteHits = []
        selected = nil
        rows = []
    }

    func destinationsChanged(current: SendTarget) {
        catalog = nil
        catalogIndex = nil
        if !search.stringValue.isEmpty { onSearch?(search.stringValue) }
        refresh(current: current)
    }

    func cancelSearch() {
        generation += 1
        requests.forEach { $0.cancel() }
        requests.removeAll()
        pending = 0
        spinner.stopAnimation(nil)
    }

    // Immediate local catalog search (active + snoozed + settled) on pre-built index;
    // coalesced async T3 message-body and linked-Mac search merges in without blocking selection.
    func searchT3(_ query: String, recent: [OpenThread]) {
        cancelSearch()
        let request = generation
        localHits = nil
        remoteHits = []
        results = nil
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }

        // Resolve full catalog (including settled) from warm cache if available, else search recent instantly.
        if catalog == nil, let pre = fullCatalogProvider?() {
            catalog = pre.catalog
            catalogIndex = pre.index
        }
        let linkedRecent = recent.filter { $0.environment != nil }
        if let all = catalog, !all.isEmpty {
            let instantLocal = Array(localSearchResults(query: term, catalog: all, ids: [], index: catalogIndex).prefix(50))
            let instantLinked = linkedRecent.isEmpty ? [] : Array(localSearchResults(query: term, catalog: linkedRecent, ids: []).prefix(20))
            let instant = instantLinked.isEmpty ? instantLocal : Array(combinedSearchResults(local: instantLocal, remote: instantLinked, query: term).prefix(50))
            localHits = instant
            results = instant
        }

        let live = (2...200).contains(term.unicodeScalars.count) && listsLinkedThreads(dispatchBin: config.dispatchBin)
        let needLocalCatalogLoad = catalog == nil
        guard live || needLocalCatalogLoad else { return }
        pending = (live ? 2 : 0) + (!live && needLocalCatalogLoad ? 1 : 0)
        spinner.startAnimation(nil)
        // Short coalesce window (15 ms) avoids spawning overlapping subprocesses on bursts
        // while keeping message-only / no-match search fast.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) { [weak self] in
            guard let self, self.generation == request else { return }
            let tasks = live ? [false, true] : [false]
            for linked in tasks {
                let cached = self.catalog
                let cachedIdx = self.catalogIndex
                let lookup = SearchRequest()
                self.requests.append(lookup)
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let args = (linked ? listThreadsArguments : []) + ["--search-threads=" + term]
                    let response = live ? runDispatcher(executable: config.dispatchBin, arguments: args,
                                                         environment: config.environment, home: config.home, search: lookup) : nil
                    let output = response?.ok == true ? response?.output ?? "" : ""
                    let hits: [OpenThread]
                    let loaded: [OpenThread]?
                    let loadedIdx: SearchIndex<OpenThread>?
                    if linked {
                        loaded = nil
                        loadedIdx = nil
                        hits = linkedThreads(dispatchOutput: output)
                    } else {
                        let ids = (try? JSONDecoder().decode([String].self, from: Data(output.utf8))) ?? []
                        let all: [OpenThread]
                        let idx: SearchIndex<OpenThread>?
                        if let cached {
                            all = cached
                            idx = cachedIdx
                        } else {
                            all = loadThreads(databasePath: config.t3Database, limit: -1, includeSettled: true)
                            idx = all.isEmpty ? nil : SearchIndex(all) { [$0.title, $0.project] }
                        }
                        loaded = all
                        loadedIdx = idx
                        if all.isEmpty {
                            hits = Array(localSearchResults(query: term, catalog: recent, ids: ids).prefix(50))
                        } else {
                            let localOnly = Array(localSearchResults(query: term, catalog: all, ids: ids, index: idx).prefix(50))
                            if linkedRecent.isEmpty {
                                hits = localOnly
                            } else {
                                let linkedHits = localSearchResults(query: term, catalog: linkedRecent, ids: [])
                                hits = Array(combinedSearchResults(local: localOnly, remote: linkedHits, query: term).prefix(50))
                            }
                        }
                    }
                    DispatchQueue.main.async {
                        guard let self, self.generation == request else { return }
                        self.pending -= 1
                        if self.pending == 0 { self.spinner.stopAnimation(nil) }
                        if linked {
                            self.remoteHits = hits
                        } else {
                            self.catalog = loaded
                            self.catalogIndex = loadedIdx
                            self.localHits = hits
                        }
                        // A faster peer must not displace the visible local matches.
                        guard let local = self.localHits else { return }
                        let merged = self.remoteHits.isEmpty ? local : combinedSearchResults(local: local, remote: self.remoteHits, query: term)
                        let changed = merged != self.results
                        self.results = merged
                        if changed || self.pending == 0 {
                            self.refresh(current: nil)
                        }
                    }
                }
            }
        }
    }

    override init() {
        let width = PanelMetrics.width, height: CGFloat = 200
        window = PromptPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                             styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        window.animationBehavior = .none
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
        let rowsChanged = rows != self.rows
        self.rows = rows
        self.selected = selected
        if rowsChanged || table.numberOfRows != rows.count {
            table.reloadData()
            onResize()
        }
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
        let keep = navigated ? popupTarget(rows, at: selected) : nil
        let folder = navigated && popupChoice(rows, at: selected) == .addFolder
        // Return must not silently pick a provisional match during a search.
        let selection = folder ? r.lastIndex(of: .addFolder) :
            popupSelection(r, current: keep ?? (search.stringValue.isEmpty ? current : nil))
        let provisional = pending > 0 && localHits?.isEmpty != false
        show(r, selected: provisional && !navigated ? nil : selection)
    }

    // Typing filters the rows and selects the first match.
    func controlTextDidChange(_ obj: Notification) {
        navigated = false
        onSearch?(search.stringValue)
        refresh(current: nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch popupCommand(NSStringFromSelector(selector)) {
        case .up:
            navigated = true
            selected = movedSelection(rows, from: selected, by: -1)
            select()
        case .down:
            navigated = true
            selected = movedSelection(rows, from: selected, by: 1)
            select()
        case .pick:
            if let c = popupChoice(rows, at: selected) { onPick(c) }
        case .close:
            onClose()
        case .none:
            return false
        }
        return true
    }

    @objc private func rowClicked() {
        if let c = popupChoice(rows, at: table.clickedRow) { onPick(c) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = rows[row]
        let kind = PopupCell.kind(for: item)
        let cell = (tableView.makeView(withIdentifier: kind.id, owner: nil) as? PopupCell) ?? PopupCell(kind: kind)
        cell.configure(item)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rv = (tableView.makeView(withIdentifier: PopupRowView.reuseID, owner: nil) as? PopupRowView) ?? PopupRowView()
        rv.identifier = PopupRowView.reuseID
        return rv
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        PopupMetrics.height(of: rows[row])
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        popupChoice(rows, at: row) != nil
    }
}

final class Controller: NSObject, NSTextViewDelegate, NSPopoverDelegate {
    private let watchers = config.captureDirs.map { CaptureWatcher(directory: $0) }
    private var iconAnchor = NSRect.zero
    private var icon: PromptPanel?
    private var panel: PromptPanel?
    private var field: PromptTextView?
    private var scroll: NSScrollView?
    private var clipObservers: [NSObjectProtocol] = []
    private var thumbnail: ThumbView?
    private var status: NSTextField?
    private var gear: NSButton?
    private weak var sendButton: NSButton?
    private weak var divider: NSBox?
    private weak var modelBar: ModelBar?

    @objc private func sendClicked() {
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
    private var threads: [OpenThread] = []
    // This Mac's part of `threads`, kept to merge the other Macs' in when they arrive.
    private var localThreads: [OpenThread] = []
    // Small copies of the captures on screen, decoded off the main thread.
    private var thumbs: [URL: NSImage] = [:]
    // Pixel sizes read from 24-byte PNG headers for instant aspect layout before decode lands.
    private var thumbSizes: [URL: CGSize] = [:]
    private let thumbQueue = DispatchQueue(label: "ShotPrompt.thumbs", qos: .userInteractive)
    // The picker's projects and threads, read while the icon shows, so the
    // panel opens without waiting on T3's database.
    private var prefetched: (app: Target, projects: [Project], threads: [OpenThread])?
    private var prefetchGen = 0
    private var panelGen = 0
    private var entries: [PickerEntry] = []
    private var cachedFullCatalog: [OpenThread] = []
    private var cachedFullIndex: SearchIndex<OpenThread>?
    private var cachedThreadIndex: SearchIndex<OpenThread>?
    private var cachedEntryIndex: SearchIndex<PickerEntry>?
    private var warmIconShell: IconShell?
    private var iconGlowStop: (() -> Void)?
    private var warmPopup: TargetPopup?
    private var spareComposeShell: ComposeShell?
    private var pendingResetShell: ComposeShell?
    private var activeComposeShell: ComposeShell?
    private var isExpanding = false
    private var lastHadText = false
    private var lastFade: Fade?
    private var lastSendApp: Target?
    private static let gearIcon = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")!
    private static let sendIcon = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: "Send prompt")!
    private static let copyIcon = NSImage(systemSymbolName: "doc.on.doc.fill", accessibilityDescription: "Copy to clipboard")!
    private static let badgeIcon = NSImage(systemSymbolName: "bubble.left.fill", accessibilityDescription: nil)
    // Where Enter sends; retarget() works it out from what you picked and
    // the project the captured window belongs to.
    private var target: SendTarget = .newThread(root: defaultFolder())
    private var picked: SendTarget? {
        didSet {
            if let hit = searchPick, picked != .thread(id: hit.id) {
                searchPick = nil
                threads = mergedThreads(local: localThreads, linked: linkedThreadCache)
                cachedThreadIndex = nil
            }
        }
    }
    private var detectedRoot: String?
    // Where the last send went. It outlives the panel, in memory only.
    private var lastTarget: LastTarget?
    // A send into an open thread worked: "✓ Added to" shows until the timer closes the panel.
    private var noticeTimer: Timer?
    private var sent = false
    // The search popup Tab or a chip click opens, and when it last lost the keys.
    private var popup: TargetPopup?
    private var popupObserver: NSObjectProtocol?
    private var popupMoveObserver: NSObjectProtocol?
    private var popupClosedAt: Date?
    private var menuOpen = false
    private var menuObservers: [NSObjectProtocol] = []
    private var image: URL?
    private var idleTimer: Timer?
    private var keyMonitor: Any?
    private var fnMonitor: Any?
    // Dictation: Fn is down, a dictation app has the microphone (checked
    // by micTimer), and when either was last seen.
    private var fnHeld = false
    private var micLive = false
    private var micTimer: Timer?
    private var dictationEndedAt: Date?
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
    private var lastAppObserver: NSObjectProtocol?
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
    private struct MirrorState {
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
    private var mirror: MirrorState?
    // Bumped when a turn ends or the panel closes, so a late poll is dropped.
    private var mirrorGen = 0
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
    private var openTurns: Set<Int> = []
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

    func start() {
        for watcher in watchers {
            watcher.onCapture = { [weak self] url in trace("file written"); self?.decodeThenShow(url) }
            // A folder that is missing, or that macOS keeps from this app, is skipped.
            do { try watcher.start() } catch { NSLog("ShotPrompt: cannot watch %@", watcher.directory.path) }
        }
        lastApp = NSWorkspace.shared.frontmostApplication.flatMap { Self.bystander($0) ? nil : $0 }
        if let a = lastApp { appHistory = [(a, .distantPast)] }
        lastAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  !Self.bystander(app) else { return }
            guard let self else { return }
            self.lastApp = app
            self.appHistory = Array((self.appHistory + [(app, Date())]).suffix(appHistoryLimit))
        }
        settingsObserver = NotificationCenter.default.addObserver(
            forName: settingsChangedNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.refreshContext() }
        // At launch, not on the first capture: warm pre-built reusable UI shells,
        // CoreAudio driver, and background SQLite + search index caches.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.warmUpShells()
            // The first CoreAudio query loads its driver (60-100 ms); the
            // dictation check would otherwise pay that 0.5 s after the first icon.
            _ = Self.dictationMicLive()
            self.warmCatalogInBackground()
        }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] e in
            guard let self else { return }
            let point = NSEvent.mouseLocation
            if e.type == .leftMouseDown { self.mouseDown = point; return }
            if let down = self.mouseDown, hypot(point.x - down.x, point.y - down.y) >= 2 {
                self.drag = (down, point, Date())
            }
        }
    }

    private func warmCatalogInBackground() {
        let app = currentTarget()
        if app == .command, listsLinkedThreads(dispatchBin: config.dispatchBin) {
            ModelBar.warmCache(for: defaultFolder())
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            if app.usesProject { _ = allProjects() }
            guard app.addsToThreads else { return }
            let full = loadThreads(databasePath: config.t3Database, limit: -1, includeSettled: true)
            let idx = full.isEmpty ? nil : SearchIndex(full) { [$0.title, $0.project] }
            // Also warm active-2000 slice in the SQLite cache from the already-loaded full catalog.
            _ = loadThreads(databasePath: config.t3Database)
            DispatchQueue.main.async {
                guard let self else { return }
                self.cachedFullCatalog = full
                self.cachedFullIndex = idx
            }
        }
    }

    // Shows the icon immediately without waiting on 25 ms PNG zlib decompression;
    // decodes the thumbnail off the main thread and swaps it in-place once ready.
    private func decodeThenShow(_ url: URL) {
        if let px = pixelSize(of: url) { thumbSizes[url] = px }
        show(url)
        // Skip decoding if the capture was ignored or pasted directly into T3.
        guard image == url || extraImages.contains(url) else { return }
        thumbQueue.async { [weak self] in
            let cg = captureThumbnail(of: url)
            DispatchQueue.main.async {
                guard let self else { return }
                if let cg {
                    let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    self.thumbs[url] = img
                    if self.image == url {
                        if self.icon != nil {
                            self.warmIconShell?.imageView.layer?.contents = img
                        }
                        if let tv = self.thumbnail {
                            tv.image = img
                        }
                    } else if self.extraImages.contains(url) {
                        self.layoutChips()
                    }
                }
                // Only the captures still on screen keep theirs.
                self.thumbs = self.thumbs.filter { $0.key == self.image || self.extraImages.contains($0.key) }
                self.thumbSizes = self.thumbSizes.filter { $0.key == self.image || self.extraImages.contains($0.key) }
            }
        }
    }

    // The capture's small copy: decoded already, else nil while async decode is in flight.
    private func thumb(_ url: URL) -> NSImage? {
        thumbs[url]
    }

    // Reads the picker's projects and threads in the background while the icon shows.
    private func prefetchPicker() {
        prefetchGen += 1
        prefetched = nil
        let gen = prefetchGen, app = currentTarget()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let projects = app.usesProject ? allProjects() : []
            let threads = pickerThreads(app: app) { loadThreads(databasePath: config.t3Database) }
            let full = app.addsToThreads ? loadThreads(databasePath: config.t3Database, limit: -1, includeSettled: true) : []
            let needsRebuild: Bool = DispatchQueue.main.sync {
                guard let self else { return false }
                return full != self.cachedFullCatalog || self.cachedFullIndex == nil
            }
            let fullIndex = (needsRebuild && !full.isEmpty) ? SearchIndex(full) { [$0.title, $0.project] } : nil
            DispatchQueue.main.async {
                guard let self, gen == self.prefetchGen else { return }
                trace("prefetch arrived")
                self.prefetched = (app, projects, threads)
                if needsRebuild {
                    self.cachedFullCatalog = full
                    self.cachedFullIndex = fullIndex
                }
            }
        }
    }

    // Pre-build reusable IconShell, ComposeShell, CaptureGlowPanel, and TargetPopup once at launch
    // so first capture, first expand, and first picker open pay zero window/text-system setup.
    private func warmUpShells() {
        PopupCell.warmSymbols()
        if warmIconShell == nil {
            let iconShell = buildIconShell()
            warmIconShell = iconShell
            _ = makeOrReuseGlowPanel(frame: NSRect(x: -10000, y: -10000, width: iconSize + 56, height: iconSize + 56),
                                     matching: iconShell.panel)
        }
        if spareComposeShell == nil {
            let shell = buildComposeShell()
            shell.panel.alphaValue = 0
            shell.panel.keyable = false
            shell.panel.setFrameOrigin(NSPoint(x: -10000, y: -10000))
            shell.field.string = "warm"
            _ = shell.field.inputContext
            shell.field.layoutManager?.ensureLayout(for: shell.field.textContainer!)
            let sf = shell.status.font!
            _ = styledStatus(targetHint(hasPicker: true, app: .command, target: .newThread(root: "/")), tone: .normal, font: sf)
            _ = styledStatus(targetHint(hasPicker: true, app: .command, target: .thread(id: "w")), tone: .normal, font: sf)
            _ = styledStatus("Launching…", tone: .normal, font: sf)
            _ = styledStatus("Sending…", tone: .normal, font: sf)
            shell.status.attributedStringValue = styledStatus(targetHint(hasPicker: true), tone: .normal, font: sf)
            _ = destinationTitle("→ warm · proj", font: shell.chip.font!)
            shell.chip.attributedTitle = destinationTitle("+ warm", font: shell.chip.font!)
            shell.content.layoutSubtreeIfNeeded()
            shell.panel.orderFrontRegardless()
            shell.panel.displayIfNeeded()
            shell.panel.orderOut(nil)
            shell.field.string = ""
            shell.panel.alphaValue = 1
            shell.panel.keyable = true
            spareComposeShell = shell
        }
        if warmPopup == nil {
            let pop = TargetPopup()
            pop.window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
            pop.window.alphaValue = 0
            pop.window.keyable = false
            let warmRows = popupRows(
                threads: [OpenThread(id: "w1", title: "Warm thread", project: "proj", updatedAt: Date())],
                entries: pickerEntries(projects: [Project(title: "Warm project", root: "/tmp")], defaultRoot: "/tmp"),
                detectedRoot: nil, current: .newThread(root: "/tmp"), query: "", now: Date())
            pop.show(warmRows, selected: 1)
            pop.window.orderFrontRegardless()
            pop.window.displayIfNeeded()
            pop.window.orderOut(nil)
            pop.window.alphaValue = 1
            pop.window.keyable = true
            pop.reset()
            warmPopup = pop
        }
    }

    private static func bystander(_ app: NSRunningApplication) -> Bool {
        isBystander(bundleID: app.bundleIdentifier,
                    isSelf: app.processIdentifier == ProcessInfo.processInfo.processIdentifier)
    }

    private var hasText: Bool { !(field?.string.isEmpty ?? true) }

    private func show(_ url: URL) {
        trace("show start")
        defer { trace("show end"); if tracing { DispatchQueue.main.async { trace("show runloop free") } } }
        captures += 1
        // Compute capture region once and reuse across moment, showIcon, and readContext.
        let dragRect = dragRegion(of: url)
        let region = captureRect(attribute: extendedAttribute(screenCaptureRectAttribute, of: url)) ?? dragRect
        // A drag that made this capture dates it; macOS may save it seconds later.
        let dragged = dragRect != nil ? drag?.at : nil
        let moment = captureMoment(fileCreated: creationDate(url), mouseUp: dragged, now: Date())
        // The app in front when the capture was taken, not when its file came.
        let app = appInFront(at: moment, history: appHistory)
            ?? capturedApp(front: NSWorkspace.shared.frontmostApplication, previous: lastApp,
                           isBystander: Self.bystander)
        let toT3 = pastesIntoT3(enabled: UserDefaults.standard.bool(forKey: pasteIntoT3Key),
                                capturedBundleID: app?.bundleIdentifier)
        // A new capture while typing joins the prompt's screenshots. While a
        // send is running, the sent screenshots stay.
        switch captureAction(hasText: hasText && !sent, editable: field?.isEditable ?? true,
                             count: mirrorCaptureCount(mirroring: mirror != nil, extra: extraImages.count),
                             pasteIntoT3: toT3, mirroring: mirrorTakesInput(mirroring: mirror != nil, noticeShowing: sent)) {
        case .ignore:
            return
        case .addImage:
            extraImages.append(url)
            layoutChips()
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
            paste(url, into: app!)
        case .showIcon:
            showIcon(url, region: region)
            readContext(app, image: url, region: region)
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
        guard let d = drag, let pixels = thumbSizes[url] ?? pixelSize(of: url), let primary = NSScreen.screens.first else { return nil }
        let screen = NSScreen.screens.first { $0.frame.contains(d.up) } ?? primary
        return ShotPromptCore.captureRegion(down: d.down, up: d.up, upAge: Date().timeIntervalSince(d.at),
                                            imagePixels: pixels, scale: screen.backingScaleFactor)
            .map { topLeft($0, primaryHeight: primary.frame.height) }
    }

    // Reads the captured window off the main thread (Accessibility calls can
    // take a moment), then shows its chips and picks its project. A newer
    // capture makes the result stale. An excluded app is not read at all.
    private func readContext(_ app: NSRunningApplication?, image: URL, region: CGRect? = nil) {
        contextReads += 1
        let read = contextReads
        window = nil; serverFolder = nil; context = CaptureContext(); removedKinds = []
        let settings = ContextSettings(value: { UserDefaults.standard.object(forKey: $0) })
        autoProject = settings.autoProject
        if panel != nil { applyContext() }
        guard let app, !settings.excludes(app.bundleIdentifier) else { return }
        let resolvedRegion = region ?? captureRegion(of: image)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var w = Self.readWindow(app, settings: settings)
            if settings.element, let r = resolvedRegion { w.element = Self.element(at: center(r), in: app) }
            if settings.windowShot, CGPreflightScreenCaptureAccess() {
                w.windowShot = Self.windowShot(of: app, region: resolvedRegion, capture: image)
            }
            let server = settings.autoProject ? Self.serverFolder(w) : nil
            trace("context read done")
            DispatchQueue.main.async {
                guard let self, read == self.contextReads else { return Self.discard(w.windowShot) }
                trace("context applied start"); defer { trace("context applied end") }
                self.window = w
                self.serverFolder = server
                self.refreshContext()
            }
        }
    }

    // The app, and through Accessibility its focused window's title and
    // AXDocument (a browser's page address, a document app's file), else the
    // address of the page in its web area (Electron apps). Safari shows its
    // address to neither. Without the Accessibility grant, only the app.
    private static func readWindow(_ app: NSRunningApplication, settings: ContextSettings) -> WindowInfo {
        var w = WindowInfo(appName: app.localizedName, bundleID: app.bundleIdentifier)
        guard settings.needsAccessibility, AXIsProcessTrusted() else { return w }
        let a = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(a, 0.5)
        guard let focused = axValue(a, kAXFocusedWindowAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return w }
        let win = focused as! AXUIElement
        w.title = axValue(win, kAXTitleAttribute) as? String
        w.document = axValue(win, kAXDocumentAttribute) as? String
        if cleanURL(w.document, keepQuery: true) == nil {
            w.webURL = webAreaURL(in: win)
        }
        return w
    }

    // The element under a point, with its ancestors, when it belongs to the
    // captured app (and not, say, the icon this app shows over the capture).
    private static func element(at point: CGPoint, in app: NSRunningApplication) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        var hit: AXUIElement?
        var pid: pid_t = 0
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              let first = hit, AXUIElementGetPid(first, &pid) == .success, pid == app.processIdentifier
        else { return nil }
        var nodes: [ElementInfo] = []
        var node: AXUIElement? = first
        while let e = node, nodes.count < 8 {
            nodes.append(ElementInfo(
                role: axValue(e, kAXRoleAttribute) as? String, subrole: axValue(e, kAXSubroleAttribute) as? String,
                title: axValue(e, kAXTitleAttribute) as? String, label: axValue(e, kAXDescriptionAttribute) as? String,
                value: axValue(e, kAXValueAttribute) as? String, domID: axValue(e, "AXDOMIdentifier") as? String,
                classes: axValue(e, "AXDOMClassList") as? [String] ?? []))
            node = axValue(e, kAXParentAttribute).flatMap {
                CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil
            }
        }
        return describeElement(nodes)
    }

    // The captured app's window as an image, through `screencapture -l`
    // (Screen Recording), with the capture outlined when its place is known.
    // Nil when the capture already is the whole window.
    private static func windowShot(of app: NSRunningApplication, region: CGRect?, capture: URL) -> URL? {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let windows = info.compactMap { w -> ListedWindow? in
            guard let id = w[kCGWindowNumber as String] as? Int, let pid = w[kCGWindowOwnerPID as String] as? Int32,
                  let bounds = (w[kCGWindowBounds as String] as? NSDictionary)
                    .flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }) else { return nil }
            return ListedWindow(id: id, pid: pid, layer: w[kCGWindowLayer as String] as? Int ?? 0, bounds: bounds)
        }
        guard let win = pickWindow(windows, pid: app.processIdentifier, at: region.map(center)) else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ShotPrompt-window")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("window-\(UUID().uuidString).png")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", String(win.id), out.path]
        do { try task.run() } catch { return nil }
        task.waitUntilExit()
        guard task.terminationStatus == 0, let shot = pixelSize(of: out) else { discard(out); return nil }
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
    private static func webAreaURL(in window: AXUIElement) -> String? {
        var queue = ArraySlice([window])
        var visited = 0
        let deadline = Date().addingTimeInterval(webAreaSearchSeconds)
        while let e = queue.popFirst(), visited < webAreaSearchLimit, Date() < deadline {
            visited += 1
            if axValue(e, kAXRoleAttribute) as? String == "AXWebArea", let u = axValue(e, "AXURL") {
                return (u as? URL)?.absoluteString ?? u as? String
            }
            queue.append(contentsOf: axValue(e, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        }
        return nil
    }

    // The folder of the server behind a localhost page, through lsof.
    private static func serverFolder(_ w: WindowInfo) -> String? {
        guard let port = localPort(w.document) ?? localPort(w.webURL),
              let pid = lsofField(lsof(["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fp"]), "p") else { return nil }
        return lsofField(lsof(["-a", "-p", pid, "-d", "cwd", "-Fn"]), "n")
    }

    private static func lsof(_ arguments: [String]) -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    // Shows the context in the open panel and lets the window pick the project.
    private func applyContext() {
        layoutChips()
        detectedRoot = autoProject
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
        let minutes = lastTargetMinutes(UserDefaults.standard.object(forKey: lastTargetMinutesKey))
        let remembered = rememberedTarget(lastTarget, minutes: minutes, now: Date(), threads: threads, entries: entries)
        target = resolveTarget(picked: picked, remembered: remembered, detectedRoot: detectedRoot,
                               entries: entries, defaultRoot: defaultFolder())
        guard let b = chip else { return }
        modelBar?.update(for: target)
        let c = targetChip(target, threads: threads, entries: entries, app: app ?? .command)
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
        if !isExpanding { layoutStatus() }
    }

    // One removable chip per piece of context, between the prompt and the
    // status row. The prompt moves up to make room.
    private func layoutChips() {
        guard let content = panel?.contentView, scroll != nil else { return }
        let items = contextChips(context)
        if items.isEmpty && extraImages.isEmpty && chipViews.isEmpty && chipsHeight == 0 {
            return
        }
        chipViews.forEach { $0.removeFromSuperview() }
        chipViews = items.map { chip in
            let b = ChipButton(title: "", target: self, action: #selector(removeChip(_:)))
            b.isBordered = false
            b.contentTintColor = .labelColor
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            // A symbol for its kind in front, so two chips never look alike.
            let title = NSMutableAttributedString()
            if let symbol = NSImage(systemSymbolName: chip.kind.symbolName, accessibilityDescription: chip.kind.noun)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .regular)) {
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
            b.toolTip = "\(chip.noun): \(chip.detail)\nSent with the prompt. Click (or Shift+Tab, then Delete) to leave it out."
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
            let small = self.thumb(url)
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
            title.append(NSAttributedString(string: " Capture \(n)", attributes: [.font: NSFont.systemFont(ofSize: 11)]))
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
        let layout = chipLayout(widths: chipViews.map(\.chipWidth),
                                x: PanelMetrics.inputX(mirroring: mirror != nil), maxX: PanelMetrics.width - 12)
        let bottom = mirror == nil ? PanelMetrics.composeBottom : PanelMetrics.bottom
        for (b, f) in zip(chipViews, layout.frames) {
            b.frame = NSRect(x: f.minX, y: bottom - 10 + destRow + layout.height - f.maxY,
                             width: f.width, height: f.height)
            content.addSubview(b)
        }
        chipsHeight = layout.height
        // Rebuilt while a send is in flight (the prompt is locked): what is
        // being sent can't be removed, whatever path rebuilt the chips.
        if field?.isEditable == false { chipViews.forEach { $0.isEnabled = false } }
        if !isExpanding { fitPrompt() }
    }

    // A capture at a readable size, under its chip or the thumbnail. A
    // capture chip's preview has its own Remove button.
    private var preview: NSPopover?
    @objc private func previewImage(_ sender: NSButton) {
        guard extraImages.indices.contains(sender.tag) else { return }
        let tag = sender.tag
        showPreview(extraImages[tag], from: sender) { [weak self] in self?.removeExtra(at: tag) }
    }

    // The "Whole window" chip shows its image; Remove there leaves it out.
    @objc private func previewWindowShot(_ sender: NSButton) {
        guard let url = context.windowShot else { return }
        showPreview(url, from: sender) { [weak self, weak sender] in
            guard let self, let sender else { return }
            self.removeChip(sender)
        }
    }

    @objc private func previewMain() {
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
        let maxW: CGFloat = 360, maxH: CGFloat = 240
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
        pop.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
    }

    @objc private func removeFromPreview(_ sender: NSButton) {
        let remove = previewRemove
        previewRemove = nil
        previewOrigin = nil
        preview?.close()
        remove?()
        refocus()
    }

    private func removeExtra(at index: Int) {
        guard extraImages.indices.contains(index) else { return }
        extraImages.remove(at: index)
        layoutChips()
        releaseNote()
    }

    func popoverDidClose(_ notification: Notification) {
        // An older preview closing after a newer one opened changes nothing.
        guard (notification.object as? NSPopover) === preview else { return }
        preview = nil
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
        guard extraImages.indices.contains(sender.tag) else { return }
        let focused = focusedChipIndex(sender)
        extraImages.remove(at: sender.tag)
        layoutChips()
        releaseNote()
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
        if mirror == nil { armIdle() }
        switch key {
        case .remove where event.keyCode == 49: previewMain()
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
        guard let raw = sender.identifier?.rawValue else { return }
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
        let menu = settingsMenu.newMenu()
        menuObservers += holdOpen(while: menu)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    // Builds the context from the window as read with the settings as they are
    // now, not as they were at the capture: a change in either menu, even
    // while the read was still running, shows in the chips and in what Enter sends.
    private func refreshContext() {
        let settings = ContextSettings(value: { UserDefaults.standard.object(forKey: $0) })
        autoProject = settings.autoProject
        if let w = window {
            context = removedKinds.reduce(buildContext(w, settings: settings)) { $0.removing($1) }
        }
        // The start folder follows the remembered-target setting, so the
        // popup's first project and the start target follow a change to it.
        if panel != nil {
            entries = pickerEntries(projects: projects, defaultRoot: defaultFolder())
            cachedEntryIndex = nil
        }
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
        let deadline = Date().addingTimeInterval(pasteWaitSeconds)
        let capture = captures
        func attempt() {
            // A newer capture took over the screen, as it does from an icon.
            guard capture == captures else { return }
            if app.isActive, let composer = Self.composer(in: t3) {
                AXUIElementSetAttributeValue(composer, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                // The focus reaches T3's page a moment after it is set. The
                // clipboard is set right before Cmd+V, so each paste sends its own image.
                DispatchQueue.main.asyncAfter(deadline: .now() + pastePollSeconds) {
                    if breaksLineBeforePaste(text: Self.axValue(composer, kAXValueAttribute) as? String,
                                             caret: Self.caret(in: composer)) {
                        Self.key(kVK_Return, flags: .maskShift, to: app)
                    }
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setData(png, forType: .png)
                    Self.key(kVK_ANSI_V, flags: .maskCommand, to: app)
                }
                return
            }
            guard Date() < deadline else {
                NSLog("ShotPrompt: T3 shows no chat to paste into")
                return showIcon(url)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + pastePollSeconds) { attempt() }
        }
        attempt()
    }

    private static func axValue(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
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
                isComposer(role: axValue(e, kAXRoleAttribute) as? String,
                           classes: axValue(e, "AXDOMClassList") as? [String] ?? [])
            },
            isFocused: { axValue($0, kAXFocusedAttribute) as? Bool == true })
    }

    // Where the caret sits in the composer, or nil when T3 does not say.
    private static func caret(in composer: AXUIElement) -> Int? {
        guard let value = axValue(composer, kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        return AXValueGetValue(value as! AXValue, .cfRange, &range) ? range.location : nil
    }

    // A key press (Shift+Enter, Cmd+V), posted to T3 itself so it cannot land in another app.
    // Posts a key the icon took to the app in front. Needs Accessibility;
    // without it the shortcut only removes the icon, as before.
    private static func forward(_ event: NSEvent) {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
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

    // Reusable icon panel shell built once at launch and recycled across captures.
    private struct IconShell {
        let panel: PromptPanel
        let imageView: NSView
        let click: ClickView
    }

    private func buildIconShell() -> IconShell {
        let size = iconSize
        let p = PromptPanel(
            contentRect: NSRect(x: -10000, y: -10000, width: size, height: size),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered, defer: false)
        p.animationBehavior = .none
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
        badge.image = Self.badgeIcon
        badge.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            .applying(.init(paletteColors: [.controlAccentColor]))
        disc.addSubview(badge)
        content.addSubview(disc)
        let click = ClickView(frame: content.bounds)
        click.toolTip = "Type or click to ask about this capture"
        click.setAccessibilityElement(true)
        click.setAccessibilityRole(.button)
        click.setAccessibilityLabel("Ask about this capture")
        click.onClick = { [weak self] in self?.expand() }
        content.addSubview(click)
        return IconShell(panel: p, imageView: iv, click: click)
    }

    // The icon at the top-left corner of a new capture.
    private func showIcon(_ url: URL, region: CGRect? = nil) {
        dismiss()
        image = url
        let shell = warmIconShell ?? {
            let s = buildIconShell()
            warmIconShell = s
            return s
        }()
        let p = shell.panel
        shell.imageView.layer?.contents = thumb(url)

        let mouse = NSEvent.mouseLocation
        // The capture's region, back in screen coordinates (topLeft flips both ways).
        let resolvedRegion = region ?? captureRegion(of: url)
        let capture = NSScreen.screens.first.flatMap { primary in
            resolvedRegion.map { topLeft($0, primaryHeight: primary.frame.height) }
        }
        // The screen with the capture's corner; when the corner is in a gap between
        // screens, the one with the mouse, where the capture ended.
        let corner = capture.map { CGPoint(x: $0.minX, y: $0.maxY - 1) }
        let screen = corner.flatMap { c in NSScreen.screens.first { $0.frame.contains(c) } }
            ?? NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main!
        p.setFrameOrigin(iconOrigin(capture: capture, mouse: mouse, visible: screen.visibleFrame))

        iconAnchor = p.frame
        icon = p
        p.orderFrontRegardless()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            iconGlowStop = animateCapture(p, visible: screen.visibleFrame)
        }
        // With "Type on the icon" off, the keys stay with your app.
        let typeToOpen = typeToOpenSetting(UserDefaults.standard.object(forKey: typeToOpenKey))
        if typeToOpen { p.makeKey() }
        shell.click.toolTip = typeToOpen ? "Type or click to ask about this capture" : "Click to ask about this capture"

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // Esc on a capture preview closes only the preview.
            if let pop = self.preview, event.keyCode == 53 {
                pop.close()
                return nil
            }
            let w = event.window
            // Keys typed fast after the first one were queued for the icon,
            // which the first key just closed: they belong in the new prompt.
            if let f = self.field, let stale = w as? PromptPanel, stale !== self.panel, stale !== self.icon,
               stale !== self.popup?.window, self.popup == nil, !self.menuOpen,
               event.modifierFlags.intersection([.command, .control]).isEmpty {
                f.keyDown(with: event)
                return nil
            }
            let ours = !self.menuOpen && w != nil
                && (w === self.panel || w === self.icon || w === self.popup?.window)
            switch keyAction(isOurs: ours, isEscape: event.keyCode == 53,
                             commandOrControl: !event.modifierFlags.intersection([.command, .control]).isEmpty,
                             onIcon: w === self.icon, popupOpen: self.popup != nil) {
            case .pass:
                return event
            case .dismiss:
                let onIcon = w === self.icon
                self.dismiss()
                // A Cmd or Ctrl shortcut on the icon was meant for the app in
                // front (Cmd+V after Shottr copied the capture): pass it on.
                if onIcon, event.keyCode != 53 { Self.forward(event) }
                return nil
            case .expandAndType:
                trace("key on icon")
                self.expand()
                self.field?.keyDown(with: event)
                trace("panel shown with key")
                if tracing { DispatchQueue.main.async { trace("panel runloop free") } }
                return nil
            case .closePopup:
                self.closePopup(refocus: true)
                return nil
            }
        }
        fnMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self, !self.menuOpen else { return event }
            switch fnAction(keyCode: event.keyCode, fnDown: event.modifierFlags.contains(.function),
                            onIcon: self.icon != nil,
                            typeToOpen: typeToOpenSetting(UserDefaults.standard.object(forKey: typeToOpenKey))) {
            case .none: break
            case .expandAndHold:
                self.expand()
                self.fnHeld = true
            case .hold:
                self.fnHeld = true
            case .release:
                self.fnHeld = false; self.dictationEndedAt = Date()
                if !self.hasText { self.armIdle(dictationGraceSeconds) }
            }
            return event
        }
        micTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.micLive = Self.dictationMicLive()
            guard self.micLive else { return }
            self.dictationEndedAt = Date()
            if expandsForDictation(micLive: true, onIcon: self.icon != nil,
                                   typeToOpen: typeToOpenSetting(UserDefaults.standard.object(forKey: typeToOpenKey))) {
                self.expand()
            }
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            switch activationAction(
                activatedPID: app?.processIdentifier, activatedBundleID: app?.bundleIdentifier,
                ownPID: ProcessInfo.processInfo.processIdentifier,
                returnToPID: self.returnTo?.processIdentifier,
                panelOpen: self.panel != nil, iconOpen: self.icon != nil,
                iconTimeLeft: self.idleTimer?.fireDate.timeIntervalSinceNow ?? 0,
                dictating: self.dictating) {
            case .none: break
            case .clearReturn: self.returnTo = nil
            case .dismissIfEmpty:
                self.closePopup(refocus: false)
                self.dismissIfEmpty()
            case .shortenIcon(let seconds): self.armIdle(seconds)
            }
        }
        armIdle(iconSeconds)
        prefetchPicker()
        // Ensure a warm compose shell is ready if a previous reply mirror consumed it.
        if spareComposeShell == nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.icon === p, self.spareComposeShell == nil else { return }
                trace("spare start"); defer { trace("spare end") }
                self.spareComposeShell = self.buildComposeShell()
            }
        }
    }

    // Complete pre-built compose panel reused across captures so expand() avoids
    // allocating NSWindow, NSTextView/NSLayoutManager, ModelBar, buttons, and observers.
    private final class ComposeShell {
        let panel: PromptPanel
        let content: PanelSurface
        let thumbnail: ThumbView
        let scroll: NSScrollView
        let clip: TopClipView
        let field: PromptTextView
        let gear: NSButton
        let divider: NSBox
        let modelBar: ModelBar
        let sendButton: FirstMouseButton
        let status: NSTextField
        let chip: NSButton
        var clipObservers: [NSObjectProtocol]

        init(panel: PromptPanel, content: PanelSurface, thumbnail: ThumbView, scroll: NSScrollView,
             clip: TopClipView, field: PromptTextView, gear: NSButton, divider: NSBox,
             modelBar: ModelBar, sendButton: FirstMouseButton, status: NSTextField, chip: NSButton,
             clipObservers: [NSObjectProtocol]) {
            self.panel = panel; self.content = content; self.thumbnail = thumbnail
            self.scroll = scroll; self.clip = clip; self.field = field
            self.gear = gear; self.divider = divider; self.modelBar = modelBar
            self.sendButton = sendButton; self.status = status; self.chip = chip
            self.clipObservers = clipObservers
        }

        deinit {
            clipObservers.forEach(NotificationCenter.default.removeObserver)
        }
    }

    private func buildComposeShell() -> ComposeShell {
        let width = PanelMetrics.width, thumb = PanelMetrics.thumb
        let p = PromptPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: PanelMetrics.minHeight),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered, defer: false)
        p.animationBehavior = .none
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

        let iv = ThumbView(frame: NSRect(x: 14, y: PanelMetrics.minHeight - thumb - 12, width: thumb, height: thumb))
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.autoresizingMask = [.minYMargin]
        iv.toolTip = "Click to see the capture"
        iv.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(previewMain)))
        iv.setAccessibilityElement(true)
        iv.setAccessibilityRole(.button)
        iv.setAccessibilityLabel("Capture 1, always sent. Space to show")
        iv.onPress = { [weak self] in self?.previewMain() }
        iv.onKey = { [weak self, weak iv] key, event in
            guard let self, let iv else { return }
            self.stopKeyed(iv, key, event)
        }
        content.addSubview(iv)
        iv.frameCapture(radius: 6)

        let x = PanelMetrics.inputX(mirroring: false), w = width - x - 12
        let sv = NSScrollView(frame: NSRect(x: x, y: PanelMetrics.composeBottom, width: w, height: 18))
        sv.drawsBackground = false
        sv.borderType = .noBorder
        sv.autohidesScrollers = true
        sv.automaticallyAdjustsContentInsets = false
        sv.verticalScroller = ThinScroller()
        let clip = TopClipView()
        clip.drawsBackground = false
        sv.contentView = clip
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
        let observers = [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: clip, queue: .main) { [weak self] _ in
                self?.updateFade()
            }
        }

        let gear = NSButton(image: Self.gearIcon, target: self, action: #selector(openSettings(_:)))
        gear.isBordered = false
        gear.refusesFirstResponder = true
        gear.contentTintColor = .secondaryLabelColor
        gear.frame = NSRect(x: 10, y: 11, width: 24, height: 24)
        gear.toolTip = "What each capture sends, and other settings"
        content.addSubview(gear)

        let line = NSBox(frame: NSRect(x: 14, y: PanelMetrics.footerHeight, width: width - 28, height: 1))
        line.boxType = .separator
        content.addSubview(line)

        let bar = ModelBar(width: width)
        bar.present = { [weak self] menu, sender in
            guard let self else { return }
            let observers = self.holdOpen(while: menu)
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 3), in: sender)
            observers.forEach { NotificationCenter.default.removeObserver($0) }
        }
        content.addSubview(bar)

        let button = FirstMouseButton(image: Self.sendIcon, target: self, action: #selector(sendClicked))
        button.isBordered = false
        button.imageScaling = .scaleProportionallyUpOrDown
        button.symbolConfiguration = .init(pointSize: 26, weight: .medium)
        let size = PanelMetrics.sendSize
        button.frame = NSRect(x: width - size - 12, y: 8, width: size, height: size)
        button.toolTip = "Send prompt (Return)"
        button.setAccessibilityLabel("Send prompt")
        content.addSubview(button)

        let s = NSTextField(labelWithString: "")
        s.frame = NSRect(x: 40, y: 15, width: w - 20, height: 16)
        s.font = .systemFont(ofSize: 11)
        s.textColor = .secondaryLabelColor
        s.lineBreakMode = .byTruncatingTail
        content.addSubview(s)

        let b = NSButton(title: "", target: self, action: #selector(chipClicked))
        b.isBordered = false
        b.wantsLayer = true
        b.layer?.cornerRadius = 6
        b.font = .systemFont(ofSize: 11, weight: .medium)
        b.lineBreakMode = .byTruncatingTail
        b.refusesFirstResponder = true
        content.addSubview(b)

        return ComposeShell(panel: p, content: content, thumbnail: iv, scroll: sv, clip: clip, field: f,
                            gear: gear, divider: line, modelBar: bar, sendButton: button, status: s, chip: b,
                            clipObservers: observers)
    }

    private func resetComposeShell(_ shell: ComposeShell) {
        let width = PanelMetrics.width
        let x = PanelMetrics.inputX(mirroring: false), w = width - x - 12
        shell.panel.keyable = true
        shell.panel.animationBehavior = .none
        shell.panel.onMouseDown = nil
        shell.panel.onSettleKey = nil
        shell.panel.setFrame(NSRect(x: -10000, y: -10000, width: width, height: PanelMetrics.minHeight), display: false)
        shell.thumbnail.image = nil
        shell.field.string = ""
        shell.field.isEditable = true
        shell.field.placeholder = "Ask about this capture"
        shell.field.font = .systemFont(ofSize: 16)
        shell.scroll.hasVerticalScroller = false
        shell.clip.pinTop = true
        shell.scroll.frame = NSRect(x: x, y: PanelMetrics.composeBottom, width: w, height: 18)
        shell.gear.isHidden = false
        shell.sendButton.isHidden = false
        shell.divider.isHidden = false
        shell.divider.frame.origin.y = PanelMetrics.footerHeight
        shell.modelBar.hide()
        shell.status.isHidden = false
        shell.status.toolTip = nil
        shell.status.maximumNumberOfLines = 1
        shell.status.cell?.wraps = false
        shell.status.cell?.lineBreakMode = .byTruncatingTail
        shell.status.frame = NSRect(x: 40, y: 15, width: w - 20, height: 16)
        shell.chip.isHidden = false
        shell.chip.isEnabled = true
        shell.chip.cell?.wraps = false
        shell.chip.cell?.lineBreakMode = .byTruncatingTail
        lastFade = nil
        lastHadText = false
    }

    // Opens the prompt panel where the icon was.
    private func expand() {
        guard let i = icon, let url = image else { return }
        let anchor = iconAnchor
        iconGlowStop?()
        iconGlowStop = nil
        i.orderOut(nil)
        icon = nil
        panelGen += 1
        let gen = panelGen
        let thumb = PanelMetrics.thumb
        let shell: ComposeShell
        if let spare = spareComposeShell {
            spareComposeShell = nil
            shell = spare
        } else if let pending = pendingResetShell {
            pendingResetShell = nil
            resetComposeShell(pending)
            shell = pending
        } else {
            shell = buildComposeShell()
        }
        activeComposeShell = shell
        let p = shell.panel, iv = shell.thumbnail, sv = shell.scroll, f = shell.field
        let gear = shell.gear, line = shell.divider, button = shell.sendButton, s = shell.status

        trace("expand window built")
        let picture = self.thumb(url)
        let imgSize = picture?.size ?? thumbSizes[url] ?? .zero
        iv.frame = thumbFrame(image: imgSize,
                              in: NSRect(x: 14, y: p.frame.height - thumb - 12, width: thumb, height: thumb), alignTop: true)
        iv.image = picture
        trace("expand thumb built")

        let app = currentTarget()
        self.app = app
        if let pre = prefetched, pre.app == app {
            projects = pre.projects
            localThreads = pre.threads
            // Read while the icon showed, up to 20 s ago: read again behind the open panel.
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let projects = app.usesProject ? allProjects() : []
                let threads = pickerThreads(app: app) { loadThreads(databasePath: config.t3Database) }
                DispatchQueue.main.async { self?.pickerDataArrived(projects: projects, threads: threads, for: gen) }
            }
        } else {
            projects = app.usesProject ? allProjects() : []
            localThreads = pickerThreads(app: app) { loadThreads(databasePath: config.t3Database) }
        }
        prefetchGen += 1
        prefetched = nil
        threads = app.addsToThreads ? mergedThreads(local: localThreads, linked: linkedThreadCache) : []
        entries = pickerEntries(projects: projects, defaultRoot: defaultFolder())
        cachedThreadIndex = nil
        cachedEntryIndex = nil
        if app.addsToThreads {
            refreshLinkedThreads { [weak self] in self?.linkedThreadsArrived(for: gen) }
        }
        trace("expand data loaded")
        let hasPicker = app.usesProject
        divider = line

        if app == .command, listsLinkedThreads(dispatchBin: config.dispatchBin) {
            modelBar = shell.modelBar
        } else {
            shell.modelBar.hide()
            modelBar = nil
        }

        if lastSendApp != app {
            lastSendApp = app
            let label = app == .clipboard ? "Copy to clipboard" : "Send prompt"
            button.image = app == .clipboard ? Self.copyIcon : Self.sendIcon
            button.toolTip = label + " (Return)"
            button.setAccessibilityLabel(label)
        }
        sendButton = button

        shell.chip.isHidden = !hasPicker
        let c: NSButton? = hasPicker ? shell.chip : nil

        let screen = i.screen ?? NSScreen.main!
        panel = p; field = f; scroll = sv; thumbnail = iv; status = s; chip = c; self.gear = gear
        panelTarget = p.frame.height

        // Coalesce context chips, retarget, status layout, and prompt fit into a single pass.
        isExpanding = true
        updateSendButton()
        setStatus(targetHint(hasPicker: hasPicker, app: app))
        applyContext()
        layoutStatus()
        fitPrompt()
        isExpanding = false
        let finalOrigin = panelOrigin(iconFrame: anchor, panelHeight: panelTarget, visible: screen.visibleFrame)
        p.setFrame(NSRect(origin: finalOrigin, size: NSSize(width: PanelMetrics.width, height: panelTarget)), display: false)
        trace("expand laid out")
        p.orderFrontRegardless()
        p.makeKey()
        p.makeFirstResponder(f)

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
    @objc private func chipClicked() {
        if chipClickToggles(closedAt: popupClosedAt, now: Date()) { togglePopup() }
    }

    // The other Macs' threads came back: add them to the picker, unless the
    // panel closed or turned into a reply since.
    private func linkedThreadsArrived(for gen: Int) {
        guard panelGen == gen, panel != nil, mirror == nil else { return }
        threads = mergedThreads(local: localThreads, linked: linkedThreadCache)
        cachedThreadIndex = nil
        // A remembered thread on another Mac can only be found now.
        retainSearchPick()
        if picked == nil { retarget() }
        popup?.destinationsChanged(current: target)
    }

    // The picker's data, read again after the panel opened on what was read
    // while the icon showed. Ignored if the panel closed or became a reply.
    private func pickerDataArrived(projects new: [Project], threads local: [OpenThread], for gen: Int) {
        guard panelGen == gen, panel != nil, mirror == nil, let app else { return }
        guard new != projects || local != localThreads else { return }
        projects = new
        localThreads = local
        threads = app.addsToThreads ? mergedThreads(local: localThreads, linked: linkedThreadCache) : []
        entries = pickerEntries(projects: projects, defaultRoot: defaultFolder())
        cachedThreadIndex = nil
        cachedEntryIndex = nil
        retainSearchPick()
        if picked == nil { retarget() }
        popup?.destinationsChanged(current: target)
    }

    private func threadSearchIndex() -> SearchIndex<OpenThread> {
        if let idx = cachedThreadIndex { return idx }
        let idx = SearchIndex(threads) { [$0.title, $0.project] }
        cachedThreadIndex = idx
        return idx
    }

    private func entrySearchIndex() -> SearchIndex<PickerEntry> {
        if let idx = cachedEntryIndex { return idx }
        let idx = SearchIndex(entries) { [$0.name, ($0.root as NSString).lastPathComponent] }
        cachedEntryIndex = idx
        return idx
    }

    private func openPopup() {
        guard let p = panel, chip != nil, let f = field, f.isEditable, let app else { return }
        idleTimer?.invalidate()
        let pop = warmPopup ?? {
            let created = TargetPopup()
            warmPopup = created
            return created
        }()
        pop.reset()
        pop.fullCatalogProvider = { [weak self] in
            guard let self, !self.cachedFullCatalog.isEmpty, let idx = self.cachedFullIndex else { return nil }
            return (self.cachedFullCatalog, idx)
        }
        if app.addsToThreads {
            pop.onSearch = { [weak self, weak pop] query in
                guard let self else { return }
                pop?.searchT3(query, recent: self.threads)
            }
        } else {
            pop.onSearch = nil
        }
        pop.rowsFor = { [weak self, weak pop] query in
            guard let self else { return [] }
            let blank = query.allSatisfy(\.isWhitespace)
            return popupRows(
                threads: self.threads, entries: self.entries, detectedRoot: self.detectedRoot,
                current: self.target, query: query, now: Date(), app: app, results: pop?.results,
                threadIndex: (!blank && pop?.results == nil) ? self.threadSearchIndex() : nil,
                entryIndex: blank ? nil : self.entrySearchIndex())
        }
        pop.search.placeholderString = popupPlaceholder(app: app)
        pop.onPick = { [weak self] choice in
            switch choice {
            case .target(let t): self?.pick(t)
            case .addFolder: self?.addFolder()
            }
        }
        pop.onClose = { [weak self] in self?.closePopup(refocus: true) }
        pop.onResize = { [weak self] in self?.placePopup() }
        let rows = pop.rowsFor("")
        // Before the popup takes the keys: the panel's resign-key observer
        // fires at once, and dismissIfEmpty() must see the popup by then.
        popup = pop
        pop.show(rows, selected: popupSelection(rows, current: target))
        pop.window.order(.above, relativeTo: p.windowNumber)
        pop.window.makeKey()
        pop.window.makeFirstResponder(pop.search)
        popupMoveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: p, queue: .main
        ) { [weak self] _ in self?.placePopup() }
        popupObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: pop.window, queue: .main
        ) { [weak self] _ in self?.popupLostKey() }
    }

    // Under the panel (or above it near the bottom of the screen), as tall as
    // its rows. `panelFrame` is where the panel is going, when it is animating.
    private func placePopup(panelFrame: CGRect? = nil) {
        guard let pop = popup, let p = panel else { return }
        let visible = (p.screen ?? NSScreen.main!).visibleFrame
        let frame = panelFrame ?? p.frame
        let room = max(visible.maxY - frame.maxY, frame.minY - visible.minY) - PopupMetrics.gap - 8
        let height = min(popupHeight(pop.rows), max(160, room))
        let targetFrame = popupFrame(panel: frame, height: height, visible: visible)
        if pop.window.frame != targetFrame {
            pop.window.setFrame(targetFrame, display: false)
        }
    }

    private func closePopup(refocus again: Bool) {
        guard let pop = popup else { return }
        if let o = popupObserver { NotificationCenter.default.removeObserver(o) }
        popupObserver = nil
        if let m = popupMoveObserver { NotificationCenter.default.removeObserver(m) }
        popupMoveObserver = nil
        pop.cancelSearch()
        pop.window.orderOut(nil)
        popup = nil
        if again { refocus() }
        if !hasText { armIdle() }
    }

    // You clicked somewhere else: the popup goes, and the panel too when it
    // is empty and did not get the keys.
    private func popupLostKey() {
        popupClosedAt = Date()
        closePopup(refocus: false)
        DispatchQueue.main.async { [weak self] in
            guard let self, let p = self.panel, self.popup == nil, !p.isKeyWindow else { return }
            self.dismissIfEmpty()
        }
    }

    // A search-only thread must survive late project and linked-Mac refreshes
    // so dispatch still has its correct title and environment.
    private var searchPick: OpenThread?
    private func retainSearchPick() {
        if let t = searchPick, !threads.contains(where: { $0.id == t.id }) { threads.append(t) }
    }

    private func pick(_ choice: SendTarget) {
        picked = choice
        if case .thread(let id) = choice, let hit = popup?.results?.first(where: { $0.id == id }) {
            searchPick = hit
            retainSearchPick()
        }
        // Close popup before retarget() so fitPrompt() never resizes/redraws a closing popup.
        closePopup(refocus: true)
        if let s = status, statusTone == .error {
            showFailureAction(nil)
            setStatus(targetHint(hasPicker: true, app: app ?? .command, target: choice))
            s.toolTip = nil
        }
        retarget()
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
        let gen = panelGen
        let front = NSWorkspace.shared.frontmostApplication
        let back = appToReturnTo(frontmostPID: front?.processIdentifier,
                                 ownPID: ProcessInfo.processInfo.processIdentifier) == nil ? nil : front
        menuOpen = true
        idleTimer?.invalidate()
        let added = chooseProjectFolders()
        // A newer capture may have replaced the panel meanwhile: it is left as
        // it is, but still gets the front handed back.
        if panelGen == gen, panel != nil {
            projects = allProjects()
            entries = pickerEntries(projects: projects, defaultRoot: defaultFolder())
            cachedEntryIndex = nil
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
        let gen = panelGen
        let hadPanel = panel != nil
        var done = false
        let finish = { [weak self] in
            guard let self, !done else { return }
            done = true
            if let o = self.handBackObserver { NotificationCenter.default.removeObserver(o) }
            self.handBackObserver = nil
            // A newer capture replaced the panel meanwhile: it has its own state.
            guard self.panelGen == gen else { return }
            self.menuOpen = false
            guard hadPanel, self.panel != nil else { return }
            self.refocus()
            if !self.hasText { self.armIdle() }
        }
        menuOpen = true
        guard let app, NSApp.isActive else { returnTo = nil; return finish() }
        returnTo = app
        // A key panel loses the keys while its app is still giving up the
        // front, so the panel takes them once ShotPrompt has stepped back.
        handBackObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { _ in finish() }
        if !app.activate() { returnTo = nil; return finish() }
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
        let l = targetLayout(containerWidth: available,
                             labelWidth: b.attributedTitle.size().width,
                             hintMinX: s.frame.minX,
                             hintWidth: cell.cellSize.width + extra)
        b.frame = l.chipFrame
        var cachedOthers: [ChipName]?
        func lazyOthers(of t: OpenThread) -> [ChipName] {
            if let c = cachedOthers { return c }
            let computed = otherNames(of: t)
            cachedOthers = computed
            return computed
        }
        if case .thread(let id) = target, let t = threads.first(where: { $0.id == id }),
           (b.cell?.cellSize.width ?? .infinity) + 6 > b.frame.width {
            fitThreadChip(b, thread: t, others: lazyOthers(of: t))
        }
        // A thread chip down to its project: "· ↩ retry" goes first (the
        // button and Enter still retry), so the thread's title comes back.
        let retry = " \u{00B7} \u{21A9} retry"
        if case .thread = target, b.cell.map({ $0.cellSize.width + 6 > b.frame.width }) == true,
           statusText.hasSuffix(retry) {
            setStatus(String(statusText.dropLast(retry.count)), tone: statusTone)
            return layoutStatus(trimmed: true)
        }
        // The destination outranks the hint: a thread chip keeps a short title
        // and its whole project, and the hint (or failure text) is cut instead.
        var hintWidth = l.hintWidth
        if case .thread(let id) = target, let t = threads.first(where: { $0.id == id }), let bc = b.cell,
           bc.cellSize.width + 6 > b.frame.width {
            let keep = b.attributedTitle
            let others = lazyOthers(of: t)
            b.attributedTitle = destinationTitle(minThreadChipLabel(title: t.title, project: t.project, others: others),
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
                fitThreadChip(b, thread: t, others: others)
            }
        }
        // No short label tells this thread apart in the room left: the
        // destination takes its own row above the status, whole and wrapped,
        // and the status keeps the full width for the error and its button.
        var row: CGFloat = modelBar.flatMap { $0.isHidden ? nil : $0.frame.height } ?? 0
        if case .thread(let id) = target, let t = threads.first(where: { $0.id == id }), let bc = b.cell,
           bc.cellSize.width + 6 > b.frame.width, let content = s.superview {
            // Lined up with the prompt and the context chips above it.
            let x = PanelMetrics.inputX(mirroring: false)
            let w = content.bounds.width - 12 - x
            // Wrapped, with the selector's own padding on both sides.
            b.attributedTitle = destinationTitle("\u{2192} \(t.title) \u{00B7} \(t.project)", font: chipFont, wraps: true)
            bc.wraps = true
            bc.lineBreakMode = .byWordWrapping
            let h = max(ceil(bc.cellSize(forBounds: NSRect(x: 0, y: 0, width: w, height: 400)).height) + 4,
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
        chipViews.forEach { $0.frame.origin.y += delta }
        divider?.frame.origin.y = PanelMetrics.footerHeight + row
        if !isExpanding { fitPrompt() }
    }

    private func otherNames(of t: OpenThread) -> [ChipName] {
        threads.filter { $0.id != t.id }.map { ChipName(title: $0.title, project: $0.project) }
    }

    // The chip's whole label; a shrunk thread chip shows a shorter one.
    private var chipFullTitle: NSAttributedString?
    private var chipFont: NSFont { chip?.font ?? .systemFont(ofSize: 11, weight: .medium) }
    // A shrunk thread chip keeps its project: the title is cut, not the end.
    private func fitThreadChip(_ b: NSButton, thread t: OpenThread, others: [ChipName]) {
        guard b.attributedTitle.length > 0 else { return }
        // The button's own cell says what fits, insets included.
        let label = fitThreadChipLabel(title: t.title, project: t.project, others: others) {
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
        dictationHolds(active: fnHeld || micLive || NSEvent.modifierFlags.contains(.function),
                       endedAt: dictationEndedAt, now: Date())
    }

    // Whether a dictation app (Wispr Flow) is recording from the microphone.
    // Core Audio lists each process using audio; no permission is needed.
    private static func dictationMicLive() -> Bool {
        func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var list = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &size) == noErr, size > 0 else { return false }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &list, 0, nil, &size, &processes) == noErr else { return false }
        return processes.contains { process in
            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            var runningAddress = address(kAudioProcessPropertyIsRunningInput)
            guard AudioObjectGetPropertyData(process, &runningAddress, 0, nil, &runningSize, &running) == noErr,
                  running != 0 else { return false }
            var bundle: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var bundleAddress = address(kAudioProcessPropertyBundleID)
            // A process without a bundle ID leaves it nil, which is no dictation app.
            _ = AudioObjectGetPropertyData(process, &bundleAddress, 0, nil, &bundleSize, &bundle)
            return isDictationApp(bundleID: bundle?.takeRetainedValue() as String?)
        }
    }

    private func dismissIfEmpty() {
        // The panel resigns key when the popup takes the keys.
        guard emptyPanelCloses(hasText: hasText, menuOpen: menuOpen, popupOpen: popup != nil, sent: sent,
                               mirroring: mirror != nil) else { return }
        // Still dictating: look again later instead of closing.
        if dictating { return armIdle() }
        dismiss()
    }

    func textDidChange(_ notification: Notification) {
        trace("text change start"); defer { trace("text change end") }
        // Typing after a failed follow-up brings the reply's own status back.
        releaseNote()
        idleTimer?.invalidate()
        let empty = !hasText
        if empty { armIdle() }
        // Only force full text view redraw when placeholder visibility toggles.
        if lastHadText != !empty {
            lastHadText = !empty
            field?.needsDisplay = true
            updateSendButton()
        } else if sendButton?.isEnabled != (field?.isEditable == true && sendablePrompt(field?.string ?? "") != nil) {
            updateSendButton()
        }
        fitPrompt()
    }

    // Grow the prompt (and the panel, downward from its top edge) to fit the text.
    private func fitPrompt() {
        guard let p = panel, let f = field, let sv = scroll,
              let lm = f.layoutManager, let tc = f.textContainer, let font = f.font else { return }
        // Measure at full width only when a vertical scroller was previously shown.
        if sv.hasVerticalScroller {
            sv.hasVerticalScroller = false
            sv.tile()
        }
        lm.ensureLayout(for: tc)
        let fit = ShotPromptCore.fitPrompt(usedHeight: lm.usedRect(for: tc).height,
                                           lineHeight: lm.defaultLineHeight(for: font),
                                           maxLines: maxPromptLines, chips: chipsHeight,
                                           destinationRow: destRow)
        // A scroller only past the cap, so it does not flash on each new line.
        if sv.hasVerticalScroller != fit.scrolls {
            sv.hasVerticalScroller = fit.scrolls
        }
        (sv.contentView as? TopClipView)?.pinTop = !fit.scrolls
        let x = PanelMetrics.inputX(mirroring: mirror != nil)
        var newScrollFrame = NSRect(x: x, y: fit.promptY,
                                    width: PanelMetrics.width - x - 12, height: fit.height)
        var height = fit.panelHeight
        if mirror != nil, let box = followUpBox {
            // The follow-up sits in a visible field, the prompt inset inside it.
            let inset = MirrorMetrics.fieldInset
            let newBox = NSRect(x: x, y: PanelMetrics.bottom + chipsHeight, width: PanelMetrics.width - x - 12,
                                height: fit.height + 2 * inset)
            if box.frame != newBox { box.frame = newBox }
            newScrollFrame = newBox.insetBy(dx: 8, dy: inset)
        }
        if sv.frame != newScrollFrame { sv.frame = newScrollFrame }
        if mirror != nil {
            let m = fitMirror(replyContent: replyScroll?.documentView?.frame.height ?? 0, promptHeight: fit.height,
                              chips: chipsHeight, visibleHeight: (p.screen ?? NSScreen.main!).visibleFrame.height)
            height = m.panelHeight
            replyScroll?.frame = NSRect(x: 12, y: m.replyY, width: PanelMetrics.width - 24, height: m.replyHeight)
            replyScroll?.hasVerticalScroller = m.scrolls
        }
        if panelTarget != height {
            panelTarget = height
            if !isExpanding {
                let frame = grownFrame(p.frame, height: height, visible: p.screen?.visibleFrame)
                placePopup(panelFrame: frame)
                if p.isVisible {
                    // The thumbnail keeps to the top edge by autoresizing.
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.12
                        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        p.animator().setFrame(frame, display: false)
                    } completionHandler: {
                        f.scrollRangeToVisible(f.selectedRange())
                    }
                } else {
                    p.setFrame(frame, display: false)
                }
            }
        }
        if fit.scrolls { f.scrollRangeToVisible(f.selectedRange()) }
        updateFade()
    }

    private func updateFade() {
        guard let sv = scroll, let f = field,
              let mask = sv.contentView.layer?.mask as? CAGradientLayer else { return }
        let fd = fade(visible: sv.contentView.bounds, documentHeight: f.frame.height,
                      scrolls: sv.hasVerticalScroller)
        let bounds = sv.contentView.layer?.bounds ?? .zero
        if fd == lastFade && mask.frame == bounds { return }
        lastFade = fd
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.frame = bounds
        mask.colors = [fd.top ? NSColor.clear : NSColor.black, NSColor.black, NSColor.black,
                       fd.bottom ? NSColor.clear : NSColor.black].map(\.cgColor)
        mask.locations = [0, NSNumber(value: fd.edge), NSNumber(value: 1 - fd.edge), 1]
        CATransaction.commit()
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch textCommand(NSStringFromSelector(selector), hasPicker: chip != nil, mirroring: mirror != nil) {
        case .send: send(shift: NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false)
        case .dismiss: dismiss()
        case .openPicker: togglePopup()
        case .focusChips: focusChips()
        case .none: return false
        }
        return true
    }

    private func send(shift: Bool) {
        trace("send start")
        guard let url = image, let f = field else { return }
        guard f.isEditable, !settling, let typed = sendablePrompt(f.string) else { return }
        let gen = panelGen
        // A follow-up in a reply panel carries what you typed and the captures added since.
        let payload = followupPayload(typed: typed, context: context,
                                      images: [url] + [context.windowShot].compactMap { $0 },
                                      extra: extraImages, mirroring: mirror != nil)
        let prompt = payload.prompt, images = payload.images
        let sentTo = target
        let app = self.app ?? currentTarget()
        let started = Date()
        // A thread on another Mac: its reply is in that Mac's database, not this one's.
        let otherMac = threadEnvironment(sentTo, threads: threads)
        let mirrors = otherMac == nil
            && mirrorsReply(setting: mirrorRepliesSetting(UserDefaults.standard.object(forKey: mirrorRepliesKey)),
                            shift: shift, app: app)
        let (cwd, thread) = sendArguments(sentTo, app: app, defaultRoot: defaultFolder())
        let modelChoice = modelBar?.choice

        // Queue local dispatch handoff immediately on a high-priority thread so
        // posix_spawn runs in parallel with main-thread UI status updates.
        DispatchQueue.global(qos: .userInitiated).async {
            let (ok, out) = Self.deliver(app, prompt: prompt, images: images, cwd: cwd, thread: thread,
                                         threadEnvironment: otherMac?.id, modelChoice: modelChoice)
            trace("deliver done ok=\(ok)")
            DispatchQueue.main.async {
                if ok {
                    if app.usesProject { self.lastTarget = LastTarget(target: sentTo, at: Date()) }
                } else {
                    NSLog("ShotPrompt dispatch failed: %@", out)
                }
                // Esc during the send closed this panel, and a newer capture
                // may be on screen: leave it alone.
                guard self.panelGen == gen, self.panel != nil else { return }
                if let m = mirrorStart(ok: ok, output: out, target: sentTo, mirrors: mirrors) {
                    var toThread = false
                    if case .thread = sentTo { toThread = true }
                    self.startMirror(m, typed: typed, prompt: prompt, started: started, toThread: toThread, sentTo: sentTo)
                    return
                }
                if ok {
                    if case .thread(let id) = sentTo {
                        // A late poll of the reply must not write over the notice.
                        if self.mirror != nil { self.mirrorGen += 1 }
                        var text = "✓ Added to thread"
                        var whole: String?
                        // Measure the thread's name once in the status line's font width.
                        if let t = self.threads.first(where: { $0.id == id }),
                           let s = self.status, let content = s.superview {
                            let font = s.font ?? NSFont.systemFont(ofSize: 11)
                            let room = self.noticeRoom(s, in: content)
                            let name = threadName(t, threads: self.threads) {
                                NSAttributedString(string: "✓ Added to " + $0, attributes: [.font: font]).size().width <= room
                            }
                            text = "✓ Added to " + name
                            whole = "Added to \(t.title) \u{00B7} \(t.project)" + (t.environment.map { " on \($0.label)" } ?? "")
                        }
                        self.showNotice(text, toolTip: whole)
                    } else {
                        // The thread or terminal is already open; vanish at once, no fade.
                        self.panel?.animationBehavior = .none
                        self.dismiss()
                    }
                    return
                }
                let t3Installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: t3BundleID) != nil
                let failure = sendFailure(output: out, t3Installed: t3Installed)
                self.followUpSending = false
                self.statusNoted = self.mirror != nil
                self.actedSinceNote = false
                f.isEditable = true
                self.updateSendButton()
                self.modelBar?.enabled = true
                self.chip?.isEnabled = true
                self.chipViews.forEach { $0.isEnabled = true }
                self.status?.toolTip = out
                self.setStatus(failure.message, tone: .error)
                self.showFailureAction(failure, output: out)
                self.layoutStatus()
                // Settle comes back with the reply's own buttons.
                if let v = self.mirrorView { self.applyStatus(v) }
                self.fitMirrorStatus()
            }
        }

        followUpSending = mirror != nil
        statusNoted = false
        actedSinceNote = false
        if mirror != nil { settleButton?.isHidden = true }
        f.isEditable = false
        updateSendButton()
        modelBar?.enabled = false
        chip?.isEnabled = false
        chipViews.forEach { $0.isEnabled = false }
        if failButton != nil {
            failButton?.removeFromSuperview()
            failButton = nil
            failureAction = nil
            failureOutput = nil
            failureText = nil
        }
        setStatus(thread == nil ? "Launching…" : "Sending…")
        layoutStatus()
        if case .newThread = sentTo, app.usesProject {
            let current = recentFolders
            let updated = rememberFolder(cwd, in: current)
            if updated != current {
                UserDefaults.standard.set(updated, forKey: recentFoldersKey)
            }
        }
    }

    // The send went to T3 and its reply shows here: the panel stays and
    // keeps the keys, and the prompt box takes a follow-up.
    private func startMirror(_ m: MirrorStart, typed: String, prompt: String, started: Date, toThread: Bool,
                             sentTo: SendTarget) {
        guard let p = panel, let f = field, let content = p.contentView else { return }
        if var m0 = mirror {
            // A follow-up: the turn on screen joins the earlier ones, and its
            // polling stops; the new turn's reply shows under it.
            m0.turns.append(MirrorTurn(prompt: m0.typed, markdown: mirrorView?.markdown ?? ""))
            m0.since = mirrorSince(sendStarted: started)
            m0.prompt = prompt
            m0.typed = typed
            m0.started = started
            m0.shown = Date()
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
            chipViews.forEach { $0.isEnabled = true }
            extraImages = []
            layoutChips()
            showFailureAction(nil)
            setStatus(replyView(nil, waited: 0, toThread: true).status)
            status?.toolTip = nil
            // A new run: its tool calls start a new ticker.
            dropActivity()
            showReply(replyView(nil, waited: 0, toThread: true))
            keepKeys()
            pollMirror()
            return
        }
        // First: from now on the resign-key observer makes the panel give the keys up for good.
        mirror = MirrorState(threadID: m.threadID, url: m.url, toThread: toThread,
                             since: mirrorSince(sendStarted: started), prompt: prompt, started: started,
                             shown: Date(), typed: typed, turns: [])
        mirrorGen += 1
        mirrorView = nil
        idleTimer?.invalidate()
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
        context = CaptureContext()
        removedKinds = []
        extraImages = []
        layoutChips()

        // One header row: a small thumbnail, the prompt as sent, then ✕.
        // The compose thumbnail keeps to its box's top edge, so its top is the header's.
        let top = thumbnail?.frame.maxY ?? content.bounds.height - 10
        thumbnail?.frame = thumbFrame(image: thumbnail?.image?.size ?? .zero,
                                      in: NSRect(x: 12, y: top - MirrorMetrics.thumbHeight,
                                                 width: MirrorMetrics.thumbWidth, height: MirrorMetrics.thumbHeight),
                                      alignTop: false)
        thumbnail?.frameCapture(radius: 4)
        let x = 12 + MirrorMetrics.thumbWidth + 10
        let close = FirstMouseButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close")!,
                                     target: self, action: #selector(closeMirror))
        close.isBordered = false
        close.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        close.contentTintColor = .tertiaryLabelColor
        close.frame = NSRect(x: PanelMetrics.width - 12 - 18, y: top - 24, width: 18, height: 18)
        close.autoresizingMask = [.minYMargin]
        close.toolTip = "Close"
        content.addSubview(close)
        // The prompt as sent on one line, and under it where the reply comes from.
        let label = NSTextField(labelWithString: "")
        let labelWidth = close.frame.minX - 8 - x
        // The thread by its whole name when it fits; else shortened like the
        // chip, keeping what tells it from the other open threads; never tail-cut.
        let subFont = NSFont.systemFont(ofSize: 11)
        var fullSubtitle = subtitle
        if case .thread(let id) = sentTo, let t = threads.first(where: { $0.id == id }) {
            fullSubtitle = "in \(t.title) \u{00B7} \(t.project)"
            func fits(_ text: String) -> Bool {
                NSAttributedString(string: text, attributes: [.font: subFont]).size().width <= labelWidth - 12
            }
            let others = otherNames(of: t)
            subtitle = fits(fullSubtitle) ? fullSubtitle
                : "in " + fitThreadChipLabel(title: t.title, project: t.project, others: others,
                                             maxTitleChars: t.title.count, fits: { fits("in " + $0.dropFirst(2)) }).dropFirst(2)
        }
        let oneLine = typed.replacingOccurrences(of: "\n", with: " ")
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        // The question as large as the answer under it, and bolder.
        let header = NSMutableAttributedString(string: oneLine + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor,
            .paragraphStyle: para])
        header.append(NSAttributedString(string: subtitle, attributes: [
            .font: subFont, .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: para]))
        label.attributedStringValue = header
        label.maximumNumberOfLines = 2
        label.usesSingleLineMode = false
        label.cell?.wraps = false
        label.cell?.truncatesLastVisibleLine = true
        label.isSelectable = false
        label.toolTip = typed + "\n" + fullSubtitle
        label.alignment = .left
        label.frame = NSRect(x: x, y: top - MirrorMetrics.thumbHeight - 2, width: labelWidth,
                             height: MirrorMetrics.thumbHeight + 2)
        label.autoresizingMask = [.minYMargin]
        content.addSubview(label)
        sentLabel = label; closeButton = close

        // The reply, between the header and the follow-up box. fitPrompt places it.
        let rs = NSScrollView(frame: NSRect(x: 12, y: PanelMetrics.bottom, width: PanelMetrics.width - 24,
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
        let open = FirstMouseButton(title: "Open in T3", target: self, action: #selector(openInT3))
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
        replyScroll = rs; replyStack = stack; copyButton = copy; openButton = open; settleButton = settle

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
        chipViews.forEach { $0.isEnabled = true }
        showFailureAction(nil)
        if let s = status {
            setStatus(replyView(nil, waited: 0, toThread: toThread).status)
            s.toolTip = nil
            s.frame.origin = NSPoint(x: PanelMetrics.inputX(mirroring: true),
                                     y: copy.frame.midY - s.frame.height / 2)
            s.frame.size.width = max(content.bounds.width - s.frame.minX - 12, 0)
        }
        keepKeys()
        p.onMouseDown = { [weak self] e in self?.mirrorClicked(e) }
        p.onSettleKey = { [weak self] in
            guard let self, let b = self.settleButton, !b.isHidden else { return false }
            self.settleThread()
            return true
        }
        fitPrompt()
        showReply(replyView(nil, waited: 0, toThread: toThread))
        pollMirror()
    }

    // After a send the keys stay where they are: in the follow-up box when
    // the panel still has them, so you can type on. When you went to another
    // app during the send, they stay there, and a click on the panel takes them.
    private func keepKeys() {
        guard let p = panel, let f = field else { return }
        p.keyable = p.isKeyWindow
        if p.isKeyWindow { p.makeFirstResponder(f) }
    }

    @objc private func closeMirror() { dismiss() }

    // `Settle` or Cmd+Shift+S: settle the thread in T3, as its own Settle
    // button does, then close the panel. A refusal stays on the status line.
    @objc private func settleThread() {
        guard let m = mirror, !settling, !followUpSending else { return }
        settling = true
        statusNoted = false
        settleButton?.isHidden = true
        showFailureAction(nil)
        setStatus(settlingStatus)
        status?.toolTip = nil
        fitMirrorStatus()
        let gen = mirrorGen, thread = m.threadID
        DispatchQueue.global().async { [weak self] in
            let (ok, out) = runDispatcher(executable: config.dispatchBin, arguments: settleArguments(thread: thread),
                                          environment: config.environment, home: config.home)
            DispatchQueue.main.async { [weak self] in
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
        let gen = mirrorGen, thread = m.threadID, since = m.since, prompt = m.prompt, after = m.after
        let db = config.t3Database
        mirrorQueue.async { [weak self] in
            let snapshot = loadReply(databasePath: db, threadID: thread, since: since, prompt: prompt, after: after)
            DispatchQueue.main.async {
                guard let self, gen == self.mirrorGen, var m = self.mirror else { return }
                let now = Date()
                let poll = mirrorPoll(snapshot, last: self.mirrorView, steadySince: m.steadySince,
                                      waited: now.timeIntervalSince(m.shown), toThread: m.toThread, now: now)
                if let a = snapshot?.anchor { m.anchor = a }
                m.steadySince = poll.steadySince
                self.mirror = m
                if poll.view != self.mirrorView {
                    self.mirrorView = poll.view
                    self.showReply(poll.view)
                }
                guard poll.again else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + mirrorPollSeconds) { [weak self] in
                    guard let self, gen == self.mirrorGen else { return }
                    self.pollMirror()
                }
            }
        }
    }

    private func showReply(_ view: ReplyView) {
        trace("reply start"); defer { trace("reply end") }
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
        guard view.busy else { dropActivity(); return }
        let a = activity ?? {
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
        let laid = replyButtonsX(widths: buttons.map(\.frame.width), shown: buttons.map { !$0.isHidden },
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
    private func copyBox(_ label: NSTextField, copy text: String, leading: CGFloat, fill: NSColor?,
                         bar: Bool) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        if let fill {
            box.effectiveAppearance.performAsCurrentDrawingAppearance { box.layer?.backgroundColor = fill.cgColor }
            box.layer?.cornerRadius = 6
        }
        let b = CopyButton(image: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy")!,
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
    private func blockView(_ block: MarkdownBlock) -> NSView {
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
            let sample = digits == 0 ? marker
                : String(repeating: "0", count: max(2, digits)) + marker.filter { !$0.isNumber }
            let gap = max(16, ceil((sample as NSString).size(withAttributes: [.font: markerFont]).width) + 6)
            let para = NSMutableParagraphStyle()
            para.firstLineHeadIndent = indent
            para.headIndent = indent + gap
            para.tabStops = [NSTextTab(textAlignment: .left, location: indent + gap)]
            let line = NSMutableAttributedString(string: marker + "\t", attributes: [
                .font: markerFont, .foregroundColor: NSColor.labelColor,
            ])
            line.append(inlineText(text, font: body))
            line.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: line.length))
            return wrappingLabel(line, indent: 0)
        case .code(_, let text):
            let label = wrappingLabel(NSAttributedString(string: text, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.labelColor,
            ]), indent: 8 + 4 + 18 + 4)
            return copyBox(label, copy: copyText(block) ?? text, leading: 8,
                           fill: NSColor.labelColor.withAlphaComponent(0.08), bar: false)
        case .quote(let text):
            let label = wrappingLabel(inlineText(text, font: body, color: .secondaryLabelColor), indent: 3 + 8 + 4 + 18 + 4)
            return copyBox(label, copy: copyText(block) ?? text, leading: 11, fill: nil, bar: true)
        case .prompt(let text):
            let rule = NSBox()
            rule.boxType = .separator
            let label = wrappingLabel(NSAttributedString(string: "You: " + text, attributes: [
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
            b.attributedTitle = NSAttributedString(string: (open ? "▾ " : "▸ ") + summary, attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor,
            ])
            b.toolTip = open ? "Hide this reply" : "Show this reply"
            b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return b
        }
    }

    @objc private func copyBlock(_ sender: CopyButton) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(sender.text, forType: .string)
        sender.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Copied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak sender] in
            sender?.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy")
        }
    }

    // `Copy`: the latest reply's markdown source.
    @objc private func copyReply(_ sender: NSButton) {
        guard let text = mirrorView?.markdown else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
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

    private func showFailureAction(_ failure: SendFailure?, output: String? = nil) {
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
        b.onKey = { [weak self] key, event in
            switch key {
            // Space presses it; Delete does nothing here.
            case .remove where event.keyCode == 49: self?.runFailureAction()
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

    @objc private func runFailureAction() {
        switch failureAction {
        case .openT3? where mirror?.url != nil:
            // Under a reply: the thread itself, which opens T3 too.
            openInT3()
            setStatus("Opening T3\u{2026} \u{00B7} \u{21A9} retry")
        case .openT3?:
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: t3BundleID) else { return }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            NSWorkspace.shared.openApplication(at: app, configuration: config)
            setStatus("Opening T3\u{2026} \u{00B7} \u{21A9} retry")
        case .openAccessibility?:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
            setStatus("Allow ShotPrompt, then \u{21A9}")
        case .copyError?:
            guard let out = failureOutput else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(out, forType: .string)
            setStatus("Error copied \u{00B7} \u{21A9} retry")
        case nil:
            return
        }
        showFailureAction(nil)
        refocus()
    }

    // `Open in T3`: the thread's link, in the T3 app when it is installed.
    @objc private func openInT3() {
        guard let url = mirror?.url else { return }
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: t3BundleID) {
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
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

    private func showNotice(_ text: String, toolTip: String? = nil) {
        sent = true
        chip?.isHidden = true
        modelBar?.hide()
        gear?.isHidden = true
        sendButton?.isHidden = true
        divider?.isHidden = true
        // After a reply, the notice takes the whole footer: the reply's
        // buttons step aside so nothing sits over the thread's name.
        [settleButton, copyButton, openButton].forEach { $0?.isHidden = true }
        noticeShown = true
        if destRow > 0 { setDestRow(0) }
        if let s = status, let content = s.superview {
            s.frame.origin.x = noticeX
            s.frame.size.width = noticeRoom(s, in: content) + 4
            // Readable body text; only the check mark is green.
            let notice = NSMutableAttributedString(string: text, attributes: [
                .foregroundColor: NSColor.labelColor, .font: s.font ?? NSFont.systemFont(ofSize: 11)])
            if text.hasPrefix("✓") {
                notice.addAttribute(.foregroundColor, value: NSColor.systemGreen, range: NSRange(location: 0, length: 1))
            }
            s.attributedStringValue = notice
            statusText = text
            statusTone = .normal
            s.toolTip = toolTip
            // A name that still doesn't fit one line wraps to a second, over
            // the chips (what they named is already sent), never tail-cut.
            if notice.size().width > noticeRoom(s, in: content) {
                chipViews.forEach { $0.isHidden = true }
                s.cell?.wraps = true
                s.cell?.lineBreakMode = .byWordWrapping
                s.maximumNumberOfLines = 2
                s.frame.size.height = 30
                s.frame.origin.y = 8  // a gap under the prompt when no chips sit there
            }
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: toolTip ?? text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
        if let p = panel {
            p.keyable = false
            // No fade: the notice must not blink.
            p.animationBehavior = .none
            p.orderOut(nil)
            p.orderFrontRegardless()
        }
        noticeTimer = Timer.scheduledTimer(withTimeInterval: addedNoticeSeconds, repeats: false) { [weak self] _ in
            self?.dismiss()
        }
    }

    // Sends to the target, off the main thread. A terminal or chat app gets
    // copies of the images, since the window shot is deleted when the panel goes.
    private static func deliver(_ target: Target, prompt: String, images: [URL], cwd: String,
                                thread: String?, threadEnvironment: String? = nil, modelChoice: [String: String]? = nil)
        -> (ok: Bool, output: String) {
        switch target {
        case .command:
            return dispatch(executable: config.dispatchBin, prompt: prompt, images: images, cwd: cwd,
                            environment: config.environment, home: config.home, thread: thread,
                            threadEnvironment: threadEnvironment, modelChoice: modelChoice)
        case .clipboard:
            let copied = DispatchQueue.main.sync { copyToClipboard(images: images, prompt: prompt) }
            return copied ? (true, "") : (false, "cannot read the screenshot")
        case .claudeApp, .chatGPT:
            // Without Accessibility the keys cannot reach the app: say so and keep what you typed.
            let ask = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            guard AXIsProcessTrustedWithOptions(ask) else {
                return (false, accessibilityFailure)
            }
        case .claudeCode, .codex, .cursorAgent:
            break
        }
        let folder = stagedRoot.appendingPathComponent(UUID().uuidString)
        let staged: [URL]
        do { staged = try stageImages(images, in: folder) } catch { return (false, error.localizedDescription) }
        DispatchQueue.global(qos: .utility).async {
            pruneStaged(in: stagedRoot, now: Date(), maxAge: 24 * 3600)
        }
        if target.isChatApp {
            guard let app = appURL(target) else {
                return (false, "\(target.title) is not installed")
            }
            DispatchQueue.main.async { ChatPaster.paste(images: staged, prompt: prompt, into: app) }
            return (true, "")
        }
        let script = folder.appendingPathComponent("ShotPrompt.command")
        let text = terminalScript(target, executable: target.executable.flatMap(cliPath), prompt: prompt,
                                  images: staged, cwd: cwd)
        do {
            try text.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        } catch { return (false, error.localizedDescription) }
        // The default app for .command files: Terminal, or iTerm or another that took them.
        return NSWorkspace.shared.open(script) ? (true, "") : (false, "could not open a terminal")
    }

    private func dismiss() {
        trace("dismiss")
        let wasMirrored = mirror != nil
        panelGen += 1
        mirrorGen += 1
        mirror = nil; mirrorView = nil; shownBlocks = []; openTurns = []; activity = nil; lastShowsOpen = false; noticeShown = false
        followUpSending = false; statusNoted = false; actedSinceNote = false
        panel?.onMouseDown = nil; panel?.onSettleKey = nil
        settling = false
        replyScroll = nil; replyStack = nil; copyButton = nil; openButton = nil; settleButton = nil; followUpBox = nil
        sentLabel = nil; closeButton = nil
        closePopup(refocus: false)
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
        fnHeld = false; micLive = false; dictationEndedAt = nil
        if let o = activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        if let o = resignObserver { NotificationCenter.default.removeObserver(o) }
        activationObserver = nil; resignObserver = nil
        clipObservers.forEach(NotificationCenter.default.removeObserver)
        clipObservers = []
        menuObservers.forEach(NotificationCenter.default.removeObserver)
        menuObservers = []
        menuOpen = false
        returnTo = nil
        if let o = handBackObserver { NotificationCenter.default.removeObserver(o) }
        handBackObserver = nil
        iconGlowStop?()
        iconGlowStop = nil
        icon?.orderOut(nil)
        icon = nil
        preview?.close()
        preview = nil
        failButton?.removeFromSuperview()
        failButton = nil; failureAction = nil; failureOutput = nil; failureText = nil
        chipViews.forEach { $0.removeFromSuperview() }
        panel?.orderOut(nil)
        // Recycle the unmodified compose shell on the next tick so dismiss() returns immediately.
        if let active = activeComposeShell, !wasMirrored {
            pendingResetShell = active
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingResetShell === active else { return }
                self.pendingResetShell = nil
                self.resetComposeShell(active)
                self.spareComposeShell = active
            }
        } else if wasMirrored && spareComposeShell == nil && pendingResetShell == nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.panel == nil, self.spareComposeShell == nil, self.pendingResetShell == nil else { return }
                self.spareComposeShell = self.buildComposeShell()
            }
        }
        activeComposeShell = nil
        panel = nil; field = nil; scroll = nil; thumbnail = nil; status = nil; gear = nil; chip = nil; modelBar = nil; image = nil
        chipViews = []; chipsHeight = 0; panelTarget = 0; projects = []; destRow = 0
        prefetchGen += 1; prefetched = nil
        cachedThreadIndex = nil; cachedEntryIndex = nil
        searchPick = nil; threads = []; localThreads = []; entries = []; picked = nil; detectedRoot = nil; target = .newThread(root: defaultFolder()); app = nil
        Self.discard(window?.windowShot)
        contextReads += 1
        window = nil; serverFolder = nil; context = CaptureContext(); removedKinds = []; extraImages = []
    }
}

// Writes one on/off setting, tells an open panel, and asks for the grant the
// setting needs when it is turned on. The menu and the Settings window share it.
func writeSetting(_ key: String, on: Bool, needsAX: Bool = false, needsScreen: Bool = false) {
    UserDefaults.standard.set(on, forKey: key)
    NotificationCenter.default.post(name: settingsChangedNotification, object: nil)
    if on && needsScreen && !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
    // Turning on something that reads windows asks for the grant it needs.
    if on && needsAX {
        let ask = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(ask)
    }
}

func toggleOpenAtLogin() {
    do {
        if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
        else { try SMAppService.mainApp.register() }
    } catch {
        NSLog("ShotPrompt: open at login: %@", error.localizedDescription)
    }
}

// The menu bar icon's menu: what each capture sends, and the apps that send
// nothing. Each item writes the same UserDefaults key `defaults write` would,
// and every capture reads them again, so a change applies to the next capture.
final class SettingsMenu: NSObject, NSMenuDelegate {
    private var item: NSStatusItem?

    func start() {
        if UserDefaults.standard.object(forKey: showMenuBarIconKey) as? Bool == false { return }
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
        menu.removeAllItems()
        let s = ContextSettings(value: { UserDefaults.standard.object(forKey: $0) })
        let target = currentTarget()
        let sendTo = NSMenuItem(title: "Send to: \(target.title)", action: nil, keyEquivalent: "")
        sendTo.submenu = targetsMenu(target)
        menu.addItem(sendTo)
        let add = NSMenuItem(title: "Add project folder…", action: #selector(addFolder), keyEquivalent: "")
        add.target = self
        add.toolTip = "Folders show in the panel's project popup; the ones you send to are added on their own."
        menu.addItem(add)
        if !runByLaunchAgent {
            let login = NSMenuItem(title: "Open at login", action: #selector(flipLogin), keyEquivalent: "")
            login.target = self
            login.state = SMAppService.mainApp.status == .enabled ? .on : .off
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
        let shot = toggle("Whole window, capture outlined", ContextSettingKey.windowShot, s.windowShot,
                          needsScreen: true)
        shot.toolTip = "A second image: everything you cropped out of the window. Needs Screen Recording."
        menu.addItem(shot)
        let excluded = NSMenuItem(title: "Never from these apps", action: nil, keyEquivalent: "")
        excluded.submenu = appsMenu(s.excludedApps)
        menu.addItem(excluded)
        menu.addItem(.separator())
        let pick = toggle("Pick the project from the captured window", ContextSettingKey.autoProject,
                          s.autoProject, needsAX: true)
        pick.toolTip = "Reads the window on this Mac only; nothing extra goes into the prompt."
        menu.addItem(pick)
        menu.addItem(toggle("Paste captures taken in T3 into its chat", pasteIntoT3Key,
                            UserDefaults.standard.bool(forKey: pasteIntoT3Key), needsAX: true))
        let mirrorItem = toggle("Show T3 replies", mirrorRepliesKey,
                                mirrorRepliesSetting(UserDefaults.standard.object(forKey: mirrorRepliesKey)))
        mirrorItem.toolTip = "After a send to T3 Code the panel stays open and shows the reply. Shift+Enter does the opposite for one send."
        menu.addItem(mirrorItem)
        let typeItem = toggle("Type on the icon to open the prompt", typeToOpenKey,
                              typeToOpenSetting(UserDefaults.standard.object(forKey: typeToOpenKey)))
        typeItem.toolTip = "Off: the icon leaves the keyboard with your app; click it to ask."
        menu.addItem(typeItem)
        menu.addItem(.separator())
        menu.addItem(header("Start on the last thread or project used"))
        let minutes = lastTargetMinutes(UserDefaults.standard.object(forKey: lastTargetMinutesKey))
        for m in lastTargetChoices {
            menu.addItem(choice(lastTargetLabel(m), minutes: m, on: m == minutes))
        }
        if (s.needsAccessibility || UserDefaults.standard.bool(forKey: pasteIntoT3Key)) && !AXIsProcessTrusted() {
            menu.addItem(.separator())
            let ax = NSMenuItem(title: "Allow Accessibility for titles, addresses and projects…",
                                action: #selector(openAccessibility), keyEquivalent: "")
            ax.target = self
            menu.addItem(ax)
        }
        if s.windowShot && !CGPreflightScreenCaptureAccess() {
            let sr = NSMenuItem(title: "Allow Screen Recording for the window shot…",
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
    func targetsMenu(_ current: Target) -> NSMenu {
        let menu = NSMenu()
        for t in Target.allCases {
            let installed = isInstalled(t)
            // A CLI not found here may still be on your shell's PATH (nvm, asdf), so it stays pickable.
            let pickable = installed || t.executable != nil
            let m = NSMenuItem(title: installed ? t.title : "\(t.title) (not found)",
                               action: pickable ? #selector(pickTarget(_:)) : nil, keyEquivalent: "")
            m.target = self
            m.state = t == current ? .on : .off
            m.representedObject = t.rawValue
            if t == .command { m.toolTip = config.dispatchBin }
            menu.addItem(m)
        }
        return menu
    }

    @objc private func pickTarget(_ m: NSMenuItem) {
        UserDefaults.standard.set(m.representedObject as? String, forKey: targetKey)
    }

    @objc func addFolder() {
        // With a panel open, the panel adds it: the panel stays open behind the
        // dialog, and the new folder becomes its target.
        if controller.addFolderToOpenPanel() { return }
        _ = chooseProjectFolders()
    }

    @objc private func flipLogin() { toggleOpenAtLogin() }

    @objc func openScreenRecording() {
        NSWorkspace.shared.open(URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    private func header(_ title: String) -> NSMenuItem {
        let h = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        h.isEnabled = false
        return h
    }

    private func toggle(_ title: String, _ key: String, _ on: Bool, needsAX: Bool = false,
                        needsScreen: Bool = false) -> NSMenuItem {
        let m = NSMenuItem(title: title, action: #selector(flip(_:)), keyEquivalent: "")
        m.target = self
        m.state = on ? .on : .off
        m.representedObject = [key, needsAX, needsScreen] as [Any]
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
        UserDefaults.standard.set(minutes, forKey: lastTargetMinutesKey)
        NotificationCenter.default.post(name: settingsChangedNotification, object: nil)
    }

    @objc private func flip(_ m: NSMenuItem) {
        guard let info = m.representedObject as? [Any], let key = info[0] as? String,
              let needsAX = info[1] as? Bool, let needsScreen = info[2] as? Bool else { return }
        writeSetting(key, on: m.state != .on, needsAX: needsAX, needsScreen: needsScreen)
    }

    // Excluded apps first (checked), then the other open apps. Clicking one
    // adds it to the list or takes it off.
    func appsMenu(_ excluded: [String]) -> NSMenu {
        let menu = NSMenu()
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
        var names: [String: String] = [:]
        for app in running { names[app.bundleIdentifier!] = app.localizedName }
        func name(_ id: String) -> String {
            if let n = names[id] { return n }
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            }
            return id
        }
        let others = Set(running.map { $0.bundleIdentifier! }).subtracting(excluded)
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
        var list = ContextSettings(value: { UserDefaults.standard.object(forKey: $0) }).excludedApps
        if let i = list.firstIndex(of: id) { list.remove(at: i) } else { list.append(id) }
        UserDefaults.standard.set(list, forKey: ContextSettingKey.excludedApps)
        NotificationCenter.default.post(name: settingsChangedNotification, object: nil)
    }

    @objc func openAccessibility() {
        NSWorkspace.shared.open(URL(string:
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

    func show() {
        let w = window ?? build()
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    private func settings() -> ContextSettings {
        ContextSettings(value: { UserDefaults.standard.object(forKey: $0) })
    }

    private func refresh() { refreshers.forEach { $0() } }

    private func label(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.alignment = .right
        return l
    }

    private func check(_ title: String, _ key: String, needsAX: Bool = false, needsScreen: Bool = false,
                       tip: String? = nil, isOn: @escaping () -> Bool) -> NSButton {
        let b = NSButton(checkboxWithTitle: title, target: self, action: #selector(flipped(_:)))
        b.toolTip = tip
        keys[ObjectIdentifier(b)] = (key, needsAX, needsScreen)
        refreshers.append { [weak b] in b?.state = isOn() ? .on : .off }
        return b
    }

    @objc private func flipped(_ b: NSButton) {
        guard let k = keys[ObjectIdentifier(b)] else { return }
        writeSetting(k.key, on: b.state == .on, needsAX: k.needsAX, needsScreen: k.needsScreen)
    }

    private func column(_ views: [NSView]) -> NSStackView {
        let v = NSStackView(views: views)
        v.orientation = .vertical
        v.alignment = .leading
        v.spacing = 6
        return v
    }

    private func build() -> NSWindow {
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
            sendTo.addItem(withTitle: isInstalled(t) ? t.title : "\(t.title) (not found)")
            sendTo.lastItem?.representedObject = t.rawValue
            sendTo.lastItem?.isEnabled = isInstalled(t) || t.executable != nil
        }
        sendTo.autoenablesItems = false
        refreshers.append { [weak sendTo] in
            sendTo?.selectItem(at: Target.allCases.firstIndex(of: currentTarget()) ?? 0)
        }
        row("Send to:", [sendTo])

        let url = check("Page address or file", ContextSettingKey.url, needsAX: true) { [unowned self] in self.settings().url }
        let query = check("Keep ?query and #fragment", ContextSettingKey.urlQuery,
                          tip: "They often hold an email address, a token or a search.") { [unowned self] in
            self.settings().urlQuery
        }
        refreshers.append { [weak query, unowned self] in query?.isEnabled = self.settings().url }
        // Under the address it belongs to.
        let indented = NSStackView(views: [query])
        indented.edgeInsets = NSEdgeInsets(top: 0, left: 18, bottom: 0, right: 0)
        row("Send with each capture:", [
            check("App name", ContextSettingKey.app) { [unowned self] in self.settings().app },
            check("Window title", ContextSettingKey.title, needsAX: true) { [unowned self] in self.settings().title },
            url, indented,
            check("UI element under the capture", ContextSettingKey.element, needsAX: true) { [unowned self] in
                self.settings().element
            },
            check("Whole window, capture outlined", ContextSettingKey.windowShot, needsScreen: true,
                  tip: "A second image: everything you cropped out of the window. Needs Screen Recording.") { [unowned self] in
                self.settings().windowShot
            },
        ])

        // The apps that send nothing: the menu's list, in a pull-down.
        let apps = NSPopUpButton(frame: .zero, pullsDown: true)
        refreshers.append { [weak apps] in
            guard let apps else { return }
            let excluded = ContextSettings(value: { UserDefaults.standard.object(forKey: $0) }).excludedApps
            let menu = settingsMenu.appsMenu(excluded)
            let title = excluded.isEmpty ? "None" : excluded.count == 1 ? "1 app" : "\(excluded.count) apps"
            menu.insertItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""), at: 0)
            apps.menu = menu
        }
        row("Never send from:", [apps])

        row("Project:", [check("Pick it from the captured window", ContextSettingKey.autoProject, needsAX: true,
                               tip: "Reads the window on this Mac only; nothing extra goes into the prompt.") { [unowned self] in
            self.settings().autoProject
        }])
        row("T3 Code:", [
            check("Show replies", mirrorRepliesKey,
                  tip: "After a send to T3 Code the panel stays open and shows the reply. Shift+Enter does the opposite for one send.") {
                mirrorRepliesSetting(UserDefaults.standard.object(forKey: mirrorRepliesKey))
            },
            check("Paste captures taken in T3 into its chat", pasteIntoT3Key, needsAX: true) {
                UserDefaults.standard.bool(forKey: pasteIntoT3Key)
            },
        ])
        row("Capture icon:", [check("Type on it to open the prompt", typeToOpenKey,
                                    tip: "Off: the icon leaves the keyboard with your app; click it to ask.") {
            typeToOpenSetting(UserDefaults.standard.object(forKey: typeToOpenKey))
        }])

        let reuse = NSPopUpButton(frame: .zero, pullsDown: false)
        reuse.target = self
        reuse.action = #selector(pickMinutes(_:))
        for m in lastTargetChoices {
            reuse.addItem(withTitle: lastTargetLabel(m))
            reuse.lastItem?.representedObject = m
        }
        refreshers.append { [weak reuse] in
            let minutes = lastTargetMinutes(UserDefaults.standard.object(forKey: lastTargetMinutesKey))
            reuse?.selectItem(at: lastTargetChoices.firstIndex(of: minutes) ?? 0)
        }
        row("Reuse last destination:", [reuse])

        if !runByLaunchAgent {
            let login = NSButton(checkboxWithTitle: "Open at login", target: self, action: #selector(flipLogin(_:)))
            refreshers.append { [weak login] in login?.state = SMAppService.mainApp.status == .enabled ? .on : .off }
            row("Startup:", [login])
        }

        // The grants a setting is waiting for, while they are missing.
        let ax = NSButton(title: "Allow Accessibility…", target: settingsMenu, action: #selector(SettingsMenu.openAccessibility))
        let screen = NSButton(title: "Allow Screen Recording…", target: settingsMenu,
                              action: #selector(SettingsMenu.openScreenRecording))
        let grants = column([ax, screen])
        let grantsRow = grid.addRow(with: [label("Permissions:"), grants])
        grantsRow.yPlacement = .top
        refreshers.append { [weak ax, weak screen, weak grantsRow, unowned self] in
            let s = self.settings()
            ax?.isHidden = !((s.needsAccessibility || UserDefaults.standard.bool(forKey: pasteIntoT3Key)) && !AXIsProcessTrusted())
            screen?.isHidden = !(s.windowShot && !CGPreflightScreenCaptureAccess())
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
        let w = SettingsPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 400),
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
            NotificationCenter.default.addObserver(forName: settingsChangedNotification, object: nil, queue: .main) {
                [weak self] _ in self?.refresh()
            },
            NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: w, queue: .main) {
                [weak self] _ in self?.refresh()
            },
        ]
        window = w
        return w
    }

    @objc private func pickTarget(_ p: NSPopUpButton) {
        UserDefaults.standard.set(p.selectedItem?.representedObject as? String, forKey: targetKey)
    }

    @objc private func pickMinutes(_ p: NSPopUpButton) {
        guard let minutes = p.selectedItem?.representedObject as? Int else { return }
        UserDefaults.standard.set(minutes, forKey: lastTargetMinutesKey)
        NotificationCenter.default.post(name: settingsChangedNotification, object: nil)
    }

    @objc private func flipLogin(_ b: NSButton) {
        toggleOpenAtLogin()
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
                // The panel is gone by now, so nothing you typed may be lost: it all goes on the clipboard.
                guard trusted, let app else {
                    _ = copyToClipboard(images: images, prompt: prompt)
                    NSLog("ShotPrompt: could not paste into %@ (%@); the screenshots and prompt are on the clipboard",
                          appURL.lastPathComponent, error?.localizedDescription ?? "no Accessibility")
                    return
                }
                var steps: [() -> Void] = [{ key(kVK_ANSI_N, to: app) }]
                for url in images {
                    guard let png = pngData(of: url) else { continue }
                    steps.append { pb.clearContents(); pb.setData(png, forType: .png); key(kVK_ANSI_V, to: app) }
                }
                steps.append { pb.clearContents(); pb.setString(prompt, forType: .string); key(kVK_ANSI_V, to: app) }
                run(steps, waitingFor: app, deadline: Date().addingTimeInterval(5))
            }
        }
    }

    // Waits for the app to be in front (it may still be starting), then runs
    // each step with a pause, so the chat has taken the last paste.
    private static func run(_ steps: [() -> Void], waitingFor app: NSRunningApplication, deadline: Date) {
        guard app.isActive || Date() > deadline else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { run(steps, waitingFor: app, deadline: deadline) }
            return
        }
        for (i, step) in steps.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4 + Double(i) * 0.5, execute: step)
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

// build.sh's LaunchAgent starts this app and restarts it; it needs no login item.
let runByLaunchAgent = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == "io.github.aliir74.shot-prompt"

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
// One copy at a time: a login item and the LaunchAgent could both start one.
if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
    .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
    NSLog("ShotPrompt is already running")
    exit(0)
}
pruneStaged(in: stagedRoot, now: Date(), maxAge: 24 * 3600)
// The first launch from a download opens at login from then on; the menu turns it off.
let loginItemOfferedKey = "loginItemOffered"
let inApplications = isInApplicationsFolder(Bundle.main.bundlePath, home: config.home)
if !runByLaunchAgent && inApplications && !UserDefaults.standard.bool(forKey: loginItemOfferedKey) {
    do {
        try SMAppService.mainApp.register()
        // Only once it worked: a later launch tries again. Turning it off in the menu sticks.
        UserDefaults.standard.set(true, forKey: loginItemOfferedKey)
    } catch {
        NSLog("ShotPrompt: open at login: %@", error.localizedDescription)
    }
}
// Screenshots sent to a CLI or chat app go after a day, also while the app keeps running.
let pruneTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
    pruneStaged(in: stagedRoot, now: Date(), maxAge: 24 * 3600)
}
// Said once, on the first launch outside the LaunchAgent: what to do, and where the settings are.
let welcomedKey = "welcomed"
if !runByLaunchAgent && Bundle.main.bundleIdentifier != nil && !UserDefaults.standard.bool(forKey: welcomedKey) {
    // Run from the disk image or Downloads, it says so every launch until moved.
    if inApplications { UserDefaults.standard.set(true, forKey: welcomedKey) }
    // Once the run loop is up, so the alert comes forward like any app's.
    DispatchQueue.main.async {
        let alert = NSAlert()
        alert.messageText = "ShotPrompt is running"
        alert.informativeText = welcomeText(target: currentTarget(), inApplications: inApplications)
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
let controller = Controller()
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
if let settings = receiverSettings(port: UserDefaults.standard.integer(forKey: receiverPortKey),
                                   token: UserDefaults.standard.string(forKey: receiverTokenKey)) {
    let phone = makePhoneReceiver(config)
    let context = ReceiverContext(
        token: settings.token, defaultRoot: config.threadCwd,
        projects: { allProjects() },
        saveImage: imageSaver(dir: FileManager.default.temporaryDirectory.appendingPathComponent("ShotPrompt-phone")),
        dispatch: { prompt, image, cwd in
            dispatch(executable: config.dispatchBin, prompt: prompt, images: [image], cwd: cwd,
                     environment: config.environment, home: config.home)
        },
        peers: (UserDefaults.standard.stringArray(forKey: receiverPeersKey) ?? [])
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) }.filter { !$0.isEmpty },
        probe: { probeReceiver($0, token: settings.token) },
        onLateDispatch: { ok, output in
            NSLog("ShotPrompt receiver: late dispatch %@: %@", ok ? "finished" : "failed",
                  output.split(whereSeparator: \.isNewline).joined(separator: " | "))
        })
    do {
        receiver = try ReceiverServer(port: settings.port, onReply: { request, response in
            NSLog("ShotPrompt receiver: %@", replyLogLine(request, response))
        }) { request in
            // Logged on arrival too, so a dispatch that hangs still leaves a trace.
            if request.path == "/shot" { NSLog("ShotPrompt receiver: %@ %@ arrived", request.method, request.path) }
            return handle(request, context, phone: phone)
        }
        receiver?.start { error in
            NSLog("ShotPrompt receiver on 127.0.0.1:%d: %@", Int(settings.port), error ?? "listening")
        }
    } catch {
        NSLog("ShotPrompt receiver could not start: %@", error.localizedDescription)
    }
}
app.run()
