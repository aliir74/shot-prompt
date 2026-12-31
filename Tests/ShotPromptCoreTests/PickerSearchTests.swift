import XCTest

@testable import ShotPromptCore

final class PickerSearchTests: XCTestCase {
    let typo = OpenThread(id: "guess", title: "Marigold", project: "Shop")
    let message = OpenThread(id: "hit", title: "Notes", project: "Shop", state: .settled)
    let peer = OpenThread(
        id: "hit", title: "Mariglod", project: "Shop",
        environment: LinkedEnvironment(id: "mini", label: "Mini"))

    func testRemoteMetadataTakesPrecedenceWhenPresent() {
        let fresh = OpenThread(
            id: peer.id, title: "Fresh", project: "New project", updatedAt: Date(),
            environment: peer.environment, state: .settled)
        XCTAssertEqual(combinedSearchResults(local: [], remote: [fresh], cachedLinked: [peer]), [fresh])
        XCTAssertNil(PickerSearch().selection(in: [.header("Recent"), .addFolder], current: nil))
    }

    func testBothCompletionOrdersAndEmptyResults() {
        for order: [PickerSearch.Source] in [
            [.titles, .messages, .linked], [.titles, .linked, .messages],
            [.messages, .linked, .titles], [.linked, .titles, .messages],
        ] {
            var search = PickerSearch(live: true)
            search.requestPick()
            search.requestPick()
            for part in order.dropLast() {
                XCTAssertTrue(search.finish(part))
                XCTAssertTrue(search.provisional)
                XCTAssertNil(search.selection(in: [.addFolder], current: nil))
                XCTAssertFalse(search.takePick())
            }
            XCTAssertTrue(search.finish(order.last!))
            XCTAssertFalse(search.provisional)
            XCTAssertEqual(search.pending, 0)
            XCTAssertTrue(search.takePick())
            XCTAssertFalse(search.takePick())
        }
        let hits = ThreadSearchIndex([typo, message]).search("mariglod")
        XCTAssertFalse(hits.hasDirectMatch)
        XCTAssertEqual(hits.results(ids: []), [typo])
        XCTAssertEqual(hits.results(ids: ["hit"]).first, message)
        XCTAssertEqual(combinedSearchResults(local: [typo], remote: [peer], query: "mariglod").first, peer)
        XCTAssertEqual(combinedSearchResults(local: [message, typo], remote: [peer], query: "mariglod").first, peer)
    }

    func testDirectTitleDoesNotWaitEvenIfAnotherSourceFailed() {
        var state = PickerSearch(live: true)
        state.requestPick()
        state.finish(.messages, failed: true)
        state.finish(.titles, directMatch: true)
        XCTAssertEqual(state.pending, 1)
        XCTAssertFalse(state.provisional)
        XCTAssertTrue(state.takePick())
        state.finish(.linked)
        XCTAssertFalse(state.takePick())
        var offline = PickerSearch(live: false)
        offline.requestPick()
        offline.finish(.titles)
        XCTAssertTrue(offline.takePick())
    }

    func testListingFailurePreventsEarlyPickEvenIfTheQueryExitedSuccessfully() {
        for complete in [true, false] {
            for listingFirst in [true, false] {
                var search = PickerSearch(live: true, listingComplete: listingFirst ? complete : nil)
                search.requestPick()
                for part in [PickerSearch.Source.titles, .messages, .linked] { search.finish(part) }
                if !listingFirst {
                    XCTAssertTrue(search.provisional)
                    XCTAssertFalse(search.takePick())
                    XCTAssertTrue(search.finish(.listing, failed: !complete))
                }
                XCTAssertEqual(search.incomplete, !complete)
                XCTAssertEqual(search.takePick(), complete)
                XCTAssertFalse(search.takePick())
            }
        }
        var direct = PickerSearch(live: true, listingComplete: nil)
        direct.requestPick()
        direct.finish(.titles, directMatch: true)
        XCTAssertTrue(direct.takePick())
        XCTAssertFalse(direct.provisional)
    }

    func testTimeoutAndLateAnswerCannotCommitAGuess() {
        var search = PickerSearch(live: true)
        search.finish(.titles)
        search.requestPick()
        search.finish(.linked, failed: true)
        XCTAssertFalse(search.finish(.linked))
        XCTAssertTrue(search.provisional)
        search.finish(.messages)
        XCTAssertTrue(search.incomplete)
        XCTAssertFalse(search.takePick())
        XCTAssertFalse(search.provisional)
        XCTAssertNil(linkedSearchResponse("broken"))
        XCTAssertEqual(linkedSearchResponse("[]"), [])
    }

    func testRetainMissingChoiceWithoutOverwritingARefreshedTitle() {
        let renamed = OpenThread(id: peer.id, title: "New title", project: peer.project, environment: peer.environment)
        var rows = [renamed]
        retainDestination(message, in: &rows)  // Same ID on a different Mac.
        retainDestination(nil, in: &rows)
        retainDestination(peer, in: &rows)  // A successful send from an older draft.
        XCTAssertEqual(rows, [renamed, message])
        var empty: [OpenThread] = []
        retainDestination(peer, in: &empty)
        XCTAssertEqual(empty, [peer])
    }

    func testLinkedMetadataNeverAddsAnUnreturnedHitOrChangesItsTitle() {
        let old = OpenThread(
            id: peer.id, title: "Old", project: "Invoices", updatedAt: Date(),
            environment: peer.environment, state: .snoozed)
        let fresh = OpenThread(id: peer.id, title: "New", project: "", environment: peer.environment)
        let rows = combinedSearchResults(local: [message], remote: [fresh], cachedLinked: [old])
        XCTAssertEqual(rows.first, message)
        XCTAssertEqual(
            rows.last,
            OpenThread(
                id: peer.id, title: fresh.title, project: old.project,
                updatedAt: old.updatedAt, environment: peer.environment, state: old.state))
        XCTAssertEqual(combinedSearchResults(local: [], remote: [], cachedLinked: [old]), [])
    }

    func testManualChoiceIsBoundToEnvironmentEvenWhenRowsDisappear() {
        func rows(_ threads: [OpenThread]) -> [PopupRow] {
            popupRows(
                threads: threads, entries: [], detectedRoot: nil, current: message.target,
                query: "", now: Date())
        }
        let both = recentDestinations(local: [message], linked: [peer, peer])
        XCTAssertEqual(both, [message, peer])
        XCTAssertEqual(peer.target.environmentID, "mini")
        XCTAssertNil(message.target.environmentID)
        XCTAssertNil(SendTarget.newThread(root: "/").environmentID)
        XCTAssertEqual(ThreadSearchIndex([peer, message]).search("absent").results(ids: ["hit"]), [message])
        XCTAssertEqual(localSearchResults(query: "shop", catalog: both, ids: []), both)
        XCTAssertEqual(combinedSearchResults(local: [message], remote: [peer]), both)
        var search = PickerSearch(live: true)
        search.requestPick()
        search.navigate(to: .target(peer.target))
        XCTAssertEqual(search.selection(in: rows(both), current: nil), 2)
        XCTAssertNil(search.selection(in: rows([message]), current: nil))
        XCTAssertEqual(search.selection(in: rows(both.reversed()), current: nil), 1)
        search.finish(.titles, directMatch: true)
        XCTAssertFalse(search.takePick())
        search.navigate(to: .addFolder)
        XCTAssertEqual(search.selection(in: rows(both), current: nil), 3)
        let next = PickerSearch()
        XCTAssertNil(next.selection(in: rows([message]), current: peer.target))
        XCTAssertEqual(next.selection(in: rows(both), current: peer.target), 2)
        XCTAssertNil(
            rememberedTarget(
                LastTarget(target: peer.target, at: Date()), minutes: 10, now: Date(),
                threads: [message], entries: []))
    }
}
