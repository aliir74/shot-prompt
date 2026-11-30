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
