import Foundation
import SQLite3

public struct Project: Equatable {
    public let title: String
    public let root: String

    public init(title: String, root: String) {
        self.title = title
        self.root = root
    }
}

// T3's projects, pinned first, then by latest thread activity. Folders that are
// gone are left out. Any error gives an empty list, and the panel then has no picker.
public func loadProjects(databasePath: String) -> [Project] {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    let uri = "file:\(databasePath)?mode=ro"
    guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return [] }
    sqlite3_busy_timeout(db, 500)
    let sql = """
        SELECT p.title, p.workspace_root FROM projection_projects p
        WHERE p.deleted_at IS NULL AND p.archived_at IS NULL
        ORDER BY p.pinned_at IS NULL,
                 (SELECT max(t.updated_at) FROM orchestration_v2_projection_threads t
                  WHERE t.project_id = p.project_id) IS NULL,
                 (SELECT max(t.updated_at) FROM orchestration_v2_projection_threads t
                  WHERE t.project_id = p.project_id) DESC,
                 p.title COLLATE NOCASE
        """
    var stmt: OpaquePointer?
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
    var rows: [Project] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
        guard let t = sqlite3_column_text(stmt, 0), let r = sqlite3_column_text(stmt, 1) else { continue }
        let root = String(cString: r)
        if FileManager.default.fileExists(atPath: root) {
            rows.append(Project(title: String(cString: t), root: root))
        }
    }
    return rows
}

public struct PickerEntry: Equatable {
    // The menu title.
    public let name: String
    // The folder the thread opens in.
    public let root: String
    // The folder, with ~ for the home folder.
    public let toolTip: String
}

// The picker's list: the default folder first (added if T3 has no project
// there), then the rest in T3's order. Titles shown twice get their parent folder.
public func pickerEntries(projects: [Project], defaultRoot: String) -> [PickerEntry] {
    let start = (defaultRoot as NSString).standardizingPath
    var list = projects
    if let i = list.firstIndex(where: { ($0.root as NSString).standardizingPath == start }) {
        list.insert(list.remove(at: i), at: 0)
    } else {
        list.insert(Project(title: (start as NSString).lastPathComponent, root: start), at: 0)
    }
    var seen = Set<String>()
    var shared = Set<String>()
    for p in list where !seen.insert(p.title).inserted { shared.insert(p.title) }
    return list.map { p in
        let parent = ((p.root as NSString).deletingLastPathComponent as NSString).lastPathComponent
        let name = shared.contains(p.title) ? "\(p.title) · \(parent)" : p.title
        return PickerEntry(name: name, root: p.root, toolTip: (p.root as NSString).abbreviatingWithTildeInPath)
    }
}

// Status shown alongside a thread in the picker.
public enum ThreadState: String { case active, snoozed, settled }

public struct OpenThread: Equatable {
    public var target: SendTarget { .thread(id: id, environmentID: environment?.id) }
    public let state: ThreadState
    public let id: String
    public let title: String
    // The title of its project.
    public let project: String
    // Its last activity; nil when T3's date has no time in it.
    public let updatedAt: Date?
    // The other Mac it is on (a T3 environment linked to this one); nil for this Mac.
    public let environment: LinkedEnvironment?

    public init(
        id: String, title: String, project: String, updatedAt: Date? = nil,
        environment: LinkedEnvironment? = nil, state: ThreadState = .active
    ) {
        self.state = state
        self.id = id
        self.title = title
        self.project = project
        self.updatedAt = updatedAt
        self.environment = environment
    }
}

// Another Mac's T3, linked to this one in T3's settings.
public struct LinkedEnvironment: Equatable {
    // T3's environment id, which the dispatcher takes as --environment.
    public let id: String
    // Its name in T3, such as "Office Mac".
    public let label: String

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

// Asks the dispatcher for the open threads of the other Macs linked to T3.
public let listThreadsArguments = ["--list-threads"]

// Whether the dispatch command is t3-dispatch, which answers --list-threads.
// Another command might take the flag for a prompt and send it.
public func listsLinkedThreads(dispatchBin: String) -> Bool {
    (dispatchBin as NSString).lastPathComponent == "t3-dispatch"
}

// The other Macs' threads from `t3-dispatch --list-threads`: one line of JSON,
// a list of {environmentId, environment, id, title, project, updatedAt}.
// stdout and stderr come merged, so the line that is a JSON list is the one
// read. Anything else (an older dispatcher, a failure) gives an empty list.
public func linkedThreads(dispatchOutput: String) -> [OpenThread] {
    linkedSearchResponse(dispatchOutput) ?? []
}

// Keep a valid empty list distinct from an unavailable peer.
public func linkedSearchResponse(_ dispatchOutput: String) -> [OpenThread]? {
    struct Row: Decodable {
        let environmentId: String
        let environment: String
        let id: String
        let title: String
        let project: String
        let updatedAt: String
        let state: String?
    }
    for line in dispatchOutput.split(separator: "\n").reversed() where line.hasPrefix("[") {
        guard let rows = try? JSONDecoder().decode([Row].self, from: Data(line.utf8)) else { continue }
        guard rows.allSatisfy({ !$0.id.isEmpty && !$0.environmentId.isEmpty }) else { return nil }
        return rows.map {
            OpenThread(
                id: $0.id, title: $0.title, project: $0.project, updatedAt: parseT3Date($0.updatedAt),
                environment: LinkedEnvironment(id: $0.environmentId, label: $0.environment),
                state: ThreadState(rawValue: $0.state ?? "") ?? .active)
        }
    }
    return nil
}

// This Mac's threads and the other Macs', most recently active first; a thread
// without a time goes last. A thread listed by both keeps this Mac's row.
public func mergedThreads(local: [OpenThread], linked: [OpenThread]) -> [OpenThread] {
    let ids = Set(local.map(\.id))
    return recentDestinations(local: local, linked: linked.filter { !ids.contains($0.id) })
}

// Mac rows carry an environment all the way to dispatch. A matching ID on
// another Mac still denotes a separate destination.
public func recentDestinations(local: [OpenThread], linked: [OpenThread]) -> [OpenThread] {
    var seen = Set(local.map(\.target))
    let all = local + linked.filter { seen.insert($0.target).inserted }
    return all.enumerated().sorted { a, b in
        switch (a.element.updatedAt, b.element.updatedAt) {
        case (let x?, let y?) where x != y: return x > y
        case (_?, nil): return true
        case (nil, _?): return false
        default: return a.offset < b.offset
        }
    }.map(\.element)
}

// A list can predate a choice or omit settled threads. Keep the choice
// available, but never let a draft overwrite newer metadata for that Mac.
public func retainDestination(_ choice: OpenThread?, in rows: inout [OpenThread]) {
    guard let choice, !rows.contains(where: { $0.target == choice.target }) else { return }
    rows.append(choice)
}

// A partial list can still contain fresh rows from reachable Macs. Preserve
// the other destinations until the dispatcher confirms a complete list.
public struct LinkedThreadListing {
    public let rows: [OpenThread]
    public let complete: Bool

    public init(ok: Bool, output: String) {
        let decoded = ok ? linkedSearchResponse(output) : nil
        rows = decoded ?? []
        complete = decoded != nil && !output.split(separator: "\n").contains { $0.hasPrefix("t3-dispatch:") }
    }

    public func refreshing(_ previous: [OpenThread]) -> [OpenThread] {
        complete ? rows : recentDestinations(local: rows, linked: previous)
    }
}

// How many threads the picker lists.
public let maxThreads = 4

// How many open threads the picker reads, so a search finds old ones too.
public let maxLoadedThreads = 2000

// Include the selected thread even when settled or beyond the recent list.
// Refresh it from the same catalog so an old title cannot mask a rename.
public func loadThreads(
    databasePath: String, limit: Int = maxLoadedThreads, includeSettled: Bool = false,
    including selectedID: String? = nil
) -> [OpenThread] {
    readCatalogThreads(databasePath: databasePath, limit: limit, includeSettled: includeSettled, including: selectedID)
        ?? []
}

// An unavailable catalog must leave the open picker untouched. Only a
// completed read can establish that a selected thread is no longer visible.
public func readCatalogThreads(
    databasePath: String, limit: Int = maxLoadedThreads, includeSettled: Bool = false,
    including selectedID: String? = nil
) -> [OpenThread]? {
    guard let db = openCatalog(databasePath) else { return nil }
    defer { sqlite3_close(db) }
    guard var rows = readThreads(db, limit: limit, includeSettled: includeSettled) else { return nil }
    if let selectedID, !rows.contains(where: { $0.id == selectedID }) {
        guard let selected = readThreads(db, limit: 1, includeSettled: true, id: selectedID) else { return nil }
        rows += selected
    }
    return rows
}

private func openCatalog(_ path: String) -> OpaquePointer? {
    var db: OpaquePointer?
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        sqlite3_close(db)
        return nil
    }
    // Confirmation reads must tolerate the same brief checkpoint locks
    // as the catalog. A failed read is not proof that a thread changed.
    sqlite3_busy_timeout(db, 500)
    return db
}

// The same visibility rules apply to search, confirmation and dispatch.
// An indexed ID predicate keeps the last two reads small even in a large DB.
private func readThreads(_ db: OpaquePointer, limit: Int, includeSettled: Bool, id: String? = nil) -> [OpenThread]? {
    let sql = """
        SELECT t.thread_id, t.title, p.title, coalesce(t.updated_at, ''),
               json_extract(t.payload_json, '$.settledAt') IS NOT NULL,
               julianday(json_extract(t.payload_json, '$.snoozedUntil')) > julianday('now')
        FROM orchestration_v2_projection_threads t
        JOIN projection_projects p ON p.project_id = t.project_id
        WHERE t.thread_id IS NOT NULL AND t.title IS NOT NULL AND p.title IS NOT NULL
          AND t.deleted_at IS NULL AND t.archived_at IS NULL
          AND p.deleted_at IS NULL AND p.archived_at IS NULL
          AND json_valid(t.payload_json)
          AND (? OR json_extract(t.payload_json, '$.settledAt') IS NULL)
          AND json_extract(t.payload_json, '$.lineage.relationshipToParent') IS NOT 'subagent'
          AND coalesce(json_extract(t.payload_json, '$.lineage.sideChat'), 0) = 0
          AND json_extract(t.payload_json, '$.lineage.workflowStep') IS NOT 1
          AND json_type(t.payload_json, '$.delegatedFrom') IS NOT 'object'
          AND json_extract(t.payload_json, '$.handoff.state') IS NOT 'departed'
          \(id == nil ? "" : "AND t.thread_id = ?3")
        ORDER BY t.updated_at DESC
        LIMIT ?2
        """
    var stmt: OpaquePointer?
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
    sqlite3_bind_int(stmt, 1, includeSettled ? 1 : 0)
    sqlite3_bind_int(stmt, 2, Int32(limit))
    if let id { sqlite3_bind_text(stmt, 3, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
    var rows: [OpenThread] = []
    // The first four columns always contain text.
    func text(_ column: Int32) -> String { String(cString: sqlite3_column_text(stmt, column)) }
    var status = sqlite3_step(stmt)
    while status == SQLITE_ROW {
        let settled = sqlite3_column_int(stmt, 4) != 0
        let snoozed = sqlite3_column_int(stmt, 5) != 0
        rows.append(
            OpenThread(
                id: text(0), title: text(1), project: text(2), updatedAt: parseT3Date(text(3)),
                state: settled ? .settled : snoozed ? .snoozed : .active))
        status = sqlite3_step(stmt)
    }
    return status == SQLITE_DONE ? rows : nil
}

// A missing, moved, archived or renamed thread requires another explicit
// choice. Activity and snooze updates alone do not change a destination.
public enum ThreadValidation { case current, changed, unavailable }

public func validateThread(_ thread: OpenThread, databasePath: String) -> ThreadValidation {
    guard thread.environment == nil, let db = openCatalog(databasePath) else { return .unavailable }
    defer { sqlite3_close(db) }
    guard let rows = readThreads(db, limit: 1, includeSettled: true, id: thread.id) else { return .unavailable }
    guard let row = rows.first, row.title == thread.title, row.project == thread.project else { return .changed }
    return .current
}

// Confined to one serial worker. data_version is comparable only on the same
// connection and sees WAL commits even if the main file timestamp is unchanged.
public final class ThreadCatalog {
    private let path: String
    private var connection: OpaquePointer?
    private var cached: (version: Int64, index: ThreadSearchIndex)?

    public init(databasePath: String) { path = databasePath }
    deinit { sqlite3_close(connection) }

    public func index() -> ThreadSearchIndex? {
        var moved: Int32 = 0
        if let db = connection,
            sqlite3_file_control(db, "main", SQLITE_FCNTL_HAS_MOVED, &moved) != SQLITE_OK || moved != 0
        {
            sqlite3_close(db)
            connection = nil
            cached = nil
        }
        if connection == nil { connection = openCatalog(path) }
        guard let db = connection else { return nil }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &statement, nil) == SQLITE_OK,
            sqlite3_step(statement) == SQLITE_ROW
        else { return nil }
        let version = sqlite3_column_int64(statement, 0)
        sqlite3_reset(statement)
        if let cached, cached.version == version { return cached.index }
        guard let all = readThreads(db, limit: -1, includeSettled: true) else { return nil }
        let index = ThreadSearchIndex(all)
        cached = (version, index)
        return index
    }
}

// Where Enter sends the prompt.
public enum SendTarget: Hashable {
    // A new thread in this project folder.
    case newThread(root: String)
    // An existing thread.
    case thread(id: String, environmentID: String? = nil)

    public var environmentID: String? {
        guard case .thread(_, let environment) = self else { return nil }
        return environment
    }
}

// Longest thread title the target chip and the "✓ Added to" notice show.
public let threadTitleChars = 36
