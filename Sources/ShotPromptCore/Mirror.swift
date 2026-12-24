import Foundation
import SQLite3

// After a send to T3 Code, the panel can stay open and show the thread's reply
// as it arrives. Everything that decides how lives here; main.swift only draws.

// The UserDefaults key of "Show T3's reply in the panel".
public let mirrorRepliesKey = "mirrorReplies"

// The setting is on unless it was turned off.
public func mirrorRepliesSetting(_ stored: Any?) -> Bool {
    settingFlag(stored) ?? true
}

// Whether this send shows its reply: only the Custom command (T3 Code) target
// can, and Shift+Enter inverts the setting for one send, follow-ups included.
public func mirrorsReply(setting: Bool, shift: Bool, app: Target) -> Bool {
    app == .command && setting != shift
}

// A T3 thread's address, as t3-dispatch prints it:
// http://127.0.0.1:3773/<environment id>/<thread id>.
public struct ThreadLink: Equatable {
    public let id: String
    public let url: URL
}

// Only a link to this Mac is a thread; a GitHub or other web address that
// the dispatcher prints is never taken for one.
public let threadLinkHosts: Set<String> = ["127.0.0.1", "localhost"]

// The last line of the output that is a thread link. stdout and stderr come
// merged, so later lines that are not links are skipped.
public func threadLink(dispatchOutput: String) -> ThreadLink? {
    for line in dispatchOutput.split(separator: "\n").reversed() {
        guard let url = URL(string: line.trimmingCharacters(in: .whitespaces)),
              ["http", "https"].contains(url.scheme ?? ""), threadLinkHosts.contains(url.host ?? "") else { continue }
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if parts.count == 2 { return ThreadLink(id: parts[1], url: url) }
    }
    return nil
}

// Where the panel follows the reply: the thread and, when known, its link.
public struct MirrorStart: Equatable {
    public let threadID: String
    public let url: URL?
}

// What a finished send mirrors, or nil to close the panel as before. An open
// thread's id is the target's; its link is used only when it names that same
// thread. A new thread's id and link both come from the output.
public func mirrorStart(ok: Bool, output: String, target: SendTarget, mirrors: Bool) -> MirrorStart? {
    guard ok, mirrors else { return nil }
    let link = threadLink(dispatchOutput: output)
    switch target {
    case .thread(let id):
        return MirrorStart(threadID: id, url: link?.id == id ? link?.url : nil)
    case .newThread:
        return link.map { MirrorStart(threadID: $0.id, url: $0.url) }
    }
}

// How often the panel reads T3's database while a reply arrives. A read
// takes about 2 ms, so a reply shows within a tenth of a second.
public let mirrorPollSeconds: TimeInterval = 0.1
// How far before the send the anchor message may be stamped (clock skew).
public let mirrorSkewSeconds: TimeInterval = 2
// After this long without the sent message in T3, the status line says so.
public let mirrorMissingSeconds: TimeInterval = 20

// A time in the shape T3 stores (2026-11-30T18:03:23.500Z, UTC), so the
// strings compare in time order.
public func t3Timestamp(_ date: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    f.timeZone = TimeZone(identifier: "UTC")
    return f.string(from: date)
}

// The earliest time the send's own message can carry.
public func mirrorSince(sendStarted: Date) -> String {
    t3Timestamp(sendStarted - mirrorSkewSeconds)
}

// One row of a run, in order: its type, its status, the text the panel can
// use (an assistant message's text, an error's message, a tool call's title,
// command or file, else empty) and its place in the run.
public struct ReplyItem: Equatable {
    public let type: String
    public let status: String
    public let text: String
    public let ordinal: Int

    public init(type: String, status: String, text: String, ordinal: Int = 0) {
        self.type = type
        self.status = status
        self.text = text
        self.ordinal = ordinal
    }
}

// The user message a send made: its id and its time as T3 stores it.
public struct ReplyAnchor: Equatable {
    public let id: String
    public let at: String

    public init(id: String, at: String) {
        self.id = id
        self.at = at
    }
}

// What T3 has for one send: the status of its run (nil before T3 made one),
// the run's items after the send's own message, and that message.
public struct ReplySnapshot: Equatable {
    public let runStatus: String?
    public let items: [ReplyItem]
    public let anchor: ReplyAnchor?

    public init(runStatus: String?, items: [ReplyItem], anchor: ReplyAnchor? = nil) {
        self.runStatus = runStatus
        self.items = items
        self.anchor = anchor
    }
}

// The user message this send created (made by the user, not an agent, at or
// after `since`, never the earlier turn's message ?4; the prompt's text breaks
// a tie, else the earliest), its time, its run, and its place in the run. The turn item wins over the message row's run,
// because a queued message can move into another run.
private let anchorSQL = """
    SELECT coalesce(m.message_id, ''), coalesce(i.run_id, m.run_id, ''), coalesce(i.ordinal, 0), coalesce(m.created_at, '')
    FROM orchestration_v2_projection_messages m
    LEFT JOIN orchestration_v2_projection_turn_items i
      ON i.thread_id = m.thread_id AND i.type = 'user_message' AND i.updated_at >= ?2
     AND json_valid(i.payload_json) AND json_extract(i.payload_json, '$.messageId') = m.message_id
    WHERE m.thread_id = ?1 AND m.role = 'user' AND m.created_at >= ?2 AND m.message_id <> ?4
      AND coalesce(CASE WHEN json_valid(m.payload_json)
                        THEN json_extract(m.payload_json, '$.createdBy') END, 'user') = 'user'
    ORDER BY (CASE WHEN json_valid(m.payload_json) THEN json_extract(m.payload_json, '$.text') END = ?3) DESC,
             m.created_at ASC, m.message_id ASC, i.ordinal DESC
    LIMIT 1
    """

private let runStatusSQL = "SELECT coalesce(status, '') FROM orchestration_v2_projection_runs WHERE run_id = ?1"

// What the run did after the anchor. Only one short text per row, never a
// whole payload: a tool call gives its title, command or file, cut short.
private let itemsSQL = """
    SELECT coalesce(i.type, ''), coalesce(i.status, ''),
           CASE WHEN NOT json_valid(i.payload_json) THEN ''
                WHEN i.type = 'assistant_message'
                  THEN coalesce(json_extract(i.payload_json, '$.text'), '')
                WHEN i.type = 'error'
                  THEN coalesce(json_extract(i.payload_json, '$.failure.message'), '')
                WHEN i.type = 'command_execution' AND json_type(i.payload_json, '$.input') = 'text'
                  THEN substr(json_extract(i.payload_json, '$.input'), 1, 300)
                WHEN i.type = 'file_change'
                  THEN substr(coalesce(json_extract(i.payload_json, '$.fileName'), ''), 1, 300)
                WHEN i.type IN ('dynamic_tool', 'subagent', 'web_search', 'file_search')
                  THEN substr(coalesce(nullif(json_extract(i.payload_json, '$.title'), ''),
                                       nullif(json_extract(i.payload_json, '$.toolName'), ''),
                                       CASE WHEN json_type(i.payload_json, '$.pattern') = 'text'
                                            THEN 'Search ' || json_extract(i.payload_json, '$.pattern') END, ''), 1, 300)
                ELSE '' END,
           coalesce(i.ordinal, 0)
    FROM orchestration_v2_projection_turn_items i
    WHERE i.run_id = ?1 AND i.thread_id = ?2 AND i.ordinal > CAST(?3 AS INTEGER)
      AND NOT (i.type = 'command_execution' AND json_valid(i.payload_json)
               AND coalesce(json_extract(i.payload_json, '$.id'), '') LIKE '%:workspace-preparation%')
    ORDER BY i.ordinal
    """

// SQLITE_TRANSIENT: SQLite copies the bound text.
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// Every row of a query whose parameters and columns are all text (each column
// wrapped in coalesce), or nil when it cannot be prepared or fails part-way.
private func textRows(_ db: OpaquePointer?, _ cached: inout OpaquePointer?, _ sql: String, _ values: [String]) -> [[String]]? {
    if cached == nil {
        guard sqlite3_prepare_v2(db, sql, -1, &cached, nil) == SQLITE_OK else { return nil }
    }
    let stmt = cached!
    sqlite3_reset(stmt)
    sqlite3_clear_bindings(stmt)
    defer { sqlite3_reset(stmt) }
    for (i, value) in values.enumerated() { sqlite3_bind_text(stmt, Int32(i + 1), value, -1, sqliteTransient) }
    let columns = sqlite3_column_count(stmt)
    var rows: [[String]] = []
    var step = sqlite3_step(stmt)
    while step == SQLITE_ROW {
        rows.append((0..<columns).map { String(cString: sqlite3_column_text(stmt, $0)) })
        step = sqlite3_step(stmt)
    }
    return step == SQLITE_DONE ? rows : nil
}

// The reply to one send, read from T3's database without writing to it. Nil
// when the database cannot be read or the send's message is not there yet.
// `after` is the earlier turn's message: this send's message is a later one,
// even when both have the same text inside the clock skew.
public func loadReply(databasePath: String, threadID: String, since: String, prompt: String,
                      after: ReplyAnchor? = nil) -> ReplySnapshot? {
    // Not before the earlier turn's message, and not that message itself.
    let from = max(since, after?.at ?? "")
    let afterID = after?.id ?? ""
    let key = ReplyCacheKey(threadID: threadID, from: from, prompt: prompt, afterID: afterID)
    return SQLiteReadCache.shared.withDB(databasePath) { entry -> ReplySnapshot? in
        if let cached = entry.replyCache, cached.key == key { return cached.snapshot }
        let snapshot: ReplySnapshot?
        if let anchor = textRows(entry.db, &entry.replyAnchorStmt, anchorSQL, [threadID, from, prompt, afterID])?.first {
            let found = ReplyAnchor(id: anchor[0], at: anchor[3])
            let run = anchor[1]
            if run.isEmpty {
                snapshot = ReplySnapshot(runStatus: nil, items: [], anchor: found)
            } else if let status = textRows(entry.db, &entry.replyStatusStmt, runStatusSQL, [run]),
                      let items = textRows(entry.db, &entry.replyItemsStmt, itemsSQL, [run, threadID, anchor[2]]) {
                snapshot = ReplySnapshot(
                    runStatus: status.first?.first,
                    items: items.map { ReplyItem(type: $0[0], status: $0[1], text: $0[2], ordinal: Int($0[3]) ?? 0) },
                    anchor: found)
            } else {
                snapshot = nil
            }
        } else {
            snapshot = nil
        }
        entry.replyCache = (key, snapshot)
        return snapshot
    } ?? nil
}

// Item types that are a tool call. reasoning, checkpoint, notification,
// system_notice, compaction, todo_list and handoff are not. T3's own workspace
// preparation (a command_execution item whose id names it) is left out by itemsSQL.
public let toolItemTypes: Set<String> = [
    "command_execution", "dynamic_tool", "file_change", "file_search", "web_search", "subagent",
]
// Item types that wait on you while their status is not settled.
public let requestItemTypes: Set<String> = ["approval_request", "user_input_request", "secret_request", "link_request"]
public let settledItemStatuses: Set<String> = ["completed", "failed", "cancelled", "interrupted"]
// A run with any other status is still active (queued, preparing, starting,
// running, waiting, or one this version does not know).
public let settledRunStatuses: Set<String> = ["completed", "failed", "cancelled", "interrupted", "rolled_back"]

public enum ReplyPhase: Equatable {
    case sending, queued, working, waiting, done, stopped
}

// What the panel shows for a reply.
public struct ReplyView: Equatable {
    public let phase: ReplyPhase
    // The assistant's text so far, its blocks joined by a blank line.
    public let markdown: String
    // The status line.
    public let status: String
    // Read the database again.
    public let polling: Bool
    // Offer "Open in T3": there is something only T3 shows.
    public let offersOpen: Bool
    // The latest tool calls since the last text, for the ticker.
    public var tools: [ToolLine] = []

    // T3 is still on it: the panel shows its working dots.
    public var busy: Bool { [.sending, .queued, .working].contains(phase) }
}

public enum ToolState: Equatable {
    case running, done, failed
}

// One tool call in the panel's ticker. `id` is its place in the run, so a
// line keeps its view while its state changes.
public struct ToolLine: Equatable {
    public let id: Int
    public let label: String
    public let state: ToolState

    public init(id: Int, label: String, state: ToolState) {
        self.id = id
        self.label = label
        self.state = state
    }
}

// How many tool calls the ticker shows at once.
public let tickerLineCount = 4
// Longest tool label; the panel cuts it again to its width.
public let toolLabelChars = 120

// A tool call's line: a command's first line, an edited file's name, else its
// title with every path cut to the file's name.
public func toolLabel(type: String, text: String) -> String {
    let words = { (s: String) in s.split(whereSeparator: \.isWhitespace).map(String.init) }
    let name = { (path: String) in (path.hasPrefix("/") || path.hasPrefix("~/")) && path.count > 1
        ? (path.split(separator: "/").last.map(String.init) ?? path) : path }
    let line: String
    switch type {
    case "command_execution":
        let first = text.split(whereSeparator: \.isNewline).map { words(String($0)) }.first { !$0.isEmpty }
        line = first.map { "$ " + $0.joined(separator: " ") } ?? "Command"
    case "file_change":
        let file = text.trimmingCharacters(in: .whitespacesAndNewlines)
        line = file.isEmpty ? "Edit" : "Edit " + name(file)
    default:
        let title = words(text).map(name).joined(separator: " ")
        let fallback = ["subagent": "Agent", "web_search": "Web search", "file_search": "Search"][type] ?? "Tool"
        line = title.isEmpty ? fallback : type == "subagent" ? "Agent: " + title : title
    }
    return line.count > toolLabelChars ? String(line.prefix(toolLabelChars - 1)) + "…" : line
}

// The ticker: the last few tool calls after the last text, oldest first.
public func toolLines(_ items: [ReplyItem]) -> [ToolLine] {
    let start = items.lastIndex(where: isText).map { $0 + 1 } ?? 0
    return items[start...].filter { toolItemTypes.contains($0.type) }.suffix(tickerLineCount).map { item in
        let state: ToolState = item.status == "completed" ? .done
            : settledItemStatuses.contains(item.status) ? .failed : .running
        return ToolLine(id: item.ordinal, label: toolLabel(type: item.type, text: item.text), state: state)
    }
}

// Longest error message the status line shows.
public let replyErrorChars = 120

private func toolCount(_ n: Int) -> String { n == 1 ? "1 tool" : "\(n) tools" }

// An assistant message with something in it.
private func isText(_ item: ReplyItem) -> Bool {
    item.type == "assistant_message" && !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

// The panel's view of one send's reply. `waited` is the time since the send
// finished; `toThread` is true for a send into an existing thread (every
// follow-up is one), which T3 may queue behind a busy turn.
public func replyView(_ snapshot: ReplySnapshot?, waited: TimeInterval, toThread: Bool) -> ReplyView {
    let late = waited >= mirrorMissingSeconds
    let pending = toThread
        ? ReplyView(phase: .queued, markdown: "", status: "queued in T3…", polling: true, offersOpen: late)
        : ReplyView(phase: .sending, markdown: "", status: "waiting for T3…", polling: true, offersOpen: false)
    guard let snap = snapshot else {
        return toThread || !late ? pending
            : ReplyView(phase: .sending, markdown: "", status: "T3 has not shown this message yet", polling: true, offersOpen: true)
    }
    let markdown = snap.items.filter(isText).map(\.text).joined(separator: "\n\n")
    let status = snap.runStatus
    let settled = status.map(settledRunStatuses.contains) ?? false
    // A request left open under a settled run is stale: the run's status wins.
    let asking = !settled && snap.items.contains { requestItemTypes.contains($0.type) && !settledItemStatuses.contains($0.status) }
    if asking || status == "waiting" {
        return ReplyView(phase: .waiting, markdown: markdown, status: "T3 is waiting for you", polling: true, offersOpen: true)
    }
    guard let run = status else { return pending }
    let tools = snap.items.filter { toolItemTypes.contains($0.type) }.count
    switch run {
    case "queued":
        return ReplyView(phase: .queued, markdown: markdown, status: "queued in T3…", polling: true, offersOpen: false)
    case "completed":
        return ReplyView(phase: .done, markdown: markdown, status: tools == 0 ? "done" : "done · \(toolCount(tools))",
                         polling: false, offersOpen: markdown.isEmpty)
    case "failed":
        let message = snap.items.last { $0.type == "error" && !$0.text.isEmpty }?.text
        return ReplyView(phase: .stopped, markdown: markdown,
                         status: message.map { "T3 failed: " + cutTitle($0, to: replyErrorChars) } ?? "T3 failed",
                         polling: false, offersOpen: true)
    case _ where settled:
        return ReplyView(phase: .stopped, markdown: markdown, status: "stopped in T3", polling: false, offersOpen: true)
    default:
        // Tools since the last text block.
        let recent = snap.items[(snap.items.lastIndex(where: isText).map { $0 + 1 } ?? 0)...].filter { toolItemTypes.contains($0.type) }.count
        return ReplyView(phase: .working, markdown: markdown, status: recent == 0 ? "thinking…" : "running \(toolCount(recent))…",
                         polling: true, offersOpen: false, tools: toolLines(snap.items))
    }
}

// How long a settled view must stay the same before polling stops: T3 writes
// rows a moment after it settles a run, and reads its status and items apart.
public let mirrorSettleSeconds: TimeInterval = 1.5

// One poll's result: the view to show, since when it has been settled and
// unchanged (nil while T3 works or after a failed read), and whether to read again.
public struct MirrorPoll: Equatable {
    public let view: ReplyView
    public let steadySince: Date?
    public let again: Bool
}

public func mirrorPoll(_ snapshot: ReplySnapshot?, last: ReplyView?, steadySince: Date?, waited: TimeInterval,
                       toThread: Bool, now: Date) -> MirrorPoll {
    // A read that failed after the reply showed keeps it on screen (a blank
    // reply would lose the scroll) and reads again, without counting as settled.
    if snapshot == nil, let last, ![.sending, .queued].contains(last.phase) {
        return MirrorPoll(view: last, steadySince: nil, again: true)
    }
    let view = replyView(snapshot, waited: waited, toThread: toThread)
    let steady = view.polling ? nil : view == last ? (steadySince ?? now) : now
    return MirrorPoll(view: view, steadySince: steady,
                      again: steady.map { now.timeIntervalSince($0) < mirrorSettleSeconds } ?? true)
}

// What a send from the panel carries. The first message gets the capture
// context and every screenshot; a follow-up in a reply panel only what you
// typed and the captures taken since.
public func followupPayload(typed: String, context: CaptureContext, images: [URL], extra: [URL],
                            mirroring: Bool) -> (prompt: String, images: [URL]) {
    mirroring ? (typed, extra) : (promptWithContext(typed, context, captures: 1 + extra.count), images + extra)
}

// While a follow-up is being sent, and while a note for you shows (the
// follow-up failed, or a capture was past the limit) until you type, remove a
// capture or send, a poll must not overwrite the status line.
public func statusHeld(sending: Bool, noted: Bool, actedSinceNote: Bool) -> Bool {
    sending || (noted && !actedSinceNote)
}

public enum StatusTone: Equatable {
    case normal, attention, error
}

// The buttons and status colour around a reply.
public struct ReplyChrome: Equatable {
    public let showsOpen: Bool
    public let showsCopy: Bool
    // Settle the thread: only once the turn is done (T3 refuses a settle
    // while a run is active), and not while a follow-up is on its way.
    public let showsSettle: Bool
    public let tone: StatusTone
}

public func replyChrome(view: ReplyView, hasURL: Bool, sending: Bool = false) -> ReplyChrome {
    let tone: StatusTone = view.phase == .waiting ? .attention : view.phase == .stopped ? .error : .normal
    return ReplyChrome(showsOpen: hasURL && (view.offersOpen || view.phase == .done), showsCopy: !view.markdown.isEmpty,
                       showsSettle: view.phase == .done && !sending, tone: tone)
}

// The status shown while a settle runs, and what a failed one says.
public let settlingStatus = "settling…"
// T3's refusal is JSON with the reason in its "message" field ("Thread … is
// still running. Stop it before settling."); that reads better than the rest.
public func settleFailure(_ output: String) -> String {
    var reason = output.split(separator: "\n").last.map(String.init) ?? ""
    if let r = reason.range(of: #""message":\s*"((?:[^"\\]|\\.)*)""#, options: .regularExpression) {
        reason = String(reason[r]).replacingOccurrences(of: #"^"message":\s*""#, with: "", options: .regularExpression)
        reason.removeLast()
    }
    return reason.isEmpty ? "could not settle" : "could not settle: " + cutTitle(reason, to: replyErrorChars)
}
