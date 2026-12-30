import AppKit
import ShotPromptCore
import XCTest

@testable import ShotPrompt

extension T3PasteTests {
    @MainActor
    func testClipboardPreservesOrderAndAttachesPromptOnlyOnce() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let dir = try makeTempDir(self)
        let bad = dir.appendingPathComponent("invalid.png")
        let first = dir.appendingPathComponent("first.png")
        let last = dir.appendingPathComponent("last.jpg")
        try Data("invalid".utf8).write(to: bad)
        writeImage(.png, to: first)
        writeImage(.jpeg, to: last, width: 8)
        board.clearContents()
        XCTAssertTrue(board.setString("original", forType: .string))
        XCTAssertFalse(copyToClipboard(images: [bad], prompt: "ignored", pasteboard: board))
        XCTAssertEqual(board.string(forType: .string), "original")

        let prompt = "Compare\nthese captures"
        XCTAssertTrue(copyToClipboard(images: [bad, first, last], prompt: prompt, pasteboard: board))
        let items = try XCTUnwrap(board.pasteboardItems)
        XCTAssertEqual(items.count, 2)
        let a = try XCTUnwrap(items.first)
        let b = try XCTUnwrap(items.last)
        XCTAssertEqual(a.string(forType: .string), prompt)
        XCTAssertNil(b.string(forType: .string))
        XCTAssertEqual(a.data(forType: .png), try Data(contentsOf: first))
        let converted = try XCTUnwrap(b.data(forType: .png))
        XCTAssertEqual(size(of: converted).width, 8)
        XCTAssertEqual(size(of: converted).type, "public.png")
    }
}

final class TraceTests: XCTestCase {
    func testDisabledTraceSkipsStageAndClock() {
        func stage() -> String {
            XCTFail("Evaluated a disabled trace")
            return ""
        }
        trace(stage(), enabled: false)
        XCTAssertNil(
            watchHitches(
                enabled: false,
                clock: {
                    XCTFail("Read a disabled clock")
                    return 0
                }))
    }

    @MainActor
    func testOnlyLongGapsAreReportedAndEachTickResetsTheClock() throws {
        let pipe = Pipe()
        let output = pipe.fileHandleForWriting
        var now: CFTimeInterval = 0
        let timer = try XCTUnwrap(watchHitches(enabled: true, clock: { now }, output: output))
        XCTAssertEqual(timer.timeInterval, 0.008, accuracy: 0.000001)
        for instant in [0.020, 0.050, 0.059, 0.075, 0.100] {
            now = instant
            timer.fire()
        }
        timer.invalidate()
        try output.close()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        XCTAssertEqual(
            lines.map { $0.split(separator: " ").suffix(2).joined(separator: " ") }, ["hitch 30.0", "hitch 25.0"])
        for line in lines {
            XCTAssertTrue(line.hasPrefix("trace "))
            XCTAssertNotNil(Double(line.split(separator: " ").dropFirst().first ?? ""))
        }
    }
}

extension T3PasteTests {
    private func isolatedDelivery(_ root: URL) -> Controller.DeliveryServices {
        Controller.DeliveryServices(
            configuration: Config(environment: ["SHOT_PROMPT_DISPATCH": "/bin/echo"], home: root),
            staging: root.appendingPathComponent("staging"),
            copy: { _, _ in
                XCTFail("Unexpected clipboard access")
                return false
            },
            canPaste: {
                XCTFail("Unexpected permission check")
                return false
            },
            application: { _ in
                XCTFail("Unexpected app lookup")
                return nil
            },
            paste: { _, _, _ in XCTFail("Unexpected chat paste") },
            executable: { _ in
                XCTFail("Unexpected CLI lookup")
                return nil
            },
            openTerminal: { _ in
                XCTFail("Unexpected terminal launch")
                return false
            })
    }

    @MainActor
    func testDirectDeliveryUsesOriginalCapturesAndNeverStages() throws {
        let root = try makeTempDir(self)
        let image = root.appendingPathComponent("test capture.png")
        writeImage(.png, to: image)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var services = isolatedDelivery(root)
        services.copy = { copyToClipboard(images: $0, prompt: $1, pasteboard: board) }
        let result = Controller.deliver(
            .clipboard, prompt: "hello", images: [image], cwd: root.path, thread: nil, services: services)
        XCTAssertTrue(result.ok)
        XCTAssertEqual(board.string(forType: .string), "hello")
        XCTAssertEqual(board.data(forType: .png), try Data(contentsOf: image))
        let missing = Controller.deliver(
            .clipboard, prompt: "lost", images: [], cwd: root.path, thread: nil, services: services)
        XCTAssertFalse(missing.ok)
        XCTAssertEqual(missing.output, "cannot read the screenshot")
        XCTAssertEqual(board.string(forType: .string), "hello")
        let dispatched = Controller.deliver(
            .command, prompt: "explain this", images: [image], cwd: root.path, thread: "abc", threadEnvironment: "peer",
            services: services)
        XCTAssertTrue(dispatched.ok)
        XCTAssertEqual(
            dispatched.output, "--thread abc --environment peer --cwd \(root.path) --image \(image.path) explain this")
        XCTAssertFalse(FileManager.default.fileExists(atPath: services.staging.path))
    }

    func testChatDeliveryChecksPermissionBeforeStagingAndPreservesImageOrder() throws {
        let root = try makeTempDir(self)
        var services = isolatedDelivery(root)
        let first = root.appendingPathComponent("first.png")
        let second = root.appendingPathComponent("second.jpg")
        writeImage(.png, to: first)
        writeImage(.jpeg, to: second, width: 10)
        func send(_ target: Target) -> (ok: Bool, output: String) {
            Controller.deliver(
                target, prompt: "compare", images: [first, second], cwd: root.path, thread: nil, services: services)
        }
        services.canPaste = { false }
        let denied = send(.chatGPT)
        XCTAssertFalse(denied.ok)
        XCTAssertEqual(denied.output, accessibilityFailure)
        XCTAssertFalse(FileManager.default.fileExists(atPath: services.staging.path))
        services.canPaste = { true }
        services.application = { _ in nil }
        let absent = send(.claudeApp)
        XCTAssertFalse(absent.ok)
        XCTAssertEqual(absent.output, Target.claudeApp.title + " is not installed")
        let app = root.appendingPathComponent("Fixture.app")
        services.application = { target in
            XCTAssertEqual(target, .chatGPT)
            return app
        }
        var copied: [URL] = []
        services.paste = { images, prompt, destination in
            XCTAssertEqual(destination, app)
            XCTAssertEqual(prompt, "compare")
            copied = images
        }
        XCTAssertTrue(send(.chatGPT).ok)
        XCTAssertEqual(copied.map(\.lastPathComponent), ["shot-1.png", "shot-2.jpg"])
        XCTAssertEqual(
            try copied.map { try Data(contentsOf: $0) }, try [first, second].map { try Data(contentsOf: $0) })
        XCTAssertEqual(
            copied.first?.deletingLastPathComponent().deletingLastPathComponent().path, services.staging.path)
    }

    func testTerminalDeliveryWritesExecutableScriptAndPropagatesFailures() throws {
        let root = try makeTempDir(self)
        var services = isolatedDelivery(root)
        let image = root.appendingPathComponent("capture.png")
        func send(_ target: Target) -> (ok: Bool, output: String) {
            Controller.deliver(
                target, prompt: "what's here?", images: [image], cwd: root.path, thread: nil, services: services)
        }
        let missing = send(.codex)
        XCTAssertFalse(missing.ok)
        XCTAssertFalse(missing.output.isEmpty)
        writeImage(.png, to: image)
        services.executable = { "/fixture bin/" + $0 }
        var scripts: [URL] = []
        services.openTerminal = {
            scripts.append($0)
            return scripts.count > 1
        }
        for target in [Target.codex, .claudeCode, .cursorAgent] {
            let result = send(target)
            XCTAssertEqual(result.ok, target != .codex)
            XCTAssertEqual(result.output, target == .codex ? "could not open a terminal" : "")
            let script = try XCTUnwrap(scripts.last)
            XCTAssertEqual(script.lastPathComponent, "ShotPrompt.command")
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: script.path))
            let staged = script.deletingLastPathComponent().appendingPathComponent("shot-1.png")
            XCTAssertEqual(try Data(contentsOf: staged), try Data(contentsOf: image))
            let executable = try XCTUnwrap(target.executable)
            XCTAssertEqual(
                try String(contentsOf: script, encoding: .utf8),
                terminalScript(
                    target, executable: "/fixture bin/" + executable, prompt: "what's here?", images: [staged],
                    cwd: root.path))
        }
        XCTAssertEqual(Set(scripts).count, 3)
    }
}
