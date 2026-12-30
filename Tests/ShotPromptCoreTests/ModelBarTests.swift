import AppKit
import ShotPromptCore
import XCTest

@testable import ShotPrompt

final class ModelBarTests: XCTestCase {
    private static let catalog = """
        {"instance":"a","model":"x","models":[
          {"instance":"a","provider":"Alpha","id":"x","name":"Chat","efforts":[]},
          {"instance":"b","provider":"Beta","id":"y","name":"Chat","efforts":[{"id":"hi","label":"High"}],"effort":"hi"}]}
        """

    @MainActor
    private func loaded(_ button: NSButton) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !button.isEnabled && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(button.isEnabled)
    }

    @MainActor
    func testModelEffortAndReset() async throws {
        _ = NSApplication.shared
        let bar = ModelBar(width: 480) { folder, _ in
            (folder == "/fixture", "ready\n" + Self.catalog.replacingOccurrences(of: "\n", with: ""))
        }
        XCTAssertTrue(bar.isHidden)
        let buttons = bar.subviews.compactMap { $0 as? NSButton }
        let model = try XCTUnwrap(buttons.first)
        let effort = try XCTUnwrap(buttons.dropFirst().first)
        let reset = try XCTUnwrap(buttons.last)
        var shown: NSMenu?
        bar.present = { menu, _ in shown = menu }
        bar.update(for: .newThread(root: "/fixture"))
        XCTAssertFalse(bar.isHidden)
        XCTAssertFalse(model.isEnabled)
        XCTAssertTrue(model.title.contains("Loading"))
        try await loaded(model)
        XCTAssertTrue(model.title.contains("Alpha · Chat"))
        XCTAssertTrue(effort.isHidden)
        XCTAssertFalse(reset.isEnabled)
        model.performClick(nil)
        let menu = try XCTUnwrap(shown)
        let alternate = try XCTUnwrap(menu.items.last)
        XCTAssertEqual(alternate.title, "Chat")
        menu.performActionForItem(at: menu.index(of: alternate))
        XCTAssertEqual(bar.choice, ["instance": "b", "model": "y"])
        XCTAssertFalse(effort.isHidden)
        effort.performClick(nil)
        let levels = try XCTUnwrap(shown)
        XCTAssertEqual(levels.items.first?.title, "Model default · High")
        levels.performActionForItem(at: levels.numberOfItems - 1)
        XCTAssertEqual(bar.choice?["effort"], "hi")
        menu.performActionForItem(at: 1)
        try await loaded(model)
        XCTAssertEqual(bar.choice?["effort"], "hi")
        levels.performActionForItem(at: 0)
        XCTAssertNil(bar.choice?["effort"])
        bar.enabled = false
        XCTAssertFalse(model.isEnabled || effort.isEnabled || reset.isEnabled)
        bar.enabled = true
        reset.performClick(nil)
        XCTAssertEqual(bar.choice, [:])
        bar.update(for: .thread(id: "existing"))
        XCTAssertTrue(bar.isHidden)
        XCTAssertNil(bar.choice)
    }

    @MainActor
    func testLookupFailureAndDismissal() async throws {
        _ = NSApplication.shared
        let bar = ModelBar(width: 480) { folder, _ in
            folder == "/bad" ? (true, "malformed") : (false, String(repeating: "x", count: 350))
        }
        let model = try XCTUnwrap(bar.subviews.first as? NSButton)
        bar.update(for: .newThread(root: "/bad"))
        try await loaded(model)
        XCTAssertEqual(model.toolTip, "Check T3 and update t3-dispatch.")
        model.performClick(nil)
        try await loaded(model)
        XCTAssertTrue(model.title.contains("Retry"))
        bar.update(for: .newThread(root: "/failure"))
        try await loaded(model)
        XCTAssertEqual(model.toolTip, String(repeating: "x", count: 300))
        bar.update(for: .newThread(root: "/bad"))
        bar.hide()
        XCTAssertTrue(bar.isHidden)
        XCTAssertNil(bar.catalog)
    }
}
