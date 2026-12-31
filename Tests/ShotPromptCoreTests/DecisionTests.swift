import XCTest

@testable import ShotPromptCore

final class DecisionTests: XCTestCase {
    func testCaptureAction() {
        XCTAssertEqual(captureAction(hasText: false, editable: true), .showIcon)
        XCTAssertEqual(captureAction(hasText: false, editable: false), .showIcon)
        XCTAssertEqual(captureAction(hasText: true, editable: true), .addImage)
        XCTAssertEqual(captureAction(hasText: true, editable: false), .ignore, "a send is running")
        XCTAssertEqual(captureAction(hasText: false, editable: true, pasteIntoT3: true), .pasteIntoT3)
        XCTAssertEqual(
            captureAction(hasText: true, editable: true, pasteIntoT3: true), .addImage,
            "you already chose the panel")
        XCTAssertEqual(captureAction(hasText: true, editable: false, pasteIntoT3: true), .ignore)
        XCTAssertEqual(captureAction(hasText: true, editable: true, count: maxCaptures - 1), .addImage)
        XCTAssertEqual(captureAction(hasText: true, editable: true, count: maxCaptures), .full)
    }

    func testMirrorTakesInput() {
        XCTAssertTrue(mirrorTakesInput(mirroring: true, noticeShowing: false))
        XCTAssertFalse(
            mirrorTakesInput(mirroring: true, noticeShowing: true),
            "a follow-up that did not mirror shows Added to, then the panel closes")
        XCTAssertFalse(mirrorTakesInput(mirroring: false, noticeShowing: false))
        XCTAssertFalse(mirrorTakesInput(mirroring: false, noticeShowing: true))
        // A capture during that notice replaces the panel, as after any other send.
        XCTAssertEqual(
            captureAction(
                hasText: false, editable: false,
                mirroring: mirrorTakesInput(mirroring: true, noticeShowing: true)), .showIcon)
    }

    func key(ours: Bool = true, esc: Bool = false, cmd: Bool = false, icon: Bool = false) -> KeyAction {
        keyAction(isOurs: ours, isEscape: esc, commandOrControl: cmd, onIcon: icon)
    }

    func testKeyAction() {
        XCTAssertEqual(key(ours: false, esc: true), .pass, "other windows and an open menu keep their keys")
        XCTAssertEqual(key(esc: true), .dismiss, "Esc always closes")
        XCTAssertEqual(key(esc: true, icon: true), .dismiss)
        XCTAssertEqual(key(cmd: true, icon: true), .dismiss, "Cmd+V into another app")
        XCTAssertEqual(key(cmd: true), .pass, "in the panel, shortcuts edit the prompt even when empty")
        XCTAssertEqual(key(icon: true), .expandAndType)
        XCTAssertEqual(key(), .pass, "plain keys in the panel type")
    }

    func edit(
        _ chars: String?, _ code: UInt16 = 99, cmd: Bool = true, shift: Bool = false,
        option: Bool = false, control: Bool = false
    ) -> String? {
        editCommand(characters: chars, keyCode: code, command: cmd, shift: shift, option: option, control: control)
    }

    func testEditCommand() {
        XCTAssertEqual(edit("a"), "selectAll:")
        XCTAssertEqual(edit("c"), "copy:")
        XCTAssertEqual(edit("V"), "paste:")
        XCTAssertEqual(edit("x"), "cut:")
        XCTAssertEqual(edit("z"), "undo:")
        XCTAssertEqual(edit("z", shift: true), "redo:")
        XCTAssertNil(edit("a", shift: true))
        XCTAssertNil(edit("q"))
        XCTAssertNil(edit("v", cmd: false))
        XCTAssertNil(edit("v", option: true))
        XCTAssertNil(edit("v", control: true))
        XCTAssertEqual(edit("ر", 9), "paste:", "Persian layout: the V key by position")
        XCTAssertEqual(edit("ش", 0), "selectAll:")
        XCTAssertEqual(edit(nil, 8), "copy:")
        XCTAssertEqual(edit("ab", 7), "cut:")
        XCTAssertEqual(edit("1", 6), "undo:")
        XCTAssertNil(edit("ش", 99), "an unknown key")
    }

    func testFnAction() {
        XCTAssertEqual(fnAction(keyCode: 56, fnDown: true, onIcon: true), .none, "Shift is not Fn")
        XCTAssertEqual(fnAction(keyCode: fnKeyCode, fnDown: true, onIcon: false), .hold)
        XCTAssertEqual(fnAction(keyCode: fnKeyCode, fnDown: true, onIcon: true), .expandAndHold)
        XCTAssertEqual(fnAction(keyCode: fnKeyCode, fnDown: false, onIcon: false), .release)
    }

    func testDictationHolds() {
        let now = Date()
        XCTAssertTrue(dictationHolds(active: true, endedAt: nil, now: now))
        XCTAssertFalse(dictationHolds(active: false, endedAt: nil, now: now))
        XCTAssertTrue(
            dictationHolds(active: false, endedAt: now.addingTimeInterval(-2), now: now),
            "the words arrive after dictation ends")
        XCTAssertFalse(
            dictationHolds(
                active: false, endedAt: now.addingTimeInterval(-dictationGraceSeconds),
                now: now))
    }

    func testDictationApps() {
        XCTAssertTrue(isDictationApp(bundleID: "com.electron.wispr-flow"))
        XCTAssertTrue(isDictationApp(bundleID: "com.electron.wispr-flow.helper"), "its audio helper holds the mic")
        XCTAssertFalse(isDictationApp(bundleID: "us.zoom.xos"), "a call is not dictation")
        XCTAssertFalse(isDictationApp(bundleID: nil))
        XCTAssertTrue(expandsForDictation(micLive: true, onIcon: true))
        XCTAssertFalse(expandsForDictation(micLive: true, onIcon: false), "the panel is already open")
        XCTAssertFalse(expandsForDictation(micLive: false, onIcon: true))
    }

    func act(
        pid: Int32? = 50, bundle: String? = "com.other", returnTo: Int32? = nil, panel: Bool = false,
        icon: Bool = false, left: TimeInterval = 20, dictating: Bool = false
    ) -> ActivationAction {
        activationAction(
            activatedPID: pid, activatedBundleID: bundle, ownPID: 1, returnToPID: returnTo,
            panelOpen: panel, iconOpen: icon, iconTimeLeft: left, dictating: dictating)
    }

    func testActivationAction() {
        XCTAssertEqual(act(pid: 1, panel: true), .none, "this app coming forward")
        XCTAssertEqual(act(pid: 51, panel: true), .dismissIfEmpty)
        XCTAssertEqual(act(pid: nil, panel: true), .dismissIfEmpty, "unknown app")
        XCTAssertEqual(act(panel: true, icon: true), .dismissIfEmpty)
        XCTAssertEqual(act(icon: true), .shortenIcon(iconAwaySeconds))
        XCTAssertEqual(act(bundle: shottrBundleID, icon: true), .none, "Shottr around a capture")
        XCTAssertEqual(act(bundle: "com.apple.screencaptureui", icon: true), .none, "macOS's capture overlay")
        XCTAssertEqual(act(icon: true, left: iconAwaySeconds), .none, "already leaving soon enough")
        XCTAssertEqual(act(), .none, "nothing on screen")
        XCTAssertEqual(act(panel: true, dictating: true), .none, "Wispr Flow coming forward while you talk")
        XCTAssertEqual(act(icon: true, dictating: true), .none)
    }

    func testActivationReturnTo() {
        XCTAssertEqual(
            act(pid: 50, returnTo: 50, panel: true), .clearReturn, "the folder dialog handing the front back")
        XCTAssertEqual(act(pid: 50, returnTo: 50, icon: true), .clearReturn)
        XCTAssertEqual(act(pid: 51, returnTo: 50, panel: true), .dismissIfEmpty, "a different app is a switch")
        XCTAssertEqual(act(pid: nil, returnTo: 50, panel: true), .dismissIfEmpty, "unknown app")
        XCTAssertEqual(
            act(pid: 50, returnTo: 50, panel: true, dictating: true), .clearReturn,
            "cleared even while dictating, so a later switch to it still counts")
        XCTAssertEqual(act(pid: 1, returnTo: 1, panel: true), .none, "this app coming forward")
    }

    func testAppToReturnTo() {
        XCTAssertEqual(appToReturnTo(frontmostPID: 50, ownPID: 1), 50)
        XCTAssertNil(appToReturnTo(frontmostPID: 1, ownPID: 1), "not ShotPrompt itself")
        XCTAssertNil(appToReturnTo(frontmostPID: nil, ownPID: 1))
    }

    func testTextCommand() {
        XCTAssertEqual(textCommand("insertNewline:", hasPicker: false), .send)
        XCTAssertEqual(textCommand("cancelOperation:", hasPicker: true), .dismiss)
        XCTAssertEqual(textCommand("insertTab:", hasPicker: true), .openPicker)
        XCTAssertEqual(textCommand("insertTab:", hasPicker: false), .none)
        XCTAssertEqual(textCommand("moveUp:", hasPicker: true), .none)
    }

    func testTimings() {
        XCTAssertEqual(idleSeconds, 5)
        XCTAssertEqual(iconSeconds, 20)
        XCTAssertEqual(iconAwaySeconds, 3)
        XCTAssertEqual(maxPromptLines, 6)
        XCTAssertEqual(dictationGraceSeconds, 10)
    }

    func testKeyActionWithPopup() {
        XCTAssertEqual(
            keyAction(isOurs: true, isEscape: true, commandOrControl: false, onIcon: false, popupOpen: true),
            .closePopup, "the first Esc closes only the popup")
        XCTAssertEqual(
            keyAction(isOurs: true, isEscape: true, commandOrControl: false, onIcon: false, popupOpen: false),
            .dismiss)
        XCTAssertEqual(
            keyAction(isOurs: true, isEscape: false, commandOrControl: false, onIcon: false, popupOpen: true),
            .pass)
        XCTAssertEqual(
            keyAction(isOurs: true, isEscape: false, commandOrControl: true, onIcon: false, popupOpen: true),
            .pass)
    }
}

// The panel while a reply shows in it.
extension DecisionTests {
    func testCaptureActionWhileMirroring() {
        XCTAssertEqual(captureAction(hasText: false, editable: true, count: 0, mirroring: true), .addImage)
        XCTAssertEqual(captureAction(hasText: false, editable: true, count: 3, mirroring: true), .addImage)
        XCTAssertEqual(captureAction(hasText: false, editable: true, count: 4, mirroring: true), .full)
        XCTAssertEqual(
            captureAction(hasText: false, editable: true, count: 0, pasteIntoT3: true, mirroring: true), .addImage,
            "the open reply panel wins over the paste into T3 and over a new icon")
        XCTAssertEqual(
            captureAction(hasText: true, editable: false, count: 0, mirroring: true), .ignore,
            "a follow-up is being sent")
    }

    func testEmptyPanelCloses() {
        XCTAssertTrue(
            emptyPanelCloses(hasText: false, menuOpen: false, popupOpen: false, sent: false, mirroring: false))
        XCTAssertFalse(
            emptyPanelCloses(hasText: true, menuOpen: false, popupOpen: false, sent: false, mirroring: false))
        XCTAssertFalse(
            emptyPanelCloses(hasText: false, menuOpen: true, popupOpen: false, sent: false, mirroring: false))
        XCTAssertFalse(
            emptyPanelCloses(hasText: false, menuOpen: false, popupOpen: true, sent: false, mirroring: false))
        XCTAssertFalse(
            emptyPanelCloses(hasText: false, menuOpen: false, popupOpen: false, sent: true, mirroring: false))
        XCTAssertFalse(
            emptyPanelCloses(hasText: false, menuOpen: false, popupOpen: false, sent: false, mirroring: true))
    }

    func testTextCommandWhileMirroring() {
        XCTAssertEqual(
            textCommand("insertTab:", hasPicker: true, mirroring: true), .none, "the target is fixed to the thread")
        XCTAssertEqual(textCommand("insertNewline:", hasPicker: true, mirroring: true), .send)
        XCTAssertEqual(textCommand("cancelOperation:", hasPicker: false, mirroring: true), .dismiss)
    }

    func testMirrorClickFocuses() {
        XCTAssertTrue(mirrorClickFocuses(hasKeys: false, onButton: false))
        XCTAssertFalse(mirrorClickFocuses(hasKeys: false, onButton: true))
        XCTAssertFalse(mirrorClickFocuses(hasKeys: true, onButton: false))
    }

    func testCaptureNumbers() {
        XCTAssertEqual(captureNumber(index: 0, hasFirst: true), 2)
        XCTAssertEqual(captureNumber(index: 0, hasFirst: false), 1)
        XCTAssertEqual(captureNumber(index: 3, hasFirst: false), 4)
        XCTAssertEqual(mirrorCaptureCount(mirroring: false, extra: 0), 1)
        XCTAssertEqual(mirrorCaptureCount(mirroring: false, extra: 2), 3)
        XCTAssertEqual(mirrorCaptureCount(mirroring: true, extra: 0), 0, "a follow-up has no first capture")
        XCTAssertEqual(mirrorCaptureCount(mirroring: true, extra: 4), 4)
    }

    func testSettleShortcut() {
        func k(
            _ chars: String?, _ code: UInt16 = 1, cmd: Bool = true, shift: Bool = true,
            option: Bool = false, control: Bool = false
        ) -> Bool {
            settleShortcut(
                characters: chars, keyCode: code, command: cmd, shift: shift, option: option, control: control)
        }
        XCTAssertTrue(k("s"))
        XCTAssertTrue(k("S"))
        // Persian: the S key types "س"; its position decides.
        XCTAssertTrue(k("س"))
        XCTAssertTrue(k(nil))
        XCTAssertFalse(k("س", 2))
        // Dvorak's S sits elsewhere: the letter decides, not the position.
        XCTAssertFalse(k("o"))
        XCTAssertFalse(k("s", shift: false))
        XCTAssertFalse(k("s", cmd: false))
        XCTAssertFalse(k("s", option: true))
        XCTAssertFalse(k("s", control: true))
    }

    func testChipKeys() {
        XCTAssertEqual(textCommand("insertBacktab:", hasPicker: true), .focusChips)
        XCTAssertEqual(textCommand("insertBacktab:", hasPicker: false, mirroring: true), .focusChips)
        XCTAssertEqual(chipKey(keyCode: 51), .remove)  // Delete
        XCTAssertEqual(chipKey(keyCode: 117), .remove)  // Forward Delete
        XCTAssertEqual(chipKey(keyCode: 49), .remove)  // Space
        XCTAssertEqual(chipKey(keyCode: 123), .previous)
        XCTAssertEqual(chipKey(keyCode: 124), .next)
        XCTAssertEqual(chipKey(keyCode: 48), .back)  // Tab
        XCTAssertEqual(chipKey(keyCode: 36), .back)  // Return
        XCTAssertEqual(chipKey(keyCode: 0), .backAndType)
    }

    func testTypeToOpenSetting() {
        XCTAssertTrue(typeToOpenSetting(nil))
        XCTAssertFalse(typeToOpenSetting(false))
        XCTAssertFalse(typeToOpenSetting("NO"))
        XCTAssertTrue(typeToOpenSetting(true))
    }

    func testClickOnlyIgnoresDictation() {
        XCTAssertFalse(expandsForDictation(micLive: true, onIcon: true, typeToOpen: false))
        XCTAssertTrue(expandsForDictation(micLive: true, onIcon: true))
        XCTAssertEqual(fnAction(keyCode: fnKeyCode, fnDown: true, onIcon: true, typeToOpen: false), .hold)
        XCTAssertEqual(fnAction(keyCode: fnKeyCode, fnDown: true, onIcon: true), .expandAndHold)
    }
}
