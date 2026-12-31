import AppKit
import ApplicationServices
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import ShotPrompt
@testable import ShotPromptCore

final class CaptureExtrasTests: XCTestCase {
    func testCaptureRegion() {
        let px = CGSize(width: 400, height: 200)
        // A drag up-left or down-right gives the same rectangle.
        let r = CGRect(x: 100, y: 300, width: 200, height: 100)
        XCTAssertEqual(
            captureRegion(
                down: CGPoint(x: 100, y: 400), up: CGPoint(x: 300, y: 300), upAge: 1,
                imagePixels: px, scale: 2), r)
        XCTAssertEqual(
            captureRegion(
                down: CGPoint(x: 300, y: 300), up: CGPoint(x: 100, y: 400), upAge: 1,
                imagePixels: px, scale: 2), r)
        // A few pixels off is the same capture.
        XCTAssertEqual(
            captureRegion(
                down: CGPoint(x: 100, y: 400), up: CGPoint(x: 302.5, y: 301), upAge: 1,
                imagePixels: px, scale: 2)?.width, 202.5)
        // A click (window capture), a size that does not match, an old drag, no drag.
        XCTAssertNil(
            captureRegion(down: CGPoint(x: 5, y: 5), up: CGPoint(x: 5, y: 5), upAge: 1, imagePixels: px, scale: 2))
        XCTAssertNil(captureRegion(down: .zero, up: CGPoint(x: 300, y: 100), upAge: 1, imagePixels: px, scale: 2))
        XCTAssertNil(
            captureRegion(
                down: CGPoint(x: 100, y: 400), up: CGPoint(x: 300, y: 300), upAge: 20,
                imagePixels: px, scale: 2))
        XCTAssertNil(
            captureRegion(
                down: CGPoint(x: 100, y: 400), up: CGPoint(x: 300, y: 300), upAge: -1,
                imagePixels: px, scale: 2))
        XCTAssertNil(captureRegion(down: nil, up: .zero, upAge: 1, imagePixels: px, scale: 2))
        XCTAssertNil(captureRegion(down: .zero, up: nil, upAge: 1, imagePixels: px, scale: 2))
        XCTAssertNil(captureRegion(down: .zero, up: CGPoint(x: 1, y: 1), upAge: 1, imagePixels: px, scale: 0))
    }

    func testCoordinates() {
        XCTAssertEqual(
            topLeft(CGRect(x: 10, y: 700, width: 100, height: 50), primaryHeight: 1000),
            CGRect(x: 10, y: 250, width: 100, height: 50))
        XCTAssertEqual(center(CGRect(x: 0, y: 0, width: 10, height: 20)), CGPoint(x: 5, y: 10))
    }

    func testDescribeElement() {
        XCTAssertEqual(
            describeElement([ElementInfo(role: "AXTextArea"), ElementInfo(role: "AXApplication", title: "TextEdit")]),
            "TextArea")
        XCTAssertNil(describeElement([]))
        XCTAssertNil(describeElement([ElementInfo()]))
        let button = ElementInfo(
            role: "AXButton", title: "Merge", domID: "merge", classes: ["btn", "primary", "x", "y"])
        XCTAssertEqual(describeElement([button]), "Button \u{201C}Merge\u{201D} #merge .btn.primary.x")
        // The nearest named ancestor, past unnamed ones, not the window or the page.
        let group = ElementInfo(role: "AXGroup", label: "Checks")
        XCTAssertEqual(
            describeElement([button, ElementInfo(role: "AXGroup"), group]),
            "Button \u{201C}Merge\u{201D} #merge .btn.primary.x in Group \u{201C}Checks\u{201D}")
        XCTAssertEqual(
            describeElement([
                button, ElementInfo(role: "AXWebArea", title: "GitHub"),
                ElementInfo(role: "AXWindow", title: "w"),
            ]),
            "Button \u{201C}Merge\u{201D} #merge .btn.primary.x")
        // Static text names itself; a text field's value (what you typed) never shows.
        XCTAssertEqual(
            describeElement([ElementInfo(role: "AXStaticText", value: "Build failed")]),
            "StaticText \u{201C}Build failed\u{201D}")
        XCTAssertEqual(describeElement([ElementInfo(role: "AXTextField", value: "hunter2")]), "TextField")
        XCTAssertEqual(describeElement([ElementInfo(role: "custom")]), "custom")
    }

    func testOutlineRectAndWindowShotAdds() {
        let window = CGRect(x: 100, y: 50, width: 500, height: 400)
        XCTAssertEqual(
            outlineRect(
                region: CGRect(x: 200, y: 100, width: 50, height: 20), window: window,
                shotPixels: CGSize(width: 1000, height: 800)),
            CGRect(x: 200, y: 100, width: 100, height: 40))
        XCTAssertNil(
            outlineRect(
                region: CGRect(x: 0, y: 0, width: 50, height: 20), window: window,
                shotPixels: CGSize(width: 1000, height: 800)))
        XCTAssertNil(outlineRect(region: .zero, window: .zero, shotPixels: .zero))
        XCTAssertTrue(
            windowShotAdds(capturePixels: CGSize(width: 100, height: 100), shotPixels: CGSize(width: 1000, height: 800))
        )
        XCTAssertFalse(
            windowShotAdds(capturePixels: CGSize(width: 996, height: 804), shotPixels: CGSize(width: 1000, height: 800))
        )
    }

    func testCaptureThumbnail() throws {
        let dir = try makeTempDir(self)
        let wide = dir.appendingPathComponent("wide.png")
        let small = dir.appendingPathComponent("small.png")
        let strip = dir.appendingPathComponent("strip.png")
        writePNG(wide, width: 3024, height: 1964)
        writePNG(small, width: 100, height: 80)
        writePNG(strip, width: 4000, height: 20)
        let t = try XCTUnwrap(captureThumbnail(of: wide))
        XCTAssertEqual(min(t.width, t.height), 160, "short side fills the icon on Retina")
        XCTAssertEqual(Double(t.width) / Double(t.height), 3024.0 / 1964.0, accuracy: 0.02, "aspect kept")
        let s = try XCTUnwrap(captureThumbnail(of: small))
        XCTAssertEqual([s.width, s.height], [100, 80], "never larger than the capture")
        let st = try XCTUnwrap(captureThumbnail(of: strip))
        XCTAssertEqual(max(st.width, st.height), 1600, "a very wide capture is capped")
        XCTAssertNil(captureThumbnail(of: dir.appendingPathComponent("missing.png")))
    }

    func writePNG(_ url: URL, width: Int, height: Int) {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
    }

    // The red channel minus the green one at a pixel (top-left origin): high on the outline.
    func redness(_ url: URL, _ x: Int, _ y: Int) -> Int {
        let image = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithURL(url as CFURL, nil)!, 0, nil)!
        var px = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(
            data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return Int(px[0]) - Int(px[1])
    }

    func testFailedOutlineDestinationPreservesOriginal() throws {
        let url = try makeTempDir(self).appendingPathComponent("original.png")
        writePNG(url, width: 80, height: 60)
        let before = try Data(contentsOf: url)
        var requested: URL?
        XCTAssertFalse(
            drawOutline(on: url, rect: CGRect(x: 5, y: 5, width: 20, height: 20)) { target in
                requested = target
                return nil
            })
        XCTAssertEqual(requested, url)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testDrawOutlineAndPixelSize() throws {
        let dir = try makeTempDir(self)
        let url = dir.appendingPathComponent("w.png")
        writePNG(url, width: 300, height: 200)
        XCTAssertEqual(pixelSize(of: url), CGSize(width: 300, height: 200))
        XCTAssertTrue(drawOutline(on: url, rect: CGRect(x: 50, y: 40, width: 100, height: 60)))
        XCTAssertEqual(pixelSize(of: url), CGSize(width: 300, height: 200))
        XCTAssertGreaterThan(redness(url, 48, 70), 100, "left edge, just outside the capture")
        XCTAssertGreaterThan(redness(url, 100, 38), 100, "top edge, measured from the top")
        XCTAssertLessThan(redness(url, 100, 70), 10, "inside stays white")
        XCTAssertLessThan(redness(url, 50, 70), 10, "the capture's own edge is not covered")
        XCTAssertLessThan(redness(url, 250, 150), 10, "outside stays white")

        let text = dir.appendingPathComponent("x.txt")
        try "no".write(to: text, atomically: true, encoding: .utf8)
        XCTAssertNil(pixelSize(of: text))
        XCTAssertFalse(drawOutline(on: text, rect: .zero))
    }

    func testPickWindow() {
        let windows = [
            ListedWindow(id: 1, pid: 9, layer: 0, bounds: CGRect(x: 0, y: 0, width: 100, height: 100)),
            ListedWindow(id: 2, pid: 5, layer: 25, bounds: CGRect(x: 0, y: 0, width: 900, height: 900)),
            ListedWindow(id: 3, pid: 5, layer: 0, bounds: CGRect(x: 0, y: 0, width: 300, height: 300)),
            ListedWindow(id: 4, pid: 5, layer: 0, bounds: CGRect(x: 400, y: 0, width: 300, height: 300)),
        ]
        // The app's frontmost normal window, or the one under the capture.
        XCTAssertEqual(pickWindow(windows, pid: 5, at: nil)?.id, 3)
        XCTAssertEqual(pickWindow(windows, pid: 5, at: CGPoint(x: 500, y: 100))?.id, 4)
        XCTAssertEqual(pickWindow(windows, pid: 5, at: CGPoint(x: 2000, y: 100))?.id, 3)
        XCTAssertNil(pickWindow(windows, pid: 7, at: nil))
    }

    func testImageGuide() {
        XCTAssertNil(imageGuide(captures: 1, windowShot: false))
        XCTAssertEqual(
            imageGuide(captures: 1, windowShot: true),
            "Images: 1 is your capture; 2 is the whole window it was taken in, the capture outlined in red.")
        XCTAssertEqual(imageGuide(captures: 2, windowShot: false), "Images: 1 is your capture; 2 is another capture.")
        XCTAssertEqual(
            imageGuide(captures: 4, windowShot: false),
            "Images: 1 is your capture; 2 to 4 are more captures, in the order taken.")
    }
}

extension CaptureExtrasTests {
    private func window(_ id: Int, pid: Int32 = 10, layer: Int = 0, x: CGFloat = 200) -> [String: Any] {
        [
            kCGWindowNumber as String: id,
            kCGWindowOwnerPID as String: pid,
            kCGWindowLayer as String: layer,
            kCGWindowBounds as String: CGRect(x: x, y: 60, width: 150, height: 100).dictionaryRepresentation,
        ]
    }

    func testWindowCaptureChoosesMatchingAppAndOutlinesRegionAtPixelScale() throws {
        let root = try makeTempDir(self)
        let source = root.appendingPathComponent("crop.png")
        writePNG(source, width: 100, height: 60)
        let original = try Data(contentsOf: source)
        let info = [[:], window(1, pid: 11), window(2, layer: 1), window(3, x: 0), window(4)]
        let region = CGRect(x: 225, y: 80, width: 50, height: 30)
        let result = Controller.windowShot(info: info, pid: 10, region: region, capture: source, directory: root) {
            task in
            XCTAssertEqual(task.executableURL?.path, "/usr/sbin/screencapture")
            let args = try XCTUnwrap(task.arguments)
            XCTAssertEqual(Array(args.dropLast()), ["-x", "-o", "-l", "4"])
            let output = URL(fileURLWithPath: try XCTUnwrap(args.last))
            XCTAssertEqual(output.deletingLastPathComponent().path, root.path)
            self.writePNG(output, width: 300, height: 200)
            return true
        }
        let image = try XCTUnwrap(result)
        XCTAssertGreaterThan(redness(image, 48, 70), 100)
        XCTAssertGreaterThan(redness(image, 100, 38), 100)
        XCTAssertLessThan(redness(image, 100, 70), 10)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testWindowCaptureDiscardsInvalidPartialAndDuplicateFiles() throws {
        let root = try makeTempDir(self)
        let source = root.appendingPathComponent("whole.png")
        writePNG(source, width: 300, height: 200)
        let original = try Data(contentsOf: source)
        for scenario in ["throw", "failed", "invalid", "duplicate"] {
            var attempted = false
            let result = Controller.windowShot(
                info: [window(7)], pid: 10, region: nil, capture: source, directory: root
            ) { task in
                attempted = true
                let output = URL(fileURLWithPath: try XCTUnwrap(task.arguments?.last))
                if scenario == "invalid" {
                    try Data("broken".utf8).write(to: output)
                } else {
                    self.writePNG(output, width: scenario == "duplicate" ? 300 : 600, height: 200)
                }
                if scenario == "throw" { throw CocoaError(.fileWriteUnknown) }
                return scenario != "failed"
            }
            XCTAssertTrue(attempted)
            XCTAssertNil(result, scenario)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["whole.png"], scenario)
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
        for (pid, destination) in [(Int32(11), root), (10, source)] {
            XCTAssertNil(
                Controller.windowShot(info: [window(7)], pid: pid, region: nil, capture: source, directory: destination)
                { _ in
                    XCTFail("A missing window or unusable output directory must prevent capture")
                    return false
                })
        }
    }
}

extension CaptureExtrasTests {
    func testLocalServerLookupRequiresOneListenerAndOneFolder() {
        let page = WindowInfo(document: "http://localhost:8080/test", webURL: "http://localhost:8081")
        var calls = [[String]]()
        let folder = Controller.serverFolder(page) { task in
            XCTAssertEqual(task.executableURL?.path, "/usr/sbin/lsof")
            calls.append(task.arguments ?? [])
            return Data((calls.count == 1 ? "p92\nf1\np92\nf2" : "p92\nfcwd\nn/tmp/a b").utf8)
        }
        XCTAssertEqual(folder, "/tmp/a b")
        XCTAssertEqual(calls, [["-nP", "-iTCP:8080", "-sTCP:LISTEN", "-Fp"], ["-a", "-p", "92", "-d", "cwd", "-Fn"]])
        XCTAssertNil(
            Controller.serverFolder(WindowInfo(document: "https://example.org:8080")) { _ in
                XCTFail("Remote addresses must not trigger process lookup")
                return Data()
            })
        let fallback = WindowInfo(webURL: "http://127.0.0.1:4321")
        for output in ["", "p1\np2"] {
            XCTAssertNil(
                Controller.serverFolder(fallback) { task in
                    XCTAssertEqual(task.arguments?[1], "-iTCP:4321")
                    return Data(output.utf8)
                })
        }
        XCTAssertNil(Controller.serverFolder(fallback) { _ in throw CocoaError(.fileReadUnknown) })
        XCTAssertNil(
            Controller.serverFolder(fallback) { task in
                Data((task.arguments?.first == "-a" ? "n/tmp/a\nn/tmp/b" : "p1").utf8)
            })
    }

    func testContextSkipsAccessibilityWhenDisabledOrDenied() {
        let app = NSRunningApplication.current
        var settings = ContextSettings.defaults
        settings.title = false
        settings.url = false
        settings.element = false
        settings.autoProject = false
        for enabled in [false, true] {
            settings.title = enabled
            var checked = false
            let info = Controller.readWindow(
                app, settings: settings,
                trusted: {
                    checked = true
                    return false
                },
                attribute: { _, _ in
                    XCTFail("Unexpected accessibility read")
                    return nil
                })
            XCTAssertEqual(checked, enabled)
            XCTAssertEqual(info.appName, app.localizedName)
            XCTAssertEqual(info.bundleID, app.bundleIdentifier)
            XCTAssertNil(info.title)
            XCTAssertNil(info.document)
            XCTAssertNil(info.webURL)
        }
    }

    func testWindowContextPrefersDocumentThenNearestWebArea() {
        let root = AXUIElementCreateApplication(101)
        let child = AXUIElementCreateApplication(102)
        let sibling = AXUIElementCreateApplication(103)
        let deep = AXUIElementCreateApplication(104)
        let page = "https://example.org/path"
        for document in [page, nil] {
            for asURL in [false, true] {
                let info = Controller.readWindow(
                    .current, settings: .defaults, trusted: { true }, now: { 0 },
                    attribute: { node, name in
                        switch name {
                        case kAXFocusedWindowAttribute: return root
                        case kAXTitleAttribute: return "Tab" as NSString
                        case kAXDocumentAttribute: return document as NSString?
                        case kAXChildrenAttribute:
                            XCTAssertNil(document)
                            if node === root { return [child, sibling] as NSArray }
                            if node === child { return [deep] as NSArray }
                            return nil
                        case kAXRoleAttribute:
                            XCTAssertNil(document)
                            XCTAssertFalse(node === deep)
                            return (node === sibling ? "AXWebArea" : "AXGroup") as NSString
                        case "AXURL":
                            if asURL { return NSURL(string: page) }
                            return page as NSString
                        default:
                            XCTFail(name)
                            return nil
                        }
                    })
                XCTAssertEqual(info.title, "Tab")
                XCTAssertEqual(info.document, document)
                XCTAssertEqual(info.webURL, document == nil ? page : nil)
            }
        }
    }

    func testMalformedWindowAndCyclicAccessibilityTree() {
        let missing = Controller.readWindow(
            .current, settings: .defaults, trusted: { true }, now: { 0 },
            attribute: { _, name in
                XCTAssertEqual(name, kAXFocusedWindowAttribute)
                return "invalid" as NSString
            })
        XCTAssertNil(missing.title)
        let root = AXUIElementCreateApplication(101)
        var visits = 0
        var childReads = 0
        let info = Controller.readWindow(
            .current, settings: .defaults, trusted: { true }, now: { 0 },
            attribute: { _, name in
                if name == kAXFocusedWindowAttribute { return root }
                if name == kAXRoleAttribute { visits += 1 }
                if name == kAXChildrenAttribute {
                    childReads += 1
                    return [root, root] as NSArray
                }
                return nil
            })
        XCTAssertNil(info.webURL)
        XCTAssertEqual(visits, webAreaSearchLimit)
        XCTAssertEqual(childReads, webAreaSearchLimit / 2)
    }
}

extension CaptureExtrasTests {
    func testWebAreaDeadlineStopsBeforeReadingQueuedPage() {
        let root = AXUIElementCreateApplication(101)
        let page = AXUIElementCreateApplication(102)
        for elapsed in [webAreaSearchSeconds.nextDown, webAreaSearchSeconds, webAreaSearchSeconds.nextUp] {
            var clock: TimeInterval = 0
            var readPage = false
            let address = "https://example.org/queued"
            let info = Controller.readWindow(
                .current, settings: .defaults, trusted: { true }, now: { clock },
                attribute: { node, name in
                    if name == kAXFocusedWindowAttribute { return root }
                    if node === page {
                        readPage = true
                        if name == kAXRoleAttribute { return "AXWebArea" as NSString }
                        if name == "AXURL" { return address as NSString }
                    }
                    if node === root, name == kAXChildrenAttribute {
                        clock = elapsed
                        return [page] as NSArray
                    }
                    return nil
                })
            XCTAssertEqual(clock, elapsed)
            XCTAssertEqual(readPage, elapsed < webAreaSearchSeconds)
            XCTAssertEqual(info.webURL, elapsed < webAreaSearchSeconds ? address : nil)
        }
    }
}

extension CaptureExtrasTests {
    func testElementRejectsUntrustedMissingAndForeignHitsBeforeReadingAttributes() {
        XCTAssertNil(
            Controller.element(
                at: .zero, appPID: -1,
                trusted: {
                    XCTFail("Invalid process must short-circuit before the trust check")
                    return false
                }))
        enum Failure: CaseIterable { case denied, hitError, missing, unknownOwner, foreign }
        for failure in Failure.allCases {
            let result = Controller.element(
                at: CGPoint(x: 14, y: 25), appPID: 101, trusted: { failure != .denied },
                hitTest: { _, x, y, hit in
                    XCTAssertNotEqual(failure, .denied)
                    XCTAssertEqual(x, 14)
                    XCTAssertEqual(y, 25)
                    if failure == .hitError { return .cannotComplete }
                    if failure != .missing { hit.pointee = AXUIElementCreateApplication(101) }
                    return .success
                },
                owner: { _, pid in
                    XCTAssertTrue(failure == .unknownOwner || failure == .foreign)
                    pid.pointee = failure == .foreign ? 202 : 101
                    return failure == .unknownOwner ? .cannotComplete : .success
                },
                attribute: { _, name in
                    XCTFail("Read \(name) without an owned hit")
                    return nil
                })
            XCTAssertNil(result)
        }
    }

    func testElementSkipsEditableValuesAndStopsAtForeignParent() {
        let field = AXUIElementCreateApplication(101)
        let group = AXUIElementCreateApplication(102)
        let foreign = AXUIElementCreateApplication(103)
        let result = Controller.element(
            at: .zero, appPID: 101, trusted: { true },
            hitTest: { _, _, _, hit in
                hit.pointee = field
                return .success
            },
            owner: { node, pid in
                pid.pointee = node === foreign ? 202 : 101
                return .success
            },
            attribute: { node, name in
                XCTAssertFalse(node === foreign)
                switch name {
                case kAXRoleAttribute: return (node === field ? "AXTextField" : "AXGroup") as NSString
                case kAXSubroleAttribute: return node === field ? "AXSecureTextField" as NSString : nil
                case kAXValueAttribute:
                    XCTFail("Requested an editable or container value")
                    return nil
                case kAXTitleAttribute, kAXDescriptionAttribute:
                    XCTFail("Read an unverified name")
                    return nil
                case kAXParentAttribute: return node === field ? group : foreign
                case "AXDOMIdentifier": return node === field ? "login" as NSString : nil
                case "AXDOMClassList": return node === field ? ["input"] as NSArray : nil
                default: return nil
                }
            })
        XCTAssertEqual(result, "TextField #login .input")
    }

    func testStaticTextRequiresAnOwnedPathOutsideEditors() {
        let label = AXUIElementCreateApplication(101)
        let parent = AXUIElementCreateApplication(102)
        let window = AXUIElementCreateApplication(103)
        for kind in [
            "ordinary", "AXTextArea", "AXTextField", "AXComboBox", "editable", "highest", "secure", "unknown",
            "foreign", "cycle",
            "invalid",
        ] {
            var visits = 0
            var reads = 0
            let result = Controller.element(
                at: .zero, appPID: 101, trusted: { true },
                hitTest: { _, _, _, hit in
                    hit.pointee = label
                    return .success
                },
                owner: { node, pid in
                    pid.pointee = kind == "foreign" && node === window ? 202 : 101
                    return .success
                },
                attribute: { node, name in
                    switch name {
                    case kAXRoleAttribute:
                        visits += 1
                        if node === label { return "AXStaticText" as NSString }
                        if node === window { return "AXWindow" as NSString }
                        if kind == "unknown" { return nil }
                        return (kind.hasPrefix("AX") ? kind : "AXGroup") as NSString
                    case kAXSubroleAttribute:
                        return kind == "secure" && node === parent ? "AXSecureTextField" as NSString : nil
                    case "AXEditableAncestor":
                        return kind == "editable" && node === parent ? parent : nil
                    case "AXHighestEditableAncestor":
                        return kind == "highest" && node === label ? parent : nil
                    case kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute:
                        if node === label {
                            XCTAssertEqual(kind, "ordinary")
                            if name == kAXValueAttribute {
                                reads += 1
                                return "Ready" as NSString
                            }
                        }
                        return nil
                    case kAXParentAttribute:
                        if kind == "cycle" { return label }
                        if kind == "invalid" { return "invalid" as NSString }
                        return node === label ? parent : window
                    default: return nil
                    }
                })
            if kind == "cycle" { XCTAssertEqual(visits, 8) }
            XCTAssertEqual(reads, kind == "ordinary" ? 1 : 0, kind)
            XCTAssertEqual(result, kind == "ordinary" ? "StaticText “Ready”" : "StaticText", kind)
        }
    }
}

extension CaptureExtrasTests {
    func testEditorDescendantsNeverRequestNames() {
        for role in ["AXHeading", "AXLink"] {
            for direct in [true, false] {
                let roles = (direct ? [] : ["AXStaticText"]) + [role, "AXTextArea", "AXWindow"]
                let result = syntheticElement(roles) { _, name in
                    XCTFail("Requested \(name) inside an editor")
                    return "private draft" as NSString
                }
                XCTAssertEqual(result, direct ? String(role.dropFirst(2)) : "StaticText")
            }
        }
    }

    func testElementNamesRequireOwnedRootWithinEightNodes() {
        let path = ["AXButton", "AXGroup"] + Array(repeating: "AXGroup", count: 5)
        let safe = syntheticElement(path + ["AXApplication"]) { index, name in
            if index == 0 && name == kAXTitleAttribute { return "Run" as NSString }
            if index == 1 && name == kAXDescriptionAttribute { return "Build" as NSString }
            return nil
        }
        XCTAssertEqual(safe, "Button “Run” in Group “Build”")
        let truncated = syntheticElement(path + ["AXGroup", "AXWindow"]) { _, name in
            XCTFail("Requested \(name) before verifying the root")
            return nil
        }
        XCTAssertEqual(truncated, "Button")
    }

    private func syntheticElement(_ roles: [String], readName: (Int, String) -> CFTypeRef?) -> String? {
        let nodes = roles.indices.map { AXUIElementCreateApplication(pid_t(100 + $0)) }
        return Controller.element(
            at: .zero, appPID: 101, trusted: { true },
            hitTest: { _, _, _, hit in
                hit.pointee = nodes[0]
                return .success
            },
            owner: { _, pid in
                pid.pointee = 101
                return .success
            },
            attribute: { node, name in
                guard let index = nodes.firstIndex(where: { $0 === node }) else {
                    XCTFail("Unexpected node")
                    return nil
                }
                switch name {
                case kAXRoleAttribute: return roles[index] as NSString
                case kAXParentAttribute: return index + 1 < nodes.count ? nodes[index + 1] : nil
                case kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute: return readName(index, name)
                default: return nil
                }
            })
    }
}

extension CaptureExtrasTests {
    func testEditorLookupFailuresBlockNamesBeforeAnyContentRead() {
        let label = AXUIElementCreateApplication(101)
        let window = AXUIElementCreateApplication(102)
        for failedKey in ["AXRole", "AXSubrole", "AXEditableAncestor", "AXHighestEditableAncestor"] {
            for failure in [AXError.cannotComplete, .invalidUIElement, .apiDisabled, .success] {
                var reachedFailure = false
                let result = Controller.element(
                    at: .zero, appPID: 101, trusted: { true },
                    hitTest: { _, _, _, hit in
                        hit.pointee = label
                        return .success
                    },
                    owner: { _, pid in
                        pid.pointee = 101
                        return .success
                    },
                    attribute: { node, name in
                        try Controller.readAXAttribute(node, name) { element, key, value in
                            let keyName = key as String
                            if element === window && keyName == failedKey {
                                reachedFailure = true
                                // Even a success without a value is not proof of absence.
                                return failure
                            }
                            switch keyName {
                            case kAXRoleAttribute:
                                value.pointee = (element === label ? "AXStaticText" : "AXWindow") as NSString
                                return .success
                            case kAXParentAttribute:
                                value.pointee = window
                                return .success
                            case kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute:
                                XCTFail("Read content after \(failedKey) failed")
                                return .noValue
                            case "AXEditableAncestor": return .noValue
                            default: return .attributeUnsupported
                            }
                        }
                    })
                XCTAssertTrue(reachedFailure, failedKey)
                XCTAssertNil(result, failedKey)
            }
        }
    }
}

extension CaptureExtrasTests {
    @MainActor
    func testLateThumbnailDoesNotRebuildReplacedChipsAndCurrentLoadRestoresFocus() async throws {
        _ = NSApplication.shared
        let root = try makeTempDir(self)
        let primary = root.appendingPathComponent("primary.png")
        let removed = root.appendingPathComponent("removed.png")
        let extra = root.appendingPathComponent("extra.png")
        writePNG(primary, width: 80, height: 60)
        writePNG(removed, width: 50, height: 40)
        writePNG(extra, width: 30, height: 20)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = Controller(
            captureDirs: [], initialFolder: root.path, replyPasteboard: { board }, resetFolder: { root.path })
        defer { owner.closeMirror() }
        let (panel, _) = owner.buildPromptPanel(
            capture: primary, anchor: NSRect(x: 700, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: .clipboard,
            modelConfiguration: nil
        ) { _ in }
        panel.keyable = false
        let content = try XCTUnwrap(panel.contentView)
        let thumb = try XCTUnwrap(content.subviews.compactMap { $0 as? ThumbView }.first)
        func chip() throws -> ChipButton {
            try XCTUnwrap(content.subviews.compactMap { $0 as? ChipButton }.first)
        }
        owner.replaceAttachments(context: CaptureContext(), images: [removed])
        owner.loadThumbnail(removed)
        owner.replaceAttachments(context: CaptureContext(), images: [extra])
        let current = try chip()
        XCTAssertTrue(panel.makeFirstResponder(current))
        // The serial queue delivers the primary after the removed image.
        let icon = NSView()
        icon.wantsLayer = true
        owner.loadThumbnail(primary, iconView: icon)
        let deadline = ContinuousClock.now + .seconds(5)
        while thumb.image == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(thumb.image?.size, NSSize(width: 80, height: 60))
        XCTAssertNotNil(icon.layer?.contents)
        XCTAssertTrue(try chip() === current)
        owner.loadThumbnail(extra)
        let refreshDeadline = ContinuousClock.now + .seconds(5)
        while current.superview != nil && ContinuousClock.now < refreshDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let refreshed = try chip()
        XCTAssertFalse(refreshed === current)
        XCTAssertTrue(panel.firstResponder === refreshed)
        XCTAssertEqual(refreshed.accessibilityLabel(), "Capture 2. Space to show, Delete to remove")
        XCTAssertFalse(panel.isVisible)
    }
}
