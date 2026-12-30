import AppKit
import XCTest

@testable import ShotPrompt
@testable import ShotPromptCore

// Exercise the real popup with local rows only. Never attach the live T3 search.
final class TargetPopupTests: XCTestCase {
    private let first = SendTarget.thread(id: "first")
    private let second = SendTarget.thread(id: "second")

    private func row(_ target: SendTarget, _ title: String) -> PopupRow {
        .item(PopupItem(target: target, title: title, detail: "Demo", toolTip: title))
    }

    @MainActor
    private func table(in popup: TargetPopup) throws -> PopupTable {
        let scroll = try XCTUnwrap(popup.window.contentView?.subviews.compactMap { $0 as? NSScrollView }.first)
        return try XCTUnwrap(scroll.documentView as? PopupTable)
    }

    @MainActor
    func testRefreshNeverSubstitutesAnotherThread() throws {
        _ = NSApplication.shared
        let popup = TargetPopup()
        let table = try table(in: popup)
        let editor = NSTextView()
        var rows: [PopupRow] = [.header("Recent"), row(first, "One"), row(second, "Two"), .addFolder]
        var picks: [PopupChoice] = []
        var resizes = 0
        popup.onPick = { picks.append($0) }
        popup.onResize = { resizes += 1 }
        popup.rowsFor = { _ in rows }
        func pressReturn() {
            XCTAssertTrue(
                popup.control(popup.search, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        }
        popup.destinationsChanged(current: second)
        XCTAssertEqual(table.selectedRow, 2)
        XCTAssertEqual(table.numberOfRows, 4)
        XCTAssertFalse(popup.tableView(table, shouldSelectRow: 0))
        XCTAssertTrue(popup.tableView(table, shouldSelectRow: 3))
        XCTAssertTrue(popup.tableView(table, rowViewForRow: 1) is PopupRowView)
        let cell = try XCTUnwrap(popup.tableView(table, viewFor: table.tableColumns.first, row: 1) as? PopupCell)
        XCTAssertEqual(cell.textField?.stringValue, "One")
        XCTAssertGreaterThan(popup.tableView(table, heightOfRow: 1), popup.tableView(table, heightOfRow: 0))
        popup.destinationsChanged(current: first)
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertEqual(resizes, 1)
        rows.remove(at: 1)
        popup.destinationsChanged(current: first)
        XCTAssertEqual(table.selectedRow, -1)
        pressReturn()
        XCTAssertTrue(picks.isEmpty)
        popup.destinationsChanged(current: second)
        XCTAssertTrue(picks.isEmpty)
        pressReturn()
        XCTAssertEqual(picks, [.target(second)])
        XCTAssertFalse(popup.window.isVisible)
    }

    @MainActor
    func testSearchNavigationAndRetryKeepTheChosenDestination() throws {
        _ = NSApplication.shared
        let popup = TargetPopup()
        let table = try table(in: popup)
        let editor = NSTextView()
        var searches: [String] = []
        var picks: [PopupChoice] = []
        var closed = 0
        var rows: [PopupRow] = [.header("Threads"), row(first, "One"), .header("More"), row(second, "Two"), .addFolder]
        popup.rowsFor = { query in query == "missing" ? [.header("No match")] : rows }
        popup.onSearch = { [unowned popup] query in
            searches.append(query)
            popup.cancelSearch()
        }
        popup.onPick = { picks.append($0) }
        popup.onClose = { closed += 1 }
        func command(_ name: String) -> Bool {
            popup.control(popup.search, textView: editor, doCommandBy: Selector(name))
        }
        func type(_ query: String) {
            popup.search.stringValue = query
            popup.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: popup.search))
        }
        type("demo")
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertTrue(command("moveDown:"))
        XCTAssertEqual(table.selectedRow, 3)
        // Keep the chosen thread distinct from both its old row and the new default.
        rows.insert(row(.thread(id: "new"), "New"), at: 1)
        popup.destinationsChanged(current: first)
        XCTAssertEqual(table.selectedRow, 4)
        XCTAssertTrue(command("insertNewline:"))
        XCTAssertEqual(picks, [.target(second)])
        popup.keepChoice(second, reload: true)
        XCTAssertEqual(table.selectedRow, 4)
        XCTAssertEqual(searches, ["demo", "demo"])
        XCTAssertEqual(picks.count, 1)
        XCTAssertTrue(command("insertNewline:"))
        XCTAssertEqual(picks, [.target(second), .target(second)])
        XCTAssertTrue(command("moveDown:"))
        XCTAssertEqual(table.selectedRow, 5)
        XCTAssertTrue(command("insertNewline:"))
        XCTAssertEqual(picks.last, .addFolder)
        XCTAssertTrue(command("moveUp:"))
        XCTAssertEqual(table.selectedRow, 4)
        type("missing")
        XCTAssertEqual(table.selectedRow, -1)
        XCTAssertTrue(command("insertNewline:"))
        XCTAssertEqual(picks.count, 3)
        XCTAssertFalse(command("deleteBackward:"))
        XCTAssertTrue(command("cancelOperation:"))
        XCTAssertEqual(closed, 1)
        popup.cancelSearch()
        XCTAssertFalse(popup.window.isVisible)
    }

    @MainActor
    func testPanelRoutesShortcutsToItsEditorAndSettleHandler() throws {
        _ = NSApplication.shared
        let panel = PromptPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 80),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.keyable = false
        XCTAssertFalse(panel.canBecomeKey)
        panel.keyable = true
        XCTAssertTrue(panel.canBecomeKey)
        let editor = PromptTextView(frame: try XCTUnwrap(panel.contentView).bounds)
        panel.contentView = editor
        defer { panel.contentView = nil }
        editor.string = "Local draft"
        XCTAssertTrue(panel.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        var settled = 0
        panel.onSettleKey = {
            settled += 1
            return true
        }
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                    isARepeat: false, keyCode: code))
        }
        XCTAssertTrue(panel.performKeyEquivalent(with: try key(0, "a", .command)))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertEqual(settled, 0)
        XCTAssertTrue(panel.performKeyEquivalent(with: try key(1, "S", [.command, .shift])))
        XCTAssertEqual(settled, 1)
        XCTAssertFalse(panel.isVisible)
    }
}

extension ThreadTests {
    @MainActor
    private func searchPopup() -> TargetPopup {
        _ = NSApplication.shared
        let popup = TargetPopup()
        popup.cachedLinked = { [] }
        popup.rowsFor = { [unowned popup] term in
            popupRows(
                threads: [], entries: [], detectedRoot: nil, current: .thread(id: "other"),
                query: term, now: Date(), results: popup.results)
        }
        return popup
    }

    @MainActor
    func testPopupSearchWaitsForListingAndPicksOnlyTheLatestQuery() async throws {
        let path = try makeDB(schema + [thread("note", "Garden", updated: "2026-01-01")])
        let titles = TitleLookup(databasePath: path)
        let popup = searchPopup()
        defer { popup.cancelSearch() }
        var picks: [PopupChoice] = []
        popup.onPick = { picks.append($0) }
        popup.onSearch = { [unowned popup] query in
            popup.searchT3(query, recent: [], lookup: titles, supportsSearch: true) { args, _ in
                XCTAssertEqual(args.last, "--search-threads=orchid")
                if args.first == "--list-threads" {
                    return (
                        true,
                        #"[{"environmentId":"peer","environment":"Other","id":"remote","title":"Orchid","project":"Demo","updatedAt":""}]"#
                    )
                }
                return (true, #"["note"]"#)
            }
        }
        for query in ["garden", "  orchid  "] {
            popup.search.stringValue = query
            popup.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        }
        XCTAssertTrue(
            popup.control(popup.search, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        for _ in 0..<200 {
            if popup.results?.count == 2 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(Set((popup.results ?? []).map(\.id)), ["note", "remote"])
        XCTAssertTrue(picks.isEmpty)
        popup.listingComplete = true
        let top = try XCTUnwrap(popup.results?.first)
        XCTAssertEqual(top.id, "remote")
        XCTAssertEqual(picks, [.target(top.target)])
        popup.listingComplete = true
        XCTAssertEqual(picks.count, 1)
        popup.search.stringValue = ""
        popup.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertNil(popup.results)
        XCTAssertFalse(popup.window.isVisible)
    }

    @MainActor
    func testPopupSearchShowsIncompleteWhenCatalogIsMissing() async throws {
        let titles = TitleLookup(databasePath: dir.appendingPathComponent("missing.sqlite").path)
        let popup = searchPopup()
        defer { popup.cancelSearch() }
        popup.search.stringValue = "garden"
        popup.searchT3("garden", recent: [], lookup: titles, supportsSearch: false) { _, _ in
            XCTFail("Local search should not dispatch")
            return (false, "")
        }
        popup.refresh(current: nil)
        XCTAssertEqual(popup.rows.first, .header("Searching…"))
        let warning = PopupRow.header("Search incomplete · Check the destination")
        for _ in 0..<200 {
            if popup.rows.first == warning { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(popup.rows.first, warning)
        XCTAssertEqual(popup.results, [])
    }
}
