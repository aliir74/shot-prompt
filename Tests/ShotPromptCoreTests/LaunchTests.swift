import AppKit
import Darwin
import ShotPromptCore
import XCTest

@testable import ShotPrompt

final class LaunchTests: XCTestCase {
    @MainActor
    private func services(_ root: URL, defaults: UserDefaults) -> LaunchServices {
        _ = NSApplication.shared
        return LaunchServices(
            configuration: Config(environment: ["SHOT_PROMPT_DISPATCH": "/bin/echo"], home: root),
            defaults: defaults, staging: root.appendingPathComponent("sent"),
            phoneImages: root.appendingPathComponent("phone"), bundlePath: root.path, bundleID: nil,
            launchAgent: false,
            login: LoginItem(
                enabled: { false }, register: { XCTFail("Registered a login item") },
                unregister: { XCTFail("Removed a login item") }),
            alreadyRunning: { _ in false }, welcome: { _ in XCTFail("Unexpected welcome") },
            watchCaptures: {},
            openServer: { _ in
                XCTFail("Unexpected listener")
                throw CocoaError(.featureUnsupported)
            })
    }

    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "ShotPromptTests." + UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    @MainActor
    func testSecondCopyStopsBeforeTouchingFilesOrCaptures() throws {
        let root = try makeTempDir(self)
        var services = services(root, defaults: try isolatedDefaults())
        let old = try stagedFolder(in: services.staging, age: 48 * 3600)
        services.bundleID = "test.copy"
        var asked: [String] = []
        services.alreadyRunning = {
            asked.append($0)
            return true
        }
        services.watchCaptures = { XCTFail("Watched captures twice") }
        XCTAssertNil(Launch(services))
        XCTAssertEqual(asked, ["test.copy"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    }

    private func stagedFolder(in staging: URL, age: TimeInterval) throws -> URL {
        let folder = staging.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.creationDate: Date() - age, .modificationDate: Date() - age], ofItemAtPath: folder.path)
        return folder
    }

    @MainActor
    func testLaunchPrunesNowAndHourlyAndHonorsReceiverOnly() throws {
        for receiverOnly in [false, true] {
            let root = try makeTempDir(self)
            let defaults = try isolatedDefaults()
            defaults.set(receiverOnly, forKey: receiverOnlyKey)
            var services = services(root, defaults: defaults)
            let old = try stagedFolder(in: services.staging, age: 48 * 3600)
            let recent = try stagedFolder(in: services.staging, age: 3600)
            var watching = 0
            services.watchCaptures = { watching += 1 }
            let launch = try XCTUnwrap(Launch(services))
            defer { launch.pruneTimer.invalidate() }
            XCTAssertEqual(watching, receiverOnly ? 0 : 1)
            XCTAssertNil(launch.receiver)
            XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
            XCTAssertEqual(launch.pruneTimer.timeInterval, 3600)
            let later = try stagedFolder(in: services.staging, age: 48 * 3600)
            launch.pruneTimer.fire()
            XCTAssertFalse(FileManager.default.fileExists(atPath: later.path))
        }
    }

    @MainActor
    func testFirstLaunchWelcomesOnceAndReceiverFailureDoesNotStopTheApp() throws {
        let root = try makeTempDir(self)
        let defaults = try isolatedDefaults()
        defaults.set(48_123, forKey: receiverPortKey)
        defaults.set("secret", forKey: receiverTokenKey)
        var services = services(root, defaults: defaults)
        services.bundleID = "test.first"
        services.bundlePath = "/Applications/ShotPrompt.app"
        var registered = 0
        services.login = LoginItem(enabled: { false }, register: { registered += 1 }, unregister: {})
        var texts: [String] = []
        services.welcome = { texts.append($0) }
        var ports: [UInt16] = []
        services.openServer = {
            ports.append($0.port)
            throw CocoaError(.featureUnsupported)
        }
        for _ in 0..<2 {
            let launch = try XCTUnwrap(Launch(services))
            launch.pruneTimer.invalidate()
            XCTAssertNil(launch.receiver)
        }
        XCTAssertEqual(texts, [welcomeText(target: currentTarget(), inApplications: true)])
        XCTAssertEqual(registered, 1)
        XCTAssertEqual(ports, [48_123, 48_123])
    }

    @MainActor
    func testWelcomeWaitsForTheRunLoop() throws {
        _ = NSApplication.shared
        var alerts: [NSAlert] = []
        showWelcome("Take a screenshot") { alerts.append($0) }
        XCTAssertTrue(alerts.isEmpty)
        spin(until: { !alerts.isEmpty })
        XCTAssertEqual(alerts.map(\.messageText), ["ShotPrompt is running"])
        XCTAssertEqual(alerts.first?.informativeText, "Take a screenshot")
    }

    // The built app itself, in a throwaway home with its own bundle ID. No menu bar icon, no
    // welcome and no captures, so nothing shows on screen.
    func testBuiltAppServesThePhoneAndASecondCopyLeaves() async throws {
        let app = try BuiltApp(self)
        let port = try freePort()
        let arguments = ["-receiverPort", "\(port)", "-receiverToken", "secret"]
        let first = try app.start(arguments)
        try await waitUntil("listening") { app.log(first).contains("127.0.0.1:\(port): listening") }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/projects")!)
        let refused = try await URLSession.shared.data(for: request).1 as? HTTPURLResponse
        XCTAssertEqual(refused?.statusCode, 401)
        request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        let (body, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: body))
        try await waitUntil("reply log") { app.log(first).contains("GET /projects -> 200") }

        let second = try app.start(arguments)
        try await waitUntil("second copy leaving") { !second.isRunning }
        XCTAssertEqual(second.terminationStatus, 0)
        XCTAssertTrue(app.log(second).contains("ShotPrompt is already running"))
        XCTAssertTrue(first.isRunning)

        // Past the one-second warm-up that follows launch.
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertTrue(first.isRunning)
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        // AppKit can hold an empty, fully transparent window. Only one with a size and some opacity shows.
        let shown = windows.filter { window in
            let size = (window[kCGWindowBounds as String] as? NSDictionary)
                .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
            return window[kCGWindowOwnerPID as String] as? Int32 == first.processIdentifier
                && size?.isEmpty == false && window[kCGWindowAlpha as String] as? Double != 0
        }
        XCTAssertTrue(shown.isEmpty, "\(shown)")
        try await app.quit(first)
    }

    private func freePort() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        XCTAssertTrue(bound)
        return UInt16(bigEndian: address.sin_port)
    }
}

private func waitUntil(_ what: String, timeout: TimeInterval = 20, _ done: () -> Bool) async throws {
    let deadline = Date() + timeout
    while !done() {
        guard Date() < deadline else { throw WaitTimeout(what) }
        try await Task.sleep(for: .milliseconds(50))
    }
}

private struct WaitTimeout: Error, CustomStringConvertible {
    let description: String
    init(_ what: String) { description = "Timed out waiting for \(what)" }
}

private final class BuiltApp {
    private let root: URL
    private let binary: URL
    private var logs: [Int32: URL] = [:]
    private var processes: [Process] = []

    init(_ test: XCTestCase) throws {
        root = try makeTempDir(test)
        let built = Bundle(for: LaunchTests.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("ShotPrompt")
        let contents = root.appendingPathComponent("ShotPrompt.app/Contents")
        binary = contents.appendingPathComponent("MacOS/ShotPrompt")
        try FileManager.default.createDirectory(
            at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: built, to: binary)
        let info: [String: Any] = [
            "CFBundleIdentifier": "io.github.aliir74.shot-prompt.test-" + UUID().uuidString,
            "CFBundleExecutable": "ShotPrompt", "CFBundlePackageType": "APPL", "LSUIElement": true,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        for name in ["Desktop", "Pictures"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        test.addTeardownBlock { [self] in
            for process in processes where process.isRunning { process.terminate() }
        }
    }

    func start(_ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = binary
        // Preferences do not follow HOME, so "location" keeps it off your real screenshot folder.
        process.arguments =
            arguments + [
                "-showMenuBarIcon", "NO", "-welcomed", "YES", "-location", root.appendingPathComponent("Desktop").path,
            ]
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("SHOT_PROMPT_") || key.hasPrefix("XCTest") {
            environment[key] = nil
        }
        environment["HOME"] = root.path
        environment["CFFIXED_USER_HOME"] = root.path
        environment["SHOT_PROMPT_DISPATCH"] = "/usr/bin/true"
        process.environment = environment
        let log = root.appendingPathComponent(UUID().uuidString + ".log")
        XCTAssertTrue(FileManager.default.createFile(atPath: log.path, contents: nil))
        process.standardError = try FileHandle(forWritingTo: log)
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        processes.append(process)
        logs[process.processIdentifier] = log
        return process
    }

    func log(_ process: Process) -> String {
        logs[process.processIdentifier].flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }

    // A normal quit, so the app also writes its coverage.
    func quit(_ process: Process) async throws {
        let running = try XCTUnwrap(NSRunningApplication(processIdentifier: process.processIdentifier))
        XCTAssertEqual(running.activationPolicy, .accessory)
        XCTAssertTrue(running.terminate())
        try await waitUntil("quit") { !process.isRunning }
        XCTAssertEqual(process.terminationReason, .exit)
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
