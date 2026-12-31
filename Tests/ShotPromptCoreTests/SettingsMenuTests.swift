import AppKit
import ShotPromptCore
import XCTest

@testable import ShotPrompt

final class SettingsMenuTests: XCTestCase {
    @MainActor
    private func isolatedDefaults(suite: String = "ShotPromptTests." + UUID().uuidString) throws -> UserDefaults {
        _ = NSApplication.shared
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return defaults
    }

    @MainActor
    func testPrivacySettingsRebuildWithoutUnneededPermissionChecks() throws {
        let defaults = try isolatedDefaults()
        let owner = SettingsMenu(defaults: defaults)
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
                menu, target: .clipboard, dispatcher: "/test/dispatch",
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
        let owner = SettingsMenu(defaults: defaults)
        let menu = NSMenu()
        let names = ["z": "Zoom", "a": "Alpha", "b": "Browser", "c": "Chat"]
        defaults.set(["z", "a"], forKey: ContextSettingKey.excludedApps)
        owner.populate(
            menu, target: .command, dispatcher: "/test/dispatch",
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

extension SettingsMenuTests {
    @MainActor
    func testSettingsWindowRefreshAndActionsStayInSync() throws {
        let defaults = try isolatedDefaults()
        let center = NotificationCenter()
        var login = false
        var denyRegistration = true
        var denyRemoval = true
        let service = LoginItem(
            enabled: { login },
            register: {
                if denyRegistration { throw CocoaError(.fileWriteNoPermission) }
                login = true
            },
            unregister: {
                if denyRemoval { throw CocoaError(.fileWriteNoPermission) }
                login = false
            })
        let menu = SettingsMenu(defaults: defaults, center: center, login: service)
        var writes: [String] = []
        let owner = SettingsWindow(defaults: defaults, center: center, login: service) { key, on, ax, screen in
            writes.append(key)
            XCTAssertEqual(ax, key == ContextSettingKey.url)
            XCTAssertEqual(screen, key == ContextSettingKey.windowShot)
            defaults.set(on, forKey: key)
            center.post(name: settingsChangedNotification, object: nil)
        }
        for key in [
            ContextSettingKey.url, ContextSettingKey.title, ContextSettingKey.element,
            ContextSettingKey.autoProject, ContextSettingKey.windowShot, pasteIntoT3Key,
        ] {
            defaults.set(false, forKey: key)
        }
        defaults.set(true, forKey: ContextSettingKey.urlQuery)
        defaults.set([String](), forKey: ContextSettingKey.excludedApps)
        defaults.set(15, forKey: lastTargetMinutesKey)
        var granted = false
        defaults.set(Target.clipboard.rawValue, forKey: targetKey)
        let window = owner.build(
            menuOwner: menu, applications: { ids in menu.appsMenu(ids, running: []) { $0 } },
            target: { Target(rawValue: defaults.string(forKey: targetKey) ?? "") ?? .command },
            installed: { $0 == .clipboard || $0 == .command }, loginEnabled: service.enabled,
            accessibility: { granted }, screenAccess: { granted })
        defer { withExtendedLifetime(owner) { window.close() } }
        XCTAssertFalse(window.isVisible)
        func buttons(_ view: NSView) -> [NSButton] {
            if let button = view as? NSButton { return [button] }
            return view.subviews.flatMap { buttons($0) }
        }
        let controls = buttons(try XCTUnwrap(window.contentView))
        func button(_ title: String) throws -> NSButton {
            try XCTUnwrap(controls.first { $0.title == title }, title)
        }
        let address = try button("Page address or file")
        let query = try button("Keep ?query and #fragment")
        let screen = try button("Whole window, capture outlined")
        let accessGrant = try button("Allow Accessibility…")
        let screenGrant = try button("Allow Screen Recording…")
        let startup = try button("Open at login")
        XCTAssertEqual(startup.state, .off)
        startup.performClick(nil)
        XCTAssertFalse(login)
        XCTAssertFalse(defaults.bool(forKey: "loginItemOffered"))
        XCTAssertEqual(startup.state, .off, "Failed registration must restore the checkbox")
        denyRegistration = false
        startup.performClick(nil)
        XCTAssertTrue(login)
        XCTAssertFalse(defaults.bool(forKey: "loginItemOffered"))
        XCTAssertEqual(startup.state, .on)
        startup.performClick(nil)
        XCTAssertTrue(login)
        XCTAssertEqual(startup.state, .on)
        XCTAssertFalse(defaults.bool(forKey: "loginItemOffered"))
        denyRemoval = false
        startup.performClick(nil)
        XCTAssertFalse(login)
        XCTAssertTrue(defaults.bool(forKey: "loginItemOffered"))
        XCTAssertEqual(startup.state, .off)
        XCTAssertFalse(query.isEnabled)
        XCTAssertEqual(query.state, .on)
        XCTAssertTrue(accessGrant.isHidden && screenGrant.isHidden)
        address.performClick(nil)
        XCTAssertTrue(query.isEnabled)
        XCTAssertFalse(accessGrant.isHidden)
        XCTAssertTrue(screenGrant.isHidden)
        query.performClick(nil)
        XCTAssertFalse(defaults.bool(forKey: ContextSettingKey.urlQuery))
        screen.performClick(nil)
        XCTAssertFalse(screenGrant.isHidden)
        XCTAssertEqual(writes, [ContextSettingKey.url, ContextSettingKey.urlQuery, ContextSettingKey.windowShot])

        let popups = controls.compactMap { $0 as? NSPopUpButton }
        let apps = try XCTUnwrap(popups.first { $0.pullsDown })
        let destinations = try XCTUnwrap(popups.first { $0.numberOfItems == Target.allCases.count })
        let reuse = try XCTUnwrap(popups.first { $0.numberOfItems == lastTargetChoices.count })
        XCTAssertEqual(apps.item(at: 0)?.title, "None")
        XCTAssertEqual(destinations.selectedItem?.representedObject as? String, Target.clipboard.rawValue)
        XCTAssertEqual(reuse.selectedItem?.representedObject as? Int, 15)
        let chat = try XCTUnwrap(
            destinations.itemArray.first { $0.representedObject as? String == Target.chatGPT.rawValue })
        XCTAssertFalse(chat.isEnabled)
        granted = true
        login = true
        defaults.set(Target.command.rawValue, forKey: targetKey)
        defaults.set(["demo"], forKey: ContextSettingKey.excludedApps)
        center.post(name: NSWindow.didBecomeKeyNotification, object: window)
        XCTAssertEqual(startup.state, .on)
        XCTAssertTrue(accessGrant.isHidden && screenGrant.isHidden)
        XCTAssertEqual(apps.item(at: 0)?.title, "1 app")
        XCTAssertEqual(destinations.selectedItem?.representedObject as? String, Target.command.rawValue)
        destinations.selectItem(at: try XCTUnwrap(Target.allCases.firstIndex(of: .clipboard)))
        XCTAssertTrue(destinations.sendAction(destinations.action, to: destinations.target))
        XCTAssertEqual(defaults.string(forKey: targetKey), Target.clipboard.rawValue)
        defaults.set(["demo", "other"], forKey: ContextSettingKey.excludedApps)
        reuse.selectItem(at: try XCTUnwrap(lastTargetChoices.firstIndex(of: 30)))
        XCTAssertTrue(reuse.sendAction(reuse.action, to: reuse.target))
        XCTAssertEqual(defaults.integer(forKey: lastTargetMinutesKey), 30)
        XCTAssertEqual(apps.item(at: 0)?.title, "2 apps")
        XCTAssertEqual(destinations.selectedItem?.representedObject as? String, Target.clipboard.rawValue)
        XCTAssertFalse(window.isVisible)
    }
}

extension SettingsMenuTests {
    @MainActor
    func testPrivacyWritesNotifyAfterSavingAndOnlyRequestNeededPermissions() throws {
        let suite = "ShotPromptTests." + UUID().uuidString
        let defaults = try isolatedDefaults(suite: suite)
        let center = NotificationCenter()
        let key = ContextSettingKey.windowShot
        for enabled in [true, false] {
            for ax in [true, false] {
                for screen in [true, false] {
                    for granted in [true, false] {
                        defaults.set(!enabled, forKey: key)
                        let changed = XCTNSNotificationExpectation(
                            name: settingsChangedNotification, object: nil, notificationCenter: center)
                        changed.handler = { _ in
                            XCTAssertEqual(UserDefaults(suiteName: suite)?.bool(forKey: key), enabled)
                            return true
                        }
                        var calls: [String] = []
                        writeSetting(
                            key, on: enabled, needsAX: ax, needsScreen: screen,
                            defaults: defaults, center: center,
                            screenGranted: {
                                calls.append("check")
                                return granted
                            },
                            requestScreen: {
                                calls.append("screen")
                                return false
                            },
                            requestAX: { options in
                                let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                                XCTAssertEqual((options as NSDictionary?)?[prompt] as? Bool, true)
                                calls.append("accessibility")
                                return false
                            })
                        wait(for: [changed], timeout: 10)
                        XCTAssertEqual(defaults.bool(forKey: key), enabled)
                        var expected: [String] = []
                        if enabled && screen {
                            expected.append("check")
                            if !granted { expected.append("screen") }
                        }
                        if enabled && ax { expected.append("accessibility") }
                        XCTAssertEqual(calls, expected)
                    }
                }
            }
        }
    }
}

extension SettingsMenuTests {
    @MainActor
    func testMenuActionsPersistChoicesAndRebuildFromTheSamePreferences() throws {
        let defaults = try isolatedDefaults()
        let center = NotificationCenter()
        let owner = SettingsMenu(defaults: defaults, center: center)
        let menu = owner.newMenu()
        XCTAssertTrue(menu.delegate === owner)
        // Populate with fixture applications instead of asking the live delegate for permissions.
        menu.delegate = nil
        defaults.set(["first"], forKey: ContextSettingKey.excludedApps)
        defaults.set(true, forKey: ContextSettingKey.app)
        defaults.set(0, forKey: lastTargetMinutesKey)
        func rebuild() {
            owner.populate(
                menu, target: .command, dispatcher: "/fixture", installed: { _ in true },
                loginEnabled: false, accessibility: { true }, screenAccess: { true },
                applications: { ids in owner.appsMenu(ids, running: ["first", "second"]) { $0 } })
        }
        func choose(_ item: NSMenuItem?, notify: Bool = true) throws {
            let item = try XCTUnwrap(item)
            let action = try XCTUnwrap(item.action)
            XCTAssertTrue(item.target === owner)
            let change = XCTNSNotificationExpectation(
                name: settingsChangedNotification, object: nil, notificationCenter: center)
            change.isInverted = !notify
            XCTAssertTrue(NSApp.sendAction(action, to: owner, from: item))
            // Menu actions post synchronously, so a short wait catches unexpected notifications.
            wait(for: [change], timeout: notify ? 1 : 0.05)
        }
        rebuild()
        XCTAssertEqual(menu.item(withTitle: "Open at login")?.state, .off)
        let targets = try XCTUnwrap(menu.items.first?.submenu)
        try choose(targets.item(withTitle: Target.clipboard.title), notify: false)
        XCTAssertEqual(defaults.string(forKey: targetKey), Target.clipboard.rawValue)
        try choose(menu.item(withTitle: "15 min"))
        try choose(menu.item(withTitle: "App name"))
        let apps = try XCTUnwrap(menu.item(withTitle: "Never from these apps")?.submenu)
        try choose(apps.item(withTitle: "second"))
        XCTAssertEqual(defaults.stringArray(forKey: ContextSettingKey.excludedApps), ["first", "second"])
        try choose(apps.item(withTitle: "first"))
        XCTAssertEqual(defaults.stringArray(forKey: ContextSettingKey.excludedApps), ["second"])
        rebuild()
        XCTAssertEqual(menu.item(withTitle: "App name")?.state, .off)
        XCTAssertEqual(menu.item(withTitle: "15 min")?.state, .on)
        let updated = try XCTUnwrap(menu.item(withTitle: "Never from these apps")?.submenu)
        XCTAssertEqual(updated.items.map(\.title), ["second", "first"])
        XCTAssertEqual(updated.items.map(\.state), [.on, .off])
        for item in [menu.item(withTitle: "App name"), menu.item(withTitle: "Off"), updated.items.first] {
            item?.representedObject = [false]
            try choose(item, notify: false)
        }
        XCTAssertFalse(defaults.bool(forKey: ContextSettingKey.app))
        XCTAssertEqual(defaults.integer(forKey: lastTargetMinutesKey), 15)
        XCTAssertEqual(defaults.stringArray(forKey: ContextSettingKey.excludedApps), ["second"])
    }
}

extension SettingsMenuTests {
    @MainActor
    func testFirstLaunchRetriesRegistrationAndHonorsMenuOptOut() throws {
        let defaults = try isolatedDefaults()
        var registrations = 0
        var enabled = false
        var welcomes = 0
        let service = LoginItem(
            enabled: { enabled },
            register: {
                registrations += 1
                if registrations == 1 { throw CocoaError(.fileWriteNoPermission) }
                enabled = true
            },
            unregister: { enabled = false })
        func start(agent: Bool = false, installed: Bool = true, bundled: Bool = true) {
            configureFirstLaunch(
                defaults: defaults, launchAgent: agent, inApplications: installed,
                bundled: bundled, login: service
            ) { welcomes += 1 }
        }
        start(agent: true)
        start(installed: false, bundled: false)
        XCTAssertEqual(registrations, 0)
        XCTAssertEqual(welcomes, 0)
        start(installed: false)
        start(installed: false)
        XCTAssertEqual(welcomes, 2)
        XCTAssertEqual(registrations, 0)
        start()
        XCTAssertFalse(enabled)
        XCTAssertEqual(welcomes, 3)
        XCTAssertFalse(defaults.bool(forKey: "loginItemOffered"))
        XCTAssertTrue(defaults.bool(forKey: "welcomed"))
        start()
        XCTAssertTrue(enabled)
        XCTAssertEqual(registrations, 2)
        XCTAssertTrue(defaults.bool(forKey: "loginItemOffered"))
        let owner = SettingsMenu(defaults: defaults, login: service)
        let menu = NSMenu()
        owner.populate(
            menu, target: .clipboard, dispatcher: "/fixture", installed: { _ in false },
            loginEnabled: service.enabled(), accessibility: { true }, screenAccess: { true },
            applications: { _ in NSMenu() })
        let item = try XCTUnwrap(menu.item(withTitle: "Open at login"))
        XCTAssertEqual(item.state, .on)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: owner, from: item))
        XCTAssertFalse(enabled)
        start()
        XCTAssertFalse(enabled)
        XCTAssertEqual(registrations, 2)
        XCTAssertEqual(welcomes, 3)
    }

    @MainActor
    func testManualLoginOptOutAfterFailedFirstLaunchSurvivesRestart() throws {
        let defaults = try isolatedDefaults()
        var enabled = false
        var attempts = 0
        let login = LoginItem(
            enabled: { enabled },
            register: {
                attempts += 1
                if attempts == 1 { throw CocoaError(.fileWriteNoPermission) }
                enabled = true
            },
            unregister: { enabled = false })
        func restart() {
            configureFirstLaunch(
                defaults: defaults, launchAgent: false, inApplications: true, bundled: true, login: login
            ) {}
        }
        restart()
        let owner = SettingsMenu(defaults: defaults, login: login)
        let menu = NSMenu()
        for expected in [true, false] {
            owner.populate(
                menu, target: .clipboard, dispatcher: "/fixture", installed: { _ in false },
                loginEnabled: login.enabled(), accessibility: { true }, screenAccess: { true },
                applications: { _ in NSMenu() })
            let item = try XCTUnwrap(menu.item(withTitle: "Open at login"))
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: owner, from: item))
            XCTAssertEqual(enabled, expected)
        }
        restart()
        XCTAssertFalse(enabled)
        XCTAssertEqual(attempts, 2)
    }

    @MainActor
    func testEnablingBeforeMoveDoesNotSkipRegistrationInApplications() throws {
        let defaults = try isolatedDefaults()
        var registrations = 0
        let login = LoginItem(
            enabled: { false }, register: { registrations += 1 }, unregister: { XCTFail() })
        login.toggle(defaults: defaults)
        XCTAssertEqual(registrations, 1)
        for _ in 0..<2 {
            configureFirstLaunch(
                defaults: defaults, launchAgent: false, inApplications: true, bundled: true, login: login
            ) {}
        }
        XCTAssertEqual(registrations, 2)
    }

    @MainActor
    func testOffscreenSettingsPanelClosesOnlyOnCommandW() throws {
        _ = NSApplication.shared
        let window = SettingsPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 400),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        func press(_ flags: NSEvent.ModifierFlags) throws -> Bool {
            let event = try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "w", charactersIgnoringModifiers: "w",
                    isARepeat: false, keyCode: 13))
            return window.performKeyEquivalent(with: event)
        }
        XCTAssertFalse(try press([]))
        XCTAssertFalse(try press([.command, .shift]))
        let closed = expectation(forNotification: NSWindow.willCloseNotification, object: window)
        XCTAssertTrue(try press(.command))
        wait(for: [closed], timeout: 10)
        XCTAssertFalse(window.isVisible)
    }
}
