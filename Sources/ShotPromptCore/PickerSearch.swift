// One session per text edit. A late reply belongs to the session that
// launched it. Empty answers count as answers, missing ones do not.
public struct PickerSearch {
    public enum Source: Hashable { case titles, messages, linked, listing }

    private var waiting: Set<Source>
    private var direct = false
    private var requested = false
    public private(set) var incomplete = false
    public private(set) var manual: PopupChoice?

    public init() { waiting = [] }

    public init(live: Bool, listingComplete: Bool? = true) {
        waiting = live ? [.titles, .messages, .linked] : [.titles]
        // The dispatcher's unfiltered list can report an unreachable Mac
        // even when its query returns a successful empty array.
        if live {
            if let listingComplete { incomplete = !listingComplete }
            else { waiting.insert(.listing) }
        }
    }

    public var pending: Int { waiting.count }

    // combinedSearchResults puts a direct local title ahead of both other
    // sources. A typo can lose to either of them, even after an empty reply.
    public var provisional: Bool { !direct && !waiting.isEmpty }

    @discardableResult
    public mutating func finish(_ source: Source, directMatch: Bool = false, failed: Bool = false) -> Bool {
        guard waiting.remove(source) != nil else { return false }
        if source == .titles { direct = directMatch }
        incomplete = incomplete || failed
        return true
    }

    public mutating func navigate(to choice: PopupChoice?) {
        requested = false
        manual = choice
    }

    public func selection(in rows: [PopupRow], current: SendTarget?) -> Int? {
        if let manual {
            // If a chosen row disappears, never transfer its highlight to
            // the first row, even one with the same ID on another Mac.
            return rows.indices.first { popupChoice(rows, at: $0) == manual }
        }
        // A refreshed blank picker may have lost the draft's thread.
        // Return must not pick the first unrelated recent thread instead.
        if case .thread = current { return rows.indices.first { popupTarget(rows, at: $0) == current } }
        return provisional ? nil : popupSelection(rows, current: current)
    }

    public mutating func requestPick() {
        requested = provisional && manual == nil
    }

    // Consumed even on an empty result or a timeout. A failed source can
    // hide a better hit, so a guess then requires deliberate confirmation.
    public mutating func takePick() -> Bool {
        guard requested, !provisional else { return false }
        requested = false
        return direct || !incomplete
    }
}
