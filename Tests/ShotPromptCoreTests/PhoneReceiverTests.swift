import ShotPromptKit
import XCTest

@testable import ShotPromptCore

final class PhoneReceiverTests: XCTestCase {
    let json = JSONEncoder()
    let decoder = JSONDecoder()
    let image = Data([255, 216, 255])
    let catalog = #"{"instance":"i","model":"m","models":[]}"#
    var directory: URL!
    var receiver: PhoneReceiver!
    var ctx: ReceiverContext!
    var sent: [(PhoneShot, [URL], String)] = []
    var success = true

    override func setUpWithError() throws {
        directory = try makeTempDir(self)
        ctx = ReceiverContext(
            token: "secret", defaultRoot: "/work",
            projects: {
                [Project(title: "Other", root: "/other")]
            }, saveImage: imageSaver(dir: directory), dispatch: { _, _, _ in (false, "") })
        receiver = PhoneReceiver(
            directory: directory, machine: "Mac",
            threads: { term in
                [
                    OpenThread(
                        id: "id", title: "Test " + term, project: "Other",
                        environment: LinkedEnvironment(id: "remote", label: "Home"))
                ]
            }, models: { [unowned self] in $0 == "/work" ? catalog : "" },
            send: { [unowned self] shot, files, root in
                sent.append((shot, files, root))
                return (success, "https://example.test/env/id")
            })
    }

    func post<T: Encodable>(_ route: PhoneRoute, _ body: T) -> HTTPResponse {
        handle(
            HTTPRequest(
                method: "POST", path: route.rawValue, headers: ["authorization": "Bearer secret"],
                body: try! json.encode(body)), ctx, phone: receiver)
    }

    func targets(_ query: String = "") throws -> [Destination] {
        try decoder.decode([Destination].self, from: post(.destinations, query).body)
    }

    func testProjectsReturnTheSameSignedIDsWithoutLookingUpThreads() throws {
        let expected = try targets().filter { $0.thread == nil }
        receiver = PhoneReceiver(
            directory: directory, machine: "Mac",
            threads: { _ in
                XCTFail("A folder request must not start thread discovery")
                return []
            }, models: { _ in self.catalog }, send: { _, _, _ in (false, "") })
        let projects = try decoder.decode([Destination].self, from: post(.projects, "").body)
        XCTAssertEqual(projects, expected)
        XCTAssertEqual(post(.models, try XCTUnwrap(projects.first).id).status, 200)
    }

    func testModelOverrideIsRejectedForAnExistingThread() throws {
        let thread = try XCTUnwrap(targets().first { $0.thread != nil })
        let shot = PhoneShot(id: UUID(), target: thread, prompt: "Continue", images: [], model: ["model": "other"])
        XCTAssertEqual(post(.send, shot).status, 400)
    }

    func testReceiverUsesTheLocalHostNameWithoutResolvingIt() throws {
        var name = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        XCTAssertEqual(gethostname(&name, name.count - 1), 0)
        receiver = PhoneReceiver(
            directory: directory, threads: { _ in [] },
            models: { _ in "" }, send: { _, _, _ in (false, "") })
        XCTAssertEqual(try targets().first?.detail, String(cString: name).lowercased())
        let local = PhoneReceiver.localMachine { buffer, _ in
            _ = strcpy(buffer, "Home-Mac.local")
            return 0
        }
        XCTAssertEqual(local, "home-mac.local")
        // Two Macs with an unavailable name must not sign destinations under a common fallback.
        XCTAssertNotEqual(PhoneReceiver.localMachine { _, _ in -1 }, PhoneReceiver.localMachine { _, _ in -1 })
    }

    func testSharedLinkKeepsPageIDsOnly() {
        XCTAssertEqual(
            sharedWebLink(URL(string: "https://me:pw@www.youtube.com/watch?v=ABC&t=90&token=hidden#abc")!),
            "https://www.youtube.com/watch?v=ABC&t=90")
        XCTAssertEqual(
            sharedWebLink(URL(string: "https://news.ycombinator.com/item?id=42&utm_campaign=abc")!),
            "https://news.ycombinator.com/item?id=42")
        XCTAssertEqual(sharedWebLink(URL(string: "https://example.org/?secret=123")!), "https://example.org/")
        XCTAssertEqual(sharedWebLink(URL(string: "https://example.org/news")!), "https://example.org/news")
        XCTAssertNil(sharedWebLink(URL(fileURLWithPath: "/path")))
    }

    func testEnvironmentDiscoveryRequiresAuthentication() throws {
        let peers = ["https://work-mac.example.ts.net:8444", "https://home-mac.example.ts.net:8444"]
        ctx = ReceiverContext(
            token: "secret", defaultRoot: "/work", projects: { [] },
            saveImage: imageSaver(dir: directory), dispatch: { _, _, _ in (false, "") },
            peers: peers)
        XCTAssertEqual(handle(HTTPRequest(method: "POST", path: "/v1/environments"), ctx, phone: receiver).status, 401)
        XCTAssertEqual(try decoder.decode([String].self, from: post(.environments, "").body), peers)
    }

    func testLookupAndValidation() throws {
        XCTAssertEqual(handle(HTTPRequest(method: "POST", path: "/v1/destinations"), ctx, phone: receiver).status, 401)
        XCTAssertEqual(handle(HTTPRequest(method: "POST", path: "/v1/destinations"), ctx).status, 404)
        XCTAssertEqual(post(.destinations, String(repeating: "a", count: 201)).status, 400)
        let rows = try targets()
        XCTAssertEqual(rows.map(\.title), ["work", "Other", "Test "])
        XCTAssertEqual(try targets("oth").map(\.title), ["Other", "Test oth"])
        XCTAssertEqual(post(.models, rows[0].id).body, Data(catalog.utf8))
        XCTAssertEqual(post(.models, rows[1].id).status, 503)
        XCTAssertEqual(post(.models, "/arbitrary").status, 400)
        XCTAssertEqual(post(.status, "bad").status, 400)
        XCTAssertEqual(post(.status, UUID()).status, 404)
        let forged = Destination(id: rows[2].id, title: "", detail: "", thread: "id", environment: "other")
        for dest in [forged, Destination(id: "bad", title: "", detail: "")] {
            XCTAssertEqual(
                post(.send, PhoneShot(id: UUID(), target: dest, prompt: "ok", images: [], model: nil)).status, 400)
        }
        for images in [[Data()], Array(repeating: image, count: 5)] {
            XCTAssertEqual(
                post(.send, PhoneShot(id: UUID(), target: rows[0], prompt: "ok", images: images, model: nil)).status,
                400)
        }
        XCTAssertEqual(
            post(.send, PhoneShot(id: UUID(), target: rows[0], prompt: " ", images: [], model: nil)).status, 400)
        XCTAssertEqual(
            post(.send, PhoneShot(id: UUID(), target: rows[0], prompt: "ok", images: [], model: ["cwd": "x"])).status,
            400)
        XCTAssertTrue(sent.isEmpty)
    }

    func testVideoNeedsExplicitRouteAndSurvivesDispatchOnly() throws {
        let target = try targets()[0]
        let mp4 = Data("\0\0\0 ftypisom0000".utf8)
        let mov = Data("\0\0\0 ftypqt  0000".utf8)
        let id = UUID()
        func request(_ videos: [Data]?) -> PhoneShot {
            PhoneShot(id: id, target: target, prompt: "", images: [image, image], model: nil, videos: videos)
        }
        for invalid in [nil, [], [Data()], [Data("0000ftypheic0000".utf8)], [mp4, mov, mp4]] as [[Data]?] {
            XCTAssertEqual(post(.sendVideo, request(invalid)).status, 400)
        }
        let shot = request([mp4, mov])
        XCTAssertEqual(post(.send, shot).status, 400)
        XCTAssertTrue(sent.isEmpty)
        receiver = PhoneReceiver(
            directory: directory, machine: "Mac", threads: { _ in [] }, models: { _ in "" },
            send: { [unowned self] shot, files, root in
                XCTAssertEqual(files.map(\.pathExtension).suffix(2), ["mp4", "mov"])
                XCTAssertEqual(try? files.suffix(2).map { try Data(contentsOf: $0) }, [mp4, mov])
                sent.append((shot, files, root))
                return (true, "")
            })
        XCTAssertEqual(post(.sendVideo, shot).status, 202)
        spin { self.post(.status, id).status == 200 }
        XCTAssertEqual(post(.sendVideo, shot).status, 200)
        XCTAssertEqual(post(.sendVideo, request([mov])).status, 400)
        XCTAssertEqual(sent.count, 1)
        let files = try XCTUnwrap(sent.first?.1)
        spin { files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) } }
        XCTAssertEqual(files.count, 4)
    }

    func testImageWithoutCaption() throws {
        for target in try targets().suffix(2) {
            let shot = PhoneShot(id: UUID(), target: target, prompt: "", images: [image], model: nil)
            guard post(.send, shot).status == 202 else { return XCTFail("Image-only send rejected") }
            spin { self.post(.status, shot.id).status == 200 }
            XCTAssertEqual(sent.last?.0.prompt, "")
            XCTAssertEqual(sent.last?.1.count, 1)
        }
    }

    func testReceiptAndReplay() throws {
        let rows = try targets()
        let model = ["instance": "i", "model": "m", "effort": "high"]
        let shot = PhoneShot(id: UUID(), target: rows[1], prompt: "Why?", images: [image, image], model: model)
        XCTAssertEqual(post(.send, shot).status, 202)
        spin { self.post(.status, shot.id).status == 200 }
        let receipt = try decoder.decode(PhoneReceipt.self, from: post(.send, shot).body)
        XCTAssertEqual(receipt.state, .sent)
        XCTAssertEqual(receipt.appLink, "t3code://threads/env/id")
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.0.model, model)
        XCTAssertEqual(sent.first?.1.count, 2)
        XCTAssertEqual(sent.first?.2, "/other")
        for ok in [true, false] {
            success = ok
            let reply = PhoneShot(id: UUID(), target: rows[2], prompt: "Next", images: [], model: nil)
            XCTAssertEqual(post(.send, reply).status, 202)
            spin { self.post(.status, reply.id).status == 200 }
            let result = try decoder.decode(PhoneReceipt.self, from: post(.status, reply.id).body)
            XCTAssertEqual(result.state, ok ? .sent : .failed)
            XCTAssertEqual(sent.last?.0.target.environment, "remote")
            XCTAssertEqual(sent.last?.0.target.thread, "id")
        }
    }

    func testLocalThreadAndInterruptedReceipt() throws {
        let finished = expectation(description: "dispatch returned")
        let storage = directory.appendingPathComponent("storage")
        receiver = PhoneReceiver(
            directory: storage, machine: "Mac",
            threads: { _ in
                [OpenThread(id: "local", title: "Local", project: "Other")]
            }, models: { _ in "" },
            send: { _, _, _ in
                try! FileManager.default.moveItem(at: storage, to: storage.appendingPathExtension("old"))
                finished.fulfill()
                return (true, "")
            })
        let row = try XCTUnwrap(try targets().last)
        let shot = PhoneShot(id: UUID(), target: row, prompt: "Hello", images: [], model: nil)
        XCTAssertEqual(post(.send, shot).status, 202)
        wait(for: [finished], timeout: 10)
    }

    func testInterruptedSendAndChangedPayload() throws {
        let gate = DispatchSemaphore(value: 0)
        let queued = expectation(description: "dispatched")
        let live = receiver!
        let row = try targets()[0]
        let shot = PhoneShot(id: UUID(), target: row, prompt: "First", images: [], model: nil)
        receiver = PhoneReceiver(
            directory: directory, machine: "Mac", threads: { _ in [] }, models: { _ in "" },
            send: { _, _, _ in
                queued.fulfill()
                _ = gate.wait(timeout: .now() + 3)
                return (true, "")
            })
        XCTAssertEqual(post(.send, shot).status, 202)
        wait(for: [queued], timeout: 10)
        XCTAssertEqual(post(.send, shot).status, 202)
        let running = receiver!
        receiver = live
        let interrupted = try decoder.decode(PhoneReceipt.self, from: post(.status, shot.id).body)
        XCTAssertEqual(interrupted.state, .failed)
        gate.signal()
        receiver = running
        spin { self.post(.status, shot.id).status == 200 }
        receiver = PhoneReceiver(
            directory: directory, machine: "Renamed Mac", threads: { _ in [] }, models: { _ in "" },
            send: { _, _, _ in
                XCTFail("Second dispatch")
                return (false, "")
            })
        let unsent = PhoneShot(id: UUID(), target: row, prompt: "Unsent", images: [], model: nil)
        XCTAssertEqual(post(.send, unsent).status, 400)
        XCTAssertEqual(try decoder.decode(PhoneReceipt.self, from: post(.send, shot).body).state, .sent)
        let changed = PhoneShot(id: shot.id, target: row, prompt: "Edited", images: [], model: nil)
        XCTAssertEqual(post(.send, changed).status, 400)
        let bad = PhoneShot(id: UUID(), target: try targets()[0], prompt: "Test", images: [image], model: nil)
        ctx = ReceiverContext(
            token: "secret", defaultRoot: "/work", projects: { [] },
            saveImage: { _, _ in throw CocoaError(.fileWriteUnknown) }, dispatch: { _, _, _ in (false, "") })
        XCTAssertEqual(post(.send, bad).status, 202)
        spin { self.post(.status, bad.id).status == 200 }
        XCTAssertEqual(try decoder.decode(PhoneReceipt.self, from: post(.status, bad.id).body).state, .failed)
    }

    func testWriteFailures() throws {
        let row = try targets()[0]
        let shot = PhoneShot(id: UUID(), target: row, prompt: "Hello", images: [image], model: nil)
        try Data().write(to: directory.appendingPathComponent(shot.id.uuidString))
        XCTAssertEqual(post(.send, shot).status, 502)
    }
}
