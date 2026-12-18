import XCTest
import UIKit
import UniformTypeIdentifiers

final class PhoneTests: XCTestCase {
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

    @MainActor func testEnvironmentSwitchAndReset() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var home = try Receiver(address: "home-mac.example.ts.net:8444", token: "test")
        home.peers = ["https://work-mac.example.ts.net:8444", "https://home-mac.example.ts.net:8444/",
                      "https://other.different.ts.net:8444", "http://wrong.example.ts.net",
                      "https://bad.example.ts.net/path", "https://office-mac.example.ts.net:8444"]
        let composer = Composer()
        composer.connect(home)
        await composer.discover(defaults: defaults)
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
        composer.setDefault(home, defaults: defaults)
        let share = Composer()
        share.connect(home)
        await share.discover(defaults: defaults)
        XCTAssertEqual(share.receiver, home)
        share.draft.submittedTo = home.url
        share.choose(share.environments[1])
        XCTAssertEqual(share.receiver, home)
    }

    @MainActor func testLateCaptureDoesNotReplaceTyping() throws {
        let composer = Composer()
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
        let composer = Composer()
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
        let composer = Composer()
        var home = try Receiver(address: "home-mac.example.ts.net", token: "test")
        composer.connection = home
        composer.receiver = home
        composer.select(Destination(id: "id", title: "Home project", detail: "Home"))
        composer.draft.prompt = "Keep typing"
        home.peers = ["https://work-mac.example.ts.net"]
        composer.connect(home)
        await composer.discover(defaults: .standard)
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
        let composer = Composer()
        composer.connect(work)
        let last = Destination(id: "last", title: "Last", detail: "Work")
        composer.draft.target = last
        composer.draft.selectedOn = work.url
        XCTAssertNil(composer.modelRevision)
        await composer.discover(defaults: defaults)
        XCTAssertNotNil(composer.modelRevision)
        composer.draft.submittedTo = work.url
        XCTAssertNil(composer.modelRevision)
        composer.draft.submittedTo = nil
        XCTAssertNotNil(composer.modelRevision)
        composer.rows = [Destination(id: "first", title: "First", detail: "Work"), last]
        composer.loading = true
        composer.reset()
        XCTAssertTrue(composer.loading)
        XCTAssertEqual(composer.draft.target, last)
    }

    func testStaleRemoveCannotRemoveAnotherPhoto() {
        var images = [Data([0]), Data([1])]
        images.remove(Data([0]), at: 0)
        images.remove(Data([0]), at: 0)
        images.remove(Data([1]), at: 1)
        XCTAssertEqual(images, [Data([1])])
    }

    @MainActor func testReopeningSameProjectRefreshesModels() throws {
        let composer = Composer()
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
        let composer = Composer()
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
