import ImageIO
import XCTest

@testable import ShotPromptCore

final class CaptureTests: XCTestCase {
    // Tags a file the way macOS tags a screenshot.
    func tag(_ url: URL, _ name: String = screenCaptureAttribute, _ value: Data = Data([1])) {
        _ = value.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, value.count, 0, 0) }
    }

    func testIsImageName() {
        XCTAssertTrue(isImageName("SCR-1.png"))
        XCTAssertTrue(isImageName("Screenshot 2026-11-26 at 1.02.03 PM.png"))
        XCTAssertTrue(isImageName("a.JPEG"))
        XCTAssertTrue(isImageName("a.jpg"))
        XCTAssertTrue(isImageName("Screenshot 1.heic"), "macOS's HDR captures")
        XCTAssertFalse(isImageName(".Screenshot 2026-11-26.png"), "macOS writes a hidden file first")
        XCTAssertFalse(isImageName("a.gif"))
        XCTAssertFalse(isImageName("a.png.tmp"))
    }

    func testIsCapture() throws {
        let dir = try makeTempDir(self)
        func file(_ name: String) -> URL {
            let u = dir.appendingPathComponent(name)
            FileManager.default.createFile(atPath: u.path, contents: Data([1]))
            return u
        }
        XCTAssertTrue(isCapture(file("SCR-20261102-abc.png")), "Shottr's name is enough")
        XCTAssertTrue(isCapture(file("SCR-1.PNG")))
        XCTAssertFalse(isCapture(file("scr-1.png")), "prefix is case-sensitive")
        XCTAssertFalse(isCapture(file("Screenshot 1.png")), "an untagged image is not a capture")
        let native = file("Screenshot 2.png")
        tag(native)
        XCTAssertTrue(isCapture(native), "a tagged image is")
        let gif = file("SCR-1.gif")
        tag(gif)
        XCTAssertFalse(isCapture(gif), "only png and jpeg")
    }

    func testAttributeChangedBetweenSizeQueryAndRead() {
        for result in [-1, 1, 3] {
            var requests: [Int] = []
            let data = readAttribute { _, count in
                requests.append(count)
                return count == 0 ? 2 : result
            }
            XCTAssertNil(data)
            XCTAssertEqual(requests, [0, 2])
        }
    }

    func testExtendedAttribute() throws {
        let dir = try makeTempDir(self)
        let f = dir.appendingPathComponent("x.png")
        FileManager.default.createFile(atPath: f.path, contents: Data([1]))
        XCTAssertNil(extendedAttribute(screenCaptureAttribute, of: f))
        tag(f, screenCaptureAttribute, Data([7, 8]))
        XCTAssertEqual(extendedAttribute(screenCaptureAttribute, of: f), Data([7, 8]))
        tag(f, "com.example.empty", Data())
        XCTAssertEqual(extendedAttribute("com.example.empty", of: f), Data())
        XCTAssertNil(extendedAttribute(screenCaptureAttribute, of: dir.appendingPathComponent("missing")))
    }

    func testCaptureRect() throws {
        func plist(_ v: Any) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: v, format: .binary, options: 0)
        }
        XCTAssertEqual(
            captureRect(attribute: try plist([2775.0, 45.0, 660.0, 1342.0])),
            CGRect(x: 2775, y: 45, width: 660, height: 1342))
        XCTAssertNil(captureRect(attribute: nil))
        XCTAssertNil(captureRect(attribute: Data([1, 2, 3])), "not a property list")
        XCTAssertNil(captureRect(attribute: try plist([1.0, 2.0, 3.0])), "three numbers")
        XCTAssertNil(captureRect(attribute: try plist([1.0, 2.0, 0.0, 4.0])), "no width")
        XCTAssertNil(captureRect(attribute: try plist([1.0, 2.0, 3.0, 0.0])), "no height")
        XCTAssertNil(captureRect(attribute: try plist(["a"])), "not numbers")
    }

    func testIsFresh() {
        let now = Date()
        XCTAssertTrue(isFresh(created: now.addingTimeInterval(-5), now: now))
        XCTAssertFalse(isFresh(created: now.addingTimeInterval(-captureMaxAge), now: now), "moved in, not taken")
        XCTAssertFalse(isFresh(created: nil, now: now))
    }

    func testCreationDate() throws {
        let dir = try makeTempDir(self)
        let f = dir.appendingPathComponent("x.png")
        FileManager.default.createFile(atPath: f.path, contents: Data([1]))
        XCTAssertNotNil(creationDate(f))
        XCTAssertNil(creationDate(dir.appendingPathComponent("missing")))
    }

    func testListImages() throws {
        let dir = try makeTempDir(self)
        for name in ["SCR-a.png", "Screenshot b.jpeg", "notes.txt", ".hidden.png", "SCR-c.heic"] {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data())
        }
        XCTAssertEqual(Set(listImages(in: dir)), ["SCR-a.png", "Screenshot b.jpeg", "SCR-c.heic"])
        XCTAssertEqual(listImages(in: URL(fileURLWithPath: "/nonexistent/\(UUID())")), [])
    }

    func testNewImages() {
        XCTAssertEqual(newImages(current: ["a.png", "c.png", "b.png"], known: ["a.png"]), ["b.png", "c.png"])
        XCTAssertEqual(newImages(current: ["a.png"], known: ["a.png", "0.png"]), [])
    }

    func testScreenshotFolder() {
        let home = URL(fileURLWithPath: "/Users/someone")
        XCTAssertEqual(screenshotFolder(location: nil, home: home).path, "/Users/someone/Desktop")
        XCTAssertEqual(screenshotFolder(location: "  ", home: home).path, "/Users/someone/Desktop")
        XCTAssertEqual(screenshotFolder(location: "~/Pictures/Shots", home: home).path, "/Users/someone/Pictures/Shots")
        XCTAssertEqual(screenshotFolder(location: "/Volumes/x", home: home).path, "/Volumes/x")
    }

    func testUniqueFolders() {
        let a = URL(fileURLWithPath: "/a")
        let b = URL(fileURLWithPath: "/b")
        XCTAssertEqual(uniqueFolders([a, b, URL(fileURLWithPath: "/a/"), URL(fileURLWithPath: "/b/../a")]), [a, b])
    }

    func testWriteCheck() {
        XCTAssertEqual(writeCheck(size: 0, lastSize: -1, tries: 0, maxTries: 20), .retry)
        XCTAssertEqual(writeCheck(size: 10, lastSize: -1, tries: 0, maxTries: 20), .retry, "first size seen")
        XCTAssertEqual(writeCheck(size: 20, lastSize: 10, tries: 1, maxTries: 20), .retry, "still growing")
        XCTAssertEqual(writeCheck(size: 20, lastSize: 20, tries: 2, maxTries: 20), .ready)
        XCTAssertEqual(writeCheck(size: 0, lastSize: 0, tries: 2, maxTries: 20), .retry, "empty is never stable")
        XCTAssertEqual(writeCheck(size: 30, lastSize: 20, tries: 21, maxTries: 20), .ready, "out of tries, take it")
        XCTAssertEqual(writeCheck(size: 0, lastSize: 0, tries: 21, maxTries: 20), .giveUp, "out of tries, still empty")
        XCTAssertEqual(
            writeCheck(size: 5, lastSize: 0, tries: 20, maxTries: 20), .retry, "tries equal to max still retries")
    }

    func testWriteCheckCompleteFile() {
        XCTAssertEqual(
            writeCheck(size: 10, lastSize: -1, tries: 0, maxTries: 60, complete: true), .ready,
            "a whole image goes at the first look")
        XCTAssertEqual(
            writeCheck(size: 0, lastSize: -1, tries: 0, maxTries: 60, complete: true), .retry,
            "an empty file is never whole")
    }

    func testWriteCheckNeedsSteadySize() {
        XCTAssertEqual(
            writeCheck(size: 20, lastSize: 20, tries: 1, maxTries: 60, steady: 1, needed: 3), .retry,
            "one equal size is 50 ms, too short a pause to trust")
        XCTAssertEqual(writeCheck(size: 20, lastSize: 20, tries: 2, maxTries: 60, steady: 2, needed: 3), .retry)
        XCTAssertEqual(
            writeCheck(size: 20, lastSize: 20, tries: 3, maxTries: 60, steady: 3, needed: 3), .ready,
            "held for 150 ms")
        XCTAssertEqual(
            writeCheck(size: 30, lastSize: 20, tries: 4, maxTries: 60, steady: 0, needed: 3), .retry,
            "it grew again: start over")
    }

    func testEndsImage() {
        XCTAssertTrue(endsImage([0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]), "PNG IEND and CRC")
        XCTAssertTrue(endsImage([0x12, 0xFF, 0xD9]), "JPEG end of image")
        XCTAssertFalse(endsImage([0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60]), "PNG cut one byte short")
        XCTAssertFalse(endsImage([1, 2, 3, 4, 5, 6, 7, 8]), "a PNG still being written")
        XCTAssertFalse(endsImage([]))
    }

    func testFileTailOfWholeAndPartPNG() throws {
        let dir = try makeTempDir(self)
        let url = dir.appendingPathComponent("a.png")
        let ctx = CGContext(
            data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        XCTAssertTrue(endsImage(fileTail(url)))
        let whole = try Data(contentsOf: url)
        try whole.prefix(whole.count - 4).write(to: url)
        XCTAssertFalse(endsImage(fileTail(url)), "a half-written file waits")
        XCTAssertEqual(fileTail(dir.appendingPathComponent("missing.png")), [])
    }

    func testFileSize() throws {
        let dir = try makeTempDir(self)
        let f = dir.appendingPathComponent("x")
        FileManager.default.createFile(atPath: f.path, contents: Data(count: 7))
        XCTAssertEqual(fileSize(f), 7)
        XCTAssertEqual(fileSize(dir.appendingPathComponent("missing")), 0)
    }
}

final class CaptureWatcherTests: XCTestCase {
    func testDefaults() {
        let w = CaptureWatcher(directory: URL(fileURLWithPath: "/x"))
        XCTAssertEqual(w.pollInterval, 0.05)
        XCTAssertEqual(w.maxTries, 60)
        w.onCapture(URL(fileURLWithPath: "/x/y"))  // the default handler does nothing
    }

    func testStartFailsOnMissingFolder() {
        let path = "/nonexistent/\(UUID())"
        let w = CaptureWatcher(directory: URL(fileURLWithPath: path))
        XCTAssertThrowsError(try w.start()) { error in
            XCTAssertEqual(error as? WatchError, .cannotOpen(path))
        }
    }

    func testNewCaptureIsReportedOnceWritten() throws {
        let dir = try makeTempDir(self)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("SCR-old.png").path, contents: Data([1]))
        let w = CaptureWatcher(directory: dir, pollInterval: 0.01)
        var seen: [URL] = []
        w.onCapture = { seen.append($0) }
        try w.start()
        defer { w.stop() }
        XCTAssertEqual(w.known, ["SCR-old.png"], "captures already there are not new")

        FileManager.default.createFile(atPath: dir.appendingPathComponent("notes.txt").path, contents: Data([1]))
        FileManager.default.createFile(atPath: dir.appendingPathComponent("photo.png").path, contents: Data([1]))
        let native = dir.appendingPathComponent("Screenshot 1.png")
        FileManager.default.createFile(atPath: native.path, contents: Data([1, 2]))
        _ = Data([1]).withUnsafeBytes { setxattr(native.path, screenCaptureAttribute, $0.baseAddress, 1, 0, 0) }
        FileManager.default.createFile(
            atPath: dir.appendingPathComponent("SCR-new.png").path, contents: Data([1, 2, 3]))
        spin(until: { seen.count == 2 }, timeout: 5)
        XCTAssertEqual(
            Set(seen.map(\.lastPathComponent)), ["SCR-new.png", "Screenshot 1.png"],
            "an untagged image is not a capture")
        XCTAssertEqual(w.known, ["SCR-old.png", "SCR-new.png", "Screenshot 1.png", "photo.png"])
    }

    func testOldScreenshotMovedInIsIgnored() throws {
        let dir = try makeTempDir(self)
        let f = dir.appendingPathComponent("SCR-old.png")
        FileManager.default.createFile(atPath: f.path, contents: Data([1]))
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: f.path)
        let w = CaptureWatcher(directory: dir)
        var called = false
        w.onCapture = { _ in called = true }
        w.waitUntilWritten(f, lastSize: 1, tries: 1, steady: 3)
        XCTAssertFalse(called)
    }

    func testWholeCaptureGoesAtFirstLook() throws {
        let dir = try makeTempDir(self)
        let f = dir.appendingPathComponent("SCR-whole.png")
        let ctx = CGContext(
            data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let dest = CGImageDestinationCreateWithURL(f as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let w = CaptureWatcher(directory: dir)
        var got: URL?
        w.onCapture = { got = $0 }
        // The first look, size never seen before: only its end marker can make it ready.
        w.waitUntilWritten(f, lastSize: -1, tries: 0, steady: 0)
        XCTAssertEqual(got, f)
    }

    func testScanWithNothingNew() throws {
        let dir = try makeTempDir(self)
        let w = CaptureWatcher(directory: dir)
        var called = false
        w.onCapture = { _ in called = true }
        w.scan()
        XCTAssertFalse(called)
    }

    func testEmptyCaptureIsDroppedAfterMaxTries() throws {
        let dir = try makeTempDir(self)
        let f = dir.appendingPathComponent("SCR-empty.png")
        FileManager.default.createFile(atPath: f.path, contents: Data())
        let w = CaptureWatcher(directory: dir, maxTries: 3)
        var called = false
        w.onCapture = { _ in called = true }
        // The last try: still empty, so it is dropped without scheduling another.
        w.waitUntilWritten(f, lastSize: 0, tries: 4, steady: 3)
        XCTAssertFalse(called)
    }

    func testStopClosesTheFolder() throws {
        let dir = try makeTempDir(self)
        let w = CaptureWatcher(directory: dir)
        try w.start()
        w.stop()
        w.stop()  // a second stop is harmless
        var called = false
        w.onCapture = { _ in called = true }
        FileManager.default.createFile(atPath: dir.appendingPathComponent("SCR-late.png").path, contents: Data([1]))
        var done = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { done = true }
        spin { done }
        XCTAssertFalse(called, "a stopped watcher reports nothing")
    }
}

extension CaptureWatcherTests {
    func testStopDuringDeliveryCancelsRemainderOfScan() throws {
        let dir = try makeTempDir(self)
        let watcher = CaptureWatcher(directory: dir)
        try watcher.start()
        var seen: [String] = []
        watcher.onCapture = { [weak watcher] url in
            seen.append(url.lastPathComponent)
            watcher?.stop()
        }
        for name in ["SCR-a.png", "SCR-b.png"] {
            try Data(pngEnd).write(to: dir.appendingPathComponent(name))
        }
        watcher.scan()
        XCTAssertEqual(seen, ["SCR-a.png"])
    }

    func testQueuedWriteCheckCannotOutliveStopOrCrossRestart() throws {
        for restart in [false, true] {
            let dir = try makeTempDir(self)
            let watcher = CaptureWatcher(directory: dir, pollInterval: 0.01)
            var seen: [URL] = []
            watcher.onCapture = { seen.append($0) }
            try watcher.start()
            defer { watcher.stop() }
            let pending = dir.appendingPathComponent("SCR-pending.png")
            try Data().write(to: pending)
            watcher.scan()  // Schedule a retry before the file is complete.
            watcher.stop()
            try Data(pngEnd).write(to: pending)
            if restart { try watcher.start() }
            var drained = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { drained = true }
            spin { drained }
            XCTAssertTrue(drained)
            XCTAssertTrue(seen.isEmpty, "Retired capture reported after restart=\(restart): \(seen)")
        }
    }
}
