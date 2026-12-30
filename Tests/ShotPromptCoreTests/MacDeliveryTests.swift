import AppKit
import XCTest

@testable import ShotPrompt

extension T3PasteTests {
    @MainActor
    func testClipboardPreservesOrderAndAttachesPromptOnlyOnce() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let dir = try makeTempDir(self)
        let bad = dir.appendingPathComponent("invalid.png")
        let first = dir.appendingPathComponent("first.png")
        let last = dir.appendingPathComponent("last.jpg")
        try Data("invalid".utf8).write(to: bad)
        writeImage(.png, to: first)
        writeImage(.jpeg, to: last, width: 8)
        board.clearContents()
        XCTAssertTrue(board.setString("original", forType: .string))
        XCTAssertFalse(copyToClipboard(images: [bad], prompt: "ignored", pasteboard: board))
        XCTAssertEqual(board.string(forType: .string), "original")

        let prompt = "Compare\nthese captures"
        XCTAssertTrue(copyToClipboard(images: [bad, first, last], prompt: prompt, pasteboard: board))
        let items = try XCTUnwrap(board.pasteboardItems)
        XCTAssertEqual(items.count, 2)
        let a = try XCTUnwrap(items.first)
        let b = try XCTUnwrap(items.last)
        XCTAssertEqual(a.string(forType: .string), prompt)
        XCTAssertNil(b.string(forType: .string))
        XCTAssertEqual(a.data(forType: .png), try Data(contentsOf: first))
        let converted = try XCTUnwrap(b.data(forType: .png))
        XCTAssertEqual(size(of: converted).width, 8)
        XCTAssertEqual(size(of: converted).type, "public.png")
    }
}

final class TraceTests: XCTestCase {
    func testDisabledTraceSkipsStageAndClock() {
        func stage() -> String {
            XCTFail("Evaluated a disabled trace")
            return ""
        }
        trace(stage(), enabled: false)
        XCTAssertNil(
            watchHitches(
                enabled: false,
                clock: {
                    XCTFail("Read a disabled clock")
                    return 0
                }))
    }

    @MainActor
    func testOnlyLongGapsAreReportedAndEachTickResetsTheClock() throws {
        let pipe = Pipe()
        let output = pipe.fileHandleForWriting
        var now: CFTimeInterval = 0
        let timer = try XCTUnwrap(watchHitches(enabled: true, clock: { now }, output: output))
        XCTAssertEqual(timer.timeInterval, 0.008, accuracy: 0.000001)
        for instant in [0.020, 0.050, 0.059, 0.075, 0.100] {
            now = instant
            timer.fire()
        }
        timer.invalidate()
        try output.close()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        XCTAssertEqual(
            lines.map { $0.split(separator: " ").suffix(2).joined(separator: " ") }, ["hitch 30.0", "hitch 25.0"])
        for line in lines {
            XCTAssertTrue(line.hasPrefix("trace "))
            XCTAssertNotNil(Double(line.split(separator: " ").dropFirst().first ?? ""))
        }
    }
}
