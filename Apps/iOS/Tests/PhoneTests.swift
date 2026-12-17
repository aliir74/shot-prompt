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

    func testDataProvider() async throws {
        let note = NSItemProvider()
        note.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { reply in
            reply(Data("Hello".utf8), nil)
            return nil
        }
        let value = try await SharePayload.load(note, .plainText)
        XCTAssertEqual(value, Data("Hello".utf8))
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
