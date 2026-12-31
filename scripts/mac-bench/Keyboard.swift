import SQLite3

// Included only in the offscreen test copy. Deliver AppKit key events to
// the registered local monitor without posting to the system event queue.
private var testHasKeys = false
private var monitor: ((NSEvent) -> NSEvent?)?
private func recordKeyMonitor(_ handler: @escaping (NSEvent) -> NSEvent?) -> Any? {
    monitor = handler
    return NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: handler)
}

extension Controller {
    func checkHandoff() throws {
        func key(_ window: NSWindow, _ c: Character) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: String(c), charactersIgnoringModifiers: String(c),
                isARepeat: false, keyCode: c == "\t" ? 48 : c == " " ? 49 : 0)!
        }
        for text in ["Ch", "Check total 12", String(repeating: "Check café 1234 ", count: 64)] {
            decodeThenShow(home.appendingPathComponent("fixture.png"))
            pump { self.icon != nil }
            let keys = text.map { key(icon!, $0) }
            testHasKeys = true
            // Only the test application's own queue. Let the cleanup timer
            // run with input outstanding to catch a fixed handoff deadline.
            for event in keys { NSApp.postEvent(event, atStart: false) }
            for i in keys.indices {
                if i == 1 && keys.count > 100 {
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
                }
                let event = NSApp.nextEvent(
                    matching: .keyDown, until: .distantPast,
                    inMode: .default, dequeue: true)!
                precondition(monitor!(event) == nil)
            }
            precondition(field?.string == text)
            let unrelated = Self.panelShell().0
            let foreign = key(unrelated, "x")
            precondition(monitor!(foreign) === foreign)
            testHasKeys = false
            let unfocused = key(retiredIcon!, "y")
            precondition(monitor!(unfocused) === unfocused && field?.string == text)
            dismiss()
        }

        decodeThenShow(home.appendingPathComponent("fixture.png"))
        pump { self.icon != nil }
        testHasKeys = true
        for event in "hi\tcheck".map({ key(icon!, $0) }) {
            precondition(monitor!(event) == nil)
        }
        precondition(field?.string == "hi" && popup?.search.stringValue == "check")
        let foreign = key(Self.panelShell().0, "x")
        precondition(monitor!(foreign) === foreign)
        testHasKeys = false
        let unfocused = key(retiredIcon!, "z")
        precondition(monitor!(unfocused) === unfocused && popup?.search.stringValue == "check")
        dismiss()
    }

    func checkRenamedDestination() throws {
        let file = home.appendingPathComponent("fixture.png")
        let destination = SendTarget.thread(id: "demo-0")
        let received = home.appendingPathComponent("received")
        let original = try Data(contentsOf: received)
        lastTarget = nil
        decodeThenShow(file)
        pump { self.icon != nil }
        expand()
        let f = field!
        f.insertText("Check totals", replacementRange: NSRange(location: 0, length: 0))
        openPopup()
        pick(destination, in: popup!)
        precondition(target == destination && popup == nil)
        var db: OpaquePointer?
        precondition(config.t3Database == home.appendingPathComponent("demo.db").path)
        precondition(sqlite3_open(config.t3Database, &db) == SQLITE_OK)
        // A failed Return during contention must retry the highlighted row,
        // never the old chip or whichever row now occupies its position.
        sqlite3_busy_timeout(db, 1000)
        openPopup()
        let locked = popup!
        func command(_ name: String) {
            precondition(locked.control(locked.search, textView: f, doCommandBy: NSSelectorFromString(name)))
        }
        command("moveDown:")
        let next = popupTarget(locked.rows, at: locked.selected)
        precondition(next == .thread(id: "demo-1"))
        // The catalog keeps a reader open. After a lock failure even a
        // fresh validation can hit SQLITE_IOERR_LOCK until that reader closes.
        let lookup = titles!
        let readerStillOpen = lookup.worker.sync {
            { [weak reader = lookup.catalog] in reader != nil }
        }
        precondition(readerStillOpen())
        precondition(sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
        command("insertNewline:")
        precondition(statusText.contains("verify") && popup === locked && target == destination)
        precondition(popupTarget(locked.rows, at: locked.selected) == next)
        precondition(sqlite3_exec(db, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
        precondition(lookup.worker.sync { !readerStillOpen() })
        command("insertNewline:")
        precondition(popup == nil && target == next && f.isEditable)
        openPopup()
        pick(destination, in: popup!)
        let sql = "UPDATE orchestration_v2_projection_threads SET title='Updated totals' WHERE thread_id='demo-0'"
        precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        defer {
            let restore =
                "UPDATE orchestration_v2_projection_threads SET title='Review dashboard filters 0000', payload_json='{}', deleted_at=NULL WHERE thread_id='demo-0'"
            precondition(sqlite3_exec(db, restore, nil, nil, nil) == SQLITE_OK)
            sqlite3_close(db)
        }
        send(shift: false)
        precondition(statusText.contains("Thread changed") && f.isEditable)
        openPopup()
        pump {
            self.popup?.rows.contains { row in
                if case .item(let item) = row { return item.target == destination && item.title == "Updated totals" }
                return false
            } == true
        }
        closePopup(refocus: true)
        send(shift: false)
        precondition(statusText.contains("Thread changed") && f.isEditable && f.string == "Check totals")
        let unchanged = try Data(contentsOf: received)
        precondition(unchanged == original)
        openPopup()
        pick(destination, in: popup!)
        precondition(popup == nil && target == destination && searchPick?.title == "Updated totals")
        precondition(chip?.toolTip?.contains("Updated totals") == true)
        // A read begun before this choice, followed by a late peer list,
        // cannot make a settled thread disappear for even the first frame.
        let settle =
            #"UPDATE orchestration_v2_projection_threads SET payload_json='{"settledAt":"2026-12-20"}' WHERE thread_id='demo-0'"#
        precondition(sqlite3_exec(db, settle, nil, nil, nil) == SQLITE_OK)
        let oldRead = loadThreads(databasePath: config.t3Database)
        precondition(!oldRead.contains { $0.target == destination })
        pickerDataArrived(projects: projects, threads: oldRead, for: f)
        linkedThreadsArrived(LinkedThreadListing(ok: true, output: "[]"), for: f, lastAtStart: nil)
        openPopup()
        let pop = popup!
        precondition(popupTarget(pop.rows, at: pop.selected) == destination)
        precondition(pop.control(pop.search, textView: f, doCommandBy: NSSelectorFromString("insertNewline:")))
        precondition(popup == nil && target == destination && f.isEditable)
        precondition(threads.contains { $0.target == destination && $0.title == "Updated totals" })
        // A read explicitly including the chosen ID can confirm it is gone.
        // The draft stays bound to it and a late listing cannot revive it.
        let failure = sendFailure(output: "Synthetic failure")
        status?.toolTip = "Synthetic failure"
        showFailureAction(failure, output: "Synthetic failure")
        precondition(failButton != nil)
        precondition(
            sqlite3_exec(
                db, "UPDATE orchestration_v2_projection_threads SET deleted_at='gone' WHERE thread_id='demo-0'", nil,
                nil, nil) == SQLITE_OK)
        send(shift: false)
        precondition(failButton == nil && status?.toolTip == nil && failureAction == nil)
        precondition(statusText.contains("Thread changed") && f.isEditable)
        openPopup()
        pump {
            self.popup?.rows.contains { row in
                if case .item(let item) = row { return item.target == destination }
                return false
            } == false
        }
        linkedThreadsArrived(LinkedThreadListing(ok: true, output: "[]"), for: f, lastAtStart: nil)
        precondition(popup?.selected == nil && !threads.contains { $0.target == destination })
        precondition(popup!.control(popup!.search, textView: f, doCommandBy: NSSelectorFromString("insertNewline:")))
        precondition(popup != nil && target == destination && f.string == "Check totals")
        dismiss()
    }

    func checkFailedListing() throws {
        let marker = home.appendingPathComponent("fail-list")
        try Data().write(to: marker)
        defer { try? FileManager.default.removeItem(at: marker) }
        let remembered = SendTarget.thread(id: "linked", environmentID: "peer")
        for typed in [false, true] {
            decodeThenShow(home.appendingPathComponent("fixture.png"))
            pump { self.icon != nil }
            expand()
            precondition(target == remembered)
            if typed { field!.insertText("Continue", replacementRange: NSRange(location: 0, length: 0)) }
            pump { self.linkedListingComplete != nil }
            precondition(linkedListingComplete == false && target == remembered)
            dismiss()
        }
    }
}
