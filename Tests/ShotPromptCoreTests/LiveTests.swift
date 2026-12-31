import AppKit
import XCTest

@testable import ShotPrompt
@testable import ShotPromptCore

// These use the real screen, clipboard, keyboard events and Accessibility. They run only on
// GitHub's throwaway Macs and are skipped everywhere else, so they never touch your Mac.
final class LiveTests: XCTestCase {
    override func setUpWithError() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(
            environment["GITHUB_ACTIONS"] == "true" && environment["RUNNER_ENVIRONMENT"] == "github-hosted",
            "Live system tests run only on GitHub-hosted runners")
    }

    @MainActor
    func testRunnerPermissions() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        spin(until: { NSApp.isActive })
        print(
            "live: trusted=\(AXIsProcessTrusted()) screen=\(CGPreflightScreenCaptureAccess())",
            "post=\(CGPreflightPostEventAccess()) active=\(NSApp.isActive) screens=\(NSScreen.screens.map(\.frame))",
            "front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")",
            "motion=\(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)")
        let panel = PromptPanel(
            contentRect: NSRect(x: 200, y: 200, width: 200, height: 80), styleMask: [.nonactivatingPanel, .titled],
            backing: .buffered, defer: false)
        Controller.Display.system.panel(panel)
        spin(until: { panel.isKeyWindow })
        print("live: visible=\(panel.isVisible) key=\(panel.isKeyWindow)")
        XCTAssertTrue(panel.isVisible)
        panel.orderOut(nil)
    }
}
