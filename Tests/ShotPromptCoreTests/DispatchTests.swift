import XCTest

@testable import ShotPromptCore

final class DispatchTests: XCTestCase {
    func script(_ body: String) throws -> String {
        let path = try makeTempDir(self).appendingPathComponent("t3-dispatch").path
        try ("#!/bin/sh\n" + body).write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    let home = URL(fileURLWithPath: "/Users/someone")

    func testPartialLinkedListRetainsDestinationsUntilAConfirmedEmptyReply() throws {
        let last = OpenThread(
            id: "a", title: "Existing", project: "Demo",
            environment: LinkedEnvironment(id: "home", label: "Home"))
        let bin = try script(
            """
            echo 't3-dispatch: Home: unavailable' >&2
            echo '[{"environmentId":"work","environment":"Work","id":"a","title":"New","project":"Demo","updatedAt":""}]'
            """)
        for args in [listThreadsArguments, listThreadsArguments + ["--search-threads=demo"]] {
            let r = runDispatcher(
                executable: bin, arguments: args, environment: [:], home: home, search: SearchRequest())
            XCTAssertTrue(r.ok)
            let reply = LinkedThreadListing(ok: r.ok, output: r.output)
            XCTAssertFalse(reply.complete)
            XCTAssertEqual(reply.refreshing([last]).map { $0.environment?.id }, ["work", "home"])
        }
        XCTAssertEqual(LinkedThreadListing(ok: false, output: "[]").refreshing([last]), [last])
        XCTAssertEqual(LinkedThreadListing(ok: true, output: "broken").refreshing([last]), [last])
        XCTAssertEqual(LinkedThreadListing(ok: true, output: "[]").refreshing([last]), [])
    }

    func testSearchCancellationTimeoutAndWarnings() throws {
        let request = SearchRequest()
        request.cancel()
        let bin = try script("echo warning >&2; echo '[]'")
        func run(_ path: String, _ search: SearchRequest) -> (ok: Bool, output: String) {
            runDispatcher(executable: path, arguments: [], environment: [:], home: home, search: search)
        }
        XCTAssertFalse(run(bin, request).ok)
        XCTAssertEqual(run(bin, SearchRequest()).output, "[]")
        let slow = try script("exec /bin/sleep 10")
        let start = Date()
        XCTAssertFalse(run(slow, SearchRequest(timeout: 0.1)).ok)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testArgumentsEnvironmentAndSuccess() throws {
        let bin = try script(
            """
            for a in "$@"; do echo "arg:$a"; done
            echo "path:$PATH"
            echo "keep:$KEEP"
            """)
        let r = dispatch(
            executable: bin, prompt: "what is this?",
            images: [URL(fileURLWithPath: "/tmp/SCR-1.png"), URL(fileURLWithPath: "/tmp/w.png")],
            cwd: "/work/proj", environment: ["KEEP": "yes", "PATH": "/nope"], home: home)
        XCTAssertTrue(r.ok)
        XCTAssertEqual(
            r.output,
            """
            arg:--cwd
            arg:/work/proj
            arg:--image
            arg:/tmp/SCR-1.png
            arg:--image
            arg:/tmp/w.png
            arg:what is this?
            path:/Users/someone/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin
            keep:yes
            """)
    }

    func testPromptCannotBecomeAFlag() throws {
        let bin = try script("for a in \"$@\"; do echo \"$a\"; done")
        let result = dispatch(
            executable: bin, prompt: "--list-threads", images: [], cwd: "/",
            environment: [:], home: home)
        XCTAssertEqual(result.output, "--cwd\n/\n--\n--list-threads")
    }

    func testThreadGoesFirst() throws {
        let bin = try script("for a in \"$@\"; do echo \"$a\"; done\n")
        let r = dispatch(
            executable: bin, prompt: "p", images: [URL(fileURLWithPath: "/i.png")],
            cwd: "/c", environment: [:], home: home, thread: "t-1", modelChoice: ["model": "ignored"])
        XCTAssertTrue(r.ok)
        XCTAssertEqual(r.output, "--thread\nt-1\n--cwd\n/c\n--image\n/i.png\np")
    }

    func testSettleArguments() throws {
        XCTAssertEqual(settleArguments(thread: "t-1"), ["--thread", "t-1", "--settle"])
        let bin = try script("for a in \"$@\"; do echo \"$a\"; done\n")
        let r = runDispatcher(executable: bin, arguments: settleArguments(thread: "t-1"), environment: [:], home: home)
        XCTAssertTrue(r.ok)
        XCTAssertEqual(r.output, "--thread\nt-1\n--settle")
    }

    func testFailureMergesStderr() throws {
        let bin = try script("echo out; echo 'boom' >&2; exit 2\n")
        let r = dispatch(
            executable: bin, prompt: "p", images: [URL(fileURLWithPath: "/i.png")],
            cwd: "/", environment: [:], home: home)
        XCTAssertFalse(r.ok)
        XCTAssertEqual(r.output, "out\nboom")
    }

    func testEarlyPipeCloseStillWaitsForFailure() throws {
        let bin = try script("echo partial; exec 1>&- 2>&-; /bin/sleep 0.03; exit 7")
        let result = runDispatcher(executable: bin, arguments: [], environment: [:], home: home)
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.output, "partial")
    }

    func testProcessWithoutCapturedOutput() throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "exit 7"]
        XCTAssertEqual(try runAndDrain(task), Data())
        XCTAssertEqual(task.terminationStatus, 7)
    }

    func testLargeOutputDoesNotHang() throws {
        // More than a pipe buffer (64 KB): reading must not wait for exit.
        let bin = try script("head -c 200000 /dev/zero | tr '\\\\0' x\n")
        let r = dispatch(
            executable: bin, prompt: "p", images: [URL(fileURLWithPath: "/i.png")],
            cwd: "/", environment: [:], home: home)
        XCTAssertTrue(r.ok)
        XCTAssertEqual(r.output.count, 200000)
    }

    func testMissingExecutable() {
        let r = dispatch(
            executable: "/nonexistent/\(UUID())", prompt: "p", images: [URL(fileURLWithPath: "/i.png")],
            cwd: "/", environment: [:], home: home)
        XCTAssertFalse(r.ok)
        XCTAssertFalse(r.output.isEmpty)
    }

    func testSendablePrompt() {
        XCTAssertEqual(sendablePrompt("  fix this\n"), "fix this")
        XCTAssertNil(sendablePrompt(" \n\t "))
        XCTAssertNil(sendablePrompt(""))
    }
}
