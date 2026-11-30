import Foundation
import SQLite3
import XCTest
@testable import ShotPromptCore

final class MirrorTests: XCTestCase {
    func testMirrorSetting() {
        XCTAssertEqual(mirrorRepliesKey, "mirrorReplies")
        XCTAssertTrue(mirrorRepliesSetting(nil), "on by default")
        XCTAssertTrue(mirrorRepliesSetting(true))
        XCTAssertFalse(mirrorRepliesSetting(false))
        XCTAssertFalse(mirrorRepliesSetting(NSNumber(value: 0)))
        XCTAssertFalse(mirrorRepliesSetting("NO"), "a launch argument")
        XCTAssertTrue(mirrorRepliesSetting("YES"))
        XCTAssertTrue(mirrorRepliesSetting("abc"))
    }

    func testMirrorsReply() {
        XCTAssertTrue(mirrorsReply(setting: true, shift: false, app: .command))
        XCTAssertFalse(mirrorsReply(setting: true, shift: true, app: .command),
                       "Shift+Enter inverts the setting; also: setting on, Shift+Enter on a follow-up sends and closes")
        XCTAssertTrue(mirrorsReply(setting: false, shift: true, app: .command))
        XCTAssertFalse(mirrorsReply(setting: false, shift: false, app: .command),
                       "also: setting off, plain Enter on a follow-up in a panel Shift+Enter opened sends and closes")
        XCTAssertFalse(mirrorsReply(setting: true, shift: false, app: .claudeCode))
        XCTAssertFalse(mirrorsReply(setting: false, shift: true, app: .clipboard))
        XCTAssertFalse(mirrorsReply(setting: true, shift: false, app: .claudeApp))
    }
}
