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
        let bin = try script("""
            for a in "$@"; do echo "arg:$a"; done
            echo "path:$PATH"
            echo "keep:$KEEP"
            """)
        let r = dispatch(executable: bin, prompt: "what is this?",
                         images: [URL(fileURLWithPath: "/tmp/SCR-1.png"), URL(fileURLWithPath: "/tmp/w.png")],
                         cwd: "/work/proj", environment: ["KEEP": "yes", "PATH": "/nope"], home: home)
        XCTAssertTrue(r.ok)
        XCTAssertEqual(r.output, """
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
        let result = dispatch(executable: bin, prompt: "--list-threads", images: [], cwd: "/",
                              environment: [:], home: home)
        XCTAssertEqual(result.output, "--cwd\n/\n--\n--list-threads")
    }

    func testThreadGoesFirst() throws {
        let bin = try script("for a in \"$@\"; do echo \"$a\"; done\n")
        let r = dispatch(executable: bin, prompt: "p", images: [URL(fileURLWithPath: "/i.png")],
                         cwd: "/c", environment: [:], home: home, thread: "t-1", modelChoice: ["model":"ignored"])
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
        let r = dispatch(executable: bin, prompt: "p", images: [URL(fileURLWithPath: "/i.png")],
                         cwd: "/", environment: [:], home: home)
        XCTAssertFalse(r.ok)
        XCTAssertEqual(r.output, "out\nboom")
    }

    func testLargeOutputDoesNotHang() throws {
        // More than a pipe buffer (64 KB): reading must not wait for exit.
        let bin = try script("head -c 200000 /dev/zero | tr '\\\\0' x\n")
        let r = dispatch(executable: bin, prompt: "p", images: [URL(fileURLWithPath: "/i.png")],
                         cwd: "/", environment: [:], home: home)
        XCTAssertTrue(r.ok)
        XCTAssertEqual(r.output.count, 200000)
    }

    func testMissingExecutable() {
        let r = dispatch(executable: "/nonexistent/\(UUID())", prompt: "p", images: [URL(fileURLWithPath: "/i.png")],
                         cwd: "/", environment: [:], home: home)
        XCTAssertFalse(r.ok)
        XCTAssertFalse(r.output.isEmpty)
    }

    func testSendablePrompt() {
        XCTAssertEqual(sendablePrompt("  fix this\n"), "fix this")
        XCTAssertNil(sendablePrompt(" \n\t "))
        XCTAssertNil(sendablePrompt(""))
    }

    func testRetryOnEINTR() {
        var calls = 0
        let ok = retryOnEINTR {
            calls += 1
            if calls == 1 { errno = EINTR; return -1 }
            return 42
        }
        XCTAssertEqual(ok, 42)
        XCTAssertEqual(calls, 2)
        let err = retryOnEINTR { errno = EBADF; return -1 }
        XCTAssertEqual(err, -1)
    }
}
