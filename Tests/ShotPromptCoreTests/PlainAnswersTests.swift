import XCTest
@testable import ShotPromptCore

// The picker's search and its chip labels as first written: plain, and too
// slow to run at each key. The fast ones must give the same answers.
private enum Plain {
    // Edits (insert, delete, change, swap two neighbours) between two short strings.
    static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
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

    static func startsWithTypo(_ t: [Character], _ word: [Character]) -> Bool {
        (t.count - 1...t.count + 1).contains { n in n <= word.count && editDistance(t, Array(word.prefix(n))) <= 1 }
    }

    static func termScore(_ term: String, text: String, words: [[Character]]) -> Int? {
        let t = Array(term)
        if words.contains(where: { $0.starts(with: t) }) { return 100 }
        if text.contains(term) { return 70 }
        if t.count >= 4, words.contains(where: { startsWithTypo(t, $0) }) { return 40 }
        if t.count >= 2 {
            if words.contains(where: { word in
                guard let first = t.first, word.first == first else { return false }
                var rest = t.dropFirst()
                for c in word.dropFirst() where c == rest.first { rest = rest.dropFirst() }
                return rest.isEmpty
            }) { return 30 }
            let initials = words.compactMap(\.first)
            if initials.count >= t.count, (0...initials.count - t.count).contains(where: {
                Array(initials[$0..<$0 + t.count]) == t
            }) { return 30 }
        }
        return nil
    }

    static func fuzzyScore(_ query: String, fields: [String]) -> Int? {
        let text = normalized(fields.joined(separator: "\n"))
        let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(Array.init)
        var total = 0
        for term in normalized(query).split(whereSeparator: \.isWhitespace) {
            guard let s = termScore(String(term), text: text, words: words) else { return nil }
            total += s
        }
        return total
    }

    static func localSearchResults(query: String, catalog: [OpenThread], ids: [String]) -> [OpenThread] {
        let lookup = Dictionary(catalog.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let titles = catalog.enumerated()
            .compactMap { i, t in fuzzyScore(query, fields: [t.title, t.project]).map { (i, $0, t) } }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }.map(\.2)
        let terms = normalized(query).split(whereSeparator: \.isWhitespace)
        let direct = titles.filter { t in
            let text = normalized(t.title + "\n" + t.project)
            return terms.allSatisfy { text.contains($0) }
        }
        var seen = Set<String>()
        return (direct + ids.compactMap { lookup[$0] } + titles).filter { seen.insert($0.id).inserted }
    }

    static func shortChipLabel(_ n: ChipName, chars: Int, projectChars: Int?, all: [ChipName]) -> String {
        let siblings = all.filter { $0.project == n.project && $0 != n }.map(\.title)
        let projects = Array(Set(all.map(\.project)))
        let project = projectChars.map { distinctCut(n.project, to: $0, siblings: projects) } ?? n.project
        return "→ \(distinctCut(n.title, to: chars, siblings: siblings)) \u{00B7} \(project)"
    }

    static func threadChipLabel(_ me: ChipName, chars: Int, projectChars: Int?, others: [ChipName]) -> String {
        let all = others + [me]
        let label = shortChipLabel(me, chars: chars, projectChars: projectChars, all: all)
        let clash = others.contains {
            $0 != me && shortChipLabel($0, chars: chars, projectChars: projectChars, all: all) == label
        }
        return clash ? "→ \(me.title) \u{00B7} \(me.project)" : label
    }

    static func distinctThreadChipLabel(_ me: ChipName, others: [ChipName], maxTitleChars: Int, fits: (String) -> Bool) -> String? {
        for pc in threadChipProjectSteps {
            for chars in stride(from: max(maxTitleChars, threadChipMinTitleChars), through: threadChipMinTitleChars, by: -1) {
                let label = threadChipLabel(me, chars: chars, projectChars: pc, others: others)
                if fits(label) { return label }
            }
        }
        return nil
    }
}

// The same "random" data at each run.
private struct Dice: RandomNumberGenerator {
    var state: UInt64 = 20260601
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state ^ (state >> 29)
    }
}

final class PlainAnswersTests: XCTestCase {
    private var dice = Dice()

    // Words of few letters, so near misses are common, in several scripts and with accents.
    private func word(_ letters: String, _ length: ClosedRange<Int> = 1...7) -> String {
        let letters = Array(letters)
        return String((0..<Int.random(in: length, using: &dice)).map { _ in letters.randomElement(using: &dice)! })
    }

    private func name() -> String {
        let alphabet = ["abc", "abc", "abC1", "aé-b", "سلام", "ab’…", "日本", "a\u{301}bß", "👩‍💻ab"].randomElement(using: &dice)!
        return (0..<Int.random(in: 0...5, using: &dice)).map { _ in word(alphabet) }
            .joined(separator: [" ", " ", "-", "\r\n", " · ", "  "].randomElement(using: &dice)!)
    }

    private func query(for fields: [String]) -> String {
        // Often a piece of the name with a typo, else anything.
        let words = fields.joined(separator: " ").split(separator: " ").map(String.init)
        guard Bool.random(using: &dice), var letters = words.randomElement(using: &dice).map(Array.init), !letters.isEmpty else {
            return (0..<Int.random(in: 0...2, using: &dice)).map { _ in word(["abc", "aBé", "لاس", "a’b"].randomElement(using: &dice)!) }
                .joined(separator: " ")
        }
        let i = letters.indices.randomElement(using: &dice)!
        switch Int.random(in: 0...3, using: &dice) {
        case 0: letters.remove(at: i)
        case 1: letters.insert("b", at: i)
        case 2: letters.swapAt(i, max(i - 1, 0))
        default: letters = Array(letters.prefix(i + 1))
        }
        return String(letters)
    }

    func testSearchScores() {
        var kinds: [Int?: Int] = [:]
        for _ in 0..<4000 {
            let fields = [name(), name()], q = query(for: fields)
            let expected = Plain.fuzzyScore(q, fields: fields)
            XCTAssertEqual(fuzzyScore(q, fields: fields), expected, "\(q.debugDescription) in \(fields)")
            XCTAssertEqual(matchesQuery(q, fields: fields), expected != nil)
            kinds[expected, default: 0] += 1
        }
        for score in [nil, 0, 30, 40, 70, 100] as [Int?] {
            XCTAssertGreaterThan(kinds[score, default: 0], 20, "the data should score \(score as Any) often enough")
        }
    }

    func testTypos() {
        XCTAssertEqual(Plain.editDistance([], Array("abc")), 3)
        XCTAssertEqual(Plain.editDistance(Array("urgnet"), Array("urgent")), 1, "a swap is one edit")
        XCTAssertEqual(Plain.editDistance(Array("kitten"), Array("sitting")), 3)
        for _ in 0..<4000 {
            let term = Array(word("ab", 4...7)), other = Array(word("ab", 1...9))
            XCTAssertEqual(startsWithTypo(term, other), Plain.startsWithTypo(term, other), "\(String(term)) \(String(other))")
        }
    }

    func testASCIIFoldsTheShortWay() {
        for code in UInt8(0)..<128 {
            let text = String(UnicodeScalar(code))
            XCTAssertEqual(normalized(text), ("A"..."Z").contains(text) ? String(UnicodeScalar(code + 32)) : text)
        }
    }

    func testSearchResults() {
        for _ in 0..<150 {
            let catalog = (0..<30).map { i in OpenThread(id: "\(i % 25)", title: name(), project: name()) }
            let q = query(for: catalog.map(\.title)), ids = (0..<3).map { _ in "\(Int.random(in: 0...40, using: &dice))" }
            XCTAssertEqual(localSearchResults(query: q, catalog: catalog, ids: ids),
                           Plain.localSearchResults(query: q, catalog: catalog, ids: ids), q)
        }
    }

    // Return may pick the first match while T3 still searches: nothing that comes later takes its place.
    func testFirstMatchStays() {
        var stayed = 0
        for _ in 0..<400 {
            let mac = LinkedEnvironment(id: "peer", label: "Home")
            let catalog = (0..<20).map { i in OpenThread(id: "\(i)", title: name(), project: name(), environment: i > 17 ? mac : nil) }
            let q = query(for: catalog.map(\.title)), ids = (0..<4).map { _ in "\(Int.random(in: 0..<20, using: &dice))" }
            let remote = (16..<22).map { i in OpenThread(id: "\(i)", title: name(), project: name(), environment: mac) }.shuffled(using: &dice)
            let first = localSearchResults(query: q, catalog: catalog, ids: [])
            guard firstMatchStays(first, query: q) else { continue }
            stayed += 1
            let local = Array(localSearchResults(query: q, catalog: catalog, ids: ids).prefix(50))
            XCTAssertEqual(combinedSearchResults(local: local, remote: remote, query: q).first?.id, first[0].id, q)
        }
        XCTAssertGreaterThan(stayed, 50)
        let typo = [OpenThread(id: "1", title: "Review", project: "app")]
        XCTAssertFalse(firstMatchStays(typo, query: "reveiw"), "a message hit goes above a typo")
        XCTAssertFalse(firstMatchStays([], query: "review"))
    }

    func testChipLabels() {
        let starts = ["Fix the checkout total", "Fix the checkout badge", "service-production-us-east", "Fix"]
        func title() -> String {
            starts.randomElement(using: &dice)! + ["", " ", "-", " · "].randomElement(using: &dice)! + word("abé ", 0...12)
        }
        var results = (none: 0, whole: 0, short: 0)
        for _ in 0..<120 {
            let projects = (0..<4).map { _ in title() }
            let names = (0..<14).map { _ in ChipName(title: title(), project: projects.randomElement(using: &dice)!) }
            let me = names[0], others = Array(names.dropFirst())
            for (chars, projectChars) in [(22, nil), (12, 16), (8, 12)] as [(Int, Int?)] {
                XCTAssertEqual(threadChipLabel(title: me.title, project: me.project, chars: chars, projectChars: projectChars, others: others),
                               Plain.threadChipLabel(me, chars: chars, projectChars: projectChars, others: others))
            }
            // An "i" is narrower than an "m", so a shorter label can be the wider one.
            let room = Int.random(in: 60...420, using: &dice)
            let fits = { (label: String) in label.reduce(0) { $0 + ("il -·".contains($1) ? 4 : $1 == "…" ? 12 : 8) } <= room }
            let most = [22, me.title.count].randomElement(using: &dice)!
            let expected = Plain.distinctThreadChipLabel(me, others: others, maxTitleChars: most, fits: fits)
            XCTAssertEqual(distinctThreadChipLabel(title: me.title, project: me.project, others: others, maxTitleChars: most, fits: fits),
                           expected)
            if expected == nil { results.none += 1 } else if expected!.contains("…") { results.short += 1 } else { results.whole += 1 }
        }
        XCTAssertGreaterThan(min(results.none, results.whole, results.short), 5, "the data should give each kind of label: \(results)")
    }

    // Names that repeat a word can read the same when cut: then the whole name shows, if there is room.
    func testChipLabelsThatReadTheSame() {
        let names = ["badge badge badge badge badge", "badge badge badge badge", "badge badge badge badge checkout badge"]
            .map { ChipName(title: $0, project: "app") }
        let me = names[0], others = Array(names.dropFirst()), whole = "→ \(me.title) \u{00B7} app"
        XCTAssertEqual(Plain.threadChipLabel(me, chars: 22, projectChars: nil, others: others), whole)
        XCTAssertEqual(threadChipLabel(title: me.title, project: "app", chars: 22, others: others), whole)
        for room in 0...whole.count {
            let fits = { (label: String) in label.count <= room }
            XCTAssertEqual(distinctThreadChipLabel(title: me.title, project: "app", others: others, maxTitleChars: 22, fits: fits),
                           Plain.distinctThreadChipLabel(me, others: others, maxTitleChars: 22, fits: fits), "\(room)")
        }
        XCTAssertEqual(distinctThreadChipLabel(title: me.title, project: "app", others: others, maxTitleChars: 22) { _ in true }, whole)
    }
}
