import XCTest
import ShotPromptKit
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
        ctx = ReceiverContext(token: "secret", defaultRoot: "/work", projects: {
            [Project(title: "Other", root: "/other")]
        }, saveImage: imageSaver(dir: directory), dispatch: { _, _, _ in (false, "") })
        receiver = PhoneReceiver(directory: directory, machine: "Mac", threads: { term in
            [OpenThread(id: "id", title: "Test " + term, project: "Other",
                        environment: LinkedEnvironment(id: "remote", label: "Home"))]
        }, models: { [unowned self] in $0 == "/work" ? catalog : "" },
        send: { [unowned self] shot, files, root in
            sent.append((shot, files, root))
            return (success, "https://example.test/env/id")
        })
    }

    func post<T: Encodable>(_ route: PhoneRoute, _ body: T) -> HTTPResponse {
        handle(HTTPRequest(method: "POST", path: route.rawValue, headers: ["authorization":"Bearer secret"],
                           body: try! json.encode(body)), ctx, phone: receiver)
    }

    func targets(_ query: String = "") throws -> [Destination] {
        try decoder.decode([Destination].self, from: post(.destinations, query).body)
    }

    func testReceiverUsesTheLocalHostNameWithoutResolvingIt() throws {
        var name = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        XCTAssertEqual(gethostname(&name, name.count - 1), 0)
        receiver = PhoneReceiver(directory: directory, threads: { _ in [] },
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
        XCTAssertEqual(sharedWebLink(URL(string: "https://me:pw@www.youtube.com/watch?v=ABC&t=90&token=hidden#abc")!),
                       "https://www.youtube.com/watch?v=ABC&t=90")
        XCTAssertEqual(sharedWebLink(URL(string: "https://news.ycombinator.com/item?id=42&utm_campaign=abc")!),
                       "https://news.ycombinator.com/item?id=42")
        XCTAssertEqual(sharedWebLink(URL(string: "https://example.org/?secret=123")!), "https://example.org/")
        XCTAssertEqual(sharedWebLink(URL(string: "https://example.org/news")!), "https://example.org/news")
        XCTAssertNil(sharedWebLink(URL(fileURLWithPath: "/path")))
    }

    func testEnvironmentDiscoveryRequiresAuthentication() throws {
        let peers = ["https://work-mac.example.ts.net:8444", "https://home-mac.example.ts.net:8444"]
        ctx = ReceiverContext(token: "secret", defaultRoot: "/work", projects: { [] },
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
            XCTAssertEqual(post(.send, PhoneShot(id: UUID(), target: dest, prompt: "ok", images: [], model: nil)).status, 400)
        }
        for images in [[Data()], Array(repeating: image, count: 5)] {
            XCTAssertEqual(post(.send, PhoneShot(id: UUID(), target: rows[0], prompt: "ok", images: images, model: nil)).status, 400)
        }
        XCTAssertEqual(post(.send, PhoneShot(id: UUID(), target: rows[0], prompt: " ", images: [], model: nil)).status, 400)
        XCTAssertEqual(post(.send, PhoneShot(id: UUID(), target: rows[0], prompt: "ok", images: [], model: ["cwd":"x"])).status, 400)
        XCTAssertTrue(sent.isEmpty)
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
        let model = ["instance":"i","model":"m","effort":"high"]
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
        receiver = PhoneReceiver(directory: storage, machine: "Mac", threads: { _ in
            [OpenThread(id: "local", title: "Local", project: "Other")]
        }, models: { _ in "" }, send: { _, _, _ in
            try! FileManager.default.moveItem(at: storage, to: storage.appendingPathExtension("old"))
            finished.fulfill()
            return (true, "")
        })
        let row = try XCTUnwrap(try targets().last)
        let shot = PhoneShot(id: UUID(), target: row, prompt: "Hello", images: [], model: nil)
        XCTAssertEqual(post(.send, shot).status, 202)
        wait(for: [finished], timeout: 2)
    }

    func testInterruptedSendAndChangedPayload() throws {
        let gate = DispatchSemaphore(value: 0)
        let queued = expectation(description: "dispatched")
        let live = receiver!
        let row = try targets()[0]
        let shot = PhoneShot(id: UUID(), target: row, prompt: "First", images: [], model: nil)
        receiver = PhoneReceiver(directory: directory, machine: "Mac", threads: { _ in [] }, models: { _ in "" },
                                 send: { _, _, _ in
            queued.fulfill()
            _ = gate.wait(timeout: .now() + 3)
            return (true, "")
        })
        XCTAssertEqual(post(.send, shot).status, 202)
        wait(for: [queued], timeout: 2)
        XCTAssertEqual(post(.send, shot).status, 202)
        let running = receiver!
        receiver = live
        let interrupted = try decoder.decode(PhoneReceipt.self, from: post(.status, shot.id).body)
        XCTAssertEqual(interrupted.state, .failed)
        gate.signal()
        receiver = running
        spin { self.post(.status, shot.id).status == 200 }
        receiver = PhoneReceiver(directory: directory, machine: "Renamed Mac", threads: { _ in [] }, models: { _ in "" },
                                 send: { _, _, _ in XCTFail("Second dispatch"); return (false, "") })
        let unsent = PhoneShot(id: UUID(), target: row, prompt: "Unsent", images: [], model: nil)
        XCTAssertEqual(post(.send, unsent).status, 400)
        XCTAssertEqual(try decoder.decode(PhoneReceipt.self, from: post(.send, shot).body).state, .sent)
        let changed = PhoneShot(id: shot.id, target: row, prompt: "Edited", images: [], model: nil)
        XCTAssertEqual(post(.send, changed).status, 400)
        let bad = PhoneShot(id: UUID(), target: try targets()[0], prompt: "Test", images: [image], model: nil)
        ctx = ReceiverContext(token: "secret", defaultRoot: "/work", projects: { [] },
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
        // Also cover write failure during start when the receipt directory path is a regular file.
        let blocked = directory.appendingPathComponent("file-not-dir")
        try Data("x".utf8).write(to: blocked)
        receiver = PhoneReceiver(directory: blocked, machine: "Mac", threads: { _ in [] }, models: { _ in "" },
                                 send: { _, _, _ in (true, "") })
        let fresh = PhoneShot(id: UUID(), target: row, prompt: "Blocked", images: [], model: nil)
        XCTAssertEqual(post(.send, fresh).status, 502)
    }

    func testSendWaitReturnsReceiptDirectlyOrFallsBackToPending() throws {
        let row = try targets()[0]
        receiver = PhoneReceiver(directory: directory, machine: "Mac", threads: { _ in [] }, models: { _ in "" },
                                 send: { _, _, _ in (true, "https://example.test/env/direct") }, sendWait: 2)
        let fast = PhoneShot(id: UUID(), target: row, prompt: "Fast send", images: [image], model: nil)
        let fastReply = post(.send, fast)
        XCTAssertEqual(fastReply.status, 200)
        let fastReceipt = try decoder.decode(PhoneReceipt.self, from: fastReply.body)
        XCTAssertEqual(fastReceipt.state, .sent)
        XCTAssertEqual(fastReceipt.appLink, "t3code://threads/env/direct")

        // When dispatch outlives sendWait, /v1/send falls back to 202 pending and /v1/status finishes later.
        let gate = DispatchSemaphore(value: 0)
        receiver = PhoneReceiver(directory: directory, machine: "Mac", threads: { _ in [] }, models: { _ in "" },
                                 send: { _, _, _ in _ = gate.wait(timeout: .now() + 2); return (true, "https://example.test/env/late") },
                                 sendWait: 0.05)
        let slow = PhoneShot(id: UUID(), target: row, prompt: "Slow send", images: [], model: nil)
        XCTAssertEqual(post(.send, slow).status, 202)
        gate.signal()
        spin { self.post(.status, slow.id).status == 200 }
        XCTAssertEqual(try decoder.decode(PhoneReceipt.self, from: post(.status, slow.id).body).state, .sent)
    }

    func testExpiringCacheFreshStaleBackgroundAndDeduplication() {
        var clock = Date(timeIntervalSince1970: 1000)
        let queue = DispatchQueue(label: "test.cache.refresh")
        let cache = ExpiringCache<String, Int>(freshTTL: 5, staleTTL: 20, now: { clock }, refreshQueue: queue)
        var loads = 0
        let lock = NSLock()
        func inc() -> Int { lock.lock(); defer { lock.unlock() }; loads += 1; return loads }

        // Default arguments work as expected.
        let defaultCache = ExpiringCache<String, Int>(freshTTL: 5, staleTTL: 20)
        XCTAssertEqual(defaultCache.get("d") { 1 }, 1)

        // Miss returning nil stores nothing.
        XCTAssertNil(cache.get("k") { nil })
        // Miss returning a value stores and serves fresh without reloading.
        XCTAssertEqual(cache.get("k") { inc() }, 1)
        clock = clock.addingTimeInterval(2)
        XCTAssertEqual(cache.get("k") { inc() }, 1)
        XCTAssertEqual(loads, 1)

        // Stale hit serves old value immediately and triggers a single deduplicated background refresh.
        let gate = DispatchSemaphore(value: 0)
        let refreshed = expectation(description: "stale refresh")
        clock = clock.addingTimeInterval(6) // age = 8s (between 5 and 20)
        XCTAssertEqual(cache.get("k") {
            _ = gate.wait(timeout: .now() + 2)
            let v = inc()
            refreshed.fulfill()
            return v
        }, 1)
        // A second stale read while refreshing must not launch another load.
        XCTAssertEqual(cache.get("k") { XCTFail("duplicate refresh"); return 99 }, 1)
        gate.signal()
        wait(for: [refreshed], timeout: 2)
        queue.sync {}
        XCTAssertEqual(cache.get("k") { XCTFail("should be fresh"); return 99 }, 2)

        // Past staleTTL reloads synchronously.
        clock = clock.addingTimeInterval(25)
        XCTAssertEqual(cache.get("k") { inc() }, 3)

        // peekAndRefresh: miss returns nil and populates asynchronously.
        let missDone = expectation(description: "peek miss")
        XCTAssertNil(cache.peekAndRefresh("p") {
            defer { missDone.fulfill() }
            return 10
        })
        wait(for: [missDone], timeout: 2)
        queue.sync {}
        // Fresh peek returns immediately without refreshing.
        XCTAssertEqual(cache.peekAndRefresh("p") { XCTFail("fresh peek"); return 20 }, 10)
        // Stale peek returns cached immediately and refreshes in background.
        clock = clock.addingTimeInterval(8)
        let staleDone = expectation(description: "peek stale")
        XCTAssertEqual(cache.peekAndRefresh("p") {
            defer { staleDone.fulfill() }
            return 20
        }, 10)
        wait(for: [staleDone], timeout: 2)
        queue.sync {}
        XCTAssertEqual(cache.peekAndRefresh("p") { nil }, 20)

        // triggerRefresh populates asynchronously and ignores nil results without wiping cached value.
        let nilRefresh = expectation(description: "nil refresh")
        cache.triggerRefresh("p") {
            defer { nilRefresh.fulfill() }
            return nil
        }
        wait(for: [nilRefresh], timeout: 2)
        queue.sync {}
        XCTAssertEqual(cache.peekAndRefresh("p") { nil }, 20)

        // Single-flight coalescing: a cold get joins an in-flight triggerRefresh instead of loading twice.
        let flightGate = DispatchSemaphore(value: 0)
        let started = expectation(description: "flight started")
        cache.triggerRefresh("flight") {
            started.fulfill()
            _ = flightGate.wait(timeout: .now() + 2)
            return 77
        }
        wait(for: [started], timeout: 2)
        let joined = expectation(description: "joined flight")
        var joinedValue: Int?
        DispatchQueue.global().async {
            joinedValue = cache.get("flight") { XCTFail("should coalesce with in-flight load"); return 88 }
            joined.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.05)
        flightGate.signal()
        wait(for: [joined], timeout: 2)
        XCTAssertEqual(joinedValue, 77)
    }
}
