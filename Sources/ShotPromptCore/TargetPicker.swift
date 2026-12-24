import Foundation

// T3 stores times as ISO 8601 in UTC, usually with milliseconds. Anything
// else (a bare date, an empty string) gives nil.
public func parseT3Date(_ text: String) -> Date? {
    if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) { return date }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: text) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: text)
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

// Lower case with accents dropped, so "Annelie’s" and "annelie" compare equal.
func normalized(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
}

// The names of a thread or project, ready to search. Folding them and splitting
// them into words costs far more than comparing them, so it is done once, when
// the list is read, and not again at each key.
struct SearchText: Equatable, ExpressibleByArrayLiteral {
    private enum Letters {
        // Nearly every name: ASCII bytes compare many times faster than Characters.
        case ascii([UInt8], words: [[UInt8]])
        case any(String, words: [[Character]])
    }
    private let fields: [String]
    private let letters: Letters

    init(arrayLiteral fields: String...) { self.init(fields) }

    init(_ fields: [String]) {
        self.fields = fields
        var text = fields.joined(separator: "\n")
        if !text.utf8.allSatisfy({ $0 < 0x80 }) { text = normalized(text) }
        if text.utf8.allSatisfy({ $0 < 0x80 }) {
            let bytes = text.utf8.map { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) ? $0 + 32 : $0 }
            letters = .ascii(bytes, words: bytes.split {
                !(UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) && !(UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
            }.map(Array.init))
        } else {
            letters = .any(text, words: text.split { !$0.isLetter && !$0.isNumber }.map(Array.init))
        }
    }

    static func == (a: SearchText, b: SearchText) -> Bool { a.fields == b.fields }

    func score(_ term: SearchTerm) -> Int? {
        switch letters {
        case .ascii(let text, let words):
            return termScore(term.bytes, words: words, inText: memmem(text, text.count, term.bytes, term.bytes.count) != nil)
        case .any(let text, let words):
            return termScore(term.letters, words: words, inText: text.contains(term.text))
        }
    }
}

// One typed word, ready to compare.
struct SearchTerm {
    let text: String
    let letters: [Character]
    // For ASCII names, which hold no 0xFF: it stands for every other letter.
    let bytes: [UInt8]

    init(_ text: String) {
        self.text = text
        letters = Array(text)
        bytes = letters.map { $0.asciiValue ?? 0xFF }
    }

    static func all(in query: String) -> [SearchTerm] {
        normalized(query).split(whereSeparator: \.isWhitespace).map { SearchTerm(String($0)) }
    }
}

// Whether `term` starts `word` but for one typo: a letter too many, missing or
// wrong, or two neighbours swapped. It can only be where the two first differ.
func startsWithTypo<Letter: Equatable>(_ term: [Letter], _ word: [Letter]) -> Bool {
    var i = 0
    while i < term.count, i < word.count, term[i] == word[i] { i += 1 }
    // The rest of the term from `t`, against as much of the word from `w`.
    func rest(_ t: Int, _ w: Int) -> Bool {
        let n = term.count - t
        return n <= word.count - w && (0..<max(n, 0)).allSatisfy { term[t + $0] == word[w + $0] }
    }
    return rest(i + 1, i) || rest(i, i + 1) || rest(i + 1, i + 1)
        || i + 1 < term.count && i + 1 < word.count && term[i] == word[i + 1] && term[i + 1] == word[i] && rest(i + 2, i + 2)
}

// Whether `term` is `word`'s first letter followed by more of its letters in order: "rvw" in "review".
func isWordSubsequence<Letter: Equatable>(_ term: [Letter], of word: [Letter]) -> Bool {
    guard term.first == word.first else { return false }
    var i = 1
    for c in word.dropFirst() where i < term.count && c == term[i] { i += 1 }
    return i >= term.count
}

// How well one typed word matches, best first: the start of a word (100),
// anywhere (70), one typo in a word's start (40, for 4+ letters), a word's
// letters in order or the first letters of words in a row (30). nil: no match.
func termScore<Letter: Equatable>(_ term: [Letter], words: [[Letter]], inText: @autoclosure () -> Bool) -> Int? {
    if words.contains(where: { $0.starts(with: term) }) { return 100 }
    if inText() { return directScore }
    if term.count >= 4, words.contains(where: { startsWithTypo(term, $0) }) { return 40 }
    if term.count >= 2 {
        if words.contains(where: { isWordSubsequence(term, of: $0) }) { return 30 }
        if words.count >= term.count, (0...words.count - term.count).contains(where: { start in
            term.indices.allSatisfy { words[start + $0][0] == term[$0] }
        }) { return 30 }
    }
    return nil
}

// The least score of a word that is in the name as typed.
let directScore = 70

// How well the query matches, higher is better, or nil when a typed word
// matches nothing. Words match in any order and in any field, ignoring case
// and accents. An empty query matches everything with 0. `direct`: every word
// is in the names as typed.
func fuzzyScore(_ terms: [SearchTerm], _ text: SearchText) -> (total: Int, direct: Bool)? {
    var total = 0, direct = true
    for term in terms {
        guard let score = text.score(term) else { return nil }
        total += score
        direct = direct && score >= directScore
    }
    return (total, direct)
}

public func fuzzyScore(_ query: String, fields: [String]) -> Int? {
    fuzzyScore(SearchTerm.all(in: query), SearchText(fields))?.total
}

public func matchesQuery(_ query: String, fields: [String]) -> Bool {
    fuzzyScore(query, fields: fields) != nil
}

// The items that match the query, best match first; equal scores keep their order.
func rankedMatches<T>(_ items: [T], query: String, text: (T) -> SearchText) -> [T] {
    ranking(items, query: query, text: text).map { items[$0.index] }
}

private func ranking<T>(_ items: [T], query: String,
                        text: (T) -> SearchText) -> [(index: Int, score: (total: Int, direct: Bool))] {
    let terms = SearchTerm.all(in: query)
    return items.indices
        .compactMap { i in fuzzyScore(terms, text(items[i])).map { (i, $0) } }
        .sorted { $0.1.total != $1.1.total ? $0.1.total > $1.1.total : $0.0 < $1.0 }
}

// Whether every typed word is in the thread's title or project as typed.
private func directMatch(_ query: String) -> (OpenThread) -> Bool {
    let terms = SearchTerm.all(in: query)
    return { fuzzyScore(terms, $0.search)?.direct ?? false }
}

// Keep T3 message hits even if no word appears in the title. Prefer direct
// title matches to message hits, and both to typo-only matches.
public func localSearchResults(query: String, catalog: [OpenThread], ids: [String]) -> [OpenThread] {
    let titles = ranking(catalog, query: query, text: \.search)
    var messages: [OpenThread] = []
    if !ids.isEmpty {
        let lookup = Dictionary(catalog.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        messages = ids.compactMap { lookup[$0] }
    }
    var seen = Set<String>()
    return (titles.filter(\.score.direct).map { catalog[$0.index] } + messages + titles.map { catalog[$0.index] })
        .filter { seen.insert($0.id).inserted }
}

// Whether the first local match is still the first once T3's message hits and
// the other Macs' threads join, so Return may pick it before they come. Both
// go below a name that holds every typed word (localSearchResults and
// combinedSearchResults); any other match they may push down.
public func firstMatchStays(_ local: [OpenThread], query: String) -> Bool {
    local.first.map(directMatch(query)) ?? false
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
    let matches = directMatch(query)
    var direct: [OpenThread] = [], other: [OpenThread] = []
    for row in results {
        if matches(row) { direct.append(row) } else { other.append(row) }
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
                      results: [OpenThread]? = nil) -> [PopupRow] {
    let blank = query.allSatisfy(\.isWhitespace)
    var shownThreads = results ?? (blank ? threads : rankedMatches(threads, query: query, text: \.search))
    if blank, case .thread(let id) = current,
       let index = shownThreads.firstIndex(where: { $0.id == id }), index >= maxThreads {
        shownThreads.insert(shownThreads.remove(at: index), at: 0)
    }
    let threadRows = shownThreads.prefix(blank ? maxThreads : 50).map {
        PopupRow.item(PopupItem(target: .thread(id: $0.id), title: $0.title, detail: threadDetail($0, now: now),
                                toolTip: "\($0.title) · \($0.project)", state: $0.state, linked: $0.environment != nil))
    }
    var currentRoot: String?
    if case .newThread(let root) = current { currentRoot = root }
    let first = [detectedRoot, entries.first?.root, currentRoot].compactMap { root in
        entries.first { $0.root == root }
    }
    var seen = Set<String>()
    var ordered = (first + entries).filter { seen.insert($0.root).inserted }
    if blank {
        ordered = Array(ordered.prefix(maxPopupProjects))
    } else {
        ordered = rankedMatches(ordered, query: query, text: \.search)
    }
    let projectRows = ordered.map {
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
    return distinctCut(title, to: chars, plain: plain,
                       clashing: siblings.filter { $0 != title && cutTitle($0, to: chars) == plain })
}

private func distinctCut(_ title: String, to chars: Int, plain: String, clashing: [String]) -> String {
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

// Short labels that each name only one thread. The names are grouped once, so
// a label is not compared with every other name at every size it is tried in.
private final class ChipLabels {
    private struct Cut: Hashable {
        // The titles of this project; nil: the projects' own names.
        let project: String?
        let chars: Int
    }
    private let titles: [String: [String]]
    // The names that read the same cut to a size, by that cut.
    private var alike: [Cut: [String: [String]]] = [:]

    init(_ names: [ChipName]) {
        titles = Dictionary(grouping: names, by: \.project).mapValues { $0.map(\.title) }
    }

    // Only for names given to init, so each is in its own group.
    private func cut(_ name: String, to chars: Int, project: String?) -> String {
        let key = Cut(project: project, chars: chars)
        if alike[key] == nil {
            let names = project.map { titles[$0]! } ?? Array(titles.keys)
            alike[key] = Dictionary(grouping: names) { cutTitle($0, to: chars) }
        }
        let plain = cutTitle(name, to: chars)
        return distinctCut(name, to: chars, plain: plain, clashing: alike[key]![plain]!.filter { $0 != name })
    }

    private func ending(_ project: String, _ chars: Int?) -> String {
        " \u{00B7} " + (chars.map { cut(project, to: $0, project: nil) } ?? project)
    }

    func label(_ n: ChipName, chars: Int, projectChars: Int?) -> String {
        "→ " + cut(n.title, to: chars, project: n.project) + ending(n.project, projectChars)
    }

    // Whether another thread's label reads the same at these sizes.
    func isTaken(_ label: String, by me: ChipName, chars: Int, projectChars: Int?) -> Bool {
        titles.contains { project, titles in
            label.hasSuffix(ending(project, projectChars)) && titles.contains {
                let other = ChipName(title: $0, project: project)
                return other != me && self.label(other, chars: chars, projectChars: projectChars) == label
            }
        }
    }
}

// The thread chip's label with the title cut to `chars` and the project to
// `projectChars` (nil: whole), each keeping the part that tells it apart.
// `others` are the other open threads: when the label still reads like one
// of theirs at the same sizes, the whole title and project show instead.
public func threadChipLabel(title: String, project: String, chars: Int = threadChipTitleChars,
                            projectChars: Int? = nil, others: [ChipName] = []) -> String {
    let me = ChipName(title: title, project: project)
    let labels = ChipLabels(others + [me])
    let label = labels.label(me, chars: chars, projectChars: projectChars)
    return labels.isTaken(label, by: me, chars: chars, projectChars: projectChars) ? "→ \(title) \u{00B7} \(project)" : label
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
    distinctThreadChipLabel(title: title, project: project, others: others, maxTitleChars: maxTitleChars, fits: fits)
        ?? minThreadChipLabel(title: title, project: project, others: others)
}

// The longest label that fits and names only this thread, or nil when none
// does: then the destination needs its own row.
public func distinctThreadChipLabel(title: String, project: String, others: [ChipName] = [],
                                    maxTitleChars: Int = threadChipTitleChars,
                                    fits: (String) -> Bool) -> String? {
    let me = ChipName(title: title, project: project)
    let labels = ChipLabels(others + [me])
    let whole = "→ \(title) \u{00B7} \(project)"
    let wholeFits = fits(whole)
    for pc in threadChipProjectSteps {
        for chars in stride(from: max(maxTitleChars, threadChipMinTitleChars), through: threadChipMinTitleChars, by: -1) {
            let label = labels.label(me, chars: chars, projectChars: pc)
            let labelFits = label == whole ? wholeFits : fits(label)
            guard labelFits || wholeFits else { continue }
            if labels.isTaken(label, by: me, chars: chars, projectChars: pc) {
                if wholeFits { return whole }
            } else if labelFits { return label }
        }
    }
    return nil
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
