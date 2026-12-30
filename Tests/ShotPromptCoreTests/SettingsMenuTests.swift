import AppKit
import ShotPromptCore
import XCTest

@testable import ShotPrompt

final class SettingsMenuTests: XCTestCase {
    @MainActor
    private func isolatedDefaults() throws -> UserDefaults {
        _ = NSApplication.shared
        let suite = "ShotPromptTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return defaults
    }

    @MainActor
    func testPrivacySettingsRebuildWithoutUnneededPermissionChecks() throws {
        let defaults = try isolatedDefaults()
        let owner = SettingsMenu()
        let menu = NSMenu()
        for key in [
            ContextSettingKey.title, ContextSettingKey.url, ContextSettingKey.element,
            ContextSettingKey.autoProject, ContextSettingKey.windowShot, pasteIntoT3Key,
        ] {
            defaults.set(false, forKey: key)
        }
        defaults.set(true, forKey: ContextSettingKey.urlQuery)
        defaults.set(15, forKey: lastTargetMinutesKey)
        var axReads = 0
        var screenReads = 0
        func render(granted: Bool) {
            owner.populate(
                menu, defaults: defaults, target: .clipboard, dispatcher: "/test/dispatch",
                installed: { $0 == .clipboard }, loginEnabled: nil,
                accessibility: {
                    axReads += 1
                    return granted
                },
                screenAccess: {
                    screenReads += 1
                    return granted
                },
                applications: { ids in
                    XCTAssertEqual(ids, defaultExcludedApps)
                    return NSMenu()
                })
            menu.update()
        }
        func queryItem() throws -> NSMenuItem {
            try XCTUnwrap(menu.items.first { $0.title.hasPrefix("Keep ?query") })
        }
        func permissionItems() -> [String] {
            menu.items.map(\.title).filter { $0.hasPrefix("Allow ") }
        }
        render(granted: false)
        XCTAssertEqual(axReads, 0)
        XCTAssertEqual(screenReads, 0)
        XCTAssertTrue(permissionItems().isEmpty)
        XCTAssertFalse(try queryItem().isEnabled)
        XCTAssertEqual(try queryItem().state, .on)
        XCTAssertNil(menu.item(withTitle: "Open at login"))
        XCTAssertEqual(menu.item(withTitle: "15 min")?.state, .on)
        defaults.set(true, forKey: pasteIntoT3Key)
        render(granted: false)
        XCTAssertEqual(axReads, 1)
        XCTAssertEqual(screenReads, 0)
        XCTAssertEqual(permissionItems().count, 1)
        XCTAssertTrue(permissionItems().first?.hasPrefix("Allow Accessibility") == true)
        defaults.set(false, forKey: pasteIntoT3Key)
        defaults.set(true, forKey: ContextSettingKey.url)
        defaults.set(true, forKey: ContextSettingKey.windowShot)
        defaults.set(0, forKey: lastTargetMinutesKey)
        render(granted: false)
        XCTAssertTrue(try queryItem().isEnabled)
        XCTAssertEqual(permissionItems().count, 2)
        XCTAssertTrue(permissionItems().last?.hasPrefix("Allow Screen Recording") == true)
        XCTAssertEqual(menu.item(withTitle: "Off")?.state, .on)
        XCTAssertEqual(menu.item(withTitle: "15 min")?.state, .off)
        render(granted: true)
        XCTAssertTrue(permissionItems().isEmpty)
        XCTAssertEqual(axReads, 3)
        XCTAssertEqual(screenReads, 2)
        XCTAssertEqual(menu.items.filter { $0.title == "Settings…" }.count, 1)
    }

    @MainActor
    func testDestinationsAndExcludedApplications() throws {
        let defaults = try isolatedDefaults()
        let owner = SettingsMenu()
        let menu = NSMenu()
        let names = ["z": "Zoom", "a": "Alpha", "b": "Browser", "c": "Chat"]
        defaults.set(["z", "a"], forKey: ContextSettingKey.excludedApps)
        owner.populate(
            menu, defaults: defaults, target: .command, dispatcher: "/test/dispatch",
            installed: { [.clipboard, .command].contains($0) }, loginEnabled: true,
            accessibility: { true }, screenAccess: { true },
            applications: { ids in owner.appsMenu(ids, running: ["c", "z", "b", "b"]) { names[$0] ?? $0 } })
        XCTAssertEqual(menu.item(withTitle: "Open at login")?.state, .on)
        menu.update()
        let destinations = try XCTUnwrap(menu.items.first?.submenu)
        destinations.update()
        XCTAssertTrue(destinations.autoenablesItems)
        func item(_ target: Target) throws -> NSMenuItem {
            try XCTUnwrap(destinations.items.first { $0.representedObject as? String == target.rawValue })
        }
        XCTAssertEqual(destinations.items.count, Target.allCases.count)
        XCTAssertEqual(destinations.items.filter { $0.state == .on }.map(\.title), [Target.command.title])
        XCTAssertEqual(try item(.command).toolTip, "/test/dispatch")
        XCTAssertFalse(try item(.chatGPT).isEnabled)
        XCTAssertTrue(try item(.codex).isEnabled)
        XCTAssertNil(try item(.chatGPT).action)
        XCTAssertNotNil(try item(.codex).action)
        XCTAssertTrue(try item(.codex).title.hasSuffix("(not found)"))
        XCTAssertNotNil(try item(.clipboard).action)
        let apps = try XCTUnwrap(menu.item(withTitle: "Never from these apps")?.submenu)
        XCTAssertEqual(apps.items.map(\.title), ["Alpha", "Zoom", "Browser", "Chat"])
        XCTAssertEqual(apps.items.map(\.state), [.on, .on, .off, .off])
        XCTAssertEqual(apps.items.compactMap { $0.representedObject as? String }, ["a", "z", "b", "c"])
    }
}
