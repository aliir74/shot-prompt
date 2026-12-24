import XCTest
@testable import ShotPromptCore

final class TargetPickerTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testParseT3Date() {
        XCTAssertNotNil(parseT3Date("2026-11-26T17:52:59.621Z"))
        XCTAssertNotNil(parseT3Date("2026-11-26T17:52:59Z"))
        XCTAssertEqual(parseT3Date("2026-11-26T17:52:59.621Z")!.timeIntervalSince(parseT3Date("2026-11-26T17:52:59Z")!),
                       0.621, accuracy: 0.001)
        XCTAssertNil(parseT3Date("2026-01-01"))
        XCTAssertNil(parseT3Date(""))
    }

    func ago(_ seconds: TimeInterval) -> String {
        relativeTime(from: now.addingTimeInterval(-seconds), now: now)
    }

    func testRelativeTime() {
        XCTAssertEqual(ago(0), "now")
        XCTAssertEqual(ago(59), "now")
        XCTAssertEqual(ago(60), "1m")
        XCTAssertEqual(ago(59 * 60 + 59), "59m")
        XCTAssertEqual(ago(3600), "1h")
        XCTAssertEqual(ago(23 * 3600), "23h")
        XCTAssertEqual(ago(24 * 3600), "1d")
        XCTAssertEqual(ago(10 * 86400), "10d")
        XCTAssertEqual(ago(-30), "now", "a time in the future counts as now")
    }

    func testThreadDetail() {
        let t = OpenThread(id: "1", title: "Fix", project: "app", updatedAt: now.addingTimeInterval(-120))
        XCTAssertEqual(threadDetail(t, now: now), "app · 2m")
        XCTAssertEqual(threadDetail(OpenThread(id: "1", title: "Fix", project: "app"), now: now), "app")
    }

    func testMatchesQuery() {
        let fields = ["Fix the picker", "shot-prompt"]
        XCTAssertTrue(matchesQuery("", fields: fields))
        XCTAssertTrue(matchesQuery("  \t ", fields: fields))
        XCTAssertTrue(matchesQuery("shot fix", fields: fields), "words in different fields, any order")
        XCTAssertTrue(matchesQuery("SHOT", fields: fields))
        XCTAssertTrue(matchesQuery("rompt", fields: fields), "anywhere in a word")
        XCTAssertFalse(matchesQuery("shot zzz", fields: fields))
    }

    func testFuzzyMatch() {
        let fields = ["Urgent: Review and challenge Reza’s proposal", "Vault26"]
        XCTAssertTrue(matchesQuery("urgnet", fields: fields), "two letters swapped")
        XCTAssertTrue(matchesQuery("urgen", fields: fields), "a word's start")
        XCTAssertTrue(matchesQuery("chalenge", fields: fields), "a letter missing")
        XCTAssertTrue(matchesQuery("rvw", fields: fields), "a word's letters in order")
        XCTAssertTrue(matchesQuery("rac", fields: fields), "first letters of words in a row")
        XCTAssertTrue(matchesQuery("rezas", fields: fields), "punctuation inside a word is skipped")
        XCTAssertTrue(matchesQuery("RÉZA", fields: fields), "accents and case are ignored")
        XCTAssertFalse(matchesQuery("vw", fields: fields), "letters in order must start at a word's start")
        XCTAssertFalse(matchesQuery("urxyzt", fields: fields), "two typos is too many")
        XCTAssertFalse(matchesQuery("ugt", fields: ["Fix the bug"]), "letters spread across words do not match")
        XCTAssertFalse(matchesQuery("fxi", fields: ["Fix the bug"]), "a typo needs 4 letters")
    }

    func testEditDistance() {
        XCTAssertEqual(editDistance([], Array("abc")), 3)
        XCTAssertEqual(editDistance(Array("ab"), []), 2)
        XCTAssertEqual(editDistance(Array("urgnet"), Array("urgent")), 1, "a swap is one edit")
        XCTAssertEqual(editDistance(Array("kitten"), Array("sitting")), 3)
    }

    func testFuzzyRanking() {
        let items = ["Fix urgent bug", "Agent docs", "Urgent review", "Ux regression note"]
        XCTAssertEqual(rankedMatches(items, query: "urg") { [$0] }, ["Fix urgent bug", "Urgent review"])
        XCTAssertEqual(rankedMatches(["Preview page", "Old review", "Review docs"], query: "review") { [$0] },
                       ["Old review", "Review docs", "Preview page"],
                       "a word's start beats inside a word; ties keep their order")
        XCTAssertEqual(rankedMatches(items, query: "urgnet") { [$0] }, ["Fix urgent bug", "Urgent review"])
        XCTAssertEqual(rankedMatches(items, query: "") { [$0] }, items)
    }

    func testNativeMessageSearchKeepsClosedAndLinkedDestinations() {
        let closed = OpenThread(id: "a", title: "Receipt", project: "Shop", state: .settled)
        let later = OpenThread(id: "b", title: "Checkout", project: "Shop", state: .snoozed)
        let mac = LinkedEnvironment(id: "peer", label: "Home")
        let peer = OpenThread(id: "c", title: "Cart", project: "Shop", environment: mac)
        let hits = localSearchResults(query: "checkout", catalog: [closed, later, closed],
                                      ids: ["missing", "a", "b", "a"])
        XCTAssertEqual(hits, [later, closed])
        let merged = combinedSearchResults(local: hits, remote: [peer, later])
        XCTAssertEqual(merged, [later, peer, closed])
        let rows = popupRows(threads: [], entries: [], detectedRoot: nil, current: .thread(id: "b"),
                             query: "checkout", now: now, results: merged)
        XCTAssertEqual(threadDetail(later, now: now), "Snoozed · Shop")
        XCTAssertEqual(threadDetail(closed, now: now), "Settled · Shop")
        XCTAssertEqual(popupTarget(rows, at: 3), .thread(id: "a"))
        XCTAssertEqual(threadEnvironment(popupTarget(rows, at: 2)!, threads: merged), mac)
    }

    func testDirectMatchesSurviveMessageLimitAndReopening() {
        let noise = (1...50).map { OpenThread(id: String($0), title: "Message", project: "Demo") }
        let hit = OpenThread(id: "older", title: "Redesign the destination picker", project: "App", state: .settled)
        let all = noise + [hit]
        for query in ["picker  redesign", "app picker"] {
            XCTAssertEqual(localSearchResults(query: query, catalog: all, ids: noise.map(\.id)).first, hit)
        }
        let current = SendTarget.thread(id: hit.id)
        let reopened = rows(threads: all, current: current)
        XCTAssertEqual(popupTarget(reopened, at: popupSelection(reopened, current: current)), current)
        let mac = LinkedEnvironment(id: "peer", label: "Home")
        let peer = OpenThread(id: "p", title: "Review", project: "", environment: mac)
        XCTAssertEqual(threadDetail(peer, now: now), "Home")
        XCTAssertEqual(combinedSearchResults(local: [noise[0], hit, hit], remote: [peer], query: "picker app"),
                       [hit, noise[0], peer])
        let cached = OpenThread(id: "p", title: "Review", project: "App", updatedAt: now, environment: mac)
        XCTAssertEqual(combinedSearchResults(local: [hit, cached], remote: [peer]), [hit, cached])
    }

    func testPopupSearchesBeyondTheShownThreads() {
        let many = (1...15).map { OpenThread(id: "\($0)", title: "Thread \($0)", project: "app") }
            + [OpenThread(id: "old", title: "Urgent: Review the proposal", project: "Vault26")]
        XCTAssertEqual(rows(threads: many).filter { if case .item(let i) = $0, case .thread = i.target { true } else { false } }.count,
                       maxThreads, "before typing, only the most recent")
        XCTAssertEqual(rows(threads: many, query: "urgnet").prefix(2),
                       [.header("Continue a thread"), threadItem(many.last!)])
    }

    // 8 projects; the default folder is gamma's, so it comes first.
    let names = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta"]
    var entries: [PickerEntry] {
        pickerEntries(projects: names.map { Project(title: $0.capitalized, root: "/w/x-\($0)") },
                      defaultRoot: "/w/x-gamma")
    }
    var threads: [OpenThread] {
        [OpenThread(id: "1", title: "Fix the picker", project: "app", updatedAt: now.addingTimeInterval(-120)),
         OpenThread(id: "2", title: "Write docs", project: "notes")]
    }

    func rows(threads: [OpenThread]? = nil, detected: String? = "/w/x-eta",
              current: SendTarget = .newThread(root: "/w/x-zeta"), query: String = "") -> [PopupRow] {
        popupRows(threads: threads ?? self.threads, entries: entries, detectedRoot: detected,
                  current: current, query: query, now: now)
    }

    func threadItem(_ t: OpenThread) -> PopupRow {
        .item(PopupItem(target: .thread(id: t.id), title: t.title, detail: threadDetail(t, now: now),
                        toolTip: "\(t.title) · \(t.project)"))
    }

    func projectItem(_ name: String) -> PopupRow {
        .item(PopupItem(target: .newThread(root: "/w/x-\(name)"), title: name.capitalized, detail: "",
                        toolTip: "/w/x-\(name)"))
    }

    // The project names of the item rows, in order.
    func projectNames(_ rows: [PopupRow]) -> [String] {
        rows.compactMap {
            guard case .item(let i) = $0, case .newThread = i.target else { return nil }
            return i.title.lowercased()
        }
    }

    func testPopupRowsUnfiltered() {
        XCTAssertEqual(rows(), [
            .header("Continue a thread"),
            threadItem(threads[0]),
            threadItem(threads[1]),
            .header("New thread in"),
            projectItem("eta"), projectItem("gamma"), projectItem("zeta"), projectItem("alpha"), projectItem("beta"),
            .addFolder,
        ])
        XCTAssertEqual(maxPopupProjects, 5)
        if case .item(let i) = rows()[1] { XCTAssertEqual(i.detail, "app · 2m") } else { XCTFail() }
    }

    func testPopupProjectOrder() {
        XCTAssertEqual(projectNames(rows(detected: "/w/x-gamma", current: .thread(id: "1"))),
                       ["gamma", "alpha", "beta", "delta", "epsilon"], "detected == default: still 5 distinct")
        XCTAssertEqual(projectNames(rows(detected: nil, current: .thread(id: "1"))),
                       ["gamma", "alpha", "beta", "delta", "epsilon"], "no detected project: the default leads")
        XCTAssertEqual(projectNames(rows(detected: nil, current: .newThread(root: "/w/x-theta"))),
                       ["gamma", "theta", "alpha", "beta", "delta"], "the current project is listed")
        XCTAssertEqual(projectNames(rows(detected: "/w/x-theta", current: .newThread(root: "/w/x-theta"))),
                       ["theta", "gamma", "alpha", "beta", "delta"])
    }

    func testPopupRowsWithQuery() {
        // Every folder name has "x-", no title or thread does: all 8 projects, in priority order.
        XCTAssertEqual(rows(query: "x-"), [.header("New thread in")] + [
            "eta", "gamma", "zeta", "alpha", "beta", "delta", "epsilon", "theta",
        ].map(projectItem) + [.addFolder])
        XCTAssertEqual(projectNames(rows(query: "ETA")), ["eta", "zeta", "beta", "theta"])
        XCTAssertEqual(rows(query: "app picker"),
                       [.header("Continue a thread"), threadItem(threads[0]), .addFolder])
        XCTAssertEqual(rows(query: "notes write"),
                       [.header("Continue a thread"), threadItem(threads[1]), .addFolder])
        XCTAssertEqual(rows(query: "zzz"), [.header("No match"), .addFolder], "a folder can still be added")
    }

    func testPopupRowsWithoutThreads() {
        XCTAssertEqual(rows(threads: []), [.header("New thread in")]
            + ["eta", "gamma", "zeta", "alpha", "beta"].map(projectItem) + [.addFolder])
    }

    func testPopupRowsForOtherTargets() {
        // Codex cannot add to a thread, so pickerThreads gives it none: projects only.
        let codex = pickerThreads(app: .codex) { threads }
        XCTAssertEqual(popupRows(threads: codex, entries: entries, detectedRoot: "/w/x-eta",
                                 current: .newThread(root: "/w/x-zeta"), query: "", now: now, app: .codex),
                       [.header("Start Codex in")] + ["eta", "gamma", "zeta", "alpha", "beta"].map(projectItem)
                           + [.addFolder])
        XCTAssertEqual(projectsHeader(app: .command), "New thread in")
        XCTAssertEqual(projectsHeader(app: .claudeCode), "Start Claude Code in")
        XCTAssertEqual(popupPlaceholder(app: .command), "Search threads, messages and projects")
        XCTAssertEqual(popupPlaceholder(app: .cursorAgent), "Search projects")
    }

    func testPickerThreadsOnlyForTheCommand() {
        var loads = 0
        func load() -> [OpenThread] { loads += 1; return threads }
        XCTAssertEqual(pickerThreads(app: .command, load: load), threads)
        XCTAssertEqual(loads, 1)
        for app in Target.allCases where app != .command {
            XCTAssertEqual(pickerThreads(app: app, load: load), [], app.title)
        }
        XCTAssertEqual(loads, 1, "T3's database is not read for other targets")
        XCTAssertTrue(Target.command.addsToThreads)
        XCTAssertFalse(Target.claudeCode.addsToThreads)
    }

    func testRememberedThreadFallsBackForOtherTargets() {
        let last = LastTarget(target: .thread(id: "1"), at: now.addingTimeInterval(-60))
        let codexThreads = pickerThreads(app: .codex) { threads }
        let remembered = rememberedTarget(last, minutes: 15, now: now, threads: codexThreads, entries: entries)
        XCTAssertNil(remembered)
        XCTAssertEqual(resolveTarget(picked: nil, remembered: remembered, detectedRoot: "/w/x-eta",
                                     entries: entries, defaultRoot: "/w/default"),
                       .newThread(root: "/w/x-eta"), "the project, not the thread")
        let t3Threads = pickerThreads(app: .command) { threads }
        XCTAssertEqual(rememberedTarget(last, minutes: 15, now: now, threads: t3Threads, entries: entries),
                       .thread(id: "1"))
    }

    func testSendArguments() {
        let project = sendArguments(.newThread(root: "/w/a"), app: .codex, defaultRoot: "/w/d")
        XCTAssertEqual(project.cwd, "/w/a")
        XCTAssertNil(project.thread)
        let toThread = sendArguments(.thread(id: "1"), app: .command, defaultRoot: "/w/d")
        XCTAssertEqual(toThread.cwd, "/w/d")
        XCTAssertEqual(toThread.thread, "1")
        let noThread = sendArguments(.thread(id: "1"), app: .claudeCode, defaultRoot: "/w/d")
        XCTAssertEqual(noThread.cwd, "/w/d")
        XCTAssertNil(noThread.thread, "only the custom command takes --thread")
    }

    func testAddFolderRow() {
        let r = rows()
        let last = r.count - 1
        XCTAssertEqual(r[last], .addFolder)
        XCTAssertEqual(popupChoice(r, at: last), .addFolder)
        XCTAssertNil(popupTarget(r, at: last), "it is not a target")
        XCTAssertEqual(popupChoice(r, at: 1), .target(.thread(id: "1")))
        XCTAssertNil(popupChoice(r, at: 0))
        XCTAssertNil(popupChoice(r, at: nil))
        XCTAssertEqual(movedSelection(r, from: last - 1, by: 1), last, "Down reaches it")
        let none: [PopupRow] = [.header("No match"), .addFolder]
        XCTAssertNil(popupSelection(none, current: nil), "never selected for you")
        XCTAssertEqual(movedSelection(none, from: nil, by: 1), 1)
        XCTAssertEqual(addFolderTitle, "Add project folder…")
        XCTAssertFalse(addFolderToolTip.isEmpty)
    }

    func testAddedFolderTarget() {
        XCTAssertEqual(addedFolderTarget(["/w/x-beta/", "/w/x-eta"], entries: entries),
                       .newThread(root: "/w/x-beta"), "the first chosen, as the list has it")
        XCTAssertNil(addedFolderTarget([], entries: entries), "cancelled: keep the target")
        XCTAssertNil(addedFolderTarget(["/w/unlisted"], entries: entries))
    }

    func testPopupSelection() {
        let r = rows()
        XCTAssertEqual(popupSelection(r, current: .thread(id: "2")), 2)
        XCTAssertEqual(popupSelection(r, current: .newThread(root: "/w/x-gamma")), 5)
        XCTAssertEqual(popupSelection(r, current: nil), 1)
        XCTAssertEqual(popupSelection(r, current: .thread(id: "missing")), 1)
        XCTAssertNil(popupSelection([.header("No match")], current: nil))
    }

    func testMovedSelection() {
        let r = rows()  // headers at 0 and 3, items 1, 2, 4...8, the add row at 9
        XCTAssertEqual(movedSelection(r, from: 2, by: 1), 4, "skips the header")
        XCTAssertEqual(movedSelection(r, from: 4, by: -1), 2)
        XCTAssertEqual(movedSelection(r, from: 9, by: 1), 9, "stays at the end")
        XCTAssertEqual(movedSelection(r, from: 1, by: -1), 1, "stays at the start")
        XCTAssertEqual(movedSelection(r, from: nil, by: 1), 1)
        XCTAssertEqual(movedSelection(r, from: 0, by: 1), 1, "from a header: the first item")
        XCTAssertNil(movedSelection([.header("No match")], from: nil, by: 1))
    }

    func testPopupTarget() {
        let r = rows()
        XCTAssertEqual(popupTarget(r, at: 1), .thread(id: "1"))
        XCTAssertEqual(popupTarget(r, at: 4), .newThread(root: "/w/x-eta"))
        XCTAssertNil(popupTarget(r, at: nil))
        XCTAssertNil(popupTarget(r, at: 0))
        XCTAssertNil(popupTarget(r, at: 99))
        XCTAssertNil(popupTarget(r, at: -1))
    }

    func testPopupCommand() {
        XCTAssertEqual(popupCommand("moveUp:"), .up)
        XCTAssertEqual(popupCommand("moveDown:"), .down)
        XCTAssertEqual(popupCommand("insertNewline:"), .pick)
        XCTAssertEqual(popupCommand("cancelOperation:"), .close)
        XCTAssertEqual(popupCommand("insertTab:"), .close)
        XCTAssertEqual(popupCommand("insertBacktab:"), .close)
        XCTAssertEqual(popupCommand("deleteBackward:"), PopupCommand.none)
    }

    func testChipClickToggles() {
        XCTAssertTrue(chipClickToggles(closedAt: nil, now: now))
        XCTAssertTrue(chipClickToggles(closedAt: now.addingTimeInterval(-1), now: now))
        XCTAssertFalse(chipClickToggles(closedAt: now.addingTimeInterval(-0.1), now: now),
                       "the click that closed the popup does not open it again")
        XCTAssertEqual(popupReopenGuardSeconds, 0.3)
    }

    func testLastTargetMinutes() {
        XCTAssertEqual(lastTargetMinutes(nil), 15)
        XCTAssertEqual(lastTargetMinutes(30), 30)
        XCTAssertEqual(lastTargetMinutes(NSNumber(value: 5)), 5)
        XCTAssertEqual(lastTargetMinutes("60"), 60, "a launch argument")
        XCTAssertEqual(lastTargetMinutes(0), 0)
        XCTAssertEqual(lastTargetMinutes("0"), 0)
        XCTAssertEqual(lastTargetMinutes(-3), 0)
        XCTAssertEqual(lastTargetMinutes("abc"), 15)
        XCTAssertEqual(lastTargetDefaultMinutes, 15)
        XCTAssertEqual(lastTargetMinutesKey, "lastTargetMinutes")
        XCTAssertEqual(lastTargetChoices, [0, 5, 15, 30, 60])
        XCTAssertEqual(lastTargetLabel(0), "Off")
        XCTAssertEqual(lastTargetLabel(15), "15 min")
    }

    func remembered(_ target: SendTarget?, minutesAgo: Double = 14, minutes: Int = 15) -> SendTarget? {
        rememberedTarget(target.map { LastTarget(target: $0, at: now.addingTimeInterval(-minutesAgo * 60)) },
                         minutes: minutes, now: now, threads: threads, entries: entries)
    }

    func testRememberedTarget() {
        XCTAssertNil(remembered(nil))
        XCTAssertNil(remembered(.thread(id: "1"), minutes: 0), "off")
        XCTAssertEqual(remembered(.thread(id: "1")), .thread(id: "1"))
        XCTAssertNil(remembered(.thread(id: "1"), minutesAgo: 15), "expired")
        XCTAssertNil(remembered(.thread(id: "gone")), "no longer open")
        XCTAssertEqual(remembered(.newThread(root: "/w/x-beta")), .newThread(root: "/w/x-beta"))
        XCTAssertNil(remembered(.newThread(root: "/w/removed")), "no longer a project")
    }

    func testResolveTarget() {
        func resolve(picked: SendTarget? = nil, remembered: SendTarget? = nil, detected: String? = nil,
                     entries: [PickerEntry]? = nil) -> SendTarget {
            resolveTarget(picked: picked, remembered: remembered, detectedRoot: detected,
                          entries: entries ?? self.entries, defaultRoot: "/w/default")
        }
        XCTAssertEqual(resolve(picked: .thread(id: "1"), remembered: .thread(id: "2"), detected: "/w/x-eta"),
                       .thread(id: "1"))
        XCTAssertEqual(resolve(remembered: .thread(id: "2"), detected: "/w/x-eta"), .thread(id: "2"))
        XCTAssertEqual(resolve(detected: "/w/x-eta"), .newThread(root: "/w/x-eta"))
        XCTAssertEqual(resolve(), .newThread(root: "/w/x-gamma"))
        XCTAssertEqual(resolve(entries: []), .newThread(root: "/w/default"))
    }

    func testCutTitle() {
        XCTAssertEqual(cutTitle("Short"), "Short")
        let cut = cutTitle(String(repeating: "x", count: threadTitleChars + 5))
        XCTAssertEqual(cut.count, threadTitleChars)
        XCTAssertTrue(cut.hasSuffix("…"))
        XCTAssertEqual(cutTitle("abcdef", to: 4), "abc…")
    }

    func testTargetChip() {
        let threads = [OpenThread(id: "1", title: "Fix the picker", project: "app")]
        let entries = pickerEntries(projects: [Project(title: "A", root: "/w/a"), Project(title: "B", root: "/w/b")],
                                    defaultRoot: "/w/a")
        XCTAssertEqual(targetChip(.thread(id: "1"), threads: threads, entries: entries),
                       TargetChip(label: "→ Fix the picker \u{00B7} app", toThread: true,
                                  toolTip: "Adds to: Fix the picker · app (Tab to change)"))
        XCTAssertEqual(targetChip(.thread(id: "9"), threads: threads, entries: entries).label, "→ thread")
        let two = threads + [OpenThread(id: "2", title: "Draft post", project: "blog")]
        XCTAssertEqual(targetChip(.thread(id: "1"), threads: two, entries: entries).label, "→ Fix the picker \u{00B7} app")
        XCTAssertTrue(targetChip(.thread(id: "9"), threads: threads, entries: entries).toThread)
        XCTAssertEqual(targetChip(.newThread(root: "/w/a"), threads: threads, entries: entries),
                       TargetChip(label: "+ A", toThread: false, toolTip: "New thread in /w/a (Tab to change)"))
        let other = targetChip(.newThread(root: "/w/other"), threads: threads, entries: entries)
        XCTAssertEqual(other.label, "+ other")
        XCTAssertFalse(other.toThread)
        XCTAssertEqual(other.toolTip, "New thread in /w/other (Tab to change)")
        XCTAssertEqual(targetChip(.newThread(root: "/w/a"), threads: threads, entries: entries, app: .codex).toolTip,
                       "Starts Codex in /w/a (Tab to change)")
        let long = String(repeating: "y", count: threadTitleChars + 5)
        XCTAssertEqual(targetChip(.thread(id: "2"), threads: [OpenThread(id: "2", title: long, project: "app")],
                                  entries: entries).label, "→ " + cutTitle(long, to: threadChipTitleChars) + " \u{00B7} app")
    }

    func testTargetHint() {
        XCTAssertEqual(targetHint(hasPicker: true), "↩ new thread · ⇥ change")
        XCTAssertEqual(targetHint(hasPicker: true, target: .newThread(root: "/w/a")), "↩ new thread · ⇥ change")
        XCTAssertEqual(targetHint(hasPicker: true, target: .thread(id: "1")), "↩ add · ⇥ change")
        XCTAssertEqual(targetHint(hasPicker: false), "↩ new thread · esc dismiss")
        XCTAssertEqual(targetHint(hasPicker: true, app: .codex), "↩ Codex · ⇥ change")
        XCTAssertEqual(targetHint(hasPicker: false, app: .claudeApp), "↩ Claude app · esc dismiss")
        XCTAssertEqual(targetHint(hasPicker: false, app: .clipboard), "↩ Clipboard · esc dismiss")
    }

    func testSendOutcome() {
        let threads = [OpenThread(id: "1", title: "Fix the picker", project: "app")]
        XCTAssertEqual(sendOutcome(ok: false, output: "boom", target: .thread(id: "1"), threads: threads),
                       .failure(SendFailure(message: "Couldn\u{2019}t send \u{00B7} \u{21A9} retry", action: .copyError)))
        XCTAssertEqual(sendOutcome(ok: false, output: "t3-dispatch: T3 is not running (connection refused)",
                                   target: .newThread(root: "/w/a"), threads: threads),
                       .failure(SendFailure(message: "T3 isn\u{2019}t running \u{00B7} \u{21A9} retry", action: .openT3)))
        XCTAssertEqual(sendOutcome(ok: true, output: "", target: .newThread(root: "/w/a"), threads: threads), .close)
        XCTAssertEqual(sendOutcome(ok: true, output: "", target: .thread(id: "1"), threads: threads),
                       .notice("✓ Added to Fix the picker \u{00B7} app"))
        let long = String(repeating: "z", count: threadTitleChars + 5)
        XCTAssertEqual(sendOutcome(ok: true, output: "", target: .thread(id: "2"),
                                   threads: [OpenThread(id: "2", title: long, project: "app")]),
                       .notice("✓ Added to \(long) \u{00B7} app"))
        // Two long titles that part near the end get different notices.
        let pair = [OpenThread(id: "w", title: "Fix checkout total calculation for wholesale orders", project: "shop"),
                    OpenThread(id: "r", title: "Fix checkout total calculation for retail orders", project: "shop")]
        let nw = sendOutcome(ok: true, output: "", target: .thread(id: "w"), threads: pair)
        let nr = sendOutcome(ok: true, output: "", target: .thread(id: "r"), threads: pair)
        XCTAssertNotEqual(nw, nr)
        XCTAssertEqual(sendOutcome(ok: true, output: "", target: .thread(id: "9"), threads: threads),
                       .notice("✓ Added to thread"))
        XCTAssertEqual(addedNoticeSeconds, 2)
    }

    func testSendFailure() {
        XCTAssertEqual(sendFailure(output: "T3 is not running", t3Installed: false),
                       SendFailure(message: "Couldn\u{2019}t send \u{00B7} \u{21A9} retry", action: .copyError))
        for field in ["Model", "Effort"] {
            XCTAssertEqual(sendFailure(output: "t3-dispatch: \(field) unavailable.").message, "Refresh models and reselect")
        }
        XCTAssertEqual(sendFailure(output: accessibilityFailure),
                       SendFailure(message: "Allow ShotPrompt in Accessibility, then \u{21A9}", action: .openAccessibility))
        XCTAssertEqual(sendFailure(output: "Codex is not installed"),
                       SendFailure(message: "Codex isn\u{2019}t installed", action: .copyError))
        XCTAssertEqual(sendFailure(output: "could not open a terminal").message,
                       "No terminal opened \u{00B7} \u{21A9} retry")
        XCTAssertEqual(sendFailure(output: "cannot read the screenshot"),
                       SendFailure(message: "Can\u{2019}t read the capture \u{00B7} \u{21A9} retry", action: .copyError))
        XCTAssertEqual(FailureAction.openT3.title, "Open T3")
        XCTAssertEqual(FailureAction.openAccessibility.title, "Open Settings")
        XCTAssertEqual(FailureAction.copyError.title, "Copy error")
    }

    func testLateMatchKeepsTarget() {
        XCTAssertTrue(lateMatchKeepsTarget(hasText: true, picked: false))
        XCTAssertFalse(lateMatchKeepsTarget(hasText: false, picked: false))
        XCTAssertFalse(lateMatchKeepsTarget(hasText: true, picked: true))
    }

    func testReplySubtitle() {
        let threads = [OpenThread(id: "1", title: "Fix the picker", project: "app")]
        let entries = pickerEntries(projects: [Project(title: "A", root: "/w/a")], defaultRoot: "/w/a")
        XCTAssertEqual(replySubtitle(.thread(id: "1"), threads: threads, entries: entries), "in Fix the picker \u{00B7} app")
        XCTAssertEqual(replySubtitle(.thread(id: "9"), threads: threads, entries: entries), "in an open T3 thread")
        XCTAssertEqual(replySubtitle(.newThread(root: "/w/a"), threads: threads, entries: entries), "new T3 thread in A")
        XCTAssertEqual(replySubtitle(.newThread(root: "/w/zz"), threads: threads, entries: entries), "new T3 thread in zz")
    }

    func testShrunkThreadChipKeepsProject() {
        let full = fitThreadChipLabel(title: "Fix checkout total rounding", project: "storefront") { _ in true }
        XCTAssertEqual(full, "→ " + cutTitle("Fix checkout total rounding", to: threadChipTitleChars) + " \u{00B7} storefront")
        let short = fitThreadChipLabel(title: "Fix checkout total rounding", project: "storefront") { $0.count <= 26 }
        XCTAssertTrue(short.hasSuffix("\u{00B7} storefront"))
        XCTAssertTrue(short.hasPrefix("→ Fix"))
        XCTAssertLessThanOrEqual(short.count, 26)
        // Never below the minimum: the title stays recognisable, the project whole.
        XCTAssertEqual(fitThreadChipLabel(title: "Fix checkout total rounding", project: "storefront") { _ in false },
                       "→ " + cutTitle("Fix checkout total rounding", to: threadChipMinTitleChars) + " \u{00B7} storefront")
    }

    func testShortTitleTellsSiblingThreadsApart() {
        let a = "Fix checkout total rounding", b = "Fix checkout tax calculation"
        let ca = distinctCut(a, to: threadChipMinTitleChars, siblings: [b])
        let cb = distinctCut(b, to: threadChipMinTitleChars, siblings: [a])
        XCTAssertNotEqual(ca, cb)
        XCTAssertTrue(ca.hasPrefix("Fix…"))
        XCTAssertTrue(ca.contains("tota"))
        XCTAssertTrue(cb.contains("tax"))
        // No clash: the plain cut.
        XCTAssertEqual(distinctCut(a, to: 8, siblings: ["Draft post"]), cutTitle(a, to: 8))
        XCTAssertEqual(distinctCut(a, to: 40, siblings: [b]), a)
        // Titles that part too close to the start keep the plain cut.
        XCTAssertEqual(distinctCut("Abcdef", to: 4, siblings: ["Abcdeg"]), cutTitle("Abcdef", to: 4))
        XCTAssertNil(differingParts("fix-total", clashing: ["fix-badge"]))
        let la = fitThreadChipLabel(title: a, project: "storefront", others: [ChipName(title: b, project: "storefront")]) { _ in false }
        let lb = fitThreadChipLabel(title: b, project: "storefront", others: [ChipName(title: a, project: "storefront")]) { _ in false }
        XCTAssertNotEqual(la, lb)
        XCTAssertTrue(la.hasSuffix("\u{00B7} storefront"))
        XCTAssertEqual(lb, "→ Fix…tax… \u{00B7} storefront")
    }

    // Every open thread's chip label differs from every other's, at every width.
    func testChipLabelsNeverCollide() {
        let names = [
            ChipName(title: "Fix checkout storefront.example.com", project: "web"),
            ChipName(title: "Fix checkout storefront.example.org", project: "web"),
            ChipName(title: "Fix checkout total rounding", project: "storefront"),
            ChipName(title: "Fix checkout tax calculation", project: "storefront"),
            ChipName(title: "Deploy", project: "storefront-checkout-service-prod"),
            ChipName(title: "Deploy", project: "storefront-checkout-service-stage"),
            ChipName(title: "Rate limiter returns 500 on burst", project: "api-server"),
        ]
        for chars in [threadChipMinTitleChars, 12, threadChipTitleChars] {
            let labels = names.map { n in
                threadChipLabel(title: n.title, project: n.project, chars: chars, others: names.filter { $0 != n })
            }
            XCTAssertEqual(Set(labels).count, labels.count, "chars \(chars): \(labels)")
        }
        // At the failure footer's width (about 30 characters), every fitted label
        // still fits and still differs: prod and stage stay apart.
        for width in [22, 26, 30, 40] {
            let fitted = names.map { n in
                fitThreadChipLabel(title: n.title, project: n.project, others: names.filter { $0 != n }) { $0.count <= width }
            }
            XCTAssertEqual(Set(fitted).count, fitted.count, "width \(width): \(fitted)")
            if width >= 26 { XCTAssertTrue(fitted.allSatisfy { $0.count <= width }, "width \(width): \(fitted)") }
        }
        let prod = fitThreadChipLabel(title: "Deploy", project: "storefront-checkout-service-prod",
                                      others: [ChipName(title: "Deploy", project: "storefront-checkout-service-stage")]) { $0.count <= 30 }
        XCTAssertTrue(prod.contains("prod"), prod)
    }

    // Names that differ in two places can't all be told apart in a short
    // label: the fitter says so (nil), and the panel gives the destination a row.
    func testNoDistinctShortLabelMeansOwnRow() {
        let projects = ["storefront-checkout-service-staging-us-east-1-cluster-a",
                        "storefront-checkout-service-staging-us-east-1-cluster-b",
                        "storefront-checkout-service-production-us-east-1-cluster-a",
                        "storefront-checkout-service-production-us-east-1-cluster-b"]
        let names = projects.map { ChipName(title: "Deploy", project: $0) }
        for n in names {
            let others = names.filter { $0 != n }
            XCTAssertNil(distinctThreadChipLabel(title: n.title, project: n.project, others: others) { $0.count <= 30 })
            let roomy = distinctThreadChipLabel(title: n.title, project: n.project, others: others) { $0.count <= 80 }
            XCTAssertNotNil(roomy)
        }
        let roomy = names.map { n in
            distinctThreadChipLabel(title: n.title, project: n.project, others: names.filter { $0 != n }) { $0.count <= 80 }!
        }
        XCTAssertEqual(Set(roomy).count, roomy.count)
    }

    func testNamesDifferingInTwoPlacesKeepBothParts() {
        let names = ["storefront-checkout-service-staging-us-east-1-cluster-a",
                     "storefront-checkout-service-staging-us-east-1-cluster-b",
                     "storefront-checkout-service-production-us-east-1-cluster-a",
                     "storefront-checkout-service-production-us-east-1-cluster-b"]
        let cuts = names.map { n in distinctCut(n, to: 24, siblings: names) }
        XCTAssertEqual(Set(cuts).count, 4, "\(cuts)")
        XCTAssertEqual(cuts[3], "storefront…production…cluster-b")
        // In a reply header's room (about 55 characters) all four names fit, distinct.
        let all = names.map { ChipName(title: "Deploy", project: $0) }
        let fitted = all.map { n in
            distinctThreadChipLabel(title: n.title, project: n.project, others: all.filter { $0 != n }) { $0.count <= 55 }
        }
        XCTAssertFalse(fitted.contains(nil), "\(fitted)")
        XCTAssertEqual(Set(fitted.compactMap { $0 }).count, 4)
    }

    // A name that just overflows keeps most of its title, not 22 characters.
    func testSlightOverflowKeepsMostOfTheTitle() {
        let t = OpenThread(id: "a", title: "Fix checkout total calculation for wholesale orders", project: "shop")
        let name = threadName(t, threads: [t]) { $0.count <= 50 }
        XCTAssertTrue(name.hasSuffix("\u{00B7} shop"), name)
        XCTAssertGreaterThan(name.count, 40, name)
        XCTAssertLessThanOrEqual(name.count, 50, name)
    }

    func testParseT3DateEdgeCases() {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for valid in [
            "2024-02-29T00:00:00.000Z",
            "2000-02-29T12:30:45.125z",
            "2025-02-28t23:59:59+05:30",
            "2026-04-30T08:15:00-07:00",
            "1970-01-01T00:00:00Z",
        ] {
            let expected = iso.date(from: valid.uppercased())
                ?? ISO8601DateFormatter().date(from: valid.uppercased())
            let got = parseT3Date(valid)
            XCTAssertNotNil(got, valid)
            if let expected, let got {
                XCTAssertEqual(got.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.001, valid)
            }
        }
        for invalid in [
            "",
            "2026-03-01",
            "2025-02-29T00:00:00Z",
            "1900-02-29T00:00:00Z",
            "2026-13-01T00:00:00Z",
            "2026-04-31T00:00:00Z",
            "2026-03-01T24:00:00Z",
            "2026-03-01T10:60:00Z",
            "2026-03-01T10:00:60Z",
            "2026-03-01T10:00:00",
            "2026-03-01T10:00:00.123",
            "2026-03-01T10:00:00.Z",
            "2026-03-01T10:00:00Z1",
            "2026-03-01T10:00:00X",
            "2026-03-01T10:00:00+25:00",
            "2026-03-01T10:00:00-07:99",
            "2026-03-01T10:00:00+0700",
            "abcd-03-01T10:00:00Z",
        ] {
            XCTAssertNil(parseT3Date(invalid), invalid)
        }
    }

    func testSearchIndexUnicodeSubsequenceAndPopupIndexes() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            OpenThread(id: "t1", title: "Fix checkout total", project: "storefront", updatedAt: now),
            OpenThread(id: "t2", title: "Café résumé audit", project: "billing", updatedAt: now.addingTimeInterval(-60)),
            OpenThread(id: "t3", title: "日本語テスト設計", project: "docs", updatedAt: now.addingTimeInterval(-120)),
            OpenThread(id: "t4", title: "Checkout retry policy", project: "storefront", updatedAt: now.addingTimeInterval(-180)),
        ]
        let tIdx = SearchIndex(threads) { [$0.title, $0.project] }
        XCTAssertEqual(tIdx.ranked(query: "").map(\.id), ["t1", "t2", "t3", "t4"])
        XCTAssertEqual(tIdx.ranked(query: "checkout").map(\.id), ["t1", "t4"])
        // Accent-folded Latin matches ASCII query; non-Latin Unicode matches Unicode query.
        XCTAssertEqual(tIdx.ranked(query: "cafe resume").map(\.id), ["t2"])
        XCTAssertEqual(tIdx.ranked(query: "テスト").map(\.id), ["t3"])
        // ASCII subsequence inside a word ("chkot") and initials ("fct").
        XCTAssertEqual(fuzzyScore("chkot", fields: ["Fix checkout total"]), 30)
        XCTAssertEqual(fuzzyScore("fct", fields: ["Fix checkout total"]), 30)
        // Non-ASCII query against ASCII doc returns nil; Unicode doc handles subsequence/typo/initials.
        XCTAssertNil(fuzzyScore("テスト", fields: ["Fix checkout total"]))
        XCTAssertNotNil(fuzzyScore("日本語テ", fields: ["日本語テスト 設計"]))
        XCTAssertNotNil(fuzzyScore("日設", fields: ["日本語 設計"]))

        // localSearchResults with index, empty query, empty ids, and message hits.
        XCTAssertEqual(localSearchResults(query: "", catalog: threads, ids: [], index: tIdx).map(\.id),
                       ["t1", "t2", "t3", "t4"])
        XCTAssertEqual(localSearchResults(query: "", catalog: threads, ids: []).map(\.id),
                       ["t1", "t2", "t3", "t4"])
        XCTAssertEqual(localSearchResults(query: "checkout", catalog: threads, ids: []).map(\.id),
                       ["t1", "t4"])
        let indexedHits = localSearchResults(query: "chcekout", catalog: threads, ids: ["t3"], index: tIdx)
        XCTAssertEqual(indexedHits.first?.id, "t3", "message hit beats typo match")
        XCTAssertTrue(indexedHits.map(\.id).contains("t1"))
        let directHits = localSearchResults(query: "checkout", catalog: threads, ids: ["t3"], index: tIdx)
        XCTAssertEqual(directHits.map(\.id), ["t1", "t4", "t3"])

        // combinedSearchResults with non-ASCII direct match and empty query.
        let office = LinkedEnvironment(id: "env-1", label: "Office")
        let remoteUni = [OpenThread(id: "r1", title: "日本語テスト", project: "", updatedAt: nil, environment: office, state: .active)]
        let localSame = [OpenThread(id: "r1", title: "日本語テスト", project: "docs", updatedAt: now, environment: office, state: .snoozed)]
        XCTAssertEqual(combinedSearchResults(local: localSame, remote: remoteUni, query: "テスト").first?.project, "docs")
        XCTAssertEqual(combinedSearchResults(local: localSame, remote: remoteUni, query: "テスト").first?.state, .snoozed)
        XCTAssertEqual(combinedSearchResults(local: threads, remote: remoteUni, query: "テスト").prefix(2).map(\.id), ["r1", "t3"])

        // popupRows using pre-built threadIndex and entryIndex with priority root tie-breaking.
        let projects = [
            Project(title: "app-alpha", root: "/w/app-alpha"),
            Project(title: "app-beta", root: "/w/app-beta"),
            Project(title: "app-gamma", root: "/w/app-gamma"),
            Project(title: "app-delta", root: "/w/app-delta"),
            Project(title: "app-epsilon", root: "/w/app-epsilon"),
            Project(title: "other", root: "/w/other"),
        ]
        let entries = pickerEntries(projects: projects, defaultRoot: "/w/app-alpha")
        let eIdx = SearchIndex(entries) { [$0.name, ($0.root as NSString).lastPathComponent] }
        let rows = popupRows(threads: threads, entries: entries, detectedRoot: "/w/app-gamma",
                             current: .newThread(root: "/w/app-beta"), query: "app", now: now,
                             threadIndex: tIdx, entryIndex: eIdx)
        let projectTargets = rows.compactMap { row -> String? in
            if case .item(let item) = row, case .newThread(let root) = item.target { return root }
            return nil
        }
        XCTAssertEqual(projectTargets, ["/w/app-gamma", "/w/app-alpha", "/w/app-beta", "/w/app-delta", "/w/app-epsilon"])

        // minThreadChipLabel and duplicate sibling titles in ChipContext.
        let dupSibs = [
            ChipName(title: "Fix checkout total", project: "shop"),
            ChipName(title: "Fix checkout total", project: "shop"),
        ]
        XCTAssertTrue(minThreadChipLabel(title: "Fix checkout tax", project: "shop", others: dupSibs).contains("shop"))

        // Exhaustive check: matchesPrefixWithinOneEdit matches Damerau-Levenshtein <= 1.
        let word = Array("checkout".utf8)
        for cand in ["check", "chcek", "chekc", "chek", "checck", "chxck", "xheck", "zzzzz", "checkouts"] {
            let t = Array(cand.utf8)
            let fast = matchesPrefixWithinOneEdit(t, word, 0, word.count)
            let wChars = Array("checkout")
            let tChars = Array(cand)
            let ref = (max(1, tChars.count - 1)...min(wChars.count, tChars.count + 1)).contains { n in
                editDistance(tChars, Array(wChars.prefix(n))) <= 1
            }
            XCTAssertEqual(fast, ref, "mismatch for \(cand)")
        }
    }
}
