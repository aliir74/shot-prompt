import XCTest
import UIKit
import UniformTypeIdentifiers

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
            let frames = try await Recording.frames(from: url, limit: limit)
            XCTAssertEqual(frames.count, limit)
            var previous = -1
            for frame in frames {
                XCTAssertTrue(frame.starts(with: [0xff, 0xd8]))
                let image = try XCTUnwrap(UIImage(data: frame)?.cgImage)
                XCTAssertGreaterThan(image.height, image.width)
                XCTAssertLessThanOrEqual(image.height, 1920)
                let gray = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                    bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
                gray.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let value = Int(try XCTUnwrap(gray.data).load(as: UInt8.self))
                XCTAssertGreaterThan(value, previous)
                previous = value
            }
        }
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
        var typing = true
        let editor = PromptEditor(text: .constant("draft"),
                                  typing: .init(get: { typing }, set: { typing = $0 }))
        let coordinator = editor.makeCoordinator()
        let view = PromptEditor.makeEditor()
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
        file.registerFileRepresentation(forTypeIdentifier: UTType.png.identifier, fileOptions: [], visibility: .all) { reply in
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
        file.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [], visibility: .all) { reply in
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
        let peers = home.environments(["https://home-mac.example.ts.net/",
                                       "https://work-mac.example.ts.net:8444",
                                       "https://WORK-MAC.example.ts.net:8444"])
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
        let composer = Composer(defaults: .standard)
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
        home.peers = ["https://work-mac.example.ts.net:8444", "https://home-mac.example.ts.net:8444/",
                      "https://other.different.ts.net:8444", "http://wrong.example.ts.net",
                      "https://bad.example.ts.net/path", "https://office-mac.example.ts.net:8444"]
        let composer = Composer(defaults: defaults)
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
        let share = Composer(defaults: defaults)
        share.connect(home)
        await share.discover()
        XCTAssertEqual(share.receiver, home)
        share.draft.submittedTo = home.url
        share.choose(share.environments[1])
        XCTAssertEqual(share.receiver, home)
    }

    @MainActor func testLateCaptureDoesNotReplaceTyping() throws {
        let composer = Composer(defaults: .standard)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var incoming = Draft()
        incoming.images = [Data([1])]
        try PropertyListEncoder().encode(incoming).write(to: url)
        let id = composer.draft.id
        composer.draft.prompt = "Keep typing"
        try composer.receiveCapture(url)
        XCTAssertEqual(composer.draft.prompt, "Keep typing")
        XCTAssertEqual(composer.draft.id, id)
        XCTAssertEqual(composer.draft.images, incoming.images)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let merged = url.deletingLastPathComponent().appendingPathComponent(id.uuidString)
        defer { try? FileManager.default.removeItem(at: merged) }
        XCTAssertEqual(try Draft.read(merged).prompt, "Keep typing")
        XCTAssertEqual(try Draft.read(merged).images, incoming.images)
    }

    @MainActor func testLateCaptureStaysSavedForFullOrSubmittedDraft() throws {
        let composer = Composer(defaults: .standard)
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
        let composer = Composer(defaults: .standard)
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
        let composer = Composer(defaults: defaults)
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
        let composer = Composer(defaults: .standard)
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
        let composer = Composer(defaults: .standard)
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

    @MainActor func testReceiverCacheHydratesDestinationsAndModelsWithoutStoringToken() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shot-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = ReceiverCache(folder: dir)
        var work = try Receiver(address: "work-mac.example.ts.net:8444", token: "super-secret-token")
        let home = try Receiver(address: "home-mac.example.ts.net:8444", token: "super-secret-token")
        work.peers = ["https://home-mac.example.ts.net:8444"]
        let project = Destination(id: "proj-1", title: "Demo App", detail: "Work Mac")
        let thread = Destination(id: "thr-1", title: "Speed up iPhone", detail: "Demo App · 2m", thread: "t1")
        let modelJSON = Data(#"{"instance":"codex","model":"gpt-6.3","models":[{"instance":"codex","provider":"Codex","id":"gpt-6.3","name":"GPT 6.3","efforts":[{"id":"high","label":"High"}],"effort":"high"}]}"#.utf8)
        writer.saveDestinations([project, thread], for: home)
        writer.saveModels(modelJSON, for: home, targetID: project.id)

        // Flush async disk persistence, then read from a brand-new cache instance (cold process).
        writer.flush()
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let file = try XCTUnwrap(files.first)
        let raw = try Data(contentsOf: file)
        XCTAssertNil(raw.range(of: Data("super-secret-token".utf8)), "Cache must never persist receiver token")

        let cold = ReceiverCache(folder: dir)
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let composer = Composer(defaults: defaults, cache: cold)
        composer.connect(work)
        await composer.discover()
        composer.choose(home)
        XCTAssertEqual(composer.rows, [project, thread])
        XCTAssertEqual(composer.draft.target, project)
        XCTAssertEqual(composer.models?.current?.name, "GPT 6.3")
    }

    func testLocalSearchRanksPrefixesAndMergesWithRemote() {
        let rows = [
            Destination(id: "p1", title: "ShotPrompt", detail: "Work Mac"),
            Destination(id: "p2", title: "Vault26", detail: "Work Mac"),
            Destination(id: "t1", title: "Fix screenshot cache", detail: "ShotPrompt · 3m", thread: "a"),
            Destination(id: "t2", title: "Cache invalidation bug", detail: "Vault26 · 1h", thread: "b")
        ]
        let matches = Destination.localMatches(in: rows, query: "cache")
        XCTAssertEqual(matches.map(\.id), ["t2", "t1"])
        let merged = Destination.mergedSearch(
            remote: [Destination(id: "t3", title: "Settled cache thread", detail: "Settled · 2d", thread: "c"), rows[2]],
            local: matches
        )
        XCTAssertEqual(merged.map(\.id), ["t3", "t1", "t2"])
    }

    func testCleanJPEGFastPathAndMetadataStripping() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 60)).image {
            UIColor.systemGreen.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
        }
        let clean = try Draft.jpeg(image: image)
        // Clean single-pass JPEG bypasses redundant re-encoding and returns identical bytes.
        XCTAssertEqual(try Draft.jpeg(clean), clean)

        // A JPEG containing GPS metadata must still be re-encoded to strip location data.
        let withGPS = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(withGPS, UTType.jpeg.identifier as CFString, 1, nil))
        let cg = try XCTUnwrap(image.cgImage)
        CGImageDestinationAddImage(dest, cg, [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 49.2827, kCGImagePropertyGPSLatitudeRef: "N"]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let sanitized = try Draft.jpeg(withGPS as Data)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(sanitized as CFData, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        XCTAssertNil(props?[kCGImagePropertyGPSDictionary])
    }
}
