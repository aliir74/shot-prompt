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

    private func listCache() -> ListCache {
        let cache = ListCache(file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        addTeardownBlock { cache.clear() }
        return cache
    }

    // Port 1 refuses connections, so everything shown comes from the phone.
    @MainActor func testKnownListsShowWithoutTheMac() async throws {
        let cache = listCache()
        let mac = try Receiver(address: "http://127.0.0.1:1", token: "test")
        let project = Destination(id: "a", title: "One", detail: "Work")
        let catalog = try JSONDecoder().decode(ThreadModels.self, from: Data("""
            {"instance":"i","model":"m","models":[{"instance":"i","provider":"P","id":"m","name":"Model",
            "efforts":[{"id":"low","label":"Low"}],"effort":null}]}
            """.utf8))
        cache.update(mac) { $0.rows = [project]; $0.models["a"] = catalog }
        let composer = Composer(defaults: .standard, cache: cache)
        composer.connection = nil
        composer.receiver = mac
        await composer.refresh()
        XCTAssertEqual(composer.rows, [project])
        XCTAssertEqual(composer.draft.target, project)
        XCTAssertTrue(composer.refreshFailed)
        XCTAssertNotNil(composer.error)
        composer.draft.model = ["instance": "i", "model": "gone"]
        await composer.loadModels()
        XCTAssertEqual(composer.models?.current?.name, "Model")
        XCTAssertEqual(composer.draft.model?["model"], "gone", "Only the Mac's answer may change the choice")
        // Lists belong to one Mac and one token.
        let other = try Receiver(address: "http://127.0.0.1:2", token: "test")
        XCTAssertTrue(cache.entry(other).rows.isEmpty)
        composer.connect(mac)
        XCTAssertEqual(cache.entry(mac).rows, [project], "A first connection keeps the lists")
        composer.connect(other)
        XCTAssertTrue(cache.entry(mac).rows.isEmpty)
    }

    @MainActor func testMissingSuggestionNeverMovesAStartedPrompt() throws {
        let mac = try Receiver(address: "work-mac.example.ts.net", token: "test")
        let old = Destination(id: "old", title: "Old", detail: "Work")
        let new = Destination(id: "new", title: "New", detail: "Work")
        let cache = listCache()
        for prompt in ["", "Started"] {
            let composer = Composer(defaults: .standard, cache: cache)
            composer.receiver = mac
            composer.show([old], from: mac)
            XCTAssertEqual(composer.draft.target, old)
            composer.draft.prompt = prompt
            composer.show([new], from: mac)
            XCTAssertEqual(composer.draft.target, prompt.isEmpty ? new : nil)
            XCTAssertEqual(cache.entry(mac).rows, [new])
        }
        // A thread chosen from search is not in the default list. Keep it.
        let composer = Composer(defaults: .standard)
        composer.receiver = mac
        composer.show([old], from: mac)
        composer.select(Destination(id: "t", title: "Thread", detail: "", thread: "t"))
        composer.show([new], from: mac)
        XCTAssertEqual(composer.draft.target?.id, "t")
    }

    func testPreparedImageAndThumbnail() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let png = UIGraphicsImageRenderer(size: CGSize(width: 1000, height: 3200), format: format).pngData { _ in }
        let jpeg = try await Draft.prepare(png)
        XCTAssertTrue(jpeg.starts(with: [0xff, 0xd8]))
        let small = await Draft.thumbnail(jpeg, size: 1024)
        XCTAssertEqual(small?.height, 1024)
        XCTAssertEqual(small?.width, 320)
        let none = await Draft.thumbnail(Data([1]), size: 1024)
        XCTAssertNil(none)
        var draft = Draft()
        for _ in 0..<PhoneShot.maxImages { try draft.append(jpeg) }
        XCTAssertThrowsError(try draft.append(jpeg))
    }

    @MainActor func testCanSendBeforeThreadsArriveAndKeepManualSelection() async throws {
        let composer = Composer(defaults: .standard)
        let mac = try Receiver(address: "work.example", token: "test")
        composer.receiver = mac
        composer.draft.prompt = "Hello"
        let first = Destination(id: "1", title: "First", detail: "Work")
        let second = Destination(id: "2", title: "Second", detail: "Work")
        let thread = Destination(id: "3", title: "Reply", detail: "Home", thread: "abc")
        var calls = [PhoneRoute]()
        await composer.refresh { receiver, route in
            calls.append(route)
            XCTAssertEqual(receiver, mac)
            if route == .projects { return [first, second] }
            XCTAssertTrue(composer.canSend)
            XCTAssertEqual(composer.draft.target, first)
            XCTAssertNotNil(composer.modelRevision)
            composer.select(second)
            return [first, second, thread]
        }
        XCTAssertEqual(calls, [.projects, .destinations])
        XCTAssertEqual(composer.rows, [first, second, thread])
        XCTAssertEqual(composer.draft.target, second)
        XCTAssertFalse(composer.loading)
    }

    @MainActor func testOnlyMissingProjectRouteFallsBackToCombinedLookup() async throws {
        let composer = Composer(defaults: .standard)
        composer.receiver = try Receiver(address: "older.example", token: "test")
        let row = Destination(id: "1", title: "First", detail: "Mac")
        var calls = [PhoneRoute]()
        await composer.refresh { _, route in
            calls.append(route)
            if route == .projects { throw Receiver.MissingRoute() }
            return [row]
        }
        XCTAssertEqual(calls, [.projects, .destinations])
        XCTAssertEqual(composer.draft.target, row)
        calls.removeAll()
        await composer.refresh { _, route in
            calls.append(route)
            throw Problem("Token rejected")
        }
        XCTAssertEqual(calls, [.projects])
        XCTAssertEqual(composer.error, "Token rejected")
    }

    @MainActor func testLateThreadResponseCannotCrossMacs() async throws {
        let composer = Composer(defaults: .standard)
        let work = try Receiver(address: "work.example", token: "test")
        let home = try Receiver(address: "home.example", token: "test")
        composer.receiver = work
        composer.environments = [work, home]
        let row = Destination(id: "1", title: "First", detail: "Work")
        await composer.refresh { _, route in
            if route == .destinations { composer.choose(home) }
            return [row]
        }
        XCTAssertEqual(composer.receiver, home)
        XCTAssertTrue(composer.rows.isEmpty)
        XCTAssertNil(composer.draft.target)
    }

    func testImmediateSearchMatchesTitleAndDetailOnTheCurrentMac() throws {
        let mac = try Receiver(address: "work.example", token: "test")
        let query = DestinationSearch(receiver: mac, query: "SHOT cafe")
        let project = Destination(id: "1", title: "Café Shot", detail: "Work")
        let thread = Destination(id: "2", title: "Screenshot Café", detail: "Other", thread: "t")
        let detail = Destination(id: "3", title: "Shot", detail: "Café")
        let rows = [project, thread, detail, Destination(id: "4", title: "Shot", detail: "Mac")]
        XCTAssertEqual(query.suggestions(in: rows), [project, thread, detail])
        XCTAssertTrue(DestinationSearch(receiver: nil, query: query.query).suggestions(in: rows).isEmpty)
    }

    @MainActor func testPartialRefreshKeepsThreadsUntilSuccessfulRetry() async throws {
        let mac = try Receiver(address: "one.test", token: "test")
        let cache = listCache()
        let old = Destination(id: "old", title: "Old", detail: "One")
        let new = Destination(id: "new", title: "New", detail: "One")
        let thread = Destination(id: "t", title: "Reply", detail: "One", thread: "t")
        cache.update(mac) { $0.rows = [old, thread] }
        let composer = Composer(defaults: .standard, cache: cache)
        composer.receiver = mac
        await composer.refresh { _, route in
            if route == .projects {
                XCTAssertEqual(composer.draft.target, old)
                return [new]
            }
            XCTAssertEqual(composer.draft.target, new)
            XCTAssertEqual(composer.rows, [new, thread])
            throw Problem("Offline")
        }
        XCTAssertTrue(composer.refreshFailed)
        XCTAssertEqual(cache.entry(mac).rows, [new, thread])
        composer.select(thread)
        await composer.refresh { _, _ in [new] }
        XCTAssertEqual(composer.draft.target, thread)
        XCTAssertEqual(composer.rows, [new])
        XCTAssertEqual(cache.entry(mac).rows, [new])
        XCTAssertFalse(composer.refreshFailed)
        XCTAssertNil(composer.error)
    }

    @MainActor func testLostProjectRequiresExplicitChoiceThroughRetryAndReopen() async throws {
        var mac = try Receiver(address: "one.test", token: "test")
        mac.peers = []
        let composer = Composer(defaults: .standard)
        composer.connect(mac)
        await composer.discover()
        let old = Destination(id: "old", title: "Old", detail: "One")
        let new = Destination(id: "new", title: "New", detail: "One")
        composer.show([old], from: mac)
        composer.draft.prompt = "Already started"
        await composer.refresh { _, _ in [new] }
        XCTAssertNil(composer.draft.target)
        await composer.refresh { _, _ in [new] }
        XCTAssertFalse(composer.canSend)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try composer.draft.save(to: url)
        composer.reset()
        XCTAssertEqual(composer.draft.target, new)
        try composer.load(url)
        XCTAssertNil(composer.draft.target)
        composer.select(new)
        XCTAssertTrue(composer.canSend)
        // Confirming even the current suggestion makes it a manual choice.
        composer.reset()
        composer.select(new)
        composer.show([old], from: mac)
        XCTAssertEqual(composer.draft.target, new)
    }

    @MainActor func testSubmittedDestinationAndUUIDSurviveRefreshAndTokenChange() async throws {
        let mac = try Receiver(address: "one.test", token: "original-token")
        var changed = try Receiver(address: "one.test", token: "changed-token")
        changed.peers = []
        let cache = listCache()
        let composer = Composer(defaults: .standard, cache: cache)
        composer.connection = mac
        composer.receiver = mac
        let old = Destination(id: "old", title: "Old", detail: "One")
        composer.show([old], from: mac)
        XCTAssertTrue(cache.entry(changed).rows.isEmpty)
        XCTAssertFalse(try String(contentsOf: cache.file, encoding: .utf8).contains(mac.token))
        composer.draft.prompt = "Sent"
        composer.draft.submittedTo = mac.url
        let id = composer.draft.id
        await composer.refresh { _, _ in [] }
        composer.connect(changed)
        await composer.discover()
        XCTAssertTrue(cache.entry(mac).rows.isEmpty)
        XCTAssertEqual(composer.draft.target, old)
        XCTAssertEqual(composer.draft.id, id)
        XCTAssertEqual(composer.draft.submittedTo, mac.url)
        XCTAssertNil(composer.modelRevision)
    }

    @MainActor func testNewerRefreshWinsOnSameMacEvenAfterSwitchingBack() async throws {
        let mac = try Receiver(address: "one.test", token: "test")
        let other = try Receiver(address: "two.test", token: "test")
        let composer = Composer(defaults: .standard)
        composer.environments = [mac, other]
        composer.receiver = mac
        let first = Destination(id: "old", title: "Old", detail: "One")
        let latest = Destination(id: "new", title: "New", detail: "One")
        await composer.refresh { _, route in
            if route == .destinations {
                await composer.refresh { _, _ in [latest] }
                throw Problem("Stale error")
            }
            return [first]
        }
        XCTAssertEqual(composer.rows, [latest])
        XCTAssertFalse(composer.refreshFailed)
        await composer.refresh { _, _ in
            composer.choose(other)
            composer.choose(mac)
            return [first]
        }
        XCTAssertTrue(composer.rows.isEmpty)
        XCTAssertFalse(composer.loading)
    }

    @MainActor func testLateModelsCannotCrossTokenRotation() async throws {
        let mac = try Receiver(address: "one.test", token: "old")
        let cache = listCache()
        let composer = Composer(defaults: .standard, cache: cache)
        composer.connection = mac
        composer.receiver = mac
        composer.show([Destination(id: "a", title: "A", detail: "Mac")], from: mac)
        composer.draft.prompt = "Keep this"
        await composer.loadModels { _, _ in
            var next = try Receiver(address: "one.test", token: "new")
            next.peers = []
            composer.connect(next)
            await composer.discover()
            await composer.refresh { _, _ in [Destination(id: "b", title: "B", detail: "Mac")] }
            return try JSONDecoder().decode(ThreadModels.self, from: Data(#"{"instance":"i","model":"m","models":[]}"#.utf8))
        }
        XCTAssertTrue(cache.entry(mac).models.isEmpty)
        XCTAssertNil(composer.models)
        XCTAssertNil(composer.draft.target)
        XCTAssertFalse(composer.canSend)
    }
}
