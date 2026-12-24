import Darwin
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

// MARK: - Read-only SQLite connection & snapshot cache

struct DBFileStamp: Equatable {
    let inode: UInt64
    let dbSize: Int64
    let dbMtimeSec: Int
    let dbMtimeNsec: Int
    let walSize: Int64
    let walMtimeSec: Int
    let walMtimeNsec: Int
}

func dbFileStamp(_ path: String) -> DBFileStamp? {
    var st = stat()
    guard stat(path, &st) == 0 else { return nil }
    var wst = stat()
    let hasWal = stat(path + "-wal", &wst) == 0
    return DBFileStamp(
        inode: UInt64(st.st_ino),
        dbSize: Int64(st.st_size),
        dbMtimeSec: st.st_mtimespec.tv_sec,
        dbMtimeNsec: st.st_mtimespec.tv_nsec,
        walSize: hasWal ? Int64(wst.st_size) : -1,
        walMtimeSec: hasWal ? wst.st_mtimespec.tv_sec : 0,
        walMtimeNsec: hasWal ? wst.st_mtimespec.tv_nsec : 0
    )
}

struct CachedThreadRow {
    let thread: OpenThread
    let snoozedUntilUnix: Double?
}

struct ReplyCacheKey: Equatable {
    let threadID: String
    let from: String
    let prompt: String
    let afterID: String
}

final class SQLiteDBEntry {
    let path: String
    var db: OpaquePointer
    var stamp: DBFileStamp
    var dataVersion: Int64 = -1
    var dataVersionStmt: OpaquePointer?
    var projectsStmt: OpaquePointer?
    var threadsStmt: OpaquePointer?
    var replyAnchorStmt: OpaquePointer?
    var replyStatusStmt: OpaquePointer?
    var replyItemsStmt: OpaquePointer?

    // Cached snapshots invalidated whenever file stamp or PRAGMA data_version changes.
    var rawProjects: [Project]?
    var fullThreads: [CachedThreadRow]?
    var activeThreads: (limit: Int, rows: [CachedThreadRow])?
    var replyCache: (key: ReplyCacheKey, snapshot: ReplySnapshot?)?

    init(path: String, db: OpaquePointer, stamp: DBFileStamp) {
        self.path = path
        self.db = db
        self.stamp = stamp
        sqlite3_busy_timeout(db, 500)
        sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &dataVersionStmt, nil)
    }

    func invalidateSnapshots() {
        rawProjects = nil
        fullThreads = nil
        activeThreads = nil
        replyCache = nil
    }

    func refreshStamp(_ current: DBFileStamp) {
        var version: Int64 = -1
        if let stmt = dataVersionStmt {
            sqlite3_reset(stmt)
            if sqlite3_step(stmt) == SQLITE_ROW {
                version = sqlite3_column_int64(stmt, 0)
            }
            sqlite3_reset(stmt)
        }
        if current != stamp || version != dataVersion {
            stamp = current
            dataVersion = version
            invalidateSnapshots()
        }
    }

    deinit {
        sqlite3_finalize(dataVersionStmt)
        sqlite3_finalize(projectsStmt)
        sqlite3_finalize(threadsStmt)
        sqlite3_finalize(replyAnchorStmt)
        sqlite3_finalize(replyStatusStmt)
        sqlite3_finalize(replyItemsStmt)
        sqlite3_close(db)
    }
}

final class SQLiteReadCache: @unchecked Sendable {
    static let shared = SQLiteReadCache()
    private let lock = NSLock()
    private var entries: [String: SQLiteDBEntry] = [:]
    private var order: [String] = []
    private let maxEntries = 4

    func withDB<T>(_ path: String, _ body: (SQLiteDBEntry) -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard let currentStamp = dbFileStamp(path) else {
            removeLocked(path)
            return nil
        }
        let entry: SQLiteDBEntry
        if let existing = entries[path], existing.stamp.inode == currentStamp.inode {
            existing.refreshStamp(currentStamp)
            entry = existing
        } else {
            removeLocked(path)
            var db: OpaquePointer?
            let uri = "file:\(path)?mode=ro"
            guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
                  let opened = db else {
                sqlite3_close(db)
                return nil
            }
            let created = SQLiteDBEntry(path: path, db: opened, stamp: currentStamp)
            created.refreshStamp(currentStamp)
            entries[path] = created
            order.append(path)
            if order.count > maxEntries {
                let oldest = order.removeFirst()
                entries.removeValue(forKey: oldest)
            }
            entry = created
        }
        return body(entry)
    }

    private func removeLocked(_ path: String) {
        entries.removeValue(forKey: path)
        if let i = order.firstIndex(of: path) { order.remove(at: i) }
    }
}

// MARK: - Projects

private let loadProjectsSQL = """
    SELECT p.title, p.workspace_root
    FROM projection_projects p
    LEFT JOIN (
        SELECT project_id, max(updated_at) AS last_updated
        FROM orchestration_v2_projection_threads
        GROUP BY project_id
    ) latest ON latest.project_id = p.project_id
    WHERE p.deleted_at IS NULL AND p.archived_at IS NULL
    ORDER BY p.pinned_at IS NULL,
             latest.last_updated IS NULL,
             latest.last_updated DESC,
             p.title COLLATE NOCASE
    """

// T3's projects, pinned first, then by latest thread activity. Folders that are
// gone are left out. Any error gives an empty list, and the panel then has no picker.
public func loadProjects(databasePath: String) -> [Project] {
    guard let raw = SQLiteReadCache.shared.withDB(databasePath, { entry -> [Project] in
        if let cached = entry.rawProjects { return cached }
        if entry.projectsStmt == nil {
            guard sqlite3_prepare_v2(entry.db, loadProjectsSQL, -1, &entry.projectsStmt, nil) == SQLITE_OK else {
                return []
            }
        }
        let stmt = entry.projectsStmt!
        sqlite3_reset(stmt)
        defer { sqlite3_reset(stmt) }
        var rows: [Project] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let t = sqlite3_column_text(stmt, 0), let r = sqlite3_column_text(stmt, 1) else { continue }
            rows.append(Project(title: String(cString: t), root: String(cString: r)))
        }
        entry.rawProjects = rows
        return rows
    }) else { return [] }
    return raw.filter { access($0.root, F_OK) == 0 }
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
    var seen = Set<String>(), shared = Set<String>()
    for p in list where !seen.insert(p.title).inserted { shared.insert(p.title) }
    let homePrefix = NSHomeDirectory() + "/"
    return list.map { p in
        let parent = ((p.root as NSString).deletingLastPathComponent as NSString).lastPathComponent
        let name = shared.contains(p.title) ? "\(p.title) · \(parent)" : p.title
        let tip = p.root.hasPrefix(homePrefix) ? "~/" + p.root.dropFirst(homePrefix.count)
            : (p.root as NSString).abbreviatingWithTildeInPath
        return PickerEntry(name: name, root: p.root, toolTip: tip)
    }
}

// Status shown alongside a thread in the picker.
public enum ThreadState: String { case active, snoozed, settled }

public struct OpenThread: Equatable {
    public let state: ThreadState
    public let id: String
    public let title: String
    // The title of its project.
    public let project: String
    // Its last activity; nil when T3's date has no time in it.
    public let updatedAt: Date?
    // The other Mac it is on (a T3 environment linked to this one); nil for this Mac.
    public let environment: LinkedEnvironment?

    public init(id: String, title: String, project: String, updatedAt: Date? = nil,
                environment: LinkedEnvironment? = nil, state: ThreadState = .active) {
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
        return rows.map {
            OpenThread(id: $0.id, title: $0.title, project: $0.project, updatedAt: parseT3Date($0.updatedAt),
                       environment: LinkedEnvironment(id: $0.environmentId, label: $0.environment),
                       state: ThreadState(rawValue: $0.state ?? "") ?? .active)
        }
    }
    return []
}

private func threadOrder(_ a: OpenThread, _ b: OpenThread) -> Bool? {
    switch (a.updatedAt, b.updatedAt) {
    case let (x?, y?) where x != y: return x > y
    case (_?, nil): return true
    case (nil, _?): return false
    default: return nil
    }
}

// This Mac's threads and the other Macs', most recently active first; a thread
// without a time goes last. A thread listed by both keeps this Mac's row.
public func mergedThreads(local: [OpenThread], linked: [OpenThread]) -> [OpenThread] {
    if linked.isEmpty {
        var alreadySorted = true
        for i in 1..<local.count {
            if threadOrder(local[i - 1], local[i]) == false { alreadySorted = false; break }
        }
        if alreadySorted { return local }
    }
    let ids = Set(local.map(\.id))
    let all = local + linked.filter { !ids.contains($0.id) }
    return all.enumerated().sorted { a, b in
        threadOrder(a.element, b.element) ?? (a.offset < b.offset)
    }.map(\.element)
}

// How many threads the picker lists.
public let maxThreads = 4

// How many open threads the picker reads, so a search finds old ones too.
public let maxLoadedThreads = 2000

// Index-aligned with T3's orchestration_v2_projection_threads_active_shell_idx so
// SQLite avoids reparsing payload_json for settledAt/lineage/snoozedUntil.
private let loadThreadsSQL = """
    SELECT t.thread_id, t.title, p.title, coalesce(t.updated_at, ''),
           (CASE WHEN json_valid(t.payload_json) THEN json_extract(t.payload_json, '$.settledAt') END) IS NOT NULL,
           julianday(CASE WHEN json_valid(t.payload_json) THEN json_extract(t.payload_json, '$.snoozedUntil') END)
    FROM orchestration_v2_projection_threads t
    JOIN projection_projects p ON p.project_id = t.project_id
    WHERE t.thread_id IS NOT NULL AND t.title IS NOT NULL AND p.title IS NOT NULL
      AND t.deleted_at IS NULL AND t.archived_at IS NULL
      AND p.deleted_at IS NULL AND p.archived_at IS NULL
      AND json_valid(t.payload_json)
      AND (? OR (CASE WHEN json_valid(t.payload_json) THEN json_extract(t.payload_json, '$.settledAt') END) IS NULL)
      AND (CASE WHEN json_valid(t.payload_json) THEN json_extract(t.payload_json, '$.lineage.relationshipToParent') END) IS NOT 'subagent'
      AND coalesce(CASE WHEN json_valid(t.payload_json) THEN json_extract(t.payload_json, '$.lineage.sideChat') END, 0) = 0
      AND (CASE WHEN json_valid(t.payload_json) THEN json_extract(t.payload_json, '$.lineage.workflowStep') END) IS NOT 1
      AND (instr(t.payload_json, 'delegatedFrom') = 0 OR json_type(t.payload_json, '$.delegatedFrom') IS NOT 'object')
      AND (instr(t.payload_json, 'handoff') = 0 OR json_extract(t.payload_json, '$.handoff.state') IS NOT 'departed')
    ORDER BY t.updated_at DESC
    LIMIT ?
    """

private func resolveSnoozed(_ rows: [CachedThreadRow], nowUnix: Double) -> [OpenThread] {
    var result: [OpenThread] = []
    result.reserveCapacity(rows.count)
    for row in rows {
        let t = row.thread
        if t.state != .settled, let until = row.snoozedUntilUnix {
            let liveState: ThreadState = until > nowUnix ? .snoozed : .active
            if liveState != t.state {
                result.append(OpenThread(id: t.id, title: t.title, project: t.project,
                                         updatedAt: t.updatedAt, environment: t.environment, state: liveState))
                continue
            }
        }
        result.append(t)
    }
    return result
}

private func queryThreads(_ entry: SQLiteDBEntry, limit: Int, includeSettled: Bool, nowUnix: Double) -> [CachedThreadRow] {
    if entry.threadsStmt == nil {
        guard sqlite3_prepare_v2(entry.db, loadThreadsSQL, -1, &entry.threadsStmt, nil) == SQLITE_OK else { return [] }
    }
    let stmt = entry.threadsStmt!
    sqlite3_reset(stmt)
    defer { sqlite3_reset(stmt) }
    sqlite3_bind_int(stmt, 1, includeSettled ? 1 : 0)
    sqlite3_bind_int(stmt, 2, Int32(limit))
    var rows: [CachedThreadRow] = []
    if limit > 0 { rows.reserveCapacity(min(limit, 2048)) }
    func text(_ column: Int32) -> String { String(cString: sqlite3_column_text(stmt, column)) }
    while sqlite3_step(stmt) == SQLITE_ROW {
        let settled = sqlite3_column_int(stmt, 4) != 0
        let snoozedUntil: Double? = sqlite3_column_type(stmt, 5) == SQLITE_NULL
            ? nil : (sqlite3_column_double(stmt, 5) - 2440587.5) * 86400.0
        let snoozed = snoozedUntil.map { $0 > nowUnix } ?? false
        let state: ThreadState = settled ? .settled : snoozed ? .snoozed : .active
        let thread = OpenThread(id: text(0), title: text(1), project: text(2),
                                updatedAt: parseT3Date(text(3)), state: state)
        rows.append(CachedThreadRow(thread: thread, snoozedUntilUnix: snoozedUntil))
    }
    return rows
}

// Recent destinations exclude settled threads. Search includes them but still
// omits deleted and archived rows, side chats and subagents.
public func loadThreads(databasePath: String, limit: Int = maxLoadedThreads, includeSettled: Bool = false) -> [OpenThread] {
    let nowUnix = Date().timeIntervalSince1970
    return SQLiteReadCache.shared.withDB(databasePath) { entry in
        if includeSettled && limit < 0 {
            if let full = entry.fullThreads { return resolveSnoozed(full, nowUnix: nowUnix) }
            let rows = queryThreads(entry, limit: -1, includeSettled: true, nowUnix: nowUnix)
            entry.fullThreads = rows
            return resolveSnoozed(rows, nowUnix: nowUnix)
        }
        if !includeSettled {
            if let cached = entry.activeThreads, cached.limit == limit {
                return resolveSnoozed(cached.rows, nowUnix: nowUnix)
            }
            if let full = entry.fullThreads {
                let filtered = full.filter { $0.thread.state != .settled }
                let sliced = limit >= 0 ? Array(filtered.prefix(limit)) : filtered
                entry.activeThreads = (limit, sliced)
                return resolveSnoozed(sliced, nowUnix: nowUnix)
            }
            let rows = queryThreads(entry, limit: limit, includeSettled: false, nowUnix: nowUnix)
            entry.activeThreads = (limit, rows)
            return resolveSnoozed(rows, nowUnix: nowUnix)
        }
        return resolveSnoozed(queryThreads(entry, limit: limit, includeSettled: true, nowUnix: nowUnix), nowUnix: nowUnix)
    } ?? []
}

// Where Enter sends the prompt.
public enum SendTarget: Equatable {
    // A new thread in this project folder.
    case newThread(root: String)
    // An existing thread.
    case thread(id: String)
}

// Longest thread title the target chip and the "✓ Added to" notice show.
public let threadTitleChars = 36
