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

// How often the panel reads T3's database while a reply arrives.
public let mirrorPollSeconds: TimeInterval = 0.3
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
