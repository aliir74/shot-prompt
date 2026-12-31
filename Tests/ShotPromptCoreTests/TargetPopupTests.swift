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
    func testClickBesideTheRowsPicksNothingAndTheWellFollowsTheAppearance() throws {
        _ = NSApplication.shared
        let popup = TargetPopup()
        popup.onPick = { _ in XCTFail("Picked without a row") }
        let table = try table(in: popup)
        XCTAssertTrue(table.sendAction(table.action, to: table.target))
        let well = try XCTUnwrap(popup.search.superview?.layer)
        popup.window.appearance = NSAppearance(named: .aqua)
        var drained = false
        DispatchQueue.main.async { DispatchQueue.main.async { drained = true } }
        spin(until: { drained })
        let light = well.backgroundColor
        popup.window.appearance = NSAppearance(named: .darkAqua)
        spin(until: { well.backgroundColor != light })
        XCTAssertNotEqual(well.backgroundColor, light)
    }

    // Each part of a search can finish late, fail or belong to an earlier query.
    @MainActor
    func testSearchPartsArriveInAnyOrder() throws {
        _ = NSApplication.shared
        let titles = TitleLookup(databasePath: NSTemporaryDirectory() + "missing-\(UUID().uuidString).db")
        let popup = TargetPopup()
        popup.listingComplete = true
        defer { popup.cancelSearch() }
        let remote = OpenThread(
            id: "far", title: "Garden", project: "Demo", environment: LinkedEnvironment(id: "e", label: "Other"))
        func settle(_ seconds: TimeInterval) { spin(until: { false }, timeout: seconds) }

        // Only titles: linked threads already listed still match.
        popup.searchT3("garden", recent: [remote], lookup: titles, supportsSearch: false) { _, _ in (false, "") }
        spin(until: { popup.pending == 0 })
        XCTAssertEqual(popup.results?.map(\.id), ["far"])

        // The titles finish after the search was cancelled.
        popup.searchT3("garden", recent: [], lookup: titles, supportsSearch: false) { _, _ in (false, "") }
        Thread.sleep(forTimeInterval: 0.05)
        titles.worker.sync {}
        popup.cancelSearch()
        let shown = popup.results
        settle(0.05)
        XCTAssertEqual(popup.results, shown)

        // Both dispatcher parts fail while the titles are still busy, and the later timeout changes nothing.
        let hold = DispatchSemaphore(value: 0)
        titles.worker.async { hold.wait() }
        popup.searchT3("garden", recent: [], lookup: titles, supportsSearch: true, searchTimeout: 0.3) { _, _ in
            (false, "")
        }
        settle(0.35)
        hold.signal()
        settle(0.4)
        XCTAssertEqual(popup.pending, 0)

        // Cancelled between the titles and the dispatcher's debounce.
        popup.searchT3("garden", recent: [], lookup: titles, supportsSearch: true) { _, _ in
            XCTFail("Dispatched a cancelled search")
            return (false, "")
        }
        popup.cancelSearch()
        settle(0.25)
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

extension ThreadTests {
    // Fetches enqueue their results on main. Cross both queues before inspecting the popup.
    @MainActor
    private func drainSearch(_ queue: DispatchQueue) async {
        await withCheckedContinuation { done in
            queue.async { DispatchQueue.main.async { done.resume() } }
        }
    }

    @MainActor
    func testPopupSearchRejectsRepliesFromCancelledWorkers() async throws {
        let path = try makeDB(
            schema + [
                thread("old", "Old", updated: "2026-01-01"),
                thread("new", "New", updated: "2026-01-02"),
            ])
        let titles = TitleLookup(databasePath: path)
        var picks: [PopupChoice] = []
        let popup = searchPopup()
        popup.listingComplete = true
        let queue = DispatchQueue(label: "test.picker.cancel")
        let started = expectation(description: "old search started")
        let newer = expectation(description: "replacement search started")
        let release = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        defer {
            release.signal()
            finish.signal()
            popup.cancelSearch()
        }
        popup.search.stringValue = "previous"
        popup.searchT3("previous", recent: [], lookup: titles, supportsSearch: true, searchQueue: queue) {
            args, request in
            if args.first == "--list-threads" { return (true, "[]") }
            started.fulfill()
            guard release.wait(timeout: .now() + 5) == .success else {
                XCTFail("Old search was never released")
                return (false, "")
            }
            // A cancelled request must refuse a process launch, even if its worker was delayed.
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            do {
                _ = try runAndDrain(task, search: request)
                XCTFail("Cancelled search launched a child")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            return (true, #"["old"]"#)
        }
        await fulfillment(of: [started], timeout: 3)
        popup.onPick = { picks.append($0) }
        popup.search.stringValue = "replacement"
        popup.searchT3("replacement", recent: [], lookup: titles, supportsSearch: true) { args, _ in
            if args.first == "--list-threads" { return (true, "[]") }
            newer.fulfill()
            guard finish.wait(timeout: .now() + 5) == .success else {
                XCTFail("New search was never released")
                return (false, "")
            }
            return (true, #"["new"]"#)
        }
        popup.refresh(current: nil)
        XCTAssertTrue(
            popup.control(popup.search, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        await fulfillment(of: [newer], timeout: 3)
        release.signal()
        await drainSearch(queue)
        XCTAssertEqual(popup.results, [])
        XCTAssertTrue(picks.isEmpty)
        finish.signal()
        for _ in 0..<200 {
            if !picks.isEmpty { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(picks, [.target(.thread(id: "new"))])
    }

    @MainActor
    func testPopupSearchTimeoutDiscardsLateResults() async throws {
        let titles = TitleLookup(databasePath: try makeDB(schema + [thread("note", "Garden", updated: "2026-01-01")]))
        let popup = searchPopup()
        popup.listingComplete = true
        let queue = DispatchQueue(label: "test.picker.timeout")
        let release = DispatchSemaphore(value: 0)
        defer {
            release.signal()
            popup.cancelSearch()
        }
        var picks: [PopupChoice] = []
        popup.onPick = { picks.append($0) }
        popup.search.stringValue = "orchid"
        popup.searchT3(
            "orchid", recent: [], lookup: titles, supportsSearch: true, searchQueue: queue, searchTimeout: 0.2
        ) { args, _ in
            if args.first == "--list-threads" { return (true, "[]") }
            guard release.wait(timeout: .now() + 5) == .success else {
                XCTFail("Timed-out search was never released")
                return (false, "")
            }
            return (true, #"["note"]"#)
        }
        popup.refresh(current: nil)
        XCTAssertTrue(
            popup.control(popup.search, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        let warning = PopupRow.header("Search incomplete · Check the destination")
        for _ in 0..<200 {
            if popup.rows.first == warning { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(popup.rows.first, warning)
        release.signal()
        await drainSearch(queue)
        XCTAssertEqual(popup.rows.first, warning)
        XCTAssertEqual(popup.results, [])
        XCTAssertTrue(picks.isEmpty)
    }
}

extension ThreadTests {
    private func listingFixture(name: String = "t3-dispatch") throws -> Config {
        let home = try makeTempDir(self)
        let executable = home.appendingPathComponent(name)
        let script = """
            #!/bin/sh
            echo called > "$MARKER"
            case "$*" in
              --search-threads=orchid) echo '["fresh"]'; exit 0 ;;
              --list-threads|"--list-threads --search-threads=orchid") ;;
              *) exit 1 ;;
            esac
            echo '[{"environmentId":"peer","environment":"Other","id":"remote","title":"Orchid","project":"Demo","updatedAt":""}]'
            """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return Config(
            environment: [
                "SHOT_PROMPT_DISPATCH": executable.path, "MARKER": home.appendingPathComponent("called").path,
            ], home: home)
    }

    @MainActor
    func testLinkedRefreshNeverSendsListingFlagToCustomCommands() async throws {
        let fixture = try listingFixture(name: "other-command")
        let worker = DispatchQueue(label: "fixture.custom")
        refreshLinkedThreads(configuration: fixture, worker: worker, timeout: 0) { _ in
            XCTFail("Unsupported dispatcher received a listing request")
        }
        await drainSearch(worker)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("called").path))
    }

    @MainActor
    func testLinkedRefreshDeliversParsedDestinationOnMainQueue() async throws {
        let fixture = try listingFixture()
        let worker = DispatchQueue(label: "fixture.linked")
        var replies: [LinkedThreadListing] = []
        refreshLinkedThreads(configuration: fixture, worker: worker) { listing in
            XCTAssertTrue(Thread.isMainThread)
            replies.append(listing)
        }
        await drainSearch(worker)
        XCTAssertEqual(replies.count, 1)
        let listing = try XCTUnwrap(replies.first)
        XCTAssertTrue(listing.complete)
        XCTAssertEqual(listing.rows.map(\.id), ["remote"])
        XCTAssertEqual(listing.rows.first?.target.environmentID, "peer")
    }

    @MainActor
    func testLinkedRefreshTimeoutWinsOverLateListing() async throws {
        let fixture = try listingFixture()
        let worker = DispatchQueue(label: "fixture.late", attributes: .initiallyInactive)
        let timeout = expectation(description: "Listing deadline reached")
        var replies: [LinkedThreadListing] = []
        refreshLinkedThreads(configuration: fixture, worker: worker, timeout: 0) { listing in
            XCTAssertTrue(Thread.isMainThread)
            replies.append(listing)
            timeout.fulfill()
        }
        await fulfillment(of: [timeout], timeout: 3)
        worker.activate()
        await drainSearch(worker)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("called").path))
        XCTAssertEqual(replies.count, 1)
        let listing = try XCTUnwrap(replies.first)
        XCTAssertFalse(listing.complete)
        XCTAssertTrue(listing.rows.isEmpty)
    }
}

extension ThreadTests {
    @MainActor
    private func pickerFixture(
        path: String, board: NSPasteboard,
        choose: @escaping (UserDefaults) -> [String] = { _ in
            XCTFail("Unexpected folder dialog")
            return []
        }
    ) throws -> Controller {
        _ = NSApplication.shared
        let fixture = try listingFixture()
        var environment = fixture.environment
        environment["SHOT_PROMPT_T3_DB"] = path
        let configuration = Config(environment: environment, home: fixture.home)
        let suite = "ShotPromptTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let source = Controller.PickerSource(
            configuration: { configuration }, defaults: defaults, frontmost: { nil }, choose: choose)
        let folder = dir.path
        let services = isolatedDelivery(dir)
        return Controller(
            captureDirs: [], initialFolder: folder, replyPasteboard: { board }, resetFolder: { folder },
            pickerSource: source,
            deliveryServices: {
                XCTFail("Picker must not dispatch a prompt")
                return services
            })
    }

    @MainActor
    private func openPickerDraft(_ owner: Controller, app: Target, cached: Bool) -> (PromptPanel, PromptTextView) {
        let capture = dir.appendingPathComponent("picker.png")
        return owner.buildPromptPanel(
            capture: capture, anchor: NSRect(x: 600, y: 500, width: 40, height: 40),
            visible: NSRect(x: 0, y: 0, width: 1440, height: 900), destination: app, modelConfiguration: nil
        ) { field in
            XCTAssertEqual(owner.loadPickerData(for: app, field: field), cached)
        }
    }

    private func mutablePickerCatalog() throws -> String {
        // The title index can still be reading when the fixture changes a thread.
        try makeDB(["PRAGMA journal_mode=WAL"] + schema + [thread("old", "Garden", updated: "2026-01-01")])
    }

    @MainActor
    func testPickerPrefetchRefreshAndSearchUseSameCatalog() throws {
        let path = try mutablePickerCatalog()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = try pickerFixture(path: path, board: board)
        defer { owner.closeMirror() }
        let read = owner.prefetchPicker(for: .command)
        spin(until: { read.data != nil })
        XCTAssertEqual(read.data?.threads.map(\.id), ["old"])
        _ = try makeDB([thread("fresh", "New notes", updated: "2026-01-02")])
        let (panel, field) = openPickerDraft(owner, app: .command, cached: true)
        XCTAssertEqual(owner.threads.map(\.id), ["old"])
        field.string = "Keep my prompt"
        let initial = owner.target
        owner.refreshRecents()
        spin(until: { owner.threads.count == 3 }, timeout: 5)
        XCTAssertEqual(Set(owner.threads.map(\.id)), ["old", "fresh", "remote"])
        let popup = try XCTUnwrap(owner.preparePopup())
        XCTAssertEqual(popup.cachedLinked().map(\.id), ["remote"])
        popup.search.stringValue = "orchid"
        popup.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        spin(until: { popup.results?.count == 2 }, timeout: 5)
        XCTAssertEqual(Set((popup.results ?? []).map(\.id)), ["fresh", "remote"])
        XCTAssertEqual(owner.target, initial)
        XCTAssertEqual(field.string, "Keep my prompt")
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(popup.window.isVisible)
    }

    @MainActor
    func testPickerRejectsChangedThreadAtSendAndPreservesTypedDraft() throws {
        let path = try mutablePickerCatalog()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = try pickerFixture(path: path, board: board)
        defer { owner.closeMirror() }
        let read = owner.prefetchPicker(for: .codex)
        spin(until: { read.data != nil })
        XCTAssertNil(read.titles)
        XCTAssertEqual(read.data?.threads, [])
        let (panel, field) = openPickerDraft(owner, app: .command, cached: false)
        spin(until: { owner.threads.count == 2 }, timeout: 5)
        XCTAssertEqual(Set(owner.threads.map(\.id)), ["old", "remote"])
        let choice = SendTarget.thread(id: "old")
        let popup = try XCTUnwrap(owner.preparePopup())
        popup.onPick(.target(choice))
        XCTAssertEqual(owner.target, choice)
        field.string = "Do not redirect"
        _ = try makeDB(["UPDATE orchestration_v2_projection_threads SET title = 'Replacement'"])
        owner.refreshRecents()
        spin(until: { owner.threads.contains { $0.title == "Replacement" } })
        XCTAssertTrue(owner.threads.contains { $0.title == "Replacement" })
        XCTAssertTrue(owner.textView(field, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertTrue(field.isEditable)
        XCTAssertEqual(field.string, "Do not redirect")
        let labels = try XCTUnwrap(panel.contentView).subviews.compactMap { $0 as? NSTextField }
        XCTAssertTrue(labels.contains { $0.stringValue.contains("Thread changed") })
        XCTAssertEqual(owner.target, choice)
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testPickerFolderChoiceCancelAndReplacementStayWithOriginalEditor() throws {
        let path = try makeDB(schema)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var selection: [URL] = []
        var duringDialog: (() -> Void)?
        let owner = try pickerFixture(path: path, board: board) { defaults in
            duringDialog?()
            return chooseProjectFolders(defaults: defaults) { _ in selection }
        }
        defer { owner.closeMirror() }
        XCTAssertFalse(owner.addFolderToOpenPanel())
        let (panel, field) = openPickerDraft(owner, app: .codex, cached: false)
        let initial = owner.target
        let popup = try XCTUnwrap(owner.preparePopup())
        popup.onPick(.addFolder)
        XCTAssertEqual(owner.target, initial)
        XCTAssertTrue(owner.idleTimer?.isValid == true)
        let folder = dir.appendingPathComponent("Chosen")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        selection = [folder]
        field.string = "Keep this draft"
        XCTAssertTrue(owner.addFolderToOpenPanel())
        XCTAssertEqual(owner.target, .newThread(root: (folder.path as NSString).standardizingPath))
        XCTAssertEqual(field.string, "Keep this draft")
        XCTAssertFalse(panel.isVisible)
        var replacement: PromptTextView?
        duringDialog = {
            owner.closeMirror()
            replacement = self.openPickerDraft(owner, app: .codex, cached: false).1
            replacement?.string = "New draft"
        }
        defer { duringDialog = nil }
        XCTAssertTrue(owner.addFolderToOpenPanel())
        XCTAssertTrue(owner.field === replacement)
        XCTAssertEqual(owner.field?.string, "New draft")
        XCTAssertEqual(owner.target, initial)
    }
}
