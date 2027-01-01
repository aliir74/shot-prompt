import AppIntents
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest

final class PhoneTests: XCTestCase {
    func testRecordingType() {
        XCTAssertTrue(Recording.isMovie(type: .quickTimeMovie, filename: "capture"))
        XCTAssertTrue(Recording.isMovie(type: .data, filename: "capture.MP4"))
        XCTAssertFalse(Recording.isMovie(type: .png, filename: "capture.png"))
    }

    func testRecordingFramesRespectOrderRotationAndLimit() async throws {
        // One second of four increasingly bright gray frames, 2048x160, rotated 90 degrees.
        let url = try XCTUnwrap(Bundle(for: PhoneTests.self).url(forResource: "levels", withExtension: "mp4"))
        for limit in [2, 4] {
            let frames = try await Recording.prepare(from: url, limit: limit).frames
            XCTAssertEqual(frames.count, limit)
            var previous = -1
            for frame in frames {
                XCTAssertTrue(frame.starts(with: [0xff, 0xd8]))
                let image = try XCTUnwrap(UIImage(data: frame)?.cgImage)
                XCTAssertGreaterThan(image.height, image.width)
                XCTAssertLessThanOrEqual(image.height, 1920)
                let gray = try XCTUnwrap(
                    CGContext(
                        data: nil, width: 1, height: 1, bitsPerComponent: 8,
                        bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
                gray.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let value = Int(try XCTUnwrap(gray.data).load(as: UInt8.self))
                XCTAssertGreaterThan(value, previous)
                previous = value
            }
        }
    }

    func testLargeVideoStillOffersFrames() async throws {
        let url = try XCTUnwrap(Bundle(for: PhoneTests.self).url(forResource: "levels", withExtension: "mp4"))
        let copy = try Recording.copy(url)
        let file = try FileHandle(forWritingTo: copy.url)
        // The file alone fits. The first frame pushes the request past the cap.
        let size = PhoneShot.maxBytes / 4 * 3 - 1024
        XCTAssertTrue(Recording.fits(frames: [], videoSizes: [size]))
        try file.truncate(atOffset: UInt64(size))
        try file.close()
        let result = try await copy.consume(limit: 1)
        XCTAssertEqual(result.frames.count, 1)
        XCTAssertNil(result.original)
        XCTAssertFalse(result.unsupportedFormat)
    }

    func testOversizedUnsupportedVideoStillExplainsTheFormat() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("0000ftyp3gp40000".utf8).write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(PhoneShot.maxBytes + 1))
        try file.close()
        let previews = [Data([1])]
        let result = try Recording.prepared(frames: previews, from: url)
        XCTAssertTrue(result.unsupportedFormat)
        XCTAssertNil(result.original)
        XCTAssertEqual(result.frames, previews)
    }

    func testRecordingReservesSpaceForLaterSelections() {
        XCTAssertEqual(Recording.slots(used: 0, reserving: 0), 4)
        XCTAssertEqual(Recording.slots(used: 1, reserving: 2), 1)
        XCTAssertEqual(Recording.slots(used: 4, reserving: 0), 0)
    }

    func testInvalidRecordingCleansUpOnlyTheCopy() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        try Data("invalid".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let recording = try Recording.copy(source)
        do {
            _ = try await recording.consume(limit: 4)
            XCTFail("Invalid recording accepted")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    @MainActor func testPromptScrollsPastThreeLinesWithoutReplacingText() {
        let view = PromptEditor.makeEditor()
        XCTAssertNil(view.textLayoutManager, "Keep the prompt off the viewport rendering path")
        view.frame = CGRect(x: 0, y: 0, width: 360, height: 86)
        var draft = ""
        let editor = PromptEditor(text: .init(get: { draft }, set: { draft = $0 }), typing: .constant(true))
        let coordinator = editor.makeCoordinator()
        view.delegate = coordinator
        for line in 1...12 {
            view.insertText("Line \(line) of the prompt.\n")
            view.layoutIfNeeded()
            XCTAssertEqual(draft, view.text)
            XCTAssertEqual(view.selectedRange.location, draft.utf16.count)
        }
        XCTAssertTrue(draft.hasPrefix("Line 1 of the prompt.\n"))
        XCTAssertTrue(draft.hasSuffix("Line 12 of the prompt.\n"))
        XCTAssertGreaterThan(view.contentSize.height, view.bounds.height)
    }

    @MainActor func testEndingEditingDefersFocusChangeUntilAfterViewUpdate() async {
        var typing = false
        let editor = PromptEditor(
            text: .constant("draft"),
            typing: .init(get: { typing }, set: { typing = $0 }))
        let coordinator = editor.makeCoordinator()
        let view = PromptEditor.makeEditor()
        coordinator.textViewDidBeginEditing(view)
        XCTAssertTrue(typing)
        coordinator.textViewDidEndEditing(view)
        XCTAssertTrue(typing)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        withExtendedLifetime((view, coordinator)) { XCTAssertFalse(typing) }
    }

    @MainActor func testSharedObjects() async throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).image {
            UIColor.red.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        }
        let object = NSItemProvider(item: image, typeIdentifier: UTType.image.identifier)
        let bytes = try await SharePayload.load(object, .image)
        var draft = Draft()
        try draft.addImage(bytes)
        XCTAssertEqual(draft.images.count, 1)
        let text = NSItemProvider(item: "A note 📝" as NSString, typeIdentifier: UTType.plainText.identifier)
        let note = try await SharePayload.load(text, .plainText)
        XCTAssertEqual(String(data: note, encoding: .utf8), "A note 📝")
        let link = URL(string: "https://example.org/item?id=2")!
        let page = NSItemProvider(item: link as NSURL, typeIdentifier: UTType.url.identifier)
        let url = try await SharePayload.load(page, .url)
        XCTAssertEqual(URL(dataRepresentation: url, relativeTo: nil), link)
    }

    @MainActor func testFileBackedScreenshot() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        let png = UIGraphicsImageRenderer(size: CGSize(width: 30, height: 60)).pngData { _ in }
        try png.write(to: url)
        let file = NSItemProvider()
        file.registerFileRepresentation(forTypeIdentifier: UTType.png.identifier, fileOptions: [], visibility: .all) {
            reply in
            reply(url, false, nil)
            return nil
        }
        let payload = try await SharePayload.load(file, .image)
        XCTAssertNoThrow(try Draft.jpeg(payload))

        let item = NSItemProvider(item: url as NSURL, typeIdentifier: UTType.png.identifier)
        let fromURL = try await SharePayload.load(item, .image)
        XCTAssertNoThrow(try Draft.jpeg(fromURL))
    }

    @MainActor func testScreenshotWithMultipleRepresentations() async throws {
        let png = UIGraphicsImageRenderer(size: CGSize(width: 30, height: 60)).pngData { _ in }
        let item = NSItemProvider()
        item.registerDataRepresentation(forTypeIdentifier: UTType.image.identifier, visibility: .all) { reply in
            reply(Data(), nil)
            return nil
        }
        item.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { reply in
            reply(png, nil)
            return nil
        }
        let payload = try await SharePayload.load(item, .image)
        XCTAssertNoThrow(try Draft.jpeg(payload))
    }

    @MainActor func testConcreteImageObjectWithEmptyGenericData() async throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30)).image { _ in }
        let item = NSItemProvider(item: image, typeIdentifier: UTType.png.identifier)
        item.registerDataRepresentation(forTypeIdentifier: UTType.image.identifier, visibility: .all) { reply in
            reply(Data(), nil)
            return nil
        }
        let payload = try await SharePayload.load(item, .image)
        XCTAssertNoThrow(try Draft.jpeg(payload))
    }

    func testOversizedFileBackedPDFReportsLimit() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(count: PhoneShot.maxBytes + 1).write(to: url)
        let file = NSItemProvider()
        file.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [], visibility: .all) {
            reply in
            reply(url, false, nil)
            return nil
        }
        do {
            _ = try await SharePayload.load(file, .pdf)
            XCTFail("Accepted oversized PDF")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("25 MB"), error.localizedDescription)
        }
    }

    func testDuplicateEndpoints() throws {
        let home = try Receiver(address: "Home-Mac.example.ts.net:443", token: "test")
        let peers = home.environments([
            "https://home-mac.example.ts.net/",
            "https://work-mac.example.ts.net:8444",
            "https://WORK-MAC.example.ts.net:8444",
        ])
        XCTAssertEqual(peers.map(\.name), ["Home Mac", "Work Mac"])
        XCTAssertEqual(home.preferred(in: peers, saved: "https://home-mac.example.ts.net"), home)
    }

    func testDataProvider() async throws {
        let note = NSItemProvider()
        note.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { reply in
            reply(Data("Hello".utf8), nil)
            return nil
        }
        let value = try await SharePayload.load(note, .plainText)
        XCTAssertEqual(value, Data("Hello".utf8))
    }

    @MainActor func testImageWithoutCaption() throws {
        let composer = Composer(defaults: .standard, connection: nil)
        composer.receiver = try Receiver(address: "work-mac.example.ts.net:8444", token: "test")
        composer.draft.target = Destination(id: "a", title: "One", detail: "Work")
        XCTAssertFalse(composer.canSend)
        composer.draft.images = [Data([1])]
        XCTAssertTrue(composer.canSend)
        composer.draft.prompt = "  \n"
        XCTAssertTrue(composer.canSend)
        XCTAssertEqual(composer.draft.message, "")
        composer.draft.images = []
        XCTAssertFalse(composer.canSend)
    }

    @MainActor func testEnvironmentSwitchAndReset() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var home = try Receiver(address: "home-mac.example.ts.net:8444", token: "test")
        home.peers = [
            "https://work-mac.example.ts.net:8444", "https://home-mac.example.ts.net:8444/",
            "https://other.different.ts.net:8444", "http://wrong.example.ts.net",
            "https://bad.example.ts.net/path", "https://office-mac.example.ts.net:8444",
        ]
        let composer = Composer(defaults: defaults, connection: nil)
        composer.connect(home)
        await composer.discover()
        XCTAssertEqual(composer.environments.map(\.name), ["Home Mac", "Work Mac", "Office Mac"])
        XCTAssertEqual(composer.receiver?.name, "Work Mac")
        let project = Destination(id: "a", title: "One", detail: "Work")
        composer.rows = [project]
        composer.select(project)
        composer.draft.prompt = "Keep this text"
        composer.draft.images = [Data([1])]
        composer.draft.model = ["model": "test"]
        composer.choose(home)
        XCTAssertNil(composer.draft.target)
        XCTAssertNil(composer.draft.model)
        XCTAssertTrue(composer.rows.isEmpty)
        XCTAssertEqual(composer.draft.prompt, "Keep this text")
        XCTAssertEqual(composer.draft.images, [Data([1])])
        XCTAssertFalse(composer.canSend)
        composer.reset()
        XCTAssertEqual(composer.receiver?.name, "Work Mac")
        composer.setDefault(home)
        let share = Composer(defaults: defaults, connection: nil)
        share.connect(home)
        await share.discover()
        XCTAssertEqual(share.receiver, home)
        share.draft.submittedTo = home.url
        share.choose(share.environments[1])
        XCTAssertEqual(share.receiver, home)
    }

    @MainActor private func assertReturn(
        _ composer: Composer, _ expected: [String] = [],
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        var opened: [String] = []
        await composer.returnToSource { url in
            opened.append(url.absoluteString)
            return true
        }
        XCTAssertEqual(opened, expected, file: file, line: line)
    }

    @MainActor func testReturnToSourceOnlyOnceAfterConfirmedSend() async throws {
        let composer = Composer(defaults: .standard, connection: nil)
        var incoming = Draft()
        incoming.images = [Data([1])]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(incoming.id.uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try incoming.save(to: url)
        try composer.receiveCapture(url, returnApp: "com.example.reader")
        for state in [PhoneReceipt.State.pending, .failed] {
            composer.receipt = PhoneReceipt(state, "Not sent")
            await assertReturn(composer)
        }
        composer.draft.id = UUID()  // A rejection rotates the submission ID.
        composer.receipt = PhoneReceipt(.sent, "Sent")
        await assertReturn(
            composer, ["shortcuts://run-shortcut?name=ShotPrompt%20Return&input=text&text=com.example.reader"])
        await assertReturn(composer)
    }

    @MainActor func testDirectReturnDoesNotOpenShortcuts() async throws {
        var incoming = Draft()
        incoming.images = [Data([1])]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(incoming.id.uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try incoming.save(to: url)
        let composer = Composer(defaults: .standard, connection: nil)
        for (source, expected) in [
            ("com.hammerandchisel.discord", "discord://"),
            ("COM.HAMMERANDCHISEL.DISCORD", "discord://"),
            ("com.apple.mobileslideshow", "photos-redirect://"),
            ("md.obsidian", "obsidian://"),
            ("com.tinyspeck.chatlyio", "slack://"),
            ("ph.telegra.Telegraph", "tg://"),
            ("net.whatsapp.WhatsApp", "whatsapp://"),
            ("com.spotify.client", "spotify://"),
            ("com.google.ios.youtube", "youtube://"),
            ("com.burbn.instagram", "instagram://"),
            ("com.google.Gmail", "googlegmail://"),
        ] {
            try composer.receiveCapture(url, returnApp: source)
            XCTAssertNil(composer.receipt)
            await assertReturn(composer)
            composer.receipt = PhoneReceipt(.pending, "Pending")
            await assertReturn(composer)
            composer.receipt = PhoneReceipt(.sent, "Sent")
            await assertReturn(composer, [expected])
            await assertReturn(composer)
        }
    }

    @MainActor func testRejectedDirectURLFallsBackUnlessCancelled() async throws {
        var incoming = Draft()
        incoming.images = [Data([1])]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(incoming.id.uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try incoming.save(to: url)
        for cancel in [false, true] {
            let composer = Composer(defaults: .standard, connection: nil)
            try composer.receiveCapture(url, returnApp: "com.hammerandchisel.discord")
            composer.receipt = PhoneReceipt(.sent, "Sent")
            var attempts: [String] = []
            await composer.returnToSource { url in
                attempts.append(url.absoluteString)
                if cancel { composer.cancelReturn() }
                return false
            }
            let fallback =
                "shortcuts://run-shortcut?name=ShotPrompt%20Return&input=text&text=com.hammerandchisel.discord"
            XCTAssertEqual(attempts, cancel ? ["discord://"] : ["discord://", fallback])
            await assertReturn(composer)
        }
    }

    @MainActor func testNoReturnForInvalidSourceOrAbandonedCapture() async throws {
        var incoming = Draft()
        incoming.images = [Data([1])]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(incoming.id.uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try incoming.save(to: url)
        for source in [
            nil, "", "Reader", "com.example.reader&input=other", "com.apple.springboard",
            "com.apple.SpringBoard", Bundle.main.bundleIdentifier, Bundle.main.bundleIdentifier?.uppercased(),
        ] {
            let composer = Composer(defaults: .standard, connection: nil)
            try composer.receiveCapture(url, returnApp: source)
            composer.receipt = PhoneReceipt(.sent, "Sent")
            await assertReturn(composer)
        }
        for abandon in ["background", "reset", "removed", "saved", "full"] {
            let composer = Composer(defaults: .standard, connection: nil)
            if abandon == "full" { composer.draft.images = Array(repeating: Data([2]), count: PhoneShot.maxImages) }
            try composer.receiveCapture(url, returnApp: "com.example.reader")
            switch abandon {
            case "background": composer.cancelReturn()
            case "reset": composer.reset()
            case "removed": composer.draft.images = [Data([2])]
            case "saved": try composer.load(url)
            default: break
            }
            composer.receipt = PhoneReceipt(.sent, "Sent")
            await assertReturn(composer)
        }
    }

    @MainActor func testLateCaptureDoesNotReplaceTyping() async throws {
        let composer = Composer(defaults: .standard, connection: nil)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var incoming = Draft()
        incoming.images = [Data([1])]
        try PropertyListEncoder().encode(incoming).write(to: url)
        let id = composer.draft.id
        composer.draft.prompt = "Keep typing"
        try composer.receiveCapture(url, returnApp: "com.example.reader")
        XCTAssertEqual(composer.draft.prompt, "Keep typing")
        XCTAssertEqual(composer.draft.id, id)
        XCTAssertEqual(composer.draft.images, incoming.images)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let merged = url.deletingLastPathComponent().appendingPathComponent(id.uuidString)
        defer { try? FileManager.default.removeItem(at: merged) }
        XCTAssertEqual(try Draft.read(merged).prompt, "Keep typing")
        XCTAssertEqual(try Draft.read(merged).images, incoming.images)
        composer.receipt = PhoneReceipt(.sent, "Sent")
        await assertReturn(
            composer, ["shortcuts://run-shortcut?name=ShotPrompt%20Return&input=text&text=com.example.reader"])
    }

    @MainActor func testLateCaptureStaysSavedForFullOrSubmittedDraft() throws {
        let composer = Composer(defaults: .standard, connection: nil)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var incoming = Draft()
        incoming.images = [Data([2])]
        try PropertyListEncoder().encode(incoming).write(to: url)
        composer.draft.images = Array(repeating: Data([1]), count: PhoneShot.maxImages)
        try composer.receiveCapture(url)
        XCTAssertEqual(composer.draft.images.count, PhoneShot.maxImages)
        composer.draft.images = []
        composer.draft.prompt = "Already sent"
        composer.draft.submittedTo = URL(string: "https://home.test")
        try composer.receiveCapture(url)
        XCTAssertTrue(composer.draft.images.isEmpty)
        XCTAssertNotNil(composer.notice)
        composer.reset()
        try composer.receiveCapture(url)
        XCTAssertEqual(composer.draft.id, incoming.id)
    }

    @MainActor func testPeerCacheUpdateKeepsProjectAndText() async throws {
        let composer = Composer(defaults: .standard, connection: nil)
        var home = try Receiver(address: "home-mac.example.ts.net", token: "test")
        composer.connection = home
        composer.receiver = home
        composer.select(Destination(id: "id", title: "Home project", detail: "Home"))
        composer.draft.prompt = "Keep typing"
        home.peers = ["https://work-mac.example.ts.net"]
        composer.connect(home)
        await composer.discover()
        XCTAssertEqual(composer.receiver?.url, home.url)
        XCTAssertEqual(composer.draft.target?.id, "id")
        XCTAssertEqual(composer.draft.prompt, "Keep typing")
    }

    @MainActor func testProjectRestorationAndModelReadiness() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var work = try Receiver(address: "work-mac.example.ts.net", token: "test")
        work.peers = []
        defaults.set(["id": "last", "date": Date(), "receiver": work.url.absoluteString], forKey: "recent")
        let composer = Composer(defaults: defaults, connection: nil)
        composer.connect(work)
        let last = Destination(id: "last", title: "Last", detail: "Work")
        composer.draft.target = last
        composer.draft.selectedOn = work.url
        XCTAssertNil(composer.modelRevision)
        await composer.discover()
        let original = try XCTUnwrap(composer.modelRevision)
        composer.draft.submittedTo = work.url
        XCTAssertNil(composer.modelRevision)
        // A synchronous rejection can get a new draft ID before SwiftUI
        // observes the intermediate submitted state.
        composer.draft.id = UUID()
        composer.draft.submittedTo = nil
        XCTAssertNotEqual(try XCTUnwrap(composer.modelRevision), original)
        composer.rows = [Destination(id: "first", title: "First", detail: "Work"), last]
        composer.loading = true
        composer.reset()
        XCTAssertTrue(composer.loading)
        XCTAssertEqual(composer.draft.target, last)
        // The extension writes the recent project while the app stays alive.
        let other = Destination(id: "other", title: "Other", detail: "Work")
        composer.rows.append(other)
        defaults.set(["id": "other", "date": Date(), "receiver": work.url.absoluteString], forKey: "recent")
        composer.syncDefault()
        XCTAssertEqual(composer.draft.target, last)
        composer.reset()
        XCTAssertEqual(composer.draft.target, other)
    }

    func testGalleryResetsOnLoadAndFollowsChangesWithinDraft() {
        var draft = Draft()
        let empty = draft.gallery
        draft.images = [Data([1]), Data([2]), Data([3])]
        let three = draft.gallery
        XCTAssertEqual(three.page(after: empty, current: 0), 2)
        XCTAssertEqual(three.page(after: Draft().gallery, current: 0), 0)
        draft.images.removeLast()
        XCTAssertEqual(draft.gallery.page(after: three, current: 2), 1)
        XCTAssertEqual(draft.gallery.page(after: three, current: 0), 0)
        XCTAssertEqual(empty.page(after: three, current: 2), 0)
        draft.id = UUID()
        XCTAssertEqual(draft.gallery.page(after: three, current: 2), 0)
    }

    func testStaleRemoveCannotRemoveAnotherPhoto() {
        var images = [Data([0]), Data([1])]
        images.remove(Data([0]), at: 0)
        images.remove(Data([0]), at: 0)
        images.remove(Data([1]), at: 1)
        XCTAssertEqual(images, [Data([1])])
    }

    @MainActor func testReopeningSameProjectRefreshesModels() throws {
        let composer = Composer(defaults: .standard, connection: nil)
        composer.receiver = try Receiver(address: "one.test", token: "test")
        let target = Destination(id: "one", title: "One", detail: "Example")
        composer.select(target)
        composer.rows = [target]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        for draft in [composer.draft, Draft()] {
            let prior = composer.modelRevision
            try PropertyListEncoder().encode(draft).write(to: url)
            try composer.load(url)
            XCTAssertEqual(composer.draft.target, target)
            XCTAssertNotEqual(prior, composer.modelRevision)
        }
    }

    @MainActor func testChangingReceiversDoesNotCopyPendingTarget() throws {
        let composer = Composer(defaults: .standard, connection: nil)
        let target = Destination(id: "a", title: "A", detail: "First")
        let current = Destination(id: "b", title: "B", detail: "Second")
        composer.draft.target = target
        composer.draft.submittedTo = URL(string: "https://one.test")!
        composer.receiver = try Receiver(address: "two.test", token: "test")
        composer.rows = [current]
        composer.reset()
        XCTAssertEqual(composer.draft.target, current)
        XCTAssertNil(composer.draft.submittedTo)
        XCTAssertEqual(composer.draft.selectedOn, composer.receiver?.url)
    }
}

extension PhoneTests {
    @MainActor func testPendingCaptureRetriesAfterFailureAndClearsOnlyOnSuccess() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let composer = Composer(defaults: defaults, connection: nil)
        var incoming = Draft()
        incoming.images = [Data([42])]
        let id = incoming.id.uuidString
        defaults.set(id, forKey: "capture")
        composer.busy = true
        ShotPromptApp.consumeCapture(composer: composer, defaults: defaults) {
            XCTFail("A busy composer must not touch the pending capture")
            return root
        }
        composer.busy = false
        ShotPromptApp.consumeCapture(composer: composer, defaults: defaults) { throw Problem("Unavailable") }
        XCTAssertEqual(defaults.string(forKey: "capture"), id)
        XCTAssertEqual(composer.error, "Unavailable")
        try incoming.save(to: root.appendingPathComponent(id))
        ShotPromptApp.consumeCapture(composer: composer, defaults: defaults) { root }
        XCTAssertNil(defaults.string(forKey: "capture"))
        XCTAssertEqual(composer.draft.images, incoming.images)
        XCTAssertNil(composer.error)
    }

    func testSharedTextLimitIncludesWrapperAndEscaping() throws {
        var draft = Draft()
        draft.context = [""]
        let remaining = PhoneShot.maxText - draft.message.utf8.count
        draft.context = []
        XCTAssertThrowsError(try draft.addSharedText(String(repeating: "x", count: remaining + 1)))
        XCTAssertThrowsError(try draft.addSharedText(String(repeating: "</capture-context>", count: 3000)))
        XCTAssertTrue(draft.context.isEmpty)
        try draft.addSharedText(String(repeating: "x", count: remaining))
        XCTAssertEqual(draft.message.utf8.count, PhoneShot.maxText)
        XCTAssertThrowsError(try draft.addSharedText("a"))
        XCTAssertEqual(draft.context.count, 1)
    }

    @MainActor func testShareImportPreservesOrderAndStripsLinkSecrets() async throws {
        let composer = Composer(defaults: .standard, connection: nil)
        for (type, text) in [(UTType.plainText, "Intro"), (.url, "https://example.org/page?id=5&token=private#anchor")]
        {
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { reply in
                reply(Data(text.utf8), nil)
                return nil
            }
            try await ShareController.read(provider, reserving: 0, into: composer)
        }
        XCTAssertEqual(composer.draft.context, ["Intro", "https://example.org/page?id=5"])
        do {
            try await ShareController.read(NSItemProvider(), reserving: 0, into: composer)
            XCTFail("Unexpected empty attachment")
        } catch is Problem {}
        XCTAssertEqual(composer.draft.context.count, 2)
    }
}

extension PhoneTests {
    @MainActor func testLongTargetLabelWrapsOnNarrowScreens() {
        let target = Destination(id: "a", title: String(repeating: "A long title ", count: 5), detail: "Local")
        let host = UIHostingController(rootView: TargetLabel(target: target))
        let narrow = host.sizeThatFits(in: CGSize(width: 240, height: 500))
        let wide = host.sizeThatFits(in: CGSize(width: 1600, height: 500))
        XCTAssertGreaterThan(narrow.height, wide.height)
        XCTAssertLessThanOrEqual(narrow.width, 240)
    }

    @MainActor func testOfflineComposerKeepsDraftWhenPresentedForSharing() async throws {
        let composer = Composer(defaults: .standard, connection: nil)
        composer.draft.prompt = "Review this capture"
        composer.draft.context = ["Reference"]
        let host = UIHostingController(rootView: ComposerView(composer: composer, close: {}))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 740))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        try await waitForSheet(window) {
            descendants(UITextView.self, in: host.view).contains { $0.text == composer.draft.prompt }
        }
        XCTAssertTrue(composer.draft.message.contains("Reference"))
        XCTAssertFalse(composer.canSend)
    }
}

extension PhoneTests {
    func testReceiverRetriesLostAcknowledgmentWithIdenticalShot() async throws {
        let receiver = try Receiver(address: "fixture.invalid:9443/", token: " fixture ")
        let shot = PhoneShot(
            id: UUID(), target: Destination(id: "p", title: "Project", detail: "Demo"), prompt: "hello",
            images: [Data([0, 1, 2])], model: nil)
        var requests: [URLRequest] = []
        let receipt: PhoneReceipt = try await receiver.call(.send, shot) { request in
            requests.append(request)
            if requests.count == 1 { throw URLError(.networkConnectionLost) }
            let response = HTTPURLResponse(url: receiver.url, statusCode: 202, httpVersion: nil, headerFields: nil)
            return (try JSONEncoder().encode(PhoneReceipt(.pending, "queued")), try XCTUnwrap(response))
        }
        XCTAssertEqual(receipt.state, .pending)
        XCTAssertEqual(requests.count, 2)
        let first = try XCTUnwrap(requests.first)
        XCTAssertEqual(first.url?.absoluteString, "https://fixture.invalid:9443/v1/send")
        XCTAssertEqual(first.httpMethod, "POST")
        XCTAssertEqual(first.timeoutInterval, 25)
        XCTAssertEqual(first.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertEqual(first.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(first.url, requests.last?.url)
        XCTAssertEqual(first.httpBody, requests.last?.httpBody)
        let sent = try JSONDecoder().decode(PhoneShot.self, from: XCTUnwrap(first.httpBody))
        XCTAssertEqual(sent.id, shot.id)
        XCTAssertEqual(sent.images, shot.images)
        XCTAssertEqual(sent.target, shot.target)
    }

    func testReceiverDistinguishesRejectedShotsFromServerErrors() async throws {
        let receiver = try Receiver(address: "fixture.invalid", token: "fixture")
        let cases: [(PhoneRoute, Int, String, String, Bool)] = [
            (.send, 400, #"{"message":"missing project"}"#, "missing project", true),
            (.send, 400, "", "Select the destination again and check your attachments.", true),
            (.sendVideo, 404, "", "Update ShotPrompt on the Mac or turn off video to send still frames.", true),
            (.sendVideo, 400, "", "Select the destination again and check your attachments.", true),
            (.send, 401, "", "The Mac rejected the token. Check Settings.", false),
            (.models, 404, "", "Update ShotPrompt on the Mac and check that it uses t3-dispatch.", false),
            (.status, 404, #"{"message":"unknown shot"}"#, "unknown shot", false),
            (.destinations, 503, "", "Receiver error (503).", false),
        ]
        for (route, status, body, message, rejected) in cases {
            var attempts = 0
            do {
                let _: String = try await receiver.call(route, "fixture") { _ in
                    attempts += 1
                    let response = HTTPURLResponse(
                        url: receiver.url, statusCode: status, httpVersion: nil, headerFields: nil)
                    return (Data(body.utf8), try XCTUnwrap(response))
                }
                XCTFail("Accepted HTTP \(status)")
            } catch {
                XCTAssertEqual(error is Rejection, rejected)
                XCTAssertEqual(error.localizedDescription, message)
            }
            XCTAssertEqual(attempts, 1)
        }
    }

    func testReceiverDiscoveryTimeoutAndResponseValidation() async throws {
        let receiver = try Receiver(address: "fixture.invalid", token: "fixture")
        let peers: [String] = try await receiver.call(.environments, "") { request in
            XCTAssertEqual(request.timeoutInterval, 5)
            XCTAssertEqual(request.url?.path, "/v1/environments")
            let response = HTTPURLResponse(url: receiver.url, statusCode: 200, httpVersion: nil, headerFields: nil)
            return (Data(#"["peer"]"#.utf8), try XCTUnwrap(response))
        }
        XCTAssertEqual(peers, ["peer"])
        do {
            let _: [String] = try await receiver.call(.environments, "") { _ in
                (Data(), URLResponse(url: receiver.url, mimeType: nil, expectedContentLength: 0, textEncodingName: nil))
            }
            XCTFail("Accepted a non-HTTP response")
        } catch let error as Problem {
            XCTAssertEqual(error.localizedDescription, "The receiver did not answer.")
        }
    }

    func testReceiverNeverRetriesCancellationOrCertificateErrorsAndStopsAfterOneRetry() async throws {
        let receiver = try Receiver(address: "fixture.invalid", token: "fixture")
        for code in [URLError.Code.cancelled, .serverCertificateUntrusted, .cannotConnectToHost] {
            var attempts = 0
            do {
                let _: String = try await receiver.call(.status, "fixture") { _ in
                    attempts += 1
                    throw URLError(code)
                }
                XCTFail("Transport failure ignored")
            } catch let failure as URLError {
                XCTAssertEqual(failure.code, code)
            }
            XCTAssertEqual(attempts, code == .cannotConnectToHost ? 2 : 1)
        }
    }
}

extension PhoneTests {
    func testEveryReceiverRouteUsesOneRootSlash() async throws {
        for origin in ["https://fixture.invalid:9443", "https://[::1]:8443", "https://fixture.invalid"] {
            for suffix in ["", "/"] {
                let receiver = try Receiver(address: origin + suffix, token: "fixture")
                for route in PhoneRoute.allCases {
                    let _: String = try await receiver.call(route, "fixture") { request in
                        XCTAssertEqual(request.url?.absoluteString, origin + route.rawValue)
                        let response = HTTPURLResponse(
                            url: receiver.url, statusCode: 200, httpVersion: nil, headerFields: nil)
                        return (Data(#""ok""#.utf8), try XCTUnwrap(response))
                    }
                }
                XCTAssertEqual(receiver.url.absoluteString, origin + suffix)
            }
        }
    }
}

extension PhoneTests {
    @MainActor private func showSheet<Content: View>(_ content: Content) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        window.rootViewController = UIHostingController(rootView: content)
        window.isHidden = false
        return window
    }

    @MainActor private func waitForSheet(
        _ window: UIWindow, timeout: Duration = .seconds(15), file: StaticString = #filePath, line: UInt = #line,
        until ready: () -> Bool
    ) async throws {
        // A slow layout can consume the timeout between selecting a project and
        // loading its models. Give SwiftUI at least 50 turns before failing.
        window.layoutIfNeeded()
        if ready() { return }
        let deadline = ContinuousClock.now + timeout
        var turns = 0
        repeat {
            try await Task.sleep(for: .milliseconds(25))
            window.layoutIfNeeded()
            if ready() { return }
            turns += 1
        } while turns < 50 || ContinuousClock.now < deadline
        XCTFail("Sheet did not reach the expected state", file: file, line: line)
    }

    @MainActor func testSheetWaitAllowsMultipleUpdatesAfterDeadline() async throws {
        let window = UIWindow()
        var checks = 0
        try await waitForSheet(window, timeout: .zero) {
            checks += 1
            return checks == 5
        }
        XCTAssertEqual(checks, 5)
    }

    @MainActor private func descendants<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        view.subviews.flatMap { child in
            [child as? T].compactMap { $0 } + descendants(type, in: child)
        }
    }

    @MainActor func testConnectionSheetLoadsSavedAddressAndSecureToken() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var original = try Receiver(address: "home-mac.example.ts.net:8444", token: "fixture-only")
        original.peers = ["https://work-mac.example.ts.net:8444"]
        let composer = Composer(defaults: defaults, connection: original)
        await composer.discover()
        let window = showSheet(ConnectionSheet(composer: composer))
        defer { window.isHidden = true }
        try await waitForSheet(window) {
            let fields = descendants(UITextField.self, in: window)
            return fields.contains { $0.text == original.url.absoluteString }
                && fields.contains { $0.isSecureTextEntry && $0.text == original.token }
        }
        XCTAssertEqual(composer.connection, original)
    }

    @MainActor func testAddressChangesClearOnlyThePreviousReceiversToken() throws {
        let saved = try Receiver(address: "home.invalid:8444", token: "fixture")
        let other = "https://other.invalid"
        var fields = ConnectionFields(saved)
        fields.address = saved.url.absoluteString
        XCTAssertEqual(fields.token, saved.token)
        fields.address = other
        XCTAssertEqual(fields.token, "")
        fields.address = saved.url.absoluteString
        XCTAssertEqual(fields.token, "")
        fields = ConnectionFields(saved)
        fields.address = ""
        XCTAssertEqual(fields.token, "")
        fields = ConnectionFields(saved)
        fields.token = "replacement"
        fields.address = other
        XCTAssertEqual(fields.token, "replacement")
        fields = ConnectionFields(nil)
        fields.token = "new"
        fields.address = other
        XCTAssertEqual(fields.token, "new")
    }

    @MainActor func testDestinationSheetGroupsRecentThreadsProjectsAndOverflow() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let composer = Composer(defaults: defaults, connection: nil)
        let window = showSheet(TargetSheet(composer: composer))
        defer { window.isHidden = true }
        try await waitForSheet(window) { !descendants(UICollectionView.self, in: window).isEmpty }
        let project = Destination(id: "project", title: "Project", detail: "Local")
        composer.select(project)
        composer.rows =
            [project]
            + (1...7).map { index in
                Destination(id: "t\(index)", title: "Thread \(index)", detail: "Local", thread: "thread-\(index)")
            }
        let sections = DestinationGroups(composer.rows)
        XCTAssertEqual(sections.recent.map(\.id), ["t1", "t2", "t3", "t4", "t5"])
        XCTAssertEqual(sections.projects.map(\.id), ["project"])
        XCTAssertEqual(sections.more.map(\.id), ["t6", "t7"])
        func groups() -> [Int] {
            guard let list = descendants(UICollectionView.self, in: window).first else { return [] }
            return (0..<list.numberOfSections).map { list.numberOfItems(inSection: $0) }.filter { $0 > 0 }
        }
        try await waitForSheet(window) { groups() == [5, 1, 2] }
        XCTAssertEqual(groups(), [5, 1, 2])
        composer.rows = [project, Destination(id: "second", title: "Second", detail: "Local")]
        try await waitForSheet(window) { groups() == [2] }
        XCTAssertEqual(groups(), [2])
        XCTAssertEqual(composer.draft.target, project)
    }
}

extension PhoneTests {
    private static func fixtureModels() -> Data {
        let json = """
            {"instance":"local","model":"model1","models":[
              {"instance":"local","provider":"Stub","id":"model1","name":"Test model",
               "efforts":[{"id":"high","label":"High"}],"effort":"high"}]}
            """
        return Data(json.utf8)
    }

    @MainActor func testConnectedComposerLoadsProjectAndPreservesAttachmentsThroughReceipt() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var work = try Receiver(address: "work-mac.fixture.ts.net", token: "fixture")
        work.peers = ["https://home-mac.fixture.ts.net"]
        let project = Destination(id: "p", title: "Project", detail: "Work")
        let thread = Destination(id: "t", title: "Review", detail: "Project", thread: "t")
        let composer = Composer(defaults: defaults, connection: work) { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, work.url.host)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            let input = try JSONDecoder().decode(String.self, from: XCTUnwrap(request.httpBody))
            let data: Data
            switch url.path {
            case PhoneRoute.projects.rawValue:
                XCTAssertEqual(input, "")
                data = try JSONEncoder().encode([thread, project])
            case PhoneRoute.models.rawValue:
                XCTAssertEqual(input, project.id)
                data = Self.fixtureModels()
            default:
                XCTFail("Unexpected composer request")
                throw URLError(.badURL)
            }
            return (
                data, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            )
        }
        let window = showSheet(ComposerView(composer: composer))
        defer { window.isHidden = true }
        try await waitForSheet(window) { composer.models != nil && !composer.loading }
        XCTAssertEqual(composer.draft.target, project)
        XCTAssertEqual(composer.models?.effortLabel, "High")
        XCTAssertNil(composer.draft.model)
        XCTAssertFalse(composer.canSend)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 40)).pngData { _ in }
        composer.draft.images = [image, image]
        composer.draft.context = ["Fixture reference"]
        composer.draft.prompt = "Compare these"
        composer.notice = "Saved locally"
        try await waitForSheet(window) {
            descendants(UITextView.self, in: window).contains { $0.text == "Compare these" }
        }
        XCTAssertTrue(composer.canSend)
        composer.select(thread)
        composer.draft.prompt = "Continue"
        try await waitForSheet(window) {
            descendants(UITextView.self, in: window).contains { $0.text == "Continue" }
        }
        XCTAssertNil(composer.models)
        XCTAssertNil(composer.modelRevision)
        composer.receipt = PhoneReceipt(.sent, "Delivered", appLink: "t3code://fixture")
        try await waitForSheet(window) { descendants(UITextView.self, in: window).isEmpty }
        XCTAssertEqual(composer.draft.images, [image, image])
        XCTAssertEqual(composer.draft.context, ["Fixture reference"])
    }

    @MainActor func testComposerRejectsLateDestinationAndModelResponses() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = try Receiver(address: "first.invalid", token: "fixture")
        let second = try Receiver(address: "second.invalid", token: "fixture")
        let old = Destination(id: "old", title: "Old", detail: "First")
        let new = Destination(id: "new", title: "New", detail: "Second")
        for fails in [false, true] {
            weak var active: Composer?
            let composer = Composer(defaults: defaults, connection: nil) { request in
                let url = try XCTUnwrap(request.url)
                let data: Data
                switch url.path {
                case PhoneRoute.projects.rawValue:
                    await MainActor.run { [weak active] in active?.choose(second) }
                    data = try JSONEncoder().encode([old])
                case PhoneRoute.models.rawValue:
                    await MainActor.run { [weak active] in active?.select(new) }
                    data = Self.fixtureModels()
                default:
                    XCTFail("Unexpected composer request")
                    throw URLError(.badURL)
                }
                if fails { throw Problem("Stale response") }
                return (
                    data, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                )
            }
            active = composer
            composer.environments = [first, second]
            composer.choose(first)
            await composer.refresh()
            XCTAssertEqual(composer.receiver, second)
            XCTAssertTrue(composer.rows.isEmpty)
            XCTAssertNil(composer.error)
            composer.select(old)
            await composer.loadModels()
            XCTAssertEqual(composer.draft.target, new)
            XCTAssertNil(composer.models)
            XCTAssertNil(composer.modelError)
        }
    }

    @MainActor func testComposerReportsDirectoryAndCatalogFailuresSeparately() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let composer = Composer(defaults: defaults, connection: nil) { request in
            switch request.url?.path {
            case PhoneRoute.projects.rawValue: throw Problem("Directory unavailable")
            case PhoneRoute.models.rawValue: throw Problem("Catalog unavailable")
            default: throw URLError(.badURL)
            }
        }
        composer.receiver = try Receiver(address: "fixture.invalid", token: "fixture")
        await composer.refresh()
        XCTAssertFalse(composer.loading)
        XCTAssertEqual(composer.error, "Directory unavailable")
        composer.select(Destination(id: "project", title: "New", detail: "Local"))
        await composer.loadModels()
        XCTAssertEqual(composer.modelError, "Catalog unavailable")
        XCTAssertEqual(composer.error, "Directory unavailable")
        XCTAssertNil(composer.models)
    }
}

extension PhoneTests {
    @MainActor func testConnectionProbeAndSearchUseTheirOwnReceiverCredentials() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = try Receiver(address: "current.invalid", token: "current-fixture")
        let candidate = try Receiver(address: "candidate.invalid:8443/", token: "candidate-fixture")
        let project = Destination(id: "p", title: "Project", detail: "Candidate")
        let thread = Destination(id: "t", title: "Review", detail: "Current", thread: "t")
        let composer = Composer(defaults: defaults, connection: current) { request in
            let url = try XCTUnwrap(request.url)
            let input = try JSONDecoder().decode(String.self, from: XCTUnwrap(request.httpBody))
            let rows: [Destination]
            switch url.absoluteString {
            case "https://candidate.invalid:8443/v1/projects":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer candidate-fixture")
                XCTAssertEqual(input, "")
                rows = [project]
            case "https://current.invalid/v1/destinations":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer current-fixture")
                XCTAssertEqual(input, "Review & notes")
                rows = [thread]
            default:
                throw URLError(.badURL)
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            return (try JSONEncoder().encode(rows), try XCTUnwrap(response))
        }
        composer.receiver = current
        let probe = try await composer.projects(on: candidate)
        XCTAssertEqual(probe, [project])
        let matches = try await composer.destinations(on: current, query: "Review & notes")
        XCTAssertEqual(matches, [thread])
        XCTAssertEqual(composer.connection, current)
        XCTAssertEqual(composer.receiver, current)
        XCTAssertTrue(composer.rows.isEmpty)
    }
}

extension PhoneTests {
    @MainActor private func sendingComposer(
        transport: @escaping Receiver.Transport
    ) throws -> (Composer, URL, UserDefaults) {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        }
        let composer = Composer(defaults: defaults, connection: nil, draftFolder: folder, transport: transport)
        composer.receiver = try Receiver(address: "fixture.invalid", token: "test")
        composer.select(Destination(id: "project", title: "Project", detail: "Local"))
        composer.draft.prompt = "  Hello  "
        return (composer, folder, defaults)
    }

    private static func reply(_ request: URLRequest, _ state: PhoneReceipt.State, code: Int = 200) throws -> (
        Data, URLResponse
    ) {
        let url = try XCTUnwrap(request.url)
        return (
            try JSONEncoder().encode(PhoneReceipt(state, "response")),
            try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil))
        )
    }

    @MainActor func testLargeCombinationStaysEditableBeforeWritingOrSending() async throws {
        let (composer, folder, _) = try sendingComposer { _ in
            XCTFail("Sent oversized videos")
            throw URLError(.badURL)
        }
        let clip = Recording.Import(frames: [Data([1])], original: Data(count: PhoneShot.maxBytes / 2))
        for _ in 0..<2 {
            composer.draft.append(clip)
            composer.includeVideo(try XCTUnwrap(composer.draft.clips?.last?.id)).wrappedValue = true
        }
        await composer.send()
        XCTAssertTrue(composer.error?.contains("25 MB") == true)
        XCTAssertNil(composer.draft.submittedTo)
        XCTAssertTrue(try Draft.saved(in: folder).isEmpty)
    }

    @MainActor func testOriginalRequiresConsentAndKeepsItsBytesOnRetry() async throws {
        let url = try XCTUnwrap(Bundle(for: PhoneTests.self).url(forResource: "levels", withExtension: "mp4"))
        let bytes = try Data(contentsOf: url)
        var attempts: [UUID] = []
        let (composer, folder, _) = try sendingComposer { request in
            XCTAssertEqual(request.url?.path, "/v1/send-video")
            let shot = try JSONDecoder().decode(PhoneShot.self, from: XCTUnwrap(request.httpBody))
            XCTAssertEqual(shot.videos, [bytes])
            XCTAssertEqual(shot.images.count, 2)
            attempts.append(shot.id)
            if attempts.count == 1 { throw URLError(.timedOut) }
            return try Self.reply(request, .sent)
        }
        composer.draft.append(try await Recording.prepare(from: url, limit: 2))
        XCTAssertNil(composer.draft.videos)
        let toggle = composer.includeVideo(try XCTUnwrap(composer.draft.clips?.first?.id))
        toggle.wrappedValue = true
        XCTAssertTrue(toggle.wrappedValue)
        await composer.send()
        toggle.wrappedValue = false
        let saved = try Draft.read(composer.draft.file(in: folder))
        XCTAssertEqual(saved.videos, [bytes])
        composer.draft = saved
        await composer.send()
        XCTAssertEqual(attempts, [saved.id, saved.id])
        XCTAssertEqual(composer.receipt?.state, .sent)
    }

    @MainActor func testRemovingPreviewDropsOnlyItsOriginalAndStaleToggleCannotSelectAnother() throws {
        let composer = Composer(connection: nil)
        let a = Data([1])
        let b = Data([2])
        composer.draft.append(.init(frames: [a, a], original: a))
        var next = Draft()
        next.append(.init(frames: [b], original: b))
        var textOnly = Draft(prompt: "typing")
        textOnly.appendCapture(next)
        XCTAssertEqual(textOnly.clips?.first?.frames, 0..<1)
        composer.draft.appendCapture(next)
        let old = composer.includeVideo(try XCTUnwrap(composer.draft.clips?.first?.id))
        old.wrappedValue = true
        XCTAssertEqual(composer.draft.videos, [a])
        composer.draft.removeImage(b, at: 0)
        XCTAssertEqual(composer.draft.images, [a, a, b])
        composer.draft.removeImage(a, at: 0)
        old.wrappedValue = true
        XCTAssertFalse(old.wrappedValue)
        XCTAssertNil(composer.draft.videos)
        XCTAssertEqual(composer.draft.clips?.first?.frames, 1..<2)
        XCTAssertEqual(composer.draft.clips?.first?.original, b)
    }

    @MainActor func testLostReplyRetriesSavedShotAndPollsSameID() async throws {
        var sent: [UUID] = []
        let (composer, folder, defaults) = try sendingComposer { request in
            let data = try XCTUnwrap(request.httpBody)
            if request.url?.path == PhoneRoute.status.rawValue {
                XCTAssertEqual(try JSONDecoder().decode(UUID.self, from: data), sent.first)
                return try Self.reply(request, .sent)
            }
            let shot = try JSONDecoder().decode(PhoneShot.self, from: data)
            XCTAssertEqual(shot.prompt, "Hello")
            sent.append(shot.id)
            if sent.count == 1 { throw URLError(.timedOut) }
            return try Self.reply(request, .pending)
        }
        let id = composer.draft.id
        await composer.send()
        XCTAssertTrue(composer.error?.contains("Retry uses the same request") == true)
        composer.loadFiles()
        let saved = try Draft.read(XCTUnwrap(composer.files.first))
        XCTAssertEqual(saved.id, id)
        XCTAssertEqual(saved.submittedTo, composer.receiver?.url)
        await composer.send()
        XCTAssertEqual(sent, [id, id])
        XCTAssertEqual(composer.receipt?.state, .sent)
        XCTAssertNil(composer.error)
        XCTAssertFalse(composer.busy)
        XCTAssertEqual(defaults.dictionary(forKey: "recent")?["id"] as? String, "project")
        XCTAssertTrue(try Draft.saved(in: folder).isEmpty)
    }

    @MainActor func testRejectedShotReplacesLockedFileWithEditableCopy() async throws {
        for code in [200, 400] {
            let (composer, folder, _) = try sendingComposer { try Self.reply($0, .failed, code: code) }
            let id = composer.draft.id
            await composer.send()
            XCTAssertNotEqual(composer.draft.id, id)
            XCTAssertEqual(composer.error, "response")
            XCTAssertNil(composer.receipt)
            let files = try Draft.saved(in: folder)
            XCTAssertEqual(files.count, 1)
            let saved = try Draft.read(XCTUnwrap(files.first))
            XCTAssertEqual(saved.id, composer.draft.id)
            XCTAssertNil(saved.submittedTo)
            XCTAssertEqual(saved.prompt, "  Hello  ")
        }
    }

    @MainActor func testSendPreflightAndFailedPersistenceNeverContactMac() async throws {
        let (composer, folder, _) = try sendingComposer { _ in
            XCTFail("Unexpected request")
            throw URLError(.badURL)
        }
        composer.draft.prompt = String(repeating: "é", count: PhoneShot.maxText / 2 + 1)
        await composer.send()
        XCTAssertTrue(composer.error?.contains("64 KB") == true)
        composer.draft.prompt = "Hello"
        composer.draft.submittedTo = URL(string: "https://other.invalid")
        await composer.send()
        XCTAssertTrue(composer.error?.contains("original Mac") == true)
        composer.draft.submittedTo = nil
        try FileManager.default.removeItem(at: folder)
        await composer.send()
        XCTAssertNil(composer.draft.submittedTo)
        XCTAssertFalse(composer.busy)
        XCTAssertNotNil(composer.error)
    }

    @MainActor func testDelayedReceiptDoesNotRemoveReplacementDraft() async throws {
        for code in [200, 400, 503] {
            weak var active: Composer?
            let (composer, folder, _) = try sendingComposer { request in
                await MainActor.run { [weak active] in
                    active?.reset()
                    active?.draft.prompt = "Replacement"
                    XCTAssertTrue(active?.store() == true)
                }
                return try Self.reply(request, code == 200 ? .sent : .failed, code: code)
            }
            active = composer
            let original = composer.draft.file(in: folder)
            await composer.send()
            XCTAssertNil(composer.receipt)
            XCTAssertNil(composer.error)
            XCTAssertFalse(composer.busy)
            XCTAssertEqual(try Draft.read(composer.draft.file(in: folder)).prompt, "Replacement")
            XCTAssertEqual(FileManager.default.fileExists(atPath: original.path), code != 200)
        }
    }
}

extension PhoneTests {
    private static func provider(_ type: UTType, data: Data) -> NSItemProvider {
        let item = NSItemProvider()
        item.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { reply in
            reply(data, nil)
            return nil
        }
        return item
    }

    @MainActor func testMixedShareReservesImageSlotAndContinuesAfterBadText() async throws {
        let (composer, _, _) = try sendingComposer { _ in throw URLError(.badURL) }
        let url = try XCTUnwrap(Bundle(for: PhoneTests.self).url(forResource: "levels", withExtension: "mp4"))
        let movie = NSItemProvider()
        movie.registerFileRepresentation(forTypeIdentifier: UTType.movie.identifier, fileOptions: [], visibility: .all)
        { reply in
            reply(url, false, nil)
            return nil
        }
        let png = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).pngData { _ in }
        let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 200, height: 100)).pdfData { context in
            context.beginPage()
            ("Page one" as NSString).draw(at: CGPoint(x: 10, y: 10), withAttributes: nil)
        }
        composer.importing = true
        await ShareController.readAll(
            [
                movie, Self.provider(.plainText, data: Data([0xff])), Self.provider(.pdf, data: pdf),
                Self.provider(.png, data: png),
            ], into: composer)
        XCTAssertFalse(composer.importing)
        XCTAssertEqual(composer.error, "Share UTF-8 text or an image.")
        XCTAssertEqual(composer.draft.clips?.first?.original, try Data(contentsOf: url))
        XCTAssertNil(composer.draft.videos)
        XCTAssertEqual(composer.draft.context.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }, ["Page one"])
        XCTAssertEqual(composer.draft.images.count, 4)
        for (index, bytes) in composer.draft.images.enumerated() {
            let image = try XCTUnwrap(UIImage(data: bytes))
            XCTAssertEqual(image.size.height > image.size.width, index < 3)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor func testUnsupportedSharesLeaveExistingDraftUntouched() async throws {
        let (composer, _, _) = try sendingComposer { _ in throw URLError(.badURL) }
        let movie = NSItemProvider()
        movie.registerFileRepresentation(forTypeIdentifier: UTType.movie.identifier, fileOptions: [], visibility: .all)
        { reply in
            reply(nil, false, URLError(.cannotOpenFile))
            return nil
        }
        for item in [
            movie, Self.provider(.pdf, data: Data("broken".utf8)),
            Self.provider(.url, data: Data("file:///private/example".utf8)),
        ] {
            do {
                try await ShareController.read(item, reserving: 0, into: composer)
                XCTFail("Accepted unsupported attachment")
            } catch {
                XCTAssertFalse(error.localizedDescription.isEmpty)
            }
        }
        XCTAssertTrue(composer.draft.images.isEmpty)
        XCTAssertTrue(composer.draft.context.isEmpty)
        XCTAssertEqual(composer.draft.prompt, "  Hello  ")
    }

    @MainActor func testCaptureIntentKeepsOriginalOptionalAndConsumesSourceOnce() async throws {
        defer { CaptureIntent.source = nil }
        let url = try XCTUnwrap(Bundle(for: PhoneTests.self).url(forResource: "levels", withExtension: "mp4"))
        let png = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).pngData { _ in }
        let files = [
            IntentFile(data: png, filename: "image.png", type: .png), IntentFile(fileURL: url, type: .mpeg4Movie),
            IntentFile(data: try Data(contentsOf: url), filename: "frames.mp4", type: .mpeg4Movie),
        ]
        for (index, input) in files.enumerated() {
            let (composer, folder, defaults) = try sendingComposer { _ in throw URLError(.badURL) }
            composer.reset()
            try await CaptureIntent.importCapture(input, returnApp: "md.obsidian", defaults: defaults) { folder }
            let id = try XCTUnwrap(defaults.string(forKey: "capture"))
            XCTAssertEqual(CaptureIntent.source?.id.uuidString, id)
            let file = folder.appendingPathComponent(id)
            let data = try Data(contentsOf: file)
            XCTAssertNil(data.range(of: Data("md.obsidian".utf8)))
            let saved = try Draft.read(file)
            XCTAssertEqual(saved.images.count, index == 0 ? 1 : 4)
            XCTAssertEqual(saved.clips?.first?.original, index == 0 ? nil : try Data(contentsOf: url))
            XCTAssertNil(saved.videos)
            XCTAssertTrue(saved.images.allSatisfy { $0.starts(with: [0xff, 0xd8]) })
            ShotPromptApp.consumeCapture(composer: composer, defaults: defaults) { folder }
            XCTAssertNil(defaults.string(forKey: "capture"))
            XCTAssertNil(CaptureIntent.source)
            XCTAssertEqual(composer.draft.id, saved.id)
            composer.receipt = PhoneReceipt(.sent, "ok")
            var opened: [String] = []
            for _ in 0..<2 {
                await composer.returnToSource {
                    opened.append($0.absoluteString)
                    return true
                }
            }
            XCTAssertEqual(opened, ["obsidian://"])
        }
    }

    @MainActor func testFailedCaptureSaveKeepsPriorPendingIDAndClearsSource() async throws {
        defer { CaptureIntent.source = nil }
        let (_, _, defaults) = try sendingComposer { _ in throw URLError(.badURL) }
        let previous = UUID().uuidString
        defaults.set(previous, forKey: "capture")
        let png = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).pngData { _ in }
        let file = IntentFile(data: png, filename: "image.png", type: .png)
        do {
            try await CaptureIntent.importCapture(file, returnApp: "md.obsidian", defaults: defaults) {
                throw Problem("No folder")
            }
            XCTFail("Capture unexpectedly saved")
        } catch {
            XCTAssertEqual(error.localizedDescription, "No folder")
        }
        XCTAssertNil(CaptureIntent.source)
        XCTAssertEqual(defaults.string(forKey: "capture"), previous)
    }
}

extension PhoneTests {
    @MainActor func testSavedRowsDescribePendingSendsAndFallbackContent() throws {
        let (composer, folder, _) = try sendingComposer { _ in throw URLError(.badURL) }
        var draft = composer.draft
        draft.prompt = "Review these changes"
        draft.context = ["Shared page", "More context"]
        draft.images = [Data([1])]
        let file = draft.file(in: folder)
        draft.append(.init(frames: [Data([2])], original: Data(count: 2_000_000)))
        try draft.save(in: folder)
        let first = SavedRow.summary(file)
        XCTAssertEqual(first.title, draft.prompt)
        XCTAssertEqual(
            first.detail, "Draft · Project · " + file.modified.formatted(date: .abbreviated, time: .shortened))
        draft.prompt = ""
        draft.submittedTo = try XCTUnwrap(composer.receiver?.url)
        try draft.save(in: folder)
        let pending = SavedRow.summary(file)
        XCTAssertEqual(pending.title, "Shared page")
        XCTAssertTrue(pending.detail.hasPrefix("Check send · Project · "))
        draft.context = []
        draft.target = nil
        draft.submittedTo = nil
        try draft.save(in: folder)
        let images = SavedRow.summary(file)
        XCTAssertEqual(images.title, "Shared images")
        XCTAssertEqual(images.detail, "Draft · " + file.modified.formatted(date: .abbreviated, time: .shortened))
        try Data("broken".utf8).write(to: file)
        let broken = SavedRow.summary(file)
        XCTAssertEqual(broken.title, "Unreadable draft")
        XCTAssertTrue(broken.detail.isEmpty)
    }

    @MainActor func testSavedSheetLoadsOnlyDraftIDsAndKeepsActivePromptOnReadFailure() async throws {
        let (composer, folder, _) = try sendingComposer { _ in throw URLError(.badURL) }
        let original = composer.draft
        let window = showSheet(SavedSheet(composer: composer))
        defer { window.isHidden = true }
        func rowCount() -> Int {
            guard let list = descendants(UICollectionView.self, in: window).first else { return 0 }
            return (0..<list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) }
        }
        try await waitForSheet(window) { rowCount() == 1 }
        XCTAssertTrue(composer.files.isEmpty)
        var stored = Draft()
        stored.prompt = "Second draft"
        try stored.save(in: folder)
        let corrupt = folder.appendingPathComponent(UUID().uuidString)
        try Data([0]).write(to: corrupt)
        try Data([0]).write(to: folder.appendingPathComponent("partial.tmp"))
        composer.loadFiles()
        try await waitForSheet(window) { rowCount() == 2 }
        XCTAssertEqual(Set(composer.files), [stored.file(in: folder), corrupt])
        XCTAssertThrowsError(try composer.load(corrupt))
        XCTAssertEqual(composer.draft.id, original.id)
        XCTAssertEqual(composer.draft.prompt, original.prompt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.file(in: folder).path))
        try composer.load(stored.file(in: folder))
        XCTAssertEqual(composer.draft.id, stored.id)
        XCTAssertEqual(try Draft.read(original.file(in: folder)).prompt, original.prompt)
        composer.loadFiles()
        try await waitForSheet(window) { rowCount() == 3 }
        XCTAssertEqual(composer.files.count, 3)
    }
}

extension PhoneTests {
    @MainActor func testSavedActionsProtectReplacementDirectoriesAndDismissOnlyAfterLoading() throws {
        let (composer, folder, _) = try sendingComposer { _ in throw URLError(.badURL) }
        let original = composer.draft
        let manager = FileManager.default
        var stored = Draft()
        stored.prompt = "Open this"
        try stored.save(in: folder)
        let saved = stored.file(in: folder)
        let replaced = Draft()
        let path = replaced.file(in: folder)
        try replaced.save(in: folder)
        composer.loadFiles()
        XCTAssertEqual(Set(composer.files), [saved, path])
        try manager.removeItem(at: path)
        let directory = folder.appendingPathComponent(replaced.id.uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        let marker = directory.appendingPathComponent("untouched")
        try Data([42]).write(to: marker)
        var message: String?
        let problem = Binding<String?>(get: { message }, set: { message = $0 })
        SavedSheet.delete(path, in: composer, problem: problem)
        XCTAssertNotNil(message)
        XCTAssertThrowsError(try replaced.remove(in: folder))
        XCTAssertEqual(try Data(contentsOf: marker), Data([42]))
        let alias = folder.appendingPathComponent(UUID().uuidString)
        try manager.createSymbolicLink(at: alias, withDestinationURL: saved)
        composer.loadFiles()
        XCTAssertEqual(composer.files, [saved])
        let broken = folder.appendingPathComponent(UUID().uuidString)
        try Data([0]).write(to: broken)
        composer.loadFiles()
        var dismissals = 0
        message = nil
        SavedSheet.open(broken, in: composer, problem: problem) { dismissals += 1 }
        XCTAssertEqual(dismissals, 0)
        XCTAssertNotNil(message)
        XCTAssertEqual(composer.draft.id, original.id)
        SavedSheet.delete(broken, in: composer, problem: problem)
        XCTAssertNil(message)
        XCTAssertEqual(composer.files, [saved])
        XCTAssertFalse(manager.fileExists(atPath: broken.path))
        SavedSheet.open(saved, in: composer, problem: problem) { dismissals += 1 }
        XCTAssertEqual(dismissals, 1)
        XCTAssertEqual(composer.draft.id, stored.id)
        XCTAssertEqual(try Draft.read(original.file(in: folder)).prompt, original.prompt)
        try stored.remove(in: folder)
        XCTAssertNoThrow(try stored.remove(in: folder))
        XCTAssertThrowsError(try Draft.removeFile(saved))
    }
}

extension PhoneTests {
    @MainActor func testForegroundLoadsConnectionBeforeConsumingAndLeavesActiveSendAlone() throws {
        let (composer, _, _) = try sendingComposer { _ in throw URLError(.badURL) }
        let next = try Receiver(address: "next.invalid", token: "test")
        var reads = 0
        var arrivals: [Receiver?] = []
        func transition(_ phase: ScenePhase) {
            ShotPromptApp.transition(
                to: phase, composer: composer,
                connection: {
                    reads += 1
                    return next
                }, consume: { arrivals.append(composer.connection) })
        }
        transition(.inactive)
        XCTAssertTrue(arrivals.isEmpty)
        composer.busy = true
        transition(.active)
        XCTAssertEqual(reads, 0)
        XCTAssertNotNil(composer.draft.target)
        composer.busy = false
        transition(.active)
        XCTAssertNil(composer.draft.target)
        let revision = composer.discovery
        transition(.active)
        XCTAssertEqual(composer.discovery, revision)
        XCTAssertEqual(arrivals, [nil, next, next])
        XCTAssertEqual(reads, 2)
    }

    @MainActor func testBackgroundSavesOnlyUnsentContentAndForgetsReturnApp() async throws {
        let (composer, folder, _) = try sendingComposer { _ in throw URLError(.badURL) }
        defer { CaptureIntent.source = nil }
        func background() {
            ShotPromptApp.transition(
                to: .background, composer: composer,
                connection: {
                    XCTFail("Read receiver in background")
                    return nil
                }, consume: { XCTFail("Consumed capture in background") })
        }
        composer.reset()
        background()
        XCTAssertTrue(try Draft.saved(in: folder).isEmpty)
        var incoming = Draft()
        incoming.images = [Data([1])]
        try incoming.save(in: folder)
        try composer.receiveCapture(incoming.file(in: folder), returnApp: "md.obsidian")
        CaptureIntent.source = (incoming.id, "md.obsidian")
        composer.draft.prompt = "Keep this draft"
        background()
        XCTAssertNil(CaptureIntent.source)
        XCTAssertEqual(try Draft.read(incoming.file(in: folder)).prompt, "Keep this draft")
        composer.receipt = PhoneReceipt(.sent, "Sent")
        try incoming.remove(in: folder)
        background()
        XCTAssertTrue(try Draft.saved(in: folder).isEmpty)
        await composer.returnToSource { _ in
            XCTFail("Reopened app after leaving")
            return false
        }
    }
}

extension PhoneTests {
    func testReceiverCredentialRoundTripAndReplacement() throws {
        var original = try Receiver(address: "work.example.ts.net", token: "fixture")
        original.peers = ["https://office.example.ts.net"]
        var record = NSDictionary()
        try original.save(
            update: { query, attributes in
                XCTAssertEqual(
                    query as NSDictionary as? [String: String],
                    [
                        kSecClass as String: kSecClassGenericPassword as String,
                        kSecAttrAccount as String: "receiver",
                        kSecAttrService as String: "ShotPrompt",
                    ])
                XCTAssertNil((attributes as NSDictionary)[kSecAttrSynchronizable])
                return errSecItemNotFound
            },
            add: { item, result in
                XCTAssertNil(result)
                record = item as NSDictionary
                XCTAssertEqual(
                    record[kSecAttrAccessible] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
                return errSecSuccess
            })
        func read() -> Receiver? {
            Receiver.load { query, result in
                XCTAssertEqual((query as NSDictionary)[kSecReturnData] as? Bool, true)
                result?.pointee = record[kSecValueData] as? NSData
                return errSecSuccess
            }
        }
        XCTAssertEqual(read(), original)
        let replacement = try Receiver(address: "office.example.ts.net", token: "replacement")
        try replacement.save(
            update: { _, attributes in
                record = attributes as NSDictionary
                return errSecSuccess
            },
            add: { _, _ in
                XCTFail("An existing credential must be updated in place")
                return errSecDuplicateItem
            })
        XCTAssertEqual(read(), replacement)
    }

    func testReceiverCredentialFailures() throws {
        XCTAssertNil(Receiver.load { _, _ in errSecItemNotFound })
        XCTAssertNil(
            Receiver.load { _, result in
                result?.pointee = Data("invalid".utf8) as NSData
                return errSecSuccess
            })
        let receiver = try Receiver(address: "work.example.ts.net", token: "fixture")
        for status in [errSecInteractionNotAllowed, errSecItemNotFound] {
            XCTAssertThrowsError(
                try receiver.save(
                    update: { _, _ in status },
                    add: { _, _ in
                        XCTAssertEqual(status, errSecItemNotFound)
                        return errSecInteractionNotAllowed
                    })
            ) { error in
                XCTAssertTrue(error.localizedDescription.contains(String(errSecInteractionNotAllowed)))
            }
        }
        for status in [errSecSuccess, errSecItemNotFound] {
            try Receiver.forget { query in
                XCTAssertEqual((query as NSDictionary)[kSecAttrService] as? String, "ShotPrompt")
                return status
            }
        }
        XCTAssertThrowsError(try Receiver.forget { _ in errSecInteractionNotAllowed }) { error in
            XCTAssertEqual(error.localizedDescription, "Could not remove the saved connection.")
        }
    }
}

extension PhoneTests {
    @MainActor func testShareObjectFallbackValidatesProviderContents() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 17, height: 13)).image { _ in }
        let data = try XCTUnwrap(image.pngData())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try SharePayload.decode(url as NSURL, as: .image, error: nil), data)
        XCTAssertEqual(try SharePayload.decode(data as NSData, as: .image, error: nil), data)
        let jpeg = try SharePayload.decode(image, as: .image, error: nil)
        XCTAssertEqual(UIImage(data: jpeg)?.size, UIImage(data: data)?.size)
        let page = try XCTUnwrap(URL(string: "https://example.org/notes"))
        XCTAssertEqual(try SharePayload.decode(page as NSURL, as: .url, error: nil), page.dataRepresentation)
        XCTAssertEqual(try SharePayload.decode("note" as NSString, as: .plainText, error: nil), Data("note".utf8))

        func rejects(_ item: NSSecureCoding?, _ type: UTType, _ message: String, error: Error? = nil) {
            XCTAssertThrowsError(try SharePayload.decode(item, as: type, error: error)) {
                XCTAssertEqual($0.localizedDescription, message)
            }
        }
        rejects(url as NSURL, .url, "Could not read the shared item.")
        rejects(page as NSURL, .image, "Could not read the shared item.")
        rejects(nil, .image, "Access expired", error: Problem("Access expired"))
        rejects(UIImage(), .image, "Could not load image.")
        rejects(Data("broken".utf8) as NSData, .image, "Could not read this image.")
        rejects("" as NSString, .plainText, "Use a nonempty attachment under 25 MB.")
    }
}

extension PhoneTests {
    func testSharedDraftFolderCreationAndMissingContainer() throws {
        XCTAssertThrowsError(try Draft.prepareFolder(in: nil)) {
            XCTAssertEqual($0.localizedDescription, "Check that both targets use the same App Group.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try Draft.prepareFolder(in: root)
        XCTAssertEqual(folder.path, root.appendingPathComponent("Library/Application Support/Drafts").path)
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        var draft = Draft()
        draft.prompt = "Saved on device"
        XCTAssertEqual(draft.file(in: folder).modified, .distantPast)
        try draft.save(in: folder)
        let reopened = try Draft.prepareFolder(in: root)
        XCTAssertEqual(try Draft.read(draft.file(in: reopened)).prompt, draft.prompt)
        XCTAssertGreaterThan(draft.file(in: reopened).modified, .distantPast)
    }

    func testMovieTransferCopiesTheProvidersTemporaryFile() async throws {
        let source = try XCTUnwrap(Bundle(for: PhoneTests.self).url(forResource: "levels", withExtension: "mp4"))
        let provider = NSItemProvider()
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.mpeg4Movie.identifier, fileOptions: [], visibility: .all
        ) { reply in
            reply(source, false, nil)
            return nil
        }
        let copy: Recording = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: Recording.self) { continuation.resume(with: $0) }
        }
        XCTAssertNotEqual(copy.url, source)
        guard copy.url != source else { return }
        defer { try? FileManager.default.removeItem(at: copy.url) }
        XCTAssertEqual(try Data(contentsOf: copy.url), try Data(contentsOf: source))
    }
}

private final class FixtureShareController: ShareController {
    let request = ShareRequest()
    override var extensionContext: NSExtensionContext? { request }
}

private final class ShareRequest: NSExtensionContext {
    var items: [NSExtensionItem] = []
    var completed = false
    override var inputItems: [Any] { items }
    override func completeRequest(returningItems items: [Any]?, completionHandler: (@Sendable (Bool) -> Void)? = nil) {
        XCTAssertNil(items)
        completed = true
        completionHandler?(false)
    }
}

extension PhoneTests {
    @MainActor func testShareHostImportsAcrossItemsAndCompletesOnlyOnClose() async throws {
        let (composer, _, _) = try sendingComposer { _ in throw URLError(.badURL) }
        let controller = FixtureShareController()
        let request = controller.request
        request.items = ["first", nil, "last"].map { text in
            let item = NSExtensionItem()
            item.attachments = text.map { [Self.provider(.plainText, data: Data($0.utf8))] }
            return item
        }
        controller.composer = composer
        controller.loadViewIfNeeded()
        XCTAssertTrue(composer.importing)
        let host = try XCTUnwrap(controller.children.first as? UIHostingController<ComposerView>)
        XCTAssertTrue(host.rootView.composer === composer)
        XCTAssertTrue(host.view.superview === controller.view)
        XCTAssertEqual(host.overrideUserInterfaceStyle, .dark)
        XCTAssertEqual(host.view.autoresizingMask, [.flexibleWidth, .flexibleHeight])
        try await waitForSheet(UIWindow()) { !composer.importing }
        XCTAssertEqual(composer.draft.context, ["first", "last"])
        XCTAssertNil(composer.error)
        XCTAssertFalse(request.completed)
        try XCTUnwrap(host.rootView.close)()
        XCTAssertTrue(request.completed)
    }

    @MainActor func testPhotoSelectionReservesLivePhotoAndCleansRecording() async throws {
        let (composer, _, _) = try sendingComposer { _ in throw URLError(.badURL) }
        let url = try XCTUnwrap(Bundle(for: PhoneTests.self).url(forResource: "levels", withExtension: "mp4"))
        let recording = try Recording.copy(url)
        let png = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).pngData { _ in }
        let movie = MediaSelection(
            types: [.mpeg4Movie],
            photo: {
                XCTFail()
                return nil
            }, movie: { recording })
        let live = MediaSelection(
            types: [.movie, .livePhoto], photo: { png },
            movie: {
                XCTFail()
                return nil
            })
        var finished = 0
        let task = composer.importMedia([movie, live]) { finished += 1 }
        XCTAssertTrue(composer.importing)
        XCTAssertFalse(composer.canSend)
        await task.value
        XCTAssertFalse(composer.importing)
        XCTAssertTrue(composer.canSend)
        XCTAssertNil(composer.error)
        XCTAssertEqual(finished, 1)
        XCTAssertEqual(composer.draft.images.count, 4)
        XCTAssertEqual(composer.draft.images.last, try Draft.jpeg(png))
        XCTAssertEqual(composer.draft.clips?.first?.original, try Data(contentsOf: url))
        XCTAssertNil(composer.draft.videos)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.url.path))
    }

    @MainActor func testPhotoSelectionFailuresAndLateResults() async throws {
        let (composer, _, _) = try sendingComposer { _ in throw URLError(.badURL) }
        for (type, message) in [(UTType.movie, "Could not load recording."), (.png, "Could not load photo.")] {
            composer.error = nil
            let item = MediaSelection(types: [type], photo: { nil }, movie: { nil })
            await composer.importMedia([item], finished: {}).value
            XCTAssertEqual(composer.error, message)
            XCTAssertFalse(composer.importing)
        }
        for fails in [true, false] {
            let item = MediaSelection(
                types: [.png],
                photo: {
                    composer.reset()
                    composer.error = "Replacement"
                    if fails { throw Problem("Old photo") }
                    return Data()
                }, movie: { nil })
            await composer.importMedia([item], finished: {}).value
            XCTAssertEqual(composer.error, "Replacement")
            XCTAssertTrue(composer.draft.images.isEmpty)
            XCTAssertFalse(composer.importing)
        }
        let url = try XCTUnwrap(Bundle(for: PhoneTests.self).url(forResource: "levels", withExtension: "mp4"))
        let movie = MediaSelection(
            types: [.movie], photo: { nil },
            movie: {
                composer.reset()
                return try Recording.copy(url)
            })
        await composer.importMedia([movie], finished: {}).value
        XCTAssertTrue(composer.draft.images.isEmpty)
        XCTAssertNil(composer.notice)
        XCTAssertFalse(composer.importing)
    }

    @MainActor func testBusyPickerClearsRejectedSelectionWithoutUnlockingRecognition() async throws {
        let (composer, _, _) = try sendingComposer { _ in throw URLError(.badURL) }
        var cleared = 0
        let item = MediaSelection(
            types: [.png],
            photo: {
                XCTFail()
                return nil
            },
            movie: {
                XCTFail()
                return nil
            })
        await composer.extractText {
            await composer.importMedia([item], finished: { cleared += 1 }).value
            XCTAssertTrue(composer.importing)
            XCTAssertEqual(cleared, 1)
            XCTAssertEqual(composer.error, "An import is in progress. Try again when it finishes.")
            return "Original"
        }.value
        XCTAssertEqual(cleared, 1)
        XCTAssertFalse(composer.importing)
        XCTAssertEqual(composer.draft.context, ["Original"])
    }

    @MainActor func testTextRecognitionAppliesOnlyToOriginalDraft() async throws {
        let (composer, _, _) = try sendingComposer { _ in throw URLError(.badURL) }
        let task = composer.extractText { "line one\nline two" }
        XCTAssertTrue(composer.importing)
        await task.value
        XCTAssertEqual(composer.draft.context, ["line one\nline two"])
        await composer.extractText { "" }.value
        XCTAssertEqual(composer.error, "No text found in this image.")
        XCTAssertEqual(composer.draft.context.count, 1)
        for fails in [false, true] {
            await composer.extractText {
                composer.reset()
                composer.error = "Replacement"
                if fails { throw Problem("Old recognition") }
                return "Stale"
            }.value
            XCTAssertEqual(composer.error, "Replacement")
            XCTAssertTrue(composer.draft.context.isEmpty)
            XCTAssertFalse(composer.importing)
        }
    }
}

extension PhoneTests {
    @MainActor func testDiscoveryCachesPeersOnlyForTheCurrentCredential() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let home = try Receiver(address: "home.example.ts.net", token: "fixture")
        let replacement = try Receiver(address: "home.example.ts.net", token: "replacement")
        let peer = try Receiver(address: "work-mac.example.ts.net", token: "fixture")
        let peers = [peer.url.absoluteString]
        var cached = home
        cached.peers = peers
        for scenario in ["current", "replaced", "locked", "offline", "empty"] {
            let composer = Composer(defaults: defaults, connection: home) { request in
                let url = try XCTUnwrap(request.url)
                XCTAssertEqual(url.path, PhoneRoute.environments.rawValue)
                XCTAssertEqual(url.host, home.url.host)
                if scenario == "offline" { throw URLError(.timedOut) }
                let body = try JSONEncoder().encode(scenario == "empty" ? [] : peers)
                return (
                    body, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                )
            }
            var writes: [Receiver] = []
            await composer.discover(
                loadConnection: { scenario == "replaced" ? replacement : home },
                saveConnection: {
                    writes.append($0)
                    if scenario == "locked" { throw Problem("Locked") }
                })
            let found = scenario != "offline" && scenario != "empty"
            XCTAssertEqual(writes, found && scenario != "replaced" ? [cached] : [], scenario)
            XCTAssertEqual(composer.connection, scenario == "current" ? cached : home, scenario)
            XCTAssertEqual(composer.error, scenario == "locked" ? "Locked" : nil, scenario)
            XCTAssertEqual(composer.environments, found ? [cached, peer] : [home], scenario)
            XCTAssertEqual(composer.receiver?.url, found ? peer.url : home.url, scenario)
        }
    }

    @MainActor func testDiscoveryIgnoresResponseAfterReconnect() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let home = try Receiver(address: "home.example.ts.net", token: "fixture")
        let replacement = try Receiver(address: "other.example.ts.net", token: "new")
        weak var active: Composer?
        let composer = Composer(defaults: defaults, connection: home) { request in
            await MainActor.run { [weak active] in active?.connect(replacement) }
            let url = try XCTUnwrap(request.url)
            let body = try JSONEncoder().encode(["https://work-mac.example.ts.net"])
            return (
                body, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            )
        }
        active = composer
        await composer.discover(
            loadConnection: {
                XCTFail("Stale discovery read credentials")
                return home
            },
            saveConnection: { _ in XCTFail("Stale discovery wrote credentials") })
        XCTAssertEqual(composer.connection, replacement)
        XCTAssertTrue(composer.environments.isEmpty)
        XCTAssertNil(composer.receiver)
    }

    @MainActor func testPendingSubmissionStaysSavedAfterPollingLimit() async throws {
        var submissions: [UUID] = []
        var polls: [UUID] = []
        let (composer, folder, defaults) = try sendingComposer { request in
            let data = try XCTUnwrap(request.httpBody)
            if request.url?.path == PhoneRoute.status.rawValue {
                polls.append(try JSONDecoder().decode(UUID.self, from: data))
            } else {
                XCTAssertEqual(request.url?.path, PhoneRoute.send.rawValue)
                submissions.append(try JSONDecoder().decode(PhoneShot.self, from: data).id)
            }
            return try Self.reply(request, .pending)
        }
        let id = composer.draft.id
        await composer.send()
        XCTAssertEqual(submissions, [id])
        XCTAssertEqual(polls, Array(repeating: id, count: 10))
        XCTAssertFalse(composer.busy)
        XCTAssertNil(composer.receipt)
        XCTAssertNil(composer.error)
        XCTAssertNil(defaults.object(forKey: "recent"))
        XCTAssertEqual(composer.notice, "The Mac has your request. Check again here or in Saved.")
        let saved = try Draft.read(XCTUnwrap(Draft.saved(in: folder).first))
        XCTAssertEqual(saved.id, id)
        XCTAssertEqual(saved.submittedTo, composer.receiver?.url)
        XCTAssertEqual(composer.draft.submittedTo, saved.submittedTo)
    }

    @MainActor func testRejectionReportsFailureToRetireLockedCopy() async throws {
        var original: URL?
        let (composer, folder, _) = try sendingComposer { request in
            let file = try XCTUnwrap(original)
            try FileManager.default.moveItem(at: file, to: file.appendingPathExtension("backup"))
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            return try Self.reply(request, .failed)
        }
        let file = composer.draft.file(in: folder)
        original = file
        await composer.send()
        XCTAssertTrue(composer.error?.hasPrefix("response Could not update Saved. ") == true)
        XCTAssertFalse(composer.busy)
        XCTAssertNil(composer.draft.submittedTo)
        XCTAssertTrue(try file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
        let saved = try Draft.read(XCTUnwrap(Draft.saved(in: folder).first))
        XCTAssertEqual(saved.id, composer.draft.id)
        XCTAssertEqual(saved.prompt, "  Hello  ")
        XCTAssertNil(saved.submittedTo)
    }

    @MainActor func testCaptureCleanupFailureLeavesBothSavedCopies() throws {
        let (composer, folder, _) = try sendingComposer { _ in throw URLError(.badURL) }
        var incoming = Draft()
        incoming.images = [Data([1, 2])]
        try incoming.save(in: folder)
        let url = incoming.file(in: folder)
        let combined = composer.draft.file(in: folder)
        try composer.receiveCapture(
            url,
            removeCapture: { file in
                XCTAssertEqual(file, url)
                XCTAssertEqual(try Draft.read(combined).images, incoming.images)
                throw POSIXError(.EACCES)
            })
        XCTAssertEqual(composer.notice, "A separate copy of this capture remains in Saved.")
        XCTAssertEqual(try Draft.read(combined).prompt, "  Hello  ")
        XCTAssertEqual(try Draft.read(url).images, incoming.images)
        XCTAssertEqual(composer.draft.images, incoming.images)
    }

    func testOversizeEncodedBodyNeverReachesTransport() async throws {
        let receiver = try Receiver(address: "fixture.invalid", token: "fixture")
        // Base64 and JSON quotes take the encoded body over the limit.
        let input = Data(count: PhoneShot.maxBytes * 3 / 4)
        for route in [PhoneRoute.send, .sendVideo] {
            do {
                let _: PhoneReceipt = try await receiver.call(route, input) { _ in
                    XCTFail("Oversize body reached transport")
                    throw URLError(.badURL)
                }
                XCTFail("Expected a local rejection")
            } catch let rejection as Rejection {
                XCTAssertEqual(
                    rejection.message,
                    route == .send
                        ? "Remove an attachment to fit the 25 MB request limit."
                        : "Trim the video or turn it off to fit the 25 MB request limit.")
            }
        }
    }
}

extension PhoneTests {
    @MainActor func testCaptureSceneDefersArrivalUntilBothSendAndImportFinish() async throws {
        let (composer, folder, defaults) = try sendingComposer { _ in
            XCTFail("Unexpected network request")
            throw URLError(.badURL)
        }
        composer.receiver = nil
        composer.busy = true
        composer.importing = true
        let original = composer.draft.id
        var incoming = Draft()
        incoming.images = [UIGraphicsImageRenderer(size: CGSize(width: 30, height: 20)).pngData { _ in }]
        try incoming.save(in: folder)
        defaults.set(incoming.id.uuidString, forKey: "capture")
        CaptureIntent.source = (incoming.id, "md.obsidian")
        defer { CaptureIntent.source = nil }
        var consumptions = 0
        var opened: [URL] = []
        let scene = CaptureScene(
            composer: composer, phase: .active, connection: { nil },
            consume: {
                consumptions += 1
                ShotPromptApp.consumeCapture(composer: composer, defaults: defaults) { folder }
            },
            open: { url in
                opened.append(url)
                return true
            })
        let window = showSheet(scene)
        defer { window.isHidden = true }
        try await waitForSheet(window) { consumptions == 1 }
        NotificationCenter.default.post(name: .captureReady, object: nil)
        try await waitForSheet(window) { consumptions == 2 }
        XCTAssertTrue(composer.draft.images.isEmpty)
        composer.busy = false
        try await waitForSheet(window) { consumptions == 3 }
        XCTAssertEqual(defaults.string(forKey: "capture"), incoming.id.uuidString)
        XCTAssertTrue(composer.draft.images.isEmpty)
        composer.importing = false
        try await waitForSheet(window) { composer.draft.images == incoming.images }
        XCTAssertNil(defaults.string(forKey: "capture"))
        XCTAssertNil(CaptureIntent.source)
        XCTAssertEqual(composer.draft.id, original)
        XCTAssertEqual(composer.draft.prompt, "  Hello  ")
        XCTAssertTrue(opened.isEmpty)
        composer.receipt = PhoneReceipt(.sent, "Sent")
        try await waitForSheet(window) { !opened.isEmpty }
        XCTAssertEqual(opened.map(\.absoluteString), ["obsidian://"])
        XCTAssertEqual(try Draft.read(composer.draft.file(in: folder)).images, incoming.images)
    }

    @MainActor func testInactiveSceneDiscardsReturnBeforeReactivation() async throws {
        let (composer, folder, _) = try sendingComposer { _ in throw URLError(.badURL) }
        composer.receiver = nil
        var incoming = Draft()
        incoming.images = [UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).pngData { _ in }]
        try incoming.save(in: folder)
        try composer.receiveCapture(incoming.file(in: folder), returnApp: "md.obsidian")
        var reads = 0
        var arrivals = 0
        func scene(_ phase: ScenePhase) -> CaptureScene {
            CaptureScene(
                composer: composer, phase: phase,
                connection: {
                    reads += 1
                    return nil
                },
                consume: { arrivals += 1 },
                open: { _ in
                    XCTFail("Inactive receipt opened the source app")
                    return false
                })
        }
        composer.busy = true
        let window = showSheet(scene(.inactive))
        defer { window.isHidden = true }
        try await waitForSheet(window) { arrivals == 1 }
        let host = try XCTUnwrap(window.rootViewController as? UIHostingController<CaptureScene>)
        // The busy change gives a second observed event in the same update as the receipt.
        composer.receipt = PhoneReceipt(.sent, "Sent")
        composer.busy = false
        try await waitForSheet(window) { arrivals == 2 }
        host.rootView = scene(.active)
        try await waitForSheet(window) { reads == 1 }
        XCTAssertEqual(arrivals, 3)
        await composer.returnToSource { _ in
            XCTFail("Reactivation retained the inactive return")
            return false
        }
    }
}

extension PhoneTests {
    @MainActor func testWarmShareHasProjectsAndModelsBeforeEitherRequestCompletes() async throws {
        let project = Destination(id: "one", title: "Project", detail: "Work")
        let other = Destination(id: "two", title: "Other", detail: "Work")
        let (app, folder, defaults) = try sendingComposer { request in
            let url = try XCTUnwrap(request.url)
            let data = try url.path == "/v1/projects" ? JSONEncoder().encode([project, other]) : Self.fixtureModels()
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let mac = try XCTUnwrap(app.receiver)
        app.select(nil)
        await app.refresh()
        await app.loadModels()
        let cache = PickerCache(folder: folder)
        XCTAssertEqual(cache.read(mac).projects, [project, other])
        XCTAssertTrue(try Draft.saved(in: folder).isEmpty)
        let rotated = try Receiver(address: mac.url.absoluteString, token: "new")
        XCTAssertTrue(cache.read(rotated).projects.isEmpty)
        XCTAssertTrue(try cache.read(Receiver(address: "elsewhere.invalid", token: mac.token)).models.isEmpty)
        weak var active: Composer?
        let share = Composer(defaults: defaults, connection: mac, draftFolder: folder) { request in
            let url = try XCTUnwrap(request.url)
            await MainActor.run { [weak active] in
                XCTAssertEqual(active?.draft.target, project)
                if url.path == "/v1/models" {
                    XCTAssertEqual(active?.models?.current?.name, "Test model")
                }
            }
            throw URLError(.timedOut)
        }
        active = share
        share.environments = [mac]
        share.choose(mac)
        share.draft.prompt = "Keep this draft"
        await share.refresh()
        await share.loadModels()
        XCTAssertTrue(share.canSend)
        XCTAssertNotNil(share.error)
        XCTAssertNotNil(share.modelError)
        XCTAssertTrue(share.cachedModels)
        app.draft.model = ["instance": "local", "model": "gone"]
        await app.loadModels()
        XCTAssertFalse(app.cachedModels)
        XCTAssertTrue(app.missingModel)
        XCTAssertFalse(app.canSend)
        XCTAssertEqual(app.draft.model?["model"], "gone")
        share.select(other)
        XCTAssertNil(share.models)
        share.connect(nil)
        XCTAssertTrue(cache.read(mac).models.isEmpty)
        XCTAssertTrue(cache.read(mac).projects.isEmpty)
    }

    @MainActor func testRemovedFolderDoesNotRedirectDraftAndOldMacFallsBack() async throws {
        let old = Destination(id: "old", title: "Old", detail: "Work")
        let new = Destination(id: "new", title: "New", detail: "Work")
        let (composer, folder, _) = try sendingComposer { request in
            let url = try XCTUnwrap(request.url)
            let status = url.path == "/v1/projects" ? 404 : 200
            if status == 200 { XCTAssertEqual(url.path, "/v1/destinations") }
            return (
                try JSONEncoder().encode([new]),
                HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            )
        }
        let mac = try XCTUnwrap(composer.receiver)
        let cache = PickerCache(folder: folder)
        let models = try JSONDecoder().decode(ThreadModels.self, from: Self.fixtureModels())
        cache.update(mac) {
            $0.projects = [old]
            $0.models[old.id] = models
        }
        composer.select(nil)
        composer.draft.prompt = "Keep"
        await composer.refresh()
        XCTAssertNil(composer.draft.target)
        XCTAssertFalse(composer.canSend)
        XCTAssertEqual(composer.rows, [new])
        XCTAssertTrue(cache.read(mac).models.isEmpty)
        await composer.refresh()
        XCTAssertNil(composer.draft.target)
        XCTAssertEqual(composer.draft.prompt, "Keep")
        let alternative = try Receiver(address: "other.invalid", token: "fixture")
        composer.environments = [mac, alternative]
        composer.choose(alternative)
        await composer.refresh()
        XCTAssertEqual(composer.draft.target, new)
        XCTAssertEqual(composer.draft.selectedOn, alternative.url)
        XCTAssertTrue(composer.canSend)
    }
}
