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
    func testThreadLink() {
        let full = "http://127.0.0.1:3773/5f0c1d2e-aaaa-4bbb-8ccc-000000000001/0b7e7c1e-1111-4222-8333-444444444444"
        XCTAssertEqual(threadLink(dispatchOutput: full)?.id, "0b7e7c1e-1111-4222-8333-444444444444")
        XCTAssertEqual(threadLink(dispatchOutput: full)?.url, URL(string: full))
        XCTAssertEqual(threadLink(dispatchOutput: "warning: slow git\nhttp://127.0.0.1:3773/env-1/mcp:0302d64d-b995-4c6b-a548-f745b1d711d9\n")?.id,
                       "mcp:0302d64d-b995-4c6b-a548-f745b1d711d9", "a colon in the id, lines before it, a trailing newline")
        XCTAssertEqual(threadLink(dispatchOutput: "http://127.0.0.1:3773/e/first\nhttp://127.0.0.1:3773/e/second\nlate stderr line")?.id,
                       "second", "the last line that parses wins")
        XCTAssertEqual(threadLink(dispatchOutput: "http://localhost:3773/e/t/")?.id, "t", "the other host, a trailing slash")
        for bad in ["", "ok", "http://127.0.0.1:3773/only-one", "http://127.0.0.1:3773/a/b/c", "ftp://127.0.0.1/a/b",
                    "t3-dispatch: boom", "https://github.com/o/r", "https://t3.example/e/t"] {
            XCTAssertNil(threadLink(dispatchOutput: bad), bad)
        }
        XCTAssertEqual(threadLink(dispatchOutput: "see https://github.com/o/r\nhttp://127.0.0.1:3773/e/t")?.id, "t")
        XCTAssertEqual(threadLink(dispatchOutput: "http://127.0.0.1:3773/e/t\nhttps://github.com/o/r")?.id, "t",
                       "the GitHub line is skipped, not taken")
    }

    func testMirrorStart() {
        let url = "http://127.0.0.1:3773/e/t1"
        XCTAssertNil(mirrorStart(ok: false, output: url, target: .thread(id: "t1"), mirrors: true))
        XCTAssertNil(mirrorStart(ok: true, output: url, target: .thread(id: "t1"), mirrors: false))
        XCTAssertEqual(mirrorStart(ok: true, output: "", target: .thread(id: "t1"), mirrors: true),
                       MirrorStart(threadID: "t1", url: nil), "an open thread's id is known without the URL")
        XCTAssertEqual(mirrorStart(ok: true, output: url, target: .thread(id: "t1"), mirrors: true),
                       MirrorStart(threadID: "t1", url: URL(string: url)))
        XCTAssertEqual(mirrorStart(ok: true, output: "http://127.0.0.1:3773/e/other", target: .thread(id: "t1"), mirrors: true),
                       MirrorStart(threadID: "t1", url: nil), "a link to another thread is dropped")
        XCTAssertEqual(mirrorStart(ok: true, output: "http://127.0.0.1:3773/e/new-id", target: .newThread(root: "/w/a"), mirrors: true),
                       MirrorStart(threadID: "new-id", url: URL(string: "http://127.0.0.1:3773/e/new-id")))
        XCTAssertNil(mirrorStart(ok: true, output: "done", target: .newThread(root: "/w/a"), mirrors: true),
                     "no id: the panel closes as today")
    }
    func testT3Timestamp() {
        XCTAssertEqual(t3Timestamp(parseT3Date("2026-11-30T18:03:23.500Z")!), "2026-11-30T18:03:23.500Z")
        XCTAssertEqual(t3Timestamp(parseT3Date("2026-11-30T18:03:23Z")!), "2026-11-30T18:03:23.000Z")
        XCTAssertEqual(mirrorSince(sendStarted: parseT3Date("2026-11-30T18:03:23.500Z")!), "2026-11-30T18:03:21.500Z")
        XCTAssertEqual(mirrorPollSeconds, 0.3)
        XCTAssertEqual(mirrorSkewSeconds, 2)
        XCTAssertEqual(mirrorMissingSeconds, 20)
    }
}
