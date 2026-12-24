import Foundation

// MARK: - Fast ISO-8601 UTC / offset date parsing

private func isLeapYear(_ y: Int) -> Bool {
    (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)
}

private func daysInMonth(_ y: Int, _ m: Int) -> Int {
    if m == 2 { return isLeapYear(y) ? 29 : 28 }
    return (m == 4 || m == 6 || m == 9 || m == 11) ? 30 : 31
}

// Howard Hinnant's civil-from-days algorithm: Gregorian YYYY-MM-DD to days since 1970-01-01.
private func daysSinceEpoch(year y: Int, month m: Int, day d: Int) -> Int {
    let yr = m <= 2 ? y - 1 : y
    let era = yr / 400
    let yoe = yr - era * 400
    let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146097 + doe - 719468
}

private func parseDigits(_ bytes: UnsafeBufferPointer<UInt8>, _ start: Int, _ count: Int) -> Int? {
    var v = 0
    for i in start..<(start + count) {
        let b = bytes[i]
        guard b >= 48 && b <= 57 else { return nil }
        v = v * 10 + Int(b - 48)
    }
    return v
}

// T3 stores times as ISO 8601 in UTC, usually with milliseconds. Anything
// else (a bare date, an empty string) gives nil.
public func parseT3Date(_ text: String) -> Date? {
    // Fast zero-allocation UTF-8 parser for YYYY-MM-DDTHH:MM:SS[.frac](Z|±HH:MM).
    let parsed: Date? = text.utf8.withContiguousStorageIfAvailable { bytes in
        guard bytes.count >= 20,
              bytes[4] == 45, bytes[7] == 45, // '-'
              (bytes[10] == 84 || bytes[10] == 116), // 'T' or 't'
              bytes[13] == 58, bytes[16] == 58, // ':'
              let year = parseDigits(bytes, 0, 4),
              let month = parseDigits(bytes, 5, 2), (1...12).contains(month),
              let day = parseDigits(bytes, 8, 2), (1...daysInMonth(year, month)).contains(day),
              let hour = parseDigits(bytes, 11, 2), hour <= 23,
              let minute = parseDigits(bytes, 14, 2), minute <= 59,
              let second = parseDigits(bytes, 17, 2), second <= 59 else { return nil }

        var idx = 19
        var fraction = 0.0
        if idx < bytes.count && bytes[idx] == 46 { // '.'
            idx += 1
            let fracStart = idx
            var scale = 0.1
            while idx < bytes.count && bytes[idx] >= 48 && bytes[idx] <= 57 {
                fraction += Double(bytes[idx] - 48) * scale
                scale *= 0.1
                idx += 1
            }
            guard idx > fracStart else { return nil }
        }

        var offsetSeconds = 0
        guard idx < bytes.count else { return nil }
        let tz = bytes[idx]
        if tz == 90 || tz == 122 { // 'Z' or 'z'
            guard idx + 1 == bytes.count else { return nil }
        } else if tz == 43 || tz == 45 { // '+' or '-'
            guard idx + 6 == bytes.count, bytes[idx + 3] == 58,
                  let oh = parseDigits(bytes, idx + 1, 2), oh <= 23,
                  let om = parseDigits(bytes, idx + 4, 2), om <= 59 else { return nil }
            let sign = tz == 43 ? 1 : -1
            offsetSeconds = sign * (oh * 3600 + om * 60)
        } else {
            return nil
        }

        let days = daysSinceEpoch(year: year, month: month, day: day)
        let whole = days * 86400 + hour * 3600 + minute * 60 + second - offsetSeconds
        return Date(timeIntervalSince1970: Double(whole) + fraction)
    }.flatMap { $0 }
    return parsed
}

// How long ago, in the largest whole unit: now, 5m, 3h, 2d. A time in the
// future counts as now.
public func relativeTime(from date: Date, now: Date) -> String {
    let seconds = max(Int(now.timeIntervalSince(date)), 0)
    if seconds < 60 { return "now" }
    if seconds < 3600 { return "\(seconds / 60)m" }
    if seconds < 86400 { return "\(seconds / 3600)h" }
    return "\(seconds / 86400)d"
}

// The grey text on a thread's row: the other Mac it is on, its project and
// how long ago it was active.
public func threadDetail(_ thread: OpenThread, now: Date) -> String {
    let state = thread.state == .settled ? "Settled" : thread.state == .snoozed ? "Snoozed" : ""
    let time = thread.updatedAt.map { relativeTime(from: $0, now: now) } ?? ""
    return [state, thread.environment?.label ?? "", thread.project, time]
        .filter { !$0.isEmpty }.joined(separator: " · ")
}

// The other Mac a thread target is on; nil for a new
// thread or a thread on this Mac.
public func threadEnvironment(_ target: SendTarget, threads: [OpenThread]) -> LinkedEnvironment? {
    guard case .thread(let id) = target else { return nil }
    return threads.first { $0.id == id }?.environment
}

// MARK: - Fast normalization & fuzzy search

private func isASCIIAlnumLower(_ b: UInt8) -> Bool { (b >= 97 && b <= 122) || (b >= 48 && b <= 57) }

private func lowercaseASCIIBytes(_ s: String) -> [UInt8]? {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(s.utf8.count)
    for b in s.utf8 {
        if b >= 0x80 { return nil }
        bytes.append((b >= 65 && b <= 90) ? b + 32 : b)
    }
    return bytes
}

// Lower case with accents dropped, so "Annelie’s" and "annelie" compare equal.
func normalized(_ text: String) -> String {
    if let ascii = lowercaseASCIIBytes(text) {
        return String(decoding: ascii, as: UTF8.self)
    }
    return text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
}

// Edits (insert, delete, change, swap two neighbours) between two short strings.
func editDistance(_ a: [Character], _ b: [Character]) -> Int {
    if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
    var d = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
    for i in 0...a.count { d[i][0] = i }
    for j in 0...b.count { d[0][j] = j }
    for i in 1...a.count {
        for j in 1...b.count {
            let cost = a[i - 1] == b[j - 1] ? 0 : 1
            d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
            if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
            }
        }
    }
    return d[a.count][b.count]
}

// O(m), zero-allocation exact check for whether Damerau-Levenshtein distance
// between `term` (length m >= 1) and a prefix of `word` of length m-1, m, or m+1 is <= 1.
@inline(__always)
private func sliceEqual<T: Equatable>(_ a: [T], _ aStart: Int, _ b: [T], _ bStart: Int, _ len: Int) -> Bool {
    for k in 0..<len where a[aStart + k] != b[bStart + k] { return false }
    return true
}

@inline(__always)
func matchesPrefixWithinOneEdit<T: Equatable>(_ term: [T], _ word: [T], _ wStart: Int, _ wLen: Int) -> Bool {
    let m = term.count
    guard wLen >= m - 1 else { return false }
    let limit = min(m, wLen)
    var i = 0
    while i < limit && term[i] == word[wStart + i] { i += 1 }
    if i == m { return true }
    // Delete term[i] -> matches word prefix of length m - 1
    if sliceEqual(term, i + 1, word, wStart + i, m - 1 - i) { return true }
    guard wLen >= m else { return false }
    // Substitute term[i] -> matches word prefix of length m
    if sliceEqual(term, i + 1, word, wStart + i + 1, m - 1 - i) { return true }
    // Adjacent transpose term[i] <-> term[i+1] -> matches word prefix of length m
    if i + 1 < m && term[i] == word[wStart + i + 1] && term[i + 1] == word[wStart + i]
        && sliceEqual(term, i + 2, word, wStart + i + 2, m - 2 - i) { return true }
    // Insert word[i] into term -> matches word prefix of length m + 1
    return wLen >= m + 1 && sliceEqual(term, i, word, wStart + i + 1, m - i)
}

@inline(__always)
private func isSubsequence<T: Equatable>(_ term: [T], of word: [T], _ wStart: Int, _ wLen: Int) -> Bool {
    guard wLen >= term.count, word[wStart] == term[0] else { return false }
    var ti = 1
    let m = term.count
    for wi in (wStart + 1)..<(wStart + wLen) where word[wi] == term[ti] {
        ti += 1
        if ti == m { return true }
    }
    return ti == m
}

@inline(__always)
private func containsSubarray<T: Equatable>(_ hay: [T], _ needle: [T]) -> Bool {
    let n = needle.count
    guard n > 0, hay.count >= n else { return false }
    let first = needle[0]
    let lastStart = hay.count - n
    var i = 0
    while i <= lastStart {
        if hay[i] == first && sliceEqual(hay, i + 1, needle, 1, n - 1) { return true }
        i += 1
    }
    return false
}

struct WordSpan {
    let start: Int
    let len: Int
}

struct PreparedDoc {
    // ASCII fast path (covers ~99% of titles/projects with zero Character or String allocations).
    let asciiBytes: [UInt8]?
    let asciiWords: [WordSpan]
    let asciiInitials: [UInt8]
    // Unicode fallback (used only when folded text still contains non-ASCII scalars).
    let unicodeText: String
    let unicodeWords: [[Character]]
    let unicodeInitials: [Character]

    init(fields: [String]) {
        // Fast check: try folding all fields directly into lowercase ASCII bytes with '\n' separator.
        var totalBytes = max(0, fields.count - 1)
        for f in fields { totalBytes += f.utf8.count }
        var ascii: [UInt8] = []
        ascii.reserveCapacity(totalBytes)
        var allASCII = true
        for (idx, field) in fields.enumerated() {
            if idx > 0 { ascii.append(10) } // '\n'
            for b in field.utf8 {
                if b >= 0x80 { allASCII = false; break }
                ascii.append((b >= 65 && b <= 90) ? b + 32 : b)
            }
            if !allASCII { break }
        }

        if !allASCII {
            let folded = fields.joined(separator: "\n")
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
            if let foldedASCII = lowercaseASCIIBytes(folded) {
                ascii = foldedASCII
                allASCII = true
            } else {
                self.asciiBytes = nil
                self.asciiWords = []
                self.asciiInitials = []
                self.unicodeText = folded
                let words = folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(Array.init)
                self.unicodeWords = words
                self.unicodeInitials = words.compactMap(\.first)
                return
            }
        }

        var words: [WordSpan] = []
        var initials: [UInt8] = []
        var i = 0
        let count = ascii.count
        while i < count {
            while i < count && !isASCIIAlnumLower(ascii[i]) { i += 1 }
            let start = i
            while i < count && isASCIIAlnumLower(ascii[i]) { i += 1 }
            if i > start {
                words.append(WordSpan(start: start, len: i - start))
                initials.append(ascii[start])
            }
        }
        self.asciiBytes = ascii
        self.asciiWords = words
        self.asciiInitials = initials
        self.unicodeText = ""
        self.unicodeWords = []
        self.unicodeInitials = []
    }
}

struct PreparedTerm {
    let text: String
    let ascii: [UInt8]?
    let chars: [Character]

    init(_ normalizedTerm: String) {
        self.text = normalizedTerm
        self.ascii = lowercaseASCIIBytes(normalizedTerm)
        self.chars = self.ascii == nil ? Array(normalizedTerm) : []
    }
}

struct PreparedQuery {
    let terms: [PreparedTerm]

    init(_ query: String) {
        let norm = normalized(query)
        self.terms = norm.split(whereSeparator: \.isWhitespace).map { PreparedTerm(String($0)) }
    }

    var isEmpty: Bool { terms.isEmpty }
}

private func scoreASCII(_ term: [UInt8], doc: PreparedDoc, bytes: [UInt8]) -> Int? {
    let m = term.count
    for w in doc.asciiWords where w.len >= m && sliceEqual(term, 0, bytes, w.start, m) {
        return 100
    }
    if containsSubarray(bytes, term) { return 70 }
    if m >= 4 {
        for w in doc.asciiWords where matchesPrefixWithinOneEdit(term, bytes, w.start, w.len) {
            return 40
        }
    }
    if m >= 2 {
        for w in doc.asciiWords where isSubsequence(term, of: bytes, w.start, w.len) {
            return 30
        }
        if containsSubarray(doc.asciiInitials, term) { return 30 }
    }
    return nil
}

private func scoreUnicode(_ term: PreparedTerm, doc: PreparedDoc) -> Int? {
    let t = term.chars.isEmpty ? Array(term.text) : term.chars
    let m = t.count
    for w in doc.unicodeWords where w.count >= m && sliceEqual(t, 0, w, 0, m) {
        return 100
    }
    if doc.unicodeText.contains(term.text) { return 70 }
    if m >= 4 {
        for w in doc.unicodeWords where matchesPrefixWithinOneEdit(t, w, 0, w.count) {
            return 40
        }
    }
    if m >= 2 {
        for w in doc.unicodeWords where isSubsequence(t, of: w, 0, w.count) {
            return 30
        }
        if containsSubarray(doc.unicodeInitials, t) { return 30 }
    }
    return nil
}

// Scores a prepared document against a prepared query. `direct` is true iff every
// query term matched directly (word-start 100 or substring 70, not typo/subsequence).
private func scorePrepared(_ query: PreparedQuery, doc: PreparedDoc) -> (score: Int, direct: Bool)? {
    var total = 0
    var allDirect = true
    if let bytes = doc.asciiBytes {
        for term in query.terms {
            // A non-ASCII normalized term can never match a pure-ASCII document.
            guard let tBytes = term.ascii, let s = scoreASCII(tBytes, doc: doc, bytes: bytes) else { return nil }
            total += s
            if s < 70 { allDirect = false }
        }
    } else {
        for term in query.terms {
            guard let s = scoreUnicode(term, doc: doc) else { return nil }
            total += s
            if s < 70 { allDirect = false }
        }
    }
    return (total, allDirect)
}

// Pre-normalized, pre-tokenized search corpus reused across keystrokes in the picker.
public final class SearchIndex<Item> {
    public let items: [Item]
    let docs: [PreparedDoc]

    public init(_ items: [Item], fields: (Item) -> [String]) {
        self.items = items
        self.docs = items.map { PreparedDoc(fields: fields($0)) }
    }

    public func ranked(query: String) -> [Item] {
        let q = PreparedQuery(query)
        if q.isEmpty { return items }
        var hits: [(Int, Int)] = []
        for i in 0..<docs.count {
            if let r = scorePrepared(q, doc: docs[i]) { hits.append((i, r.score)) }
        }
        hits.sort { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
        return hits.map { items[$0.0] }
    }

    func rankedWithDirect(query: PreparedQuery) -> (all: [Item], direct: [Item]) {
        if query.isEmpty { return (items, items) }
        var hits: [(index: Int, score: Int, direct: Bool)] = []
        for i in 0..<docs.count {
            if let r = scorePrepared(query, doc: docs[i]) { hits.append((i, r.score, r.direct)) }
        }
        hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
        var all: [Item] = [], direct: [Item] = []
        all.reserveCapacity(hits.count)
        for h in hits {
            let item = items[h.index]
            all.append(item)
            if h.direct { direct.append(item) }
        }
        return (all, direct)
    }
}

// How well the query matches the fields, higher is better, or nil when a typed
// word matches nothing. Words match in any order and in any field, ignoring
// case and accents. An empty query matches everything with 0.
public func fuzzyScore(_ query: String, fields: [String]) -> Int? {
    let q = PreparedQuery(query)
    if q.isEmpty { return 0 }
    return scorePrepared(q, doc: PreparedDoc(fields: fields))?.score
}

public func matchesQuery(_ query: String, fields: [String]) -> Bool {
    fuzzyScore(query, fields: fields) != nil
}

// The items that match the query, best match first; equal scores keep their order.
public func rankedMatches<T>(_ items: [T], query: String, fields: (T) -> [String]) -> [T] {
    let q = PreparedQuery(query)
    if q.isEmpty { return items }
    var hits: [(Int, Int)] = []
    for (i, item) in items.enumerated() {
        if let r = scorePrepared(q, doc: PreparedDoc(fields: fields(item))) {
            hits.append((i, r.score))
        }
    }
    hits.sort { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
    return hits.map { items[$0.0] }
}

private func isDirectMatch(_ query: PreparedQuery, _ thread: OpenThread) -> Bool {
    let doc = PreparedDoc(fields: [thread.title, thread.project])
    if let bytes = doc.asciiBytes {
        return query.terms.allSatisfy { term in
            guard let tBytes = term.ascii else { return false }
            return containsSubarray(bytes, tBytes)
        }
    }
    return query.terms.allSatisfy { doc.unicodeText.contains($0.text) }
}

// Keep T3 message hits even if no word appears in the title. Prefer direct
// title matches to message hits, and both to typo-only matches.
public func localSearchResults(query: String, catalog: [OpenThread], ids: [String],
                               index: SearchIndex<OpenThread>? = nil) -> [OpenThread] {
    let q = PreparedQuery(query)
    let titles: [OpenThread]
    let direct: [OpenThread]
    if let index {
        (titles, direct) = index.rankedWithDirect(query: q)
    } else if q.isEmpty {
        titles = catalog
        direct = catalog
    } else {
        var hits: [(index: Int, score: Int, direct: Bool)] = []
        for (i, item) in catalog.enumerated() {
            if let r = scorePrepared(q, doc: PreparedDoc(fields: [item.title, item.project])) {
                hits.append((i, r.score, r.direct))
            }
        }
        hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
        titles = hits.map { catalog[$0.index] }
        direct = hits.compactMap { $0.direct ? catalog[$0.index] : nil }
    }
    let messageHits: [OpenThread]
    if ids.isEmpty {
        messageHits = []
    } else {
        let lookup = Dictionary(catalog.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        messageHits = ids.compactMap { lookup[$0] }
    }
    var seen = Set<String>()
    return (direct + messageHits + titles).filter { seen.insert($0.id).inserted }
}

// Interleave the two sources so a full page of local results can't hide a linked Mac.
public func combinedSearchResults(local: [OpenThread], remote: [OpenThread], query: String = "") -> [OpenThread] {
    var seen = Set<String>()
    var results: [OpenThread] = []
    let known = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    for i in 0..<max(local.count, remote.count) {
        for batch in [local, remote] where i < batch.count && seen.insert(batch[i].id).inserted {
            let row = batch[i]
            if let cached = known[row.id], row.environment != nil, cached.environment == row.environment {
                results.append(OpenThread(id: row.id, title: row.title, project: row.project.isEmpty ? cached.project : row.project,
                                          updatedAt: row.updatedAt ?? cached.updatedAt, environment: row.environment,
                                          state: row.state == .active ? cached.state : row.state))
            } else {
                results.append(known[row.id] ?? row)
            }
        }
    }
    // Interleave within each tier so linked message hits never bury a title.
    let q = PreparedQuery(query)
    if q.isEmpty { return results }
    var direct: [OpenThread] = [], other: [OpenThread] = []
    for row in results {
        if isDirectMatch(q, row) { direct.append(row) } else { other.append(row) }
    }
    return direct + other
}

// A row you can pick in the target popup.
public struct PopupItem: Equatable {
    public let target: SendTarget
    // The full thread title or the project's name.
    public let title: String
    // Grey text on the right: a thread's project and time ago; empty for a project.
    public let detail: String
    public let toolTip: String
    public var state: ThreadState = .active
    public var linked = false
}

public enum PopupRow: Equatable {
    // A section title; it cannot be picked.
    case header(String)
    case item(PopupItem)
    // The last row: choose folders to add to the projects.
    case addFolder
}

public let addFolderTitle = "Add project folder…"
public let addFolderToolTip = "Choose folders to list here; the ones you send to are added on their own."

// What picking a row does: send there, or add a folder.
public enum PopupChoice: Equatable {
    case target(SendTarget)
    case addFolder
}

// The threads the picker offers: T3's open threads when the target can add
// to one, else none, so a remembered thread falls back to a project. `load`
// runs only when they are wanted.
public func pickerThreads(app: Target, load: () -> [OpenThread]) -> [OpenThread] {
    app.addsToThreads ? load() : []
}

// The title over the projects: T3 opens a new thread, the others start in the folder.
public func projectsHeader(app: Target) -> String {
    app == .command ? "New thread in" : "Start \(app.title) in"
}

public func popupPlaceholder(app: Target) -> String {
    app.addsToThreads ? "Search threads, messages and projects" : "Search projects"
}

// How many projects the popup lists before you type.
public let maxPopupProjects = 5

// The popup: open threads first, then projects for a new thread, then the
// row that adds a folder. Before you type, the threads are the maxThreads
// most recent including the selected thread, and the projects are the detected one, the default, the current
// target's and then the rest, cut to maxPopupProjects. Typing searches all
// threads and projects fuzzily, best match first, then in that same order; it
// shows up to 50 matches, including T3 message results. A section with no rows has no header.
public func popupRows(threads: [OpenThread], entries: [PickerEntry], detectedRoot: String?,
                      current: SendTarget, query: String, now: Date, app: Target = .command,
                      results: [OpenThread]? = nil,
                      threadIndex: SearchIndex<OpenThread>? = nil,
                      entryIndex: SearchIndex<PickerEntry>? = nil) -> [PopupRow] {
    let blank = query.allSatisfy(\.isWhitespace)
    let threadSlice: [OpenThread]
    if blank {
        let base = results ?? threads
        var top = Array(base.prefix(maxThreads))
        if case .thread(let id) = current, !top.contains(where: { $0.id == id }),
           let match = base.first(where: { $0.id == id }) {
            top.insert(match, at: 0)
            if top.count > maxThreads { top.removeLast() }
        }
        threadSlice = top
    } else if let results {
        threadSlice = Array(results.prefix(50))
    } else if let threadIndex {
        threadSlice = Array(threadIndex.ranked(query: query).prefix(50))
    } else {
        threadSlice = Array(rankedMatches(threads, query: query) { [$0.title, $0.project] }.prefix(50))
    }

    let threadRows = threadSlice.map {
        PopupRow.item(PopupItem(target: .thread(id: $0.id), title: $0.title, detail: threadDetail($0, now: now),
                                toolTip: "\($0.title) · \($0.project)", state: $0.state, linked: $0.environment != nil))
    }

    var currentRoot: String?
    if case .newThread(let root) = current { currentRoot = root }

    let orderedProjects: [PickerEntry]
    if blank {
        // Fast O(maxPopupProjects) selection without hashing all 120 projects.
        var picked: [PickerEntry] = []
        picked.reserveCapacity(maxPopupProjects)
        func appendUnique(_ entry: PickerEntry) {
            guard picked.count < maxPopupProjects, !picked.contains(where: { $0.root == entry.root }) else { return }
            picked.append(entry)
        }
        for root in [detectedRoot, entries.first?.root, currentRoot].compactMap({ $0 }) {
            if let e = entries.first(where: { $0.root == root }) { appendUnique(e) }
        }
        for e in entries {
            if picked.count >= maxPopupProjects { break }
            appendUnique(e)
        }
        orderedProjects = picked
    } else {
        let priorityRoots = [detectedRoot, entries.first?.root, currentRoot].compactMap { $0 }
        let matched: [PickerEntry]
        if let entryIndex {
            // Re-order ties by priority roots (detected, default, current) matching original order.
            let q = PreparedQuery(query)
            var priorityOrder: [String: Int] = [:]
            for r in priorityRoots where priorityOrder[r] == nil { priorityOrder[r] = priorityOrder.count }
            var hits: [(rank: Int, idx: Int, score: Int)] = []
            for i in 0..<entryIndex.docs.count {
                if let s = scorePrepared(q, doc: entryIndex.docs[i])?.score {
                    let root = entryIndex.items[i].root
                    hits.append((priorityOrder[root] ?? Int.max, i, s))
                }
            }
            hits.sort {
                if $0.score != $1.score { return $0.score > $1.score }
                if $0.rank != $1.rank { return $0.rank < $1.rank }
                return $0.idx < $1.idx
            }
            matched = hits.map { entryIndex.items[$0.idx] }
        } else {
            let first = priorityRoots.compactMap { root in entries.first { $0.root == root } }
            var seen = Set<String>()
            let ordered = (first + entries).filter { seen.insert($0.root).inserted }
            matched = rankedMatches(ordered, query: query) { [$0.name, ($0.root as NSString).lastPathComponent] }
        }
        orderedProjects = matched
    }

    let projectRows = orderedProjects.map {
        PopupRow.item(PopupItem(target: .newThread(root: $0.root), title: $0.name, detail: "", toolTip: $0.toolTip))
    }
    var rows: [PopupRow] = []
    if !threadRows.isEmpty { rows += [.header("Continue a thread")] + threadRows }
    if !projectRows.isEmpty { rows += [.header(projectsHeader(app: app))] + projectRows }
    return (rows.isEmpty ? [.header("No match")] : rows) + [.addFolder]
}

// The indexes of the rows that can be picked.
func itemIndexes(_ rows: [PopupRow]) -> [Int] {
    rows.indices.filter {
        if case .header = rows[$0] { return false }
        return true
    }
}

// The row to select: the current target's, else the first target. The add
// row is never selected for you, so Enter on "No match" adds nothing.
public func popupSelection(_ rows: [PopupRow], current: SendTarget?) -> Int? {
    let targets = itemIndexes(rows).filter { popupTarget(rows, at: $0) != nil }
    return targets.first { current != nil && popupTarget(rows, at: $0) == current } ?? targets.first
}

// Up and Down move between items, skipping headers, and stop at either end.
public func movedSelection(_ rows: [PopupRow], from index: Int?, by delta: Int) -> Int? {
    let items = itemIndexes(rows)
    guard let first = items.first else { return nil }
    guard let i = index, let pos = items.firstIndex(of: i) else { return first }
    return items[min(max(pos + delta, 0), items.count - 1)]
}

public func popupTarget(_ rows: [PopupRow], at index: Int?) -> SendTarget? {
    guard case .target(let t) = popupChoice(rows, at: index) else { return nil }
    return t
}

public func popupChoice(_ rows: [PopupRow], at index: Int?) -> PopupChoice? {
    guard let i = index, rows.indices.contains(i) else { return nil }
    switch rows[i] {
    case .header: return nil
    case .item(let item): return .target(item.target)
    case .addFolder: return .addFolder
    }
}

// After "Add project folder…": the first folder you chose, as the projects
// list it, or nil when you chose none (the target stays as it was).
public func addedFolderTarget(_ added: [String], entries: [PickerEntry]) -> SendTarget? {
    guard let first = added.first.map({ ($0 as NSString).standardizingPath }),
          let entry = entries.first(where: { ($0.root as NSString).standardizingPath == first }) else { return nil }
    return .newThread(root: entry.root)
}

// The folder and thread a send goes to. A thread only reaches the custom
// command; any other target starts in the default folder.
public func sendArguments(_ target: SendTarget, app: Target, defaultRoot: String) -> (cwd: String, thread: String?) {
    switch target {
    case .newThread(let root): return (root, nil)
    case .thread(let id): return (defaultRoot, app.addsToThreads ? id : nil)
    }
}

public enum PopupCommand: Equatable {
    case up, down, pick, close, none
}

// Keys in the popup's search field. Tab and Shift+Tab close it, like Esc.
public func popupCommand(_ selector: String) -> PopupCommand {
    switch selector {
    case "moveUp:": return .up
    case "moveDown:": return .down
    case "insertNewline:": return .pick
    case "cancelOperation:", "insertTab:", "insertBacktab:": return .close
    default: return .none
    }
}

// A click on the chip first takes the keys from the popup, which closes it;
// the same click must not open it again.
public let popupReopenGuardSeconds: TimeInterval = 0.3

public func chipClickToggles(closedAt: Date?, now: Date) -> Bool {
    guard let c = closedAt else { return true }
    return now.timeIntervalSince(c) >= popupReopenGuardSeconds
}

// How long the panel starts on the last thread or project you sent to.
public let lastTargetMinutesKey = "lastTargetMinutes"
public let lastTargetDefaultMinutes = 15
// The gear menu's choices; 0 is off.
public let lastTargetChoices = [0, 5, 15, 30, 60]

// The setting as stored: a number from the gear menu, or a string from a
// launch argument. Negative is off; missing or unreadable is the default.
public func lastTargetMinutes(_ stored: Any?) -> Int {
    var value: Int?
    if let n = stored as? Int { value = n } else if let s = stored as? String { value = Int(s) }
    guard let v = value else { return lastTargetDefaultMinutes }
    return max(v, 0)
}

public func lastTargetLabel(_ minutes: Int) -> String {
    minutes == 0 ? "Off" : "\(minutes) min"
}

// Where the last send went, and when.
public struct LastTarget: Equatable {
    public let target: SendTarget
    public let at: Date

    public init(target: SendTarget, at: Date) {
        self.target = target
        self.at = at
    }
}

// The last target, while it is younger than `minutes` and its thread is still
// open or its project still listed.
public func rememberedTarget(_ last: LastTarget?, minutes: Int, now: Date, threads: [OpenThread],
                             entries: [PickerEntry]) -> SendTarget? {
    guard let last, now.timeIntervalSince(last.at) < Double(minutes * 60) else { return nil }
    switch last.target {
    case .thread(let id): return threads.contains { $0.id == id } ? last.target : nil
    case .newThread(let root): return entries.contains { $0.root == root } ? last.target : nil
    }
}

// The target the panel starts on: what you picked, else the remembered
// target, else the detected project, else the default folder.
public func resolveTarget(picked: SendTarget?, remembered: SendTarget?, detectedRoot: String?,
                          entries: [PickerEntry], defaultRoot: String) -> SendTarget {
    picked ?? remembered ?? .newThread(root: detectedRoot ?? entries.first?.root ?? defaultRoot)
}

// A long thread title, cut with an ellipsis to `chars` characters.
public func cutTitle(_ title: String, to chars: Int = threadTitleChars) -> String {
    title.count > chars ? String(title.prefix(chars - 1)).trimmingCharacters(in: .whitespaces) + "…" : title
}

// The chip at the bottom right of the panel that names where Enter sends.
public struct TargetChip: Equatable {
    public let label: String
    // Blue for an existing thread, grey for a new thread in a project.
    public let toThread: Bool
    public let toolTip: String
}

// A thread's title on the chip, before its project.
public let threadChipTitleChars = 22

// The fewest title characters a thread chip shows: two threads in one
// project stay apart. The hint beside it gives way first.
public let threadChipMinTitleChars = 8

// A thread as the chip names it.
public struct ChipName: Equatable {
    public let title: String
    public let project: String
    public init(title: String, project: String) { self.title = title; self.project = project }
}

// A title cut to about `chars` that still tells it apart from the other
// threads in its project: when a plain cut matches theirs, the start stays
// and the cut jumps to where the titles part ("Fix…total…"), keeping the
// first differing character in view.
public func distinctCut(_ title: String, to chars: Int, siblings: [String] = []) -> String {
    let plain = cutTitle(title, to: chars)
    let clashing = siblings.filter { $0 != title && cutTitle($0, to: chars) == plain }
    guard !clashing.isEmpty, title.count > chars else { return plain }
    // Names made of parts ("service-production-us-east-1-cluster-b") that
    // differ in more than one place keep every differing part.
    if let parts = differingParts(title, clashing: clashing), parts.count <= chars + 8 { return parts }
    let t = Array(title)
    // Where the title first differs from every clashing sibling.
    let split = min(clashing.map { s in zip(t, Array(s)).prefix { $0 == $1 }.count }.reduce(0, max), t.count - 1)
    let room = max(chars - 4, 4)
    var start = split
    while start > 0 && t[start - 1] != " " { start -= 1 }
    // A long word: start inside it, so the difference stays in the window.
    if split - start >= room - 1 { start = max(split - room / 2, 0) }
    if start <= 3 { return plain }
    let rest = String(t[start...])
    let window = rest.count > room
        ? String(rest.prefix(room)).trimmingCharacters(in: .whitespaces) + "…" : rest
    return String(t.prefix(3)) + "…" + window
}

// The first part of a name, then each part that differs from a clashing
// name at the same place (with the part before it when it is short), joined
// by "…". Nil when the name has fewer than three parts or only one differs.
func differingParts(_ name: String, clashing: [String]) -> String? {
    let seps = CharacterSet(charactersIn: "-_./ ")
    func split(_ s: String) -> [String] { s.components(separatedBy: seps) }
    let mine = split(name)
    guard mine.count >= 3 else { return nil }
    let theirs = clashing.map(split)
    var keep = Set<Int>([0])
    var differing = 0
    for (i, part) in mine.enumerated() where i > 0 && theirs.contains(where: { i >= $0.count || $0[i] != part }) {
        differing += 1
        keep.insert(i)
        if part.count < 3 { keep.insert(i - 1) }
    }
    guard differing >= 2 else { return nil }
    // Rebuild with the name's own separators between kept neighbours.
    let chars = Array(name)
    var pieces: [String] = [], current = "", index = 0, lastKept = -2, sepBefore = ""
    var i = 0
    while i <= chars.count {
        if i == chars.count || seps.contains(chars[i].unicodeScalars.first!) {
            if keep.contains(index) {
                if lastKept == index - 1, !pieces.isEmpty { pieces[pieces.count - 1] += sepBefore + current }
                else { pieces.append(current) }
                lastKept = index
            }
            if i < chars.count { sepBefore = String(chars[i]) }
            current = ""; index += 1
        } else {
            current.append(chars[i])
        }
        i += 1
    }
    return pieces.joined(separator: "…")
}

// Project sizes the chip tries, longest first; nil is the whole name.
public let threadChipProjectSteps: [Int?] = [nil, 24, 16, 12]

// Pre-grouped project/sibling lookup: turns thread chip disambiguation from
// O(N^2 * steps) across all 2,000 threads into O(N + k^2) on same-project siblings.
private struct ChipContext {
    let me: ChipName
    let uniqueProjects: [String]
    let titlesByProject: [String: [String]]
    let mySiblings: [String]

    init(me: ChipName, others: [ChipName]) {
        self.me = me
        var byProject: [String: [String]] = [:]
        var projSet = Set<String>()
        var projects: [String] = []
        var mySibs: [String] = []
        for o in others {
            byProject[o.project, default: []].append(o.title)
            if projSet.insert(o.project).inserted { projects.append(o.project) }
            if o.project == me.project && o.title != me.title { mySibs.append(o.title) }
        }
        byProject[me.project, default: []].append(me.title)
        if projSet.insert(me.project).inserted { projects.append(me.project) }
        self.uniqueProjects = projects
        self.titlesByProject = byProject
        self.mySiblings = mySibs
    }

    func matchingProjects(projectChars: Int?) -> (myProj: String, candidates: [String]) {
        guard let pc = projectChars else { return (me.project, [me.project]) }
        let myProj = distinctCut(me.project, to: pc, siblings: uniqueProjects)
        let matching = uniqueProjects.filter { p in
            p == me.project || distinctCut(p, to: pc, siblings: uniqueProjects) == myProj
        }
        return (myProj, matching)
    }

    func label(chars: Int, myProj: String, candidateProjects: [String]) -> String {
        let myTitle = distinctCut(me.title, to: chars, siblings: mySiblings)
        for p in candidateProjects {
            let titles = titlesByProject[p]!
            var checked = Set<String>()
            for t in titles {
                if p == me.project && t == me.title { continue }
                guard checked.insert(t).inserted else { continue }
                let sibs = titles.filter { $0 != t }
                if distinctCut(t, to: chars, siblings: sibs) == myTitle {
                    return "→ \(me.title) \u{00B7} \(me.project)"
                }
            }
        }
        return "→ \(myTitle) \u{00B7} \(myProj)"
    }
}

// The thread chip's label with the title cut to `chars` and the project to
// `projectChars` (nil: whole), each keeping the part that tells it apart.
// `others` are the other open threads: when the label still reads like one
// of theirs at the same sizes, the whole title and project show instead.
public func threadChipLabel(title: String, project: String, chars: Int = threadChipTitleChars,
                            projectChars: Int? = nil, others: [ChipName] = []) -> String {
    let ctx = ChipContext(me: ChipName(title: title, project: project), others: others)
    let (myProj, candidates) = ctx.matchingProjects(projectChars: projectChars)
    return ctx.label(chars: chars, myProj: myProj, candidateProjects: candidates)
}

// The smallest label the chip shows; the footer makes room for it.
public func minThreadChipLabel(title: String, project: String, others: [ChipName] = []) -> String {
    threadChipLabel(title: title, project: project, chars: threadChipMinTitleChars,
                    projectChars: threadChipProjectSteps[threadChipProjectSteps.count - 1], others: others)
}

// A thread chip with less room than its label: the title gives up characters
// first, down to `threadChipMinTitleChars`, then the project; every step keeps
// the characters that tell this thread from the others.
public func fitThreadChipLabel(title: String, project: String, others: [ChipName] = [],
                               maxTitleChars: Int = threadChipTitleChars, fits: (String) -> Bool) -> String {
    let ctx = ChipContext(me: ChipName(title: title, project: project), others: others)
    if let label = distinctLabel(ctx, maxTitleChars: maxTitleChars, fits: fits) { return label }
    let (myProj, candidates) = ctx.matchingProjects(projectChars: threadChipProjectSteps[threadChipProjectSteps.count - 1])
    return ctx.label(chars: threadChipMinTitleChars, myProj: myProj, candidateProjects: candidates)
}

private func distinctLabel(_ ctx: ChipContext, maxTitleChars: Int, fits: (String) -> Bool) -> String? {
    let startChars = max(maxTitleChars, threadChipMinTitleChars)
    for pc in threadChipProjectSteps {
        let (myProj, candidates) = ctx.matchingProjects(projectChars: pc)
        var lastLabel: String?
        for chars in stride(from: startChars, through: threadChipMinTitleChars, by: -1) {
            let label = ctx.label(chars: chars, myProj: myProj, candidateProjects: candidates)
            if label == lastLabel { continue }
            lastLabel = label
            if fits(label) { return label }
        }
    }
    return nil
}

// The longest label that fits and names only this thread, or nil when none
// does: then the destination needs its own row.
public func distinctThreadChipLabel(title: String, project: String, others: [ChipName] = [],
                                    maxTitleChars: Int = threadChipTitleChars,
                                    fits: (String) -> Bool) -> String? {
    let ctx = ChipContext(me: ChipName(title: title, project: project), others: others)
    return distinctLabel(ctx, maxTitleChars: maxTitleChars, fits: fits)
}

// The project read from the window arrives a moment after the panel opens.
// Before you type it may set the target; after, the target you see stays.
public func lateMatchKeepsTarget(hasText: Bool, picked: Bool) -> Bool {
    hasText && !picked
}

public func targetChip(_ target: SendTarget, threads: [OpenThread], entries: [PickerEntry],
                       app: Target = .command) -> TargetChip {
    switch target {
    case .thread(let id):
        guard let t = threads.first(where: { $0.id == id }) else {
            return TargetChip(label: "→ thread", toThread: true, toolTip: "Adds to an open thread (Tab to change)")
        }
        // The project too, so the chip alone says where it goes.
        let others = threads.filter { $0.id != t.id }.map { ChipName(title: $0.title, project: $0.project) }
        let mac = t.environment.map { " on \($0.label)" } ?? ""
        return TargetChip(label: threadChipLabel(title: t.title, project: t.project, others: others), toThread: true,
                          toolTip: "Adds to: \(t.title) · \(t.project)\(mac) (Tab to change)")
    case .newThread(let root):
        let entry = entries.first { $0.root == root }
        let name = entry?.name ?? (root as NSString).lastPathComponent
        let folder = entry?.toolTip ?? (root as NSString).abbreviatingWithTildeInPath
        let action = app == .command ? "New thread in" : "Starts \(app.title) in"
        return TargetChip(label: "+ \(name)", toThread: false, toolTip: "\(action) \(folder) (Tab to change)")
    }
}

// The hint next to the gear; the chip says where Enter sends. A target with
// no project (a chat app, the clipboard) has no chip, so the hint names it.
// With a picker, the hint says what Enter does with the chip's target:
// "↩ new thread", "↩ add to thread", or the CLI it starts.
public func targetHint(hasPicker: Bool, app: Target = .command, target: SendTarget? = nil) -> String {
    let name = app == .command ? "new thread" : app.title
    guard hasPicker else { return "↩ \(name) · esc dismiss" }
    // Short, so the blue chip has room for the thread and its project.
    if case .thread = target { return "↩ add · ⇥ change" }
    return "↩ \(name) · ⇥ change"
}

// The line under the prompt in a reply panel's header: where the reply comes from.
public func replySubtitle(_ target: SendTarget, threads: [OpenThread], entries: [PickerEntry]) -> String {
    switch target {
    case .thread(let id):
        guard let t = threads.first(where: { $0.id == id }) else { return "in an open T3 thread" }
        return "in \(t.title) \u{00B7} \(t.project)"
    case .newThread(let root):
        let name = entries.first { $0.root == root }?.name ?? (root as NSString).lastPathComponent
        return "new T3 thread in \(name)"
    }
}

// How long "✓ Added to" shows before the panel closes.
public let addedNoticeSeconds: TimeInterval = 2

public enum SendOutcome: Equatable {
    // A new thread opens in T3, which is confirmation enough.
    case close
    // Added to an existing thread: show this, then close.
    case notice(String)
    // Show this in red and keep the panel.
    case failure(SendFailure)
}

// Whether a failed send's output says T3 is not running or not reachable.
public func t3Unreachable(output: String) -> Bool {
    let o = output.lowercased()
    return ["not running", "econnrefused", "connection refused", "could not connect", "failed to connect"]
        .contains { o.contains($0) }
}

// What the button next to a failed send's status does.
public enum FailureAction: Equatable {
    case openT3, openAccessibility, copyError

    public var title: String {
        switch self {
        case .openT3: return "Open T3"
        case .openAccessibility: return "Open Settings"
        case .copyError: return "Copy error"
        }
    }
}

public struct SendFailure: Equatable {
    // The status line, in red: what went wrong and that Enter tries again.
    public let message: String
    public let action: FailureAction
}

public let accessibilityFailure = "allow ShotPrompt in Privacy & Security > Accessibility, then press Enter again"

// A failed send in plain words, with the one action that helps. The raw
// output goes in the tooltip and behind Copy error; the prompt and captures stay.
public func sendFailure(output: String, t3Installed: Bool = true) -> SendFailure {
    let retry = " \u{00B7} \u{21A9} retry"
    if output.contains("Model unavailable.") || output.contains("Effort unavailable.") {
        return SendFailure(message: "Refresh models and reselect", action: .copyError)
    }
    if output == accessibilityFailure {
        return SendFailure(message: "Allow ShotPrompt in Accessibility, then \u{21A9}", action: .openAccessibility)
    }
    if t3Unreachable(output: output) && t3Installed {
        return SendFailure(message: "T3 isn\u{2019}t running" + retry, action: .openT3)
    }
    // Short, so "↩ retry" and the button fit beside the target chip.
    if output.hasSuffix(" is not installed") {
        return SendFailure(message: output.replacingOccurrences(of: " is not installed", with: " isn\u{2019}t installed"),
                           action: .copyError)
    }
    if output == "cannot read the screenshot" {
        return SendFailure(message: "Can\u{2019}t read the capture" + retry, action: .copyError)
    }
    if output == "could not open a terminal" {
        return SendFailure(message: "No terminal opened" + retry, action: .copyError)
    }
    return SendFailure(message: "Couldn\u{2019}t send" + retry, action: .copyError)
}

// A thread named for a one-line status: "title · project" whole when short,
// else shortened so it still names only this thread among the open ones.
// `fits` gets the name alone; the caller measures it in place (default: 48 characters).
public func threadName(_ t: OpenThread, threads: [OpenThread],
                       fits: (String) -> Bool = { $0.count <= 48 }) -> String {
    let full = "\(t.title) \u{00B7} \(t.project)"
    if fits(full) { return full }
    let others = threads.filter { $0.id != t.id }.map { ChipName(title: $0.title, project: $0.project) }
    let label = fitThreadChipLabel(title: t.title, project: t.project, others: others,
                                   maxTitleChars: t.title.count) { fits(String($0.dropFirst(2))) }
    return String(label.dropFirst(2))
}

public func sendOutcome(ok: Bool, output: String, target: SendTarget, threads: [OpenThread],
                        t3Installed: Bool = true) -> SendOutcome {
    guard ok else { return .failure(sendFailure(output: output, t3Installed: t3Installed)) }
    guard case .thread(let id) = target else { return .close }
    guard let t = threads.first(where: { $0.id == id }) else { return .notice("✓ Added to thread") }
    return .notice("✓ Added to " + threadName(t, threads: threads))
}
