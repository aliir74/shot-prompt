import Foundation

// A reply's markdown, cut into the blocks the panel draws. The grammar is
// small and pinned (see the plan); anything else stays paragraph text as written.
public enum MarkdownBlock: Equatable {
    case paragraph(String)
    case heading(level: Int, text: String)
    case listItem(marker: String, depth: Int, text: String)
    case code(language: String, text: String)
    case quote(String)
    // A follow-up you sent, shown between two replies.
    case prompt(String)
    // An earlier reply as one line you click to open or close: its turn and
    // first line. An open one has the reply's blocks after it.
    case fold(turn: Int, summary: String, open: Bool)
}

// The language after an opening fence (``` after optional spaces), else nil.
// More backticks later on the line make it inline code, not a fence.
private func fenceLanguage(_ line: String) -> String? {
    let rest = line.drop { $0 == " " }
    guard rest.hasPrefix("```") else { return nil }
    let info = rest.drop { $0 == "`" }
    guard !info.contains("```") else { return nil }
    return String(info.prefix { $0 != " " })
}

// A closing fence: three or more backticks, with only spaces around them.
private func closesFence(_ line: String) -> Bool {
    let rest = line.drop { $0 == " " }
    return rest.hasPrefix("```") && rest.drop { $0 == "`" }.allSatisfy { $0 == " " }
}

// One to six #, then a space.
private func heading(_ line: String) -> MarkdownBlock? {
    let level = line.prefix { $0 == "#" }.count
    guard (1...6).contains(level), line.dropFirst(level).first == " " else { return nil }
    return .heading(level: level, text: line.dropFirst(level + 1).trimmingCharacters(in: .whitespaces))
}

// Optional spaces (two per level), then -, *, + or digits with . or ), then a space.
private func listItem(_ line: String) -> MarkdownBlock? {
    let spaces = line.prefix { $0 == " " }.count
    let rest = line.dropFirst(spaces)
    let digits = rest.prefix { $0.isASCII && $0.isNumber }
    let after = rest.dropFirst(max(digits.count, 1))
    let bullet = digits.isEmpty && rest.first.map("-*+".contains) == true
    let numbered = !digits.isEmpty && after.first.map(".)".contains) == true
    let body = numbered ? after.dropFirst() : after
    guard bullet || numbered, body.first == " " else { return nil }
    return .listItem(
        marker: bullet ? "•" : digits + ".", depth: spaces / 2,
        text: body.trimmingCharacters(in: .whitespaces))
}

// Inside a paragraph, a numbered line starts a list only from 1 (CommonMark),
// so a wrapped line that begins "2026. " stays text. A bullet always does.
private func startsList(_ item: MarkdownBlock, after open: MarkdownBlock?) -> Bool {
    guard case .paragraph? = open, case .listItem(let marker, _, _) = item else { return true }
    return marker == "•" || marker == "1."
}

public func markdownBlocks(_ text: String) -> [MarkdownBlock] {
    var blocks: [MarkdownBlock] = []
    // The paragraph, quote or list item still taking lines.
    var open: MarkdownBlock?
    // An open code block: its language and lines.
    var code: (language: String, lines: [String])?
    func close() {
        if let b = open { blocks.append(b) }
        open = nil
    }
    for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
        if let c = code {
            let closes = closesFence(line)
            if closes { blocks.append(.code(language: c.language, text: c.lines.joined(separator: "\n"))) }
            code = closes ? nil : (c.language, c.lines + [line])
            continue
        }
        if let language = fenceLanguage(line) {
            close()
            code = (language, [])
        } else if line.trimmingCharacters(in: .whitespaces).isEmpty {
            close()
        } else if let h = heading(line) {
            close()
            blocks.append(h)
        } else if line.hasPrefix(">") {
            let body = line.dropFirst()
            let quoted = String(body.hasPrefix(" ") ? body.dropFirst() : body)
            if case .quote(let q)? = open {
                open = .quote(q + "\n" + quoted)
            } else {
                close()
                open = .quote(quoted)
            }
        } else if let item = listItem(line), startsList(item, after: open) {
            close()
            open = item
        } else if case .listItem(let marker, let depth, let t)? = open {
            open = .listItem(marker: marker, depth: depth, text: t + " " + line.trimmingCharacters(in: .whitespaces))
        } else if case .paragraph(let p)? = open {
            open = .paragraph(p + "\n" + line)
        } else {
            close()
            open = .paragraph(line)
        }
    }
    // A block never closed runs to the end: the reply is still arriving.
    if let c = code { blocks.append(.code(language: c.language, text: c.lines.joined(separator: "\n"))) }
    close()
    return blocks
}

// A run of text with one style.
public struct InlineSpan: Equatable {
    public let text: String
    public let bold: Bool
    public let italic: Bool
    public let code: Bool
}

// Bold, italic and code inside one block, from Foundation's markdown parser.
// A link reads as `text (address)`, since the panel's text is not clickable.
public func inlineSpans(_ text: String) -> [InlineSpan] {
    var parsed = AttributedString(text)
    let options = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .inlineOnlyPreservingWhitespace,
        failurePolicy: .returnPartiallyParsedIfPossible)
    if let p = try? AttributedString(markdown: text, options: options) { parsed = p }
    let runs = Array(parsed.runs)
    var spans: [InlineSpan] = []
    var linkText = ""
    for (i, run) in runs.enumerated() {
        let intent = run.inlinePresentationIntent ?? []
        let piece = String(parsed[run.range].characters)
        spans.append(
            InlineSpan(
                text: piece, bold: intent.contains(.stronglyEmphasized),
                italic: intent.contains(.emphasized), code: intent.contains(.code)))
        guard let link = run.link else { continue }
        linkText += piece
        let lastOfLink = i == runs.count - 1 || runs[i + 1].link != link
        // The address once, after the link's last run, unless the text already is it.
        if lastOfLink && linkText != link.absoluteString {
            spans.append(InlineSpan(text: " (\(link.absoluteString))", bold: false, italic: false, code: false))
        }
        if lastOfLink { linkText = "" }
    }
    // Neighbours with the same style become one span.
    var merged: [InlineSpan] = []
    for span in spans where !span.text.isEmpty {
        if let last = merged.last, (last.bold, last.italic, last.code) == (span.bold, span.italic, span.code) {
            merged[merged.count - 1] = InlineSpan(
                text: last.text + span.text, bold: span.bold, italic: span.italic, code: span.code)
        } else {
            merged.append(span)
        }
    }
    return merged
}

// What a block's own copy button copies, or nil when it has none.
public func copyText(_ block: MarkdownBlock) -> String? {
    switch block {
    case .code(_, let text), .quote(let text): return text
    default: return nil
    }
}

// One send and its reply's markdown.
public struct MirrorTurn: Equatable {
    public let prompt: String
    public let markdown: String

    public init(prompt: String, markdown: String) {
        self.prompt = prompt
        self.markdown = markdown
    }
}

// Every turn's blocks, earliest first. The first prompt is in the panel's
// header, so only later turns get a prompt block. Every reply but the last
// folds to one line, so the latest reply is not lost under the long first
// one; the turns in `open` show in full under their line.
public func mirrorBlocks(_ turns: [MirrorTurn], open: Set<Int> = []) -> [MarkdownBlock] {
    turns.enumerated().flatMap { i, turn -> [MarkdownBlock] in
        let blocks = markdownBlocks(turn.markdown)
        let head: [MarkdownBlock] = i == 0 ? [] : [.prompt(turn.prompt)]
        guard i < turns.count - 1, !blocks.isEmpty else { return head + blocks }
        let isOpen = open.contains(i)
        return head + [.fold(turn: i, summary: foldSummary(blocks), open: isOpen)] + (isOpen ? blocks : [])
    }
}

// A folded reply's line: its first block as plain text, on one line.
public func foldSummary(_ blocks: [MarkdownBlock]) -> String {
    let text: String
    switch blocks.first {
    case .paragraph(let t)?, .heading(_, let t)?, .quote(let t)?, .listItem(_, _, let t)?:
        text = inlineSpans(t).map(\.text).joined()
    case .code(_, let t)?: text = t
    case .prompt(let t)?: text = t
    case .fold(_, let t, _)?: text = t
    case nil: text = ""
    }
    return text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }.joined(separator: " ")
}

// The first index where the two lists differ, else the shorter one's count:
// the panel redraws from there.
public func firstChange(_ old: [MarkdownBlock], _ new: [MarkdownBlock]) -> Int {
    zip(old, new).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(old.count, new.count)
}
