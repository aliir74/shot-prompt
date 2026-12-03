import Foundation

public let shottrBundleID = "cc.ffitch.shottr"
// The apps that can come forward while a screenshot is taken: Shottr, macOS's
// capture overlay, and the Screenshot app (Cmd+Shift+5).
public let captureToolBundleIDs: Set<String> = [
    shottrBundleID, "com.apple.screencaptureui", "com.apple.screenshot.launcher",
]

public func isCaptureTool(_ bundleID: String?) -> Bool {
    bundleID.map(captureToolBundleIDs.contains) ?? false
}

// What a new capture does to what is on screen.
public enum CaptureAction: Equatable {
    // A send is running: the sent screenshots stay.
    case ignore
    // You have typed: add the screenshot to the prompt's, keep the prompt.
    case addImage
    // You have typed and the prompt already has maxCaptures screenshots.
    case full
    // Nothing typed: drop what is there and show the icon for the new capture.
    case showIcon
    // Nothing typed, and the capture was taken in T3 with the paste setting on:
    // drop what is there and paste the capture into T3's open chat.
    case pasteIntoT3
}

// Text in the panel means you already chose the panel, so a new capture joins
// its screenshots, even when it was taken in T3. `count` is how many it has.
// A panel showing a reply is chosen too: the capture joins the next follow-up.
public func captureAction(hasText: Bool, editable: Bool, count: Int = 1, pasteIntoT3: Bool = false,
                          mirroring: Bool = false) -> CaptureAction {
    if mirroring { return editable ? (count < maxCaptures ? .addImage : .full) : .ignore }
    guard hasText else { return pasteIntoT3 ? .pasteIntoT3 : .showIcon }
    guard editable else { return .ignore }
    return count < maxCaptures ? .addImage : .full
}

// A reply panel takes captures and clicks as input for a follow-up, except
// while it shows the "Added to" notice of a follow-up that did not mirror.
public func mirrorTakesInput(mirroring: Bool, noticeShowing: Bool) -> Bool {
    mirroring && !noticeShowing
}

public enum KeyAction: Equatable {
    // Let the key through to its window.
    case pass
    case dismiss
    // Open the prompt and type the key into it.
    case expandAndType
    // Close only the target popup; the panel stays.
    case closePopup
}

// Esc closes. On the icon, Cmd/Ctrl (Cmd+V into another app) means the
// capture was meant for something else: get out of the way. Any other key on
// the icon opens the prompt and becomes its first character. In the open
// panel, Cmd/Ctrl shortcuts edit the prompt (Cmd+V, Cmd+A), even before any
// typing. Keys for other windows, or while the gear menu is open, pass.
// The target popup counts as ours; while it is open, Esc closes only the
// popup, and a second Esc closes the panel.
public func keyAction(isOurs: Bool, isEscape: Bool, commandOrControl: Bool, onIcon: Bool,
                      popupOpen: Bool = false) -> KeyAction {
    guard isOurs else { return .pass }
    if isEscape { return popupOpen ? .closePopup : .dismiss }
    guard onIcon else { return .pass }
    return commandOrControl ? .dismiss : .expandAndType
}

// The standard edit shortcuts. This app has no menu bar, which is what maps
// them to actions in other apps, so the panel maps them itself. A non-Latin
// layout (Persian) can report its own letter, so the key's position decides then.
public func editCommand(characters: String?, keyCode: UInt16, command: Bool, shift: Bool,
                        option: Bool, control: Bool) -> String? {
    guard command, !option, !control else { return nil }
    let positions: [UInt16: String] = [0: "a", 8: "c", 9: "v", 7: "x", 6: "z"]
    var key = characters?.lowercased() ?? ""
    if !(key.count == 1 && key.first!.isASCII && key.first!.isLetter) { key = positions[keyCode] ?? "" }
    switch (key, shift) {
    case ("a", false): return "selectAll:"
    case ("c", false): return "copy:"
    case ("v", false): return "paste:"
    case ("x", false): return "cut:"
    case ("z", false): return "undo:"
    case ("z", true): return "redo:"
    default: return nil
    }
}

// Cmd+Shift+S settles the reply panel's thread, the same keys as T3's own
// Settle. Like the edit shortcuts, a non-Latin layout goes by the key's position.
public func settleShortcut(characters: String?, keyCode: UInt16, command: Bool, shift: Bool,
                           option: Bool, control: Bool) -> Bool {
    guard command, shift, !option, !control else { return false }
    let key = characters?.lowercased() ?? ""
    if key.count == 1 && key.first!.isASCII && key.first!.isLetter { return key == "s" }
    return keyCode == 1
}

// The Fn (globe) key, which dictation apps such as Wispr Flow hold while you talk.
public let fnKeyCode: UInt16 = 63

public enum FnAction: Equatable {
    case none
    // Fn went down: hold the panel open while you talk.
    case hold
    // Fn went down on the icon: open the prompt for the words to land in, and hold it.
    case expandAndHold
    // Fn came up: the words arrive a moment later, so hold a while longer.
    case release
}

public func fnAction(keyCode: UInt16, fnDown: Bool, onIcon: Bool, typeToOpen: Bool = true) -> FnAction {
    guard keyCode == fnKeyCode else { return .none }
    guard fnDown else { return .release }
    return onIcon && typeToOpen ? .expandAndHold : .hold
}

// Dictation apps whose microphone use means you are talking to the prompt.
// This covers any hotkey and hands-free mode, where Fn is not held.
public let dictationBundlePrefixes = ["com.electron.wispr-flow"]

public func isDictationApp(bundleID: String?) -> Bool {
    guard let b = bundleID else { return false }
    return dictationBundlePrefixes.contains { b.hasPrefix($0) }
}

// A dictation app took the microphone while only the icon is up: open the
// prompt, so the words land in it instead of dismissing the icon.
// With "Type on the icon" off, nothing but a click opens the prompt, dictation included.
public func expandsForDictation(micLive: Bool, onIcon: Bool, typeToOpen: Bool = true) -> Bool {
    micLive && onIcon && typeToOpen
}

// While dictation is active (Fn held, or a dictation app has the microphone),
// and for a grace period after it ends, an empty prompt is waiting for the
// words, so nothing closes it.
public func dictationHolds(active: Bool, endedAt: Date?, now: Date) -> Bool {
    if active { return true }
    guard let e = endedAt else { return false }
    return now.timeIntervalSince(e) < dictationGraceSeconds
}

public enum ActivationAction: Equatable {
    case none
    // The app ShotPrompt handed the front back to (after the folder dialog)
    // is in front again: forget it, and keep the panel.
    case clearReturn
    // The panel is open: close it if nothing is typed.
    case dismissIfEmpty
    // Only the icon is up: let it leave after this many seconds.
    case shortenIcon(TimeInterval)
}

// Switching apps before typing means the capture was not for Claude, so an
// empty prompt closes and the icon leaves soon after, unless you are
// dictating. This app coming forward, the folder dialog handing the front
// back, and a capture tool coming forward around a capture are not switches.
public func activationAction(activatedPID: Int32?, activatedBundleID: String?, ownPID: Int32,
                             returnToPID: Int32? = nil, panelOpen: Bool, iconOpen: Bool,
                             iconTimeLeft: TimeInterval, dictating: Bool = false) -> ActivationAction {
    if activatedPID == ownPID { return .none }
    if let r = returnToPID, activatedPID == r { return .clearReturn }
    if dictating { return .none }
    if panelOpen { return .dismissIfEmpty }
    guard iconOpen, !isCaptureTool(activatedBundleID), iconTimeLeft > iconAwaySeconds else { return .none }
    return .shortenIcon(iconAwaySeconds)
}

// The app to give the front back to after ShotPrompt comes forward for a
// dialog: the one in front before, unless that was ShotPrompt itself.
public func appToReturnTo(frontmostPID: Int32?, ownPID: Int32) -> Int32? {
    frontmostPID == ownPID ? nil : frontmostPID
}

public enum TextCommand: Equatable {
    case send, dismiss, openPicker, focusChips, none
}

// What a key does on a focused context chip: Delete, Forward Delete or Space
// removes it, the arrows move along the chips, and Tab, Shift+Tab or Return
// go back to the prompt. Other keys go back too and type there.
public enum ChipKey: Equatable {
    case remove, previous, next, back, backAndType
}

public func chipKey(keyCode: UInt16) -> ChipKey {
    switch keyCode {
    case 51, 117, 49: return .remove
    case 123, 126: return .previous
    case 124, 125: return .next
    case 48, 36, 76: return .back
    default: return .backAndType
    }
}

// Enter sends, Esc closes, Tab opens the target popup when there is one,
// Shift+Tab moves to the context chips so they can be removed from the keyboard.
// While a reply shows, the target is fixed to its thread, so Tab does nothing.
public func textCommand(_ selector: String, hasPicker: Bool, mirroring: Bool = false) -> TextCommand {
    switch selector {
    case "insertNewline:": return .send
    case "cancelOperation:": return .dismiss
    case "insertTab:": return hasPicker && !mirroring ? .openPicker : .none
    case "insertBacktab:": return .focusChips
    default: return .none
    }
}

// An empty panel closes when you switch apps, unless something holds it: text,
// the gear menu, the target popup, a send, or a reply showing in it.
public func emptyPanelCloses(hasText: Bool, menuOpen: Bool, popupOpen: Bool, sent: Bool, mirroring: Bool) -> Bool {
    !(hasText || menuOpen || popupOpen || sent || mirroring)
}

// A click on a reply panel that does not have the keys takes them, so you
// can type a follow-up; a click on one of its buttons only presses it.
// `hasKeys` is the window's real key state, not the panel's `keyable` flag:
// a flag left on while another app holds the keys made clicks do nothing.
public func mirrorClickFocuses(hasKeys: Bool, onButton: Bool) -> Bool {
    !hasKeys && !onButton
}

// The number a joined capture shows: after the first capture when there is one.
public func captureNumber(index: Int, hasFirst: Bool) -> Int {
    index + (hasFirst ? 2 : 1)
}

// How many screenshots the next send has (the `count` captureAction gets). A
// follow-up has no first capture: it went with the first message.
public func mirrorCaptureCount(mirroring: Bool, extra: Int) -> Int {
    mirroring ? extra : 1 + extra
}

// "Type on the icon to open the prompt": on unless turned off. Off, the icon
// never takes the keyboard; your app keeps it until you click the icon.
public let typeToOpenKey = "typeToOpen"

public func typeToOpenSetting(_ stored: Any?) -> Bool {
    settingFlag(stored) ?? true
}
