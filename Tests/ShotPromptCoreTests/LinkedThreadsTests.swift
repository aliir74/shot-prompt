import XCTest

@testable import ShotPromptCore

// Threads on the other Macs linked to T3, from `t3-dispatch --list-threads`.
final class LinkedThreadsTests: XCTestCase {
    let office = LinkedEnvironment(id: "env-office", label: "Office Mac")

    func testRejectsThreadsWithoutAnEnvironmentIdentifier() {
        let row =
            #"{"environmentId":"","environment":"Office","id":"t1","title":"Task","project":"App","updatedAt":""}"#
        XCTAssertNil(linkedSearchResponse("[\(row)]"))
    }

    func testParsesTheJSONLineAndSkipsStderr() {
        let out = """
            t3-dispatch: Home Mac: answered HTTP 502
            [{"environmentId":"env-office","environment":"Office Mac","id":"t1","title":"Fix it","project":"Vault26","updatedAt":"2026-12-08T10:00:00.000Z"},{"environmentId":"env-office","environment":"Office Mac","id":"t2","title":"Ünï","state":"settled","project":"app","updatedAt":""}]
            """
        let threads = linkedThreads(dispatchOutput: out)
        XCTAssertEqual(threads.map(\.id), ["t1", "t2"])
        XCTAssertEqual(threads[0].environment, office)
        XCTAssertEqual(threads[0].project, "Vault26")
        XCTAssertEqual(threads[0].updatedAt, parseT3Date("2026-12-08T10:00:00.000Z"))
        XCTAssertNil(threads[1].updatedAt)
        XCTAssertEqual(threads[1].state, .settled)
        XCTAssertEqual(threads[1].title, "Ünï")
    }

    func testAnythingButAListIsNoThreads() {
        XCTAssertEqual(linkedThreads(dispatchOutput: ""), [])
        XCTAssertEqual(linkedThreads(dispatchOutput: "usage: t3-dispatch [-h]"), [])
        XCTAssertEqual(linkedThreads(dispatchOutput: "[not json"), [])
        XCTAssertEqual(linkedThreads(dispatchOutput: "[{\"id\":\"t1\"}]"), [])
        XCTAssertEqual(linkedThreads(dispatchOutput: "[]"), [])
    }

    func testMergeSortsByActivityAndKeepsThisMacsRow() {
        let t0 = Date(timeIntervalSince1970: 1000)
        let local = [
            OpenThread(id: "a", title: "A", project: "p", updatedAt: t0.addingTimeInterval(30)),
            OpenThread(id: "b", title: "B", project: "p", updatedAt: t0),
            OpenThread(id: "n", title: "N", project: "p"),
        ]
        let linked = [
            OpenThread(id: "x", title: "X", project: "q", updatedAt: t0.addingTimeInterval(10), environment: office),
            OpenThread(id: "a", title: "dup", project: "q", updatedAt: t0.addingTimeInterval(99), environment: office),
            OpenThread(id: "m", title: "M", project: "q", environment: office),
        ]
        let merged = mergedThreads(local: local, linked: linked)
        XCTAssertEqual(merged.map(\.id), ["a", "x", "b", "n", "m"])
        XCTAssertNil(merged[0].environment)
        XCTAssertEqual(mergedThreads(local: local, linked: []), local)
    }

    func testDetailAndChipNameTheOtherMac() {
        let now = Date(timeIntervalSince1970: 1000)
        let t = OpenThread(
            id: "x", title: "Fix", project: "app", updatedAt: now.addingTimeInterval(-120),
            environment: office)
        XCTAssertEqual(threadDetail(t, now: now), "Office Mac · app · 2m")
        XCTAssertEqual(
            threadDetail(OpenThread(id: "y", title: "F", project: "app", environment: office), now: now),
            "Office Mac · app")
        XCTAssertEqual(
            targetChip(t.target, threads: [t], entries: []).toolTip,
            "Adds to: Fix · app on Office Mac (Tab to change)")
    }

    func testThreadEnvironment() {
        let threads = [
            OpenThread(id: "x", title: "X", project: "q", environment: office),
            OpenThread(id: "l", title: "L", project: "p"),
        ]
        XCTAssertEqual(threadEnvironment(threads[0].target, threads: threads), office)
        XCTAssertNil(threadEnvironment(.thread(id: "l"), threads: threads))
        XCTAssertNil(threadEnvironment(.thread(id: "gone"), threads: threads))
        XCTAssertNil(threadEnvironment(.newThread(root: "/tmp"), threads: threads))
    }

    func testThreadArguments() {
        XCTAssertEqual(threadArguments(thread: nil, environment: "env-office"), [])
        XCTAssertEqual(threadArguments(thread: "t1", environment: nil), ["--thread", "t1"])
        XCTAssertEqual(
            threadArguments(thread: "t1", environment: "env-office"),
            ["--thread", "t1", "--environment", "env-office"])
        XCTAssertEqual(listThreadsArguments, ["--list-threads"])
    }

    func testOnlyT3DispatchIsAskedForThreads() {
        XCTAssertTrue(listsLinkedThreads(dispatchBin: "/Users/me/.local/bin/t3-dispatch"))
        XCTAssertFalse(listsLinkedThreads(dispatchBin: "/Users/me/bin/my-sender"))
        XCTAssertFalse(listsLinkedThreads(dispatchBin: "/usr/bin/false"))
    }

    func testDispatchPassesTheEnvironment() throws {
        let path = try makeTempDir(self).appendingPathComponent("t3-dispatch").path
        try "#!/bin/sh\nprintf '%s\\n' \"$@\"\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        let r = dispatch(
            executable: path, prompt: "hi", images: [], cwd: "/tmp", environment: [:],
            home: URL(fileURLWithPath: "/tmp"), thread: "t1", threadEnvironment: "env-office")
        XCTAssertTrue(r.ok)
        XCTAssertEqual(
            r.output.split(separator: "\n"),
            ["--thread", "t1", "--environment", "env-office", "--cwd", "/tmp", "hi"])
    }
}
