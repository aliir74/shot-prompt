# Mirror T3 replies in the ShotPrompt panel

**Goal:** After a send through the Custom command (T3 Code) target, the prompt panel stays open and shows the thread's reply as it arrives, with follow-ups from the panel
**Status:** done
**Created:** 2026-11-30
**Execution:** Use `/execute-plan-md <path-to-this-file>` to run this plan task-by-task.

---

## Architecture

After a successful send to the Custom command (T3 Code) target, the panel takes the thread id (known for an open thread, parsed from the dispatcher's printed URL for a new one) and polls T3's SQLite database read-only every 300 ms on a background queue. Each poll finds the user message this send created and reads that message's run: its status and its turn items after the message (assistant text in order, tool items, open request items). Core turns that snapshot into a `ReplyView` (markdown, one status line, keep polling or stop) and parses the markdown into blocks, while `main.swift` only draws blocks, moves frames and applies Core's answers (10 decisions plus defaults, settled in the grill session of 2026-11-30).

## T3 database facts (read-only, checked on 2026-11-30)

Database: `Config.t3Database` (`~/.t3/userdata/statev2.sqlite`, WAL mode). Open it as `loadThreads` does: `file:<path>?mode=ro`, `SQLITE_OPEN_READONLY | SQLITE_OPEN_URI`, `sqlite3_busy_timeout(db, 500)`.

| Table | Columns used | What it tells |
|---|---|---|
| `orchestration_v2_projection_messages` | `message_id, thread_id, run_id, role, created_at, payload_json` (`$.text`, `$.createdBy`) | The user message a send created. `created_at` is the dispatch time, also for a message T3 queues (queued messages waited 40 to 187 s for their run). The dispatcher's rows are `createdBy: user`, `creationSource: web`, for a new thread and for `--thread`; agent-made user rows (`createdBy: agent`: MCP sends, provider and server notices) were 830 of the 1,838 user rows of the last week, so the anchor takes only `user` rows. Index `(thread_id, created_at, message_id)`. |
| `orchestration_v2_projection_turn_items` | `thread_id, run_id, ordinal, type, status, updated_at, payload_json` | Everything in a run, in order. `ordinal` = run ordinal x 1,000,000 + position. `type='user_message'` has `$.messageId` and `$.inputIntent` (`turn_start`, `queued_turn`, `steer`, `promoted_queued_to_steer`). `type='assistant_message'` has `$.text` (equal to the message row's text in 999 of 999 recent rows), `$.messageId`, `$.streaming`. Index `(run_id, ordinal)`. |
| `orchestration_v2_projection_runs` | `run_id, thread_id, status` | Turn state. Active: `queued`, `preparing`, `starting`, `running`, `waiting`. Settled: `completed`, `failed`, `cancelled`, `interrupted`, `rolled_back`. |

- Tool items: `type` in `command_execution`, `dynamic_tool`, `file_change`, `file_search`, `web_search`, `subagent`; `status` `running`, then `completed`, `failed`, `cancelled` or `interrupted`. Not tools: `reasoning`, `checkpoint`, `notification`, `system_notice`, `compaction`, `todo_list`, `handoff`.
- Waiting on the user: an item of type `approval_request`, `user_input_request`, `secret_request` or `link_request` whose status is not settled (seen: `user_input_request` / `waiting`). An open `approval_request` was never seen, so "any status that is not settled" is the rule.
- Errors: `type='error'`, `status='failed'`, text in `$.failure.message` (`$.failure.class` is `usage_limit`, `transport_error`, `provider_error`, `validation_error` or `unknown`).
- Not usable: `orchestration_v2_events` has 0 rows. `orchestration_v2_projection_runtime_requests` holds a `pending` `user_input` row from 2026-11-12 under a `completed` run, so a thread-wide "pending" query would show "waiting" forever; requests are read from the run's own turn items instead.
- No row had `streaming = 1` at rest, but 19% of assistant message rows have `updated_at` after `created_at` (0.1 s on average). Rows are therefore inserted and then updated in place, and new rows are appended. A full snapshot per poll, compared with the last one, handles both.
- A run has 21 items on average and 819 at most (last 10 days). The items query selects `type`, `status` and one extracted text per row, never a whole payload.

The two queries of one poll (`?1` thread id, `?2` since, `?3` prompt as sent):

```sql
-- Anchor: the user message this send created, its run and its place in the run.
SELECT coalesce(m.message_id, ''), coalesce(i.run_id, m.run_id, ''), coalesce(i.ordinal, 0)
FROM orchestration_v2_projection_messages m
LEFT JOIN orchestration_v2_projection_turn_items i
  ON i.thread_id = m.thread_id AND i.type = 'user_message' AND i.updated_at >= ?2
 AND json_valid(i.payload_json) AND json_extract(i.payload_json, '$.messageId') = m.message_id
WHERE m.thread_id = ?1 AND m.role = 'user' AND m.created_at >= ?2
  AND coalesce(CASE WHEN json_valid(m.payload_json)
                    THEN json_extract(m.payload_json, '$.createdBy') END, 'user') = 'user'
ORDER BY (CASE WHEN json_valid(m.payload_json) THEN json_extract(m.payload_json, '$.text') END = ?3) DESC,
         m.created_at ASC, m.message_id ASC, i.ordinal DESC
LIMIT 1;

-- Items: what the run did after the anchor (?1 run id, ?2 thread id, ?3 anchor ordinal).
SELECT coalesce(i.type, ''), coalesce(i.status, ''),
       CASE WHEN i.type = 'assistant_message' AND json_valid(i.payload_json)
              THEN coalesce(json_extract(i.payload_json, '$.text'), '')
            WHEN i.type = 'error' AND json_valid(i.payload_json)
              THEN coalesce(json_extract(i.payload_json, '$.failure.message'), '')
            ELSE '' END
FROM orchestration_v2_projection_turn_items i
WHERE i.run_id = ?1 AND i.thread_id = ?2 AND i.ordinal > ?3
ORDER BY i.ordinal;
```

Run status: `SELECT coalesce(status, '') FROM orchestration_v2_projection_runs WHERE run_id = ?1` (an empty status counts as unknown, which the view treats as still working).

Dispatcher output: `t3-dispatch` prints `http://127.0.0.1:3773/<environment id>/<thread id>` on stdout for a new thread and for `--thread` (`t3_launch.thread_url`). A new thread's id is a UUID; open threads also have ids such as `mcp:0302d64d-…`. `dispatch()` returns stdout and stderr merged, so the URL is the last line that parses as one. Only a link to this Mac (`127.0.0.1` or `localhost`) counts, so a GitHub or other web address in the output is never taken for a thread.

---

## Phase 1: Core decisions (pure, additive, TDD)

Ground rules for all three phases (repo: `/Users/aliirani/.t3/worktrees/shot-prompt/t3-099b3a05-b376a7685aa534cf`, branch `t3/mirror-t3-responses`, base `main` at `4b81fb9`):

- `swift test` also compiles `Sources/ShotPrompt/main.swift`. Phase 1 is therefore additive only: new functions, new types, new parameters with defaults. No new case on `SendOutcome`, `CaptureAction`, `TextCommand`, `KeyAction` or `ActivationAction` (each has an exhaustive `switch` in `main.swift`), no renames, no removals.
- TDD in Swift: "red" is a compile error (`cannot find 'x' in scope`) or a failing assertion. Run the named filter, see it red, implement, see it green, then refactor.
- New Core code goes in `Sources/ShotPromptCore/Mirror.swift` (tests: `Tests/ShotPromptCoreTests/MirrorTests.swift`) and `Sources/ShotPromptCore/Markdown.swift` (tests: `MarkdownTests.swift`), unless a task names another file. Every Core line needs a test: `scripts/coverage.sh` must end with `coverage: 100.00% >= 100%`. Keep a fallback on the same line as its happy path (`a ?? b`) when the fallback cannot be reached from a test.
- `main.swift` only applies Core results. If a shell step needs an `if` that decides behaviour, move it to Core first.
- The T3 database is read-only for this feature. Tests build their own SQLite files (`makeDB` in `ProjectTests.swift` is the pattern).
- Commit subjects use the repo's plain-sentence style (`git log`), not `type(scope):`.

### Task 1.1: The setting, Shift+Enter and which sends mirror
**Files:** Create: `Sources/ShotPromptCore/Mirror.swift`, `Tests/ShotPromptCoreTests/MirrorTests.swift`
- [x] Write failing tests:
  - `mirrorRepliesKey == "mirrorReplies"`.
  - `mirrorRepliesSetting`: `nil` → `true`; `true` → `true`; `false` → `false`; `NSNumber(value: 0)` → `false`; `"NO"` (a launch argument) → `false`; `"YES"` → `true`; `"abc"` → `true`.
  - `mirrorsReply(setting: true, shift: false, app: .command)` → `true`; `(true, true, .command)` → `false`; `(false, true, .command)` → `true`; `(false, false, .command)` → `false`; `(true, false, .claudeCode)` → `false`; `(false, true, .clipboard)` → `false`; `(true, false, .claudeApp)` → `false`.
  - A follow-up in a panel that already mirrors asks the same function, with no extra parameter: Shift+Enter inverts the setting for that one send there too (decision 5, read literally). So `(true, true, .command)` → `false` is also "setting on, Shift+Enter on a follow-up: send and close", and `(false, false, .command)` → `false` is also "setting off, plain Enter on a follow-up in a panel that Shift+Enter opened: send and close". Name both cases in the test's messages.
- [x] Run `swift test --filter MirrorTests`, see it fail to compile.
- [x] Implement:
  - `public let mirrorRepliesKey = "mirrorReplies"`
  - `public func mirrorRepliesSetting(_ stored: Any?) -> Bool` (`settingFlag(stored) ?? true`, the same default-on pattern as `ContextSettings`).
  - `public func mirrorsReply(setting: Bool, shift: Bool, app: Target) -> Bool`: `app == .command && setting != shift`. There is no `mirroring` parameter: a follow-up is decided like a first send.
- [x] Verify: `swift test --filter MirrorTests` → all pass, 0 failures.
- [x] Commit: `Decide which sends show the T3 reply in the panel`

### Task 1.2: Thread id and link from the dispatch output
**Files:** Modify: `Sources/ShotPromptCore/Mirror.swift`, `Tests/ShotPromptCoreTests/MirrorTests.swift`
- [x] Write failing tests for `threadLink(dispatchOutput:)`:
  - `"http://127.0.0.1:3773/5f0c1d2e-aaaa-4bbb-8ccc-000000000001/0b7e7c1e-1111-4222-8333-444444444444"` → `id == "0b7e7c1e-1111-4222-8333-444444444444"`, `url` equal to the whole string.
  - `"warning: slow git\nhttp://127.0.0.1:3773/env-1/mcp:0302d64d-b995-4c6b-a548-f745b1d711d9\n"` → id `"mcp:0302d64d-b995-4c6b-a548-f745b1d711d9"` (a colon in the id, lines before it, a trailing newline).
  - `"http://127.0.0.1:3773/e/first\nhttp://127.0.0.1:3773/e/second\nlate stderr line"` → id `"second"` (the last line that parses wins; a later plain line does not hide it).
  - `"http://localhost:3773/e/t/"` (the other accepted host, a trailing slash) → id `"t"`.
  - nil for `""`, `"ok"`, `"http://127.0.0.1:3773/only-one"`, `"http://127.0.0.1:3773/a/b/c"`, `"ftp://127.0.0.1/a/b"`, `"t3-dispatch: boom"`.
  - Other hosts are not thread links: `"https://github.com/o/r"` → nil; `"https://t3.example/e/t"` → nil; `"see https://github.com/o/r\nhttp://127.0.0.1:3773/e/t"` → id `"t"`; `"http://127.0.0.1:3773/e/t\nhttps://github.com/o/r"` → id `"t"` (the GitHub line is skipped, not taken).
- [x] Write failing tests for `mirrorStart`:
  - `(ok: false, output: <url>, target: .thread(id: "t1"), mirrors: true)` → nil.
  - `(ok: true, output: <url>, target: .thread(id: "t1"), mirrors: false)` → nil.
  - `(ok: true, output: "", target: .thread(id: "t1"), mirrors: true)` → `MirrorStart(threadID: "t1", url: nil)` (an open thread's id is known without the URL).
  - `(ok: true, output: "http://127.0.0.1:3773/e/t1", target: .thread(id: "t1"), mirrors: true)` → `MirrorStart(threadID: "t1", url: URL(string: "http://127.0.0.1:3773/e/t1"))`.
  - The target's thread id wins over a URL that names another thread: `(ok: true, output: "http://127.0.0.1:3773/e/other", target: .thread(id: "t1"), mirrors: true)` → `MirrorStart(threadID: "t1", url: nil)` (the link would open the wrong thread, so it is dropped).
  - `(ok: true, output: "http://127.0.0.1:3773/e/new-id", target: .newThread(root: "/w/a"), mirrors: true)` → `MirrorStart(threadID: "new-id", url: …)`.
  - `(ok: true, output: "done", target: .newThread(root: "/w/a"), mirrors: true)` → nil (no id: the send still succeeded and the panel closes as today).
- [x] Run `swift test --filter MirrorTests`, see red.
- [x] Implement:
  - `public struct ThreadLink: Equatable { public let id: String; public let url: URL }`
  - `public let threadLinkHosts: Set<String> = ["127.0.0.1", "localhost"]` and `public func threadLink(dispatchOutput: String) -> ThreadLink?`: walk the lines from last to first, trim each; the first that is a `URL` with scheme `http` or `https`, a host in `threadLinkHosts`, and exactly two path components after `/` gives `ThreadLink(id: <second component>, url:)`. `URL.pathComponents` drops a trailing slash and decodes percent escapes.
  - `public struct MirrorStart: Equatable { public let threadID: String; public let url: URL? }`
  - `public func mirrorStart(ok: Bool, output: String, target: SendTarget, mirrors: Bool) -> MirrorStart?`: for `.thread(id:)` the id is the target's and the url is the link's only when the link names the same id; for `.newThread` both come from the link.
- [x] Verify: `swift test --filter MirrorTests` → pass.
- [x] Commit: `Read the thread id and link from the dispatch output`

### Task 1.3: T3 timestamps and the poll constants
**Files:** Modify: `Sources/ShotPromptCore/Mirror.swift`, `Tests/ShotPromptCoreTests/MirrorTests.swift`
- [x] Write failing tests:
  - `t3Timestamp(parseT3Date("2026-11-30T18:03:23.500Z")!) == "2026-11-30T18:03:23.500Z"`; a date without milliseconds, `parseT3Date("2026-11-30T18:03:23Z")!`, → `"2026-11-30T18:03:23.000Z"`.
  - `mirrorSince(sendStarted: parseT3Date("2026-11-30T18:03:23.500Z")!) == "2026-11-30T18:03:21.500Z"`.
  - `mirrorPollSeconds == 0.3`, `mirrorSkewSeconds == 2`, `mirrorMissingSeconds == 20`.
- [x] Run `swift test --filter MirrorTests`, see red.
- [x] Implement:
  - `public let mirrorPollSeconds: TimeInterval = 0.3`, `public let mirrorSkewSeconds: TimeInterval = 2`, `public let mirrorMissingSeconds: TimeInterval = 20`
  - `public func t3Timestamp(_ date: Date) -> String` (`ISO8601DateFormatter`, `[.withInternetDateTime, .withFractionalSeconds]`, UTC; the same shape T3 stores, so strings compare in time order).
  - `public func mirrorSince(sendStarted: Date) -> String` (`t3Timestamp(sendStarted - mirrorSkewSeconds)`).
- [x] Verify: `swift test --filter MirrorTests` → pass.
- [x] Commit: `Format send times the way T3 stores them`

### Task 1.4: Read the reply snapshot from T3's database
**Files:** Modify: `Sources/ShotPromptCore/Mirror.swift`, `Tests/ShotPromptCoreTests/MirrorTests.swift`
- [x] Add a `ReplyDBTests` case class to `MirrorTests.swift` with `makeDB` (copy the helper from `ThreadTests`) and this schema:
  ```sql
  CREATE TABLE orchestration_v2_projection_messages (message_id TEXT PRIMARY KEY, thread_id TEXT, run_id TEXT, role TEXT, created_at TEXT, payload_json TEXT);
  CREATE TABLE orchestration_v2_projection_turn_items (turn_item_id TEXT PRIMARY KEY, thread_id TEXT, run_id TEXT, ordinal INTEGER, type TEXT, status TEXT, updated_at TEXT, payload_json TEXT);
  CREATE TABLE orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, thread_id TEXT, status TEXT);
  ```
  Helpers: `message(_ id:, thread:, run: String?, role:, at:, text:, createdBy: String? = nil)` (the payload has `createdBy` only when given), `item(_ id:, thread:, run:, ordinal:, type:, status:, at:, payload:)`, `run(_ id:, thread:, status:)`. All calls below use `threadID: "t"`, `since: "2026-11-30T18:00:00.000Z"`, `prompt: "ask"` unless said.
- [x] Write failing tests:
  - Missing file → nil. A database without these tables → nil.
  - Only an older user message (`17:59:59.000Z`) → nil. A user message after `since` in thread `"other"` → nil. An assistant message after `since` → nil.
  - Anchor with no run: user message `u1` at `18:00:01.000Z`, `run_id` NULL, no turn item → `ReplySnapshot(runStatus: nil, items: [])`.
  - Full run. Rows: run `r1` `running` (the earlier turn) with an `assistant_message` item at ordinal `1000009`, text `"old reply"`, updated `18:00:05.000Z`; message `u1` (`18:00:01.000Z`, text `"ask"`, run `r2`); run `r2` `running`; items in `r2`: `2000001 user_message completed {"messageId":"u1"}`, `2000002 command_execution completed`, `2000003 assistant_message completed {"text":"Hello"}`, `2000004 dynamic_tool running`, `2000005 error failed {"failure":{"message":"boom"}}`, `2000006 user_input_request waiting`. Expect `runStatus == "running"` and `items == [("command_execution","completed",""), ("assistant_message","completed","Hello"), ("dynamic_tool","running",""), ("error","failed","boom"), ("user_input_request","waiting","")]`. Nothing from `r1`.
  - Steer: `u1`'s `user_message` item sits at ordinal `1000007` inside run `r1`; `r1` has items at `1000003` (`assistant_message` `"before"`) and `1000008` (`assistant_message` `"after"`). Expect only `"after"`.
  - No turn item yet but the message row has `run_id = 'r2'`: every item of `r2` is returned (anchor ordinal 0).
  - The run row is missing while items exist → `runStatus == nil` with those items.
  - Two user messages after `since`: `u-other` (`18:00:01`, text `"other"`, run `r2`) and `u-mine` (`18:00:02`, text `"ask"`, run `r3`) → the snapshot is `r3`'s. With `prompt: "no such text"` → `r2`'s (the earliest).
  - Agent-made user rows are never the anchor: `u-agent` (`18:00:01`, text `"notice"`, `createdBy: "agent"`, run `r2`) and `u-mine` (`18:00:02`, text `"ask"`, `createdBy: "user"`, run `r3`), called with `prompt: "no such text"` → `r3`'s snapshot. With only `u-agent` after `since` → nil. A user row whose payload has no `createdBy` still counts (the tests above).
  - Bad JSON: an `assistant_message` item with payload `not json` → text `""`; a user message with payload `not json` is still found by time. An item with NULL `type` and `status` comes back as `("", "", "")`.
  - Read-only: copy the check from `ProjectTests.testOpensReadOnly`.
- [x] Run `swift test --filter ReplyDBTests`, see red.
- [x] Implement:
  - `public struct ReplyItem: Equatable { public let type: String; public let status: String; public let text: String; public init(type:status:text:) }`
  - `public struct ReplySnapshot: Equatable { public let runStatus: String?; public let items: [ReplyItem]; public init(runStatus:items:) }`
  - `public func loadReply(databasePath: String, threadID: String, since: String, prompt: String) -> ReplySnapshot?` with the anchor query, the run status query and the items query from "T3 database facts". Nil when the database cannot be opened, a statement cannot be prepared, or no anchor row is found. An empty run id (the `coalesce(…, '')`) returns `ReplySnapshot(runStatus: nil, items: [])` without the two other queries. Read the run's status before its items, so the items are never older than the status they are shown with.
  - Bind text with `sqlite3_bind_text(stmt, n, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))` (SQLITE_TRANSIENT; the existing code only binds an int). Every selected column is wrapped in `coalesce`, so each has text and no per-column nil branch is needed. A small private helper that prepares, binds and steps keeps the three queries short and fully covered.
- [x] Verify: `swift test --filter ReplyDBTests` → pass; `sqlite3 -readonly 'file:/Users/aliirani/.t3/userdata/statev2.sqlite?mode=ro' "EXPLAIN QUERY PLAN <items query with literals>"` → `SEARCH i USING INDEX orchestration_v2_projection_turn_items_run_ordinal_idx`.
- [x] Commit: `Read a send's reply from T3's database`

### Task 1.5: Turn the snapshot into what the panel shows
**Files:** Modify: `Sources/ShotPromptCore/Mirror.swift`, `Tests/ShotPromptCoreTests/MirrorTests.swift`
- [x] Write failing tests for `replyView(_:waited:toThread:)` (helper `snap(_ status: String?, _ items: (String, String, String)...)`; `tool` = `("command_execution","completed","")`; `toThread: false` unless said):
  - `nil`, waited 0 → `phase .sending`, `markdown ""`, `status "waiting for T3…"`, `polling true`, `offersOpen false`. `nil`, waited 20 → status `"T3 has not shown this message yet"`, `polling true`, `offersOpen true`.
  - A send into an open thread with no anchor yet reads as queued: `nil`, waited 0, `toThread: true` → `.queued`, `"queued in T3…"`, `polling true`, `offersOpen false`; waited 20, `toThread: true` → still `"queued in T3…"`, `offersOpen true`.
  - `snap(nil)` (the message is there, T3 has made no run for it yet) → `.sending`, `"waiting for T3…"`, `polling true`, `offersOpen false`, also with `waited: 60`; with `toThread: true` → `.queued`, `"queued in T3…"`. `snap("queued")` → `.queued`, `"queued in T3…"`, polling, for both values of `toThread`.
  - `snap("running")` → `.working`, `"thinking…"`. `snap("preparing")`, `snap("starting")` and an unknown `snap("brand_new")` → `.working`.
  - `snap("running", tool, ("dynamic_tool","running",""))` → `"running 2 tools…"`.
  - `snap("running", tool, ("assistant_message","completed","A"), ("web_search","running",""))` → `markdown "A"`, `"running 1 tool…"` (tools since the last text).
  - `snap("running", ("assistant_message","completed","A"), ("reasoning","running",""), ("assistant_message","completed","B"), ("assistant_message","completed","  \n"))` → `markdown "A\n\nB"`, `"thinking…"`.
  - Each of `file_change`, `file_search`, `subagent` counts as a tool; `checkpoint` and `notification` do not.
  - `snap("running", ("assistant_message","completed","A"), ("user_input_request","waiting",""))` → `.waiting`, `"T3 is waiting for you"`, `markdown "A"`, `polling true`, `offersOpen true`. The same with `approval_request` / `"pending"`, `secret_request` / `"running"`, `link_request` / `"waiting"`.
  - `snap("completed", ("user_input_request","waiting",""))` → `.waiting`, `polling false` (the stale-request shape seen in the real database, here inside this run).
  - `snap("waiting")` → `.waiting`. `snap("running", ("approval_request","completed",""))` → `.working`.
  - `snap("completed", tool, tool, ("assistant_message","completed","Done."))` → `.done`, `"done · 2 tools"`, `polling false`, `offersOpen false`. `snap("completed", ("assistant_message","completed","Hi"))` → `"done"`. `snap("completed", tool)` → `markdown ""`, `"done · 1 tool"`, `offersOpen true`.
  - `snap("failed", ("error","failed","Usage limit reached"))` → `.stopped`, `"T3 failed: Usage limit reached"`, `polling false`, `offersOpen true`. `snap("failed")` → `"T3 failed"`. An error text of 200 characters is cut to 120 ending in `"…"`.
  - `snap("cancelled")`, `snap("interrupted")`, `snap("rolled_back")` → `.stopped`, `"stopped in T3"`.
  - `mirrorKeepsPolling` (`working` = the view of `snap("running")`, `done` = the view of `snap("completed", text "A")`, `done2` = the view of `snap("completed", text "A", text "B")`): `(working, last: nil)` → `true`; `(done, last: nil)` → `true`; `(done, last: working)` → `true`; `(done2, last: done)` → `true`; `(done, last: done)` → `false`.
- [x] Run `swift test --filter MirrorTests`, see red.
- [x] Implement:
  - `public let toolItemTypes: Set<String>`, `requestItemTypes`, `settledItemStatuses`, `settledRunStatuses` with the values from "T3 database facts".
  - `public enum ReplyPhase: Equatable { case sending, queued, working, waiting, done, stopped }`
  - `public struct ReplyView: Equatable { public let phase: ReplyPhase; public let markdown: String; public let status: String; public let polling: Bool; public let offersOpen: Bool }`
  - `public func replyView(_ snapshot: ReplySnapshot?, waited: TimeInterval, toThread: Bool) -> ReplyView`. `toThread` is true for a send into an existing thread (every follow-up is one). Order of the rules: no snapshot (queued when `toThread`, else waiting, then "not shown yet" after `mirrorMissingSeconds`); an open request item or run status `waiting` (before any other run status); no run yet (queued when `toThread`, else waiting); `queued`; `completed`; another settled status; else working.
  - `public func mirrorKeepsPolling(_ view: ReplyView, last: ReplyView?) -> Bool` (`view.polling || view != last`). T3 writes rows a moment after it settles a run (in a real run the status was `completed` at 18:04:13.040 and its last item came at 18:04:13.153), so polling stops only once a settled view comes back unchanged. `markdown` joins the non-blank assistant texts with a blank line. Reuse `cutTitle(_:to:)` for the error text.
- [x] Verify: `swift test --filter MirrorTests` → pass.
- [x] Commit: `Work out the reply text, the status line and when to stop polling`

### Task 1.6: Markdown blocks, inline spans and copy text
**Files:** Create: `Sources/ShotPromptCore/Markdown.swift`, `Tests/ShotPromptCoreTests/MarkdownTests.swift`
- [x] Grammar (pinned; anything else is plain paragraph text as written):
  - Lines split on `\n` after `\r\n` becomes `\n`.
  - Code: a line that starts with three backticks after optional spaces opens a block; the rest of that line up to the first space is the language. The next line that starts with three backticks after optional spaces closes it. Lines between are kept as written. A block that is never closed runs to the end of the text (a reply still arriving).
  - A blank line ends the open paragraph, quote or list item.
  - Heading: one to six `#`, then a space, at the start of the line.
  - Quote: consecutive lines that start with `>`; the `>` and one space after it are removed; the lines are joined with `\n`.
  - List item: optional spaces, then `-`, `*`, `+` or digits with `.` or `)`, then a space and text. `depth` = leading spaces / 2. Bullets get the marker `"•"`, numbered items `"<n>."`. A following line that is none of the above joins the item with a space.
  - Paragraph: other consecutive lines, joined with `\n`.
- [x] Write failing tests for `markdownBlocks`:
  - `"Hello\nworld\n\nBye"` → `[.paragraph("Hello\nworld"), .paragraph("Bye")]`; `"a\r\nb"` → `[.paragraph("a\nb")]`; `""` and `"\n\n"` → `[]`.
  - `"# Title\n## Sub\n####### seven\n#nospace"` → `[.heading(level: 1, text: "Title"), .heading(level: 2, text: "Sub"), .paragraph("####### seven\n#nospace")]`.
  - `"- a\n* b\n  - c\n1. one\n2) two"` → `listItem("•", 0, "a")`, `("•", 0, "b")`, `("•", 1, "c")`, `("1.", 0, "one")`, `("2.", 0, "two")`.
  - `"- a\n  more\n\nafter"` → `[.listItem(marker: "•", depth: 0, text: "a more"), .paragraph("after")]`; `"Intro:\n- a"` → `[.paragraph("Intro:"), .listItem(…"a")]`.
  - `"-not a list\n**bold** line"` → one paragraph with both lines.
  - `"> q1\n>q2\nplain"` → `[.quote("q1\nq2"), .paragraph("plain")]`.
  - `"```swift\nlet a = 1\n\n# not a heading\n```\nafter"` → `[.code(language: "swift", text: "let a = 1\n\n# not a heading"), .paragraph("after")]`.
  - Unclosed: `"text\n```\ncode line"` → `[.paragraph("text"), .code(language: "", text: "code line")]`; `"```"` → `[.code(language: "", text: "")]`.
  - `"| a | b |\n|---|---|"` → one paragraph; `"---"` → `[.paragraph("---")]`.
- [x] Write failing tests for `inlineSpans` (helper `s(_ text:, bold:, italic:, code:)` with `false` defaults):
  - `"plain"` → `[s("plain")]`; `""` → `[]`.
  - `"a **b** c"` → `[s("a "), s("b", bold: true), s(" c")]`.
  - `*i* and` followed by `x` in single backticks → `[s("i", italic: true), s(" and "), s("x", code: true)]`; `"***both***"` → `[s("both", bold: true, italic: true)]`.
  - Links render as `text (url)`: `"[link](https://x.y)"` → `[s("link (https://x.y)")]`; `"see [a **b**](https://x.y) now"` → the spans' texts joined are `"see a b (https://x.y) now"`, `b` is bold, and the address comes once, after the link's last run; an autolink `"<https://x.y>"` → `[s("https://x.y")]` (the text already is the address).
  - `"unclosed **bold"` → the spans' texts joined equal the input and no span is bold (CommonMark leaves an unmatched delimiter as text).
  - Only cases the CommonMark spec documents are pinned to exact spans (emphasis, strong, code span, inline link, autolink). How Foundation splits runs around line breaks is not pinned: `"one\ntwo"` → the joined text, with each run of whitespace folded to one space, is `"one two"`, and no span has a flag.
- [x] Write failing tests for the rest:
  - `copyText(.code(language: "sh", text: "ls"))` → `"ls"`; `copyText(.quote("q"))` → `"q"`; nil for a paragraph, a heading, a list item and a prompt.
  - `mirrorBlocks([MirrorTurn(prompt: "ask", markdown: "A")])` → `[.paragraph("A")]`; with a second turn `MirrorTurn(prompt: "shorter", markdown: "B")` → `[.paragraph("A"), .prompt("shorter"), .paragraph("B")]`; `[]` → `[]`.
  - `firstChange([a, b], [a, b, c])` → 2; `([a, b], [a, x])` → 1; `([a], [a])` → 1; `([], [])` → 0; `([a, b], [a])` → 1.
- [x] Run `swift test --filter MarkdownTests`, see red.
- [x] Implement:
  - `public enum MarkdownBlock: Equatable { case paragraph(String); case heading(level: Int, text: String); case listItem(marker: String, depth: Int, text: String); case code(language: String, text: String); case quote(String); case prompt(String) }` (`prompt` is a follow-up you sent, shown between two replies).
  - `public func markdownBlocks(_ text: String) -> [MarkdownBlock]`
  - `public struct InlineSpan: Equatable { public let text: String; public let bold: Bool; public let italic: Bool; public let code: Bool }`
  - `public func inlineSpans(_ text: String) -> [InlineSpan]`: `(try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible))) ?? AttributedString(text)` on one line; one span per run from `inlinePresentationIntent` (`.stronglyEmphasized`, `.emphasized`, `.code`); after the last run of each link (`run.link`), ` (<address>)` is added in a plain span unless the link's text equals the address; neighbours with the same flags are merged.
  - `public func copyText(_ block: MarkdownBlock) -> String?`
  - `public struct MirrorTurn: Equatable { public let prompt: String; public let markdown: String; public init(prompt:markdown:) }` and `public func mirrorBlocks(_ turns: [MirrorTurn]) -> [MarkdownBlock]` (the first turn's prompt is in the panel's header, so only later turns get a `.prompt` block).
  - `public func firstChange(_ old: [MarkdownBlock], _ new: [MarkdownBlock]) -> Int` (the first index where they differ, else the shorter count).
- [x] Verify: `swift test --filter MarkdownTests` → pass.
- [x] Commit: `Parse a reply's markdown into blocks and spans`
- [x] Push and check CI before any shell work: `git push -u origin t3/mirror-t3-responses`, then open a draft PR (`GH_TOKEN=$(gh auth token --user aliir74) gh pr create --draft --title "Show the T3 reply in the panel after a send" --body-file <scratch file outside the repo>`, the body being the `> [!NOTE]` / `> Claude writing on behalf of Ali.` callout, a blank line, and one line saying the description follows). `inlineSpans` runs Foundation's parser, and CI's `macos-15` runner can carry another Foundation than this Mac.
- [x] Verify: `GH_TOKEN=$(gh auth token --user aliir74) gh pr checks --watch` → the `Tests` check is `pass` on the Task 1.6 commit. If an inline test fails only on CI, loosen that test to the joined-text form above and note it under Decisions; do not start Phase 2 on a red check.

### Task 1.7: Panel rules and layout while a reply shows
**Files:** Modify: `Sources/ShotPromptCore/Decisions.swift`, `Sources/ShotPromptCore/Layout.swift`, `Sources/ShotPromptCore/Mirror.swift`, `Tests/ShotPromptCoreTests/DecisionTests.swift`, `Tests/ShotPromptCoreTests/LayoutTests.swift`, `Tests/ShotPromptCoreTests/MirrorTests.swift`
- [x] Write failing tests:
  - `captureAction(hasText: false, editable: true, count: 0, mirroring: true)` → `.addImage`; `count: 3` → `.addImage`; `count: 4` → `.full`; `(hasText: false, editable: true, count: 0, pasteIntoT3: true, mirroring: true)` → `.addImage` (the open reply panel wins over the paste into T3 and over a new icon); `(hasText: true, editable: false, count: 0, mirroring: true)` → `.ignore` (a follow-up is being sent). Every existing assertion still passes.
  - `emptyPanelCloses(hasText: false, menuOpen: false, popupOpen: false, sent: false, mirroring: false)` → `true`; `false` when any one of the five is `true` (five assertions).
  - `textCommand("insertTab:", hasPicker: true, mirroring: true)` → `.none`; `textCommand("insertNewline:", hasPicker: true, mirroring: true)` → `.send`; `textCommand("cancelOperation:", hasPicker: false, mirroring: true)` → `.dismiss`.
  - `mirrorClickFocuses(keyable: false, onButton: false)` → `true`; `(false, true)` → `false`; `(true, false)` → `false`.
  - `captureNumber(index: 0, hasFirst: true)` → 2; `(0, false)` → 1; `(3, false)` → 4.
  - `mirrorCaptureCount(mirroring: false, extra: 0)` → 1; `(false, 2)` → 3; `(true, 0)` → 0; `(true, 4)` → 4 (a follow-up has no first capture, so its count starts at 0).
  - `followupPayload` with `typed: "why?"`, `context: CaptureContext(appName: "Chrome")`, `images: [/a.png, /w.png]` (the first capture and its window shot), `extra: [/b.png]`: `mirroring: false` → `prompt == promptWithContext("why?", context, captures: 2)` and `images == [/a.png, /w.png, /b.png]`; `mirroring: true` → `prompt == "why?"` (no capture-context block: it went with the first message) and `images == [/b.png]`; `mirroring: true, extra: []` → `images == []`.
  - `statusHeld(sending: false, failed: false, typedSinceFailure: false)` → `false`; `(true, false, false)` → `true`; `(false, true, false)` → `true`; `(false, true, true)` → `false`; `(true, true, true)` → `true`.
  - `replyChrome(view:hasURL:)`, with views from `replyView`: the waiting view (`markdown "A"`), `hasURL: true` → `ReplyChrome(showsOpen: true, showsCopy: true, tone: .attention)`; the same with `hasURL: false` → `showsOpen false`; the done view with text → `(false, true, .normal)`; the done view of a tools-only run (`offersOpen true`, `markdown ""`), `hasURL: true` → `(true, false, .normal)`; the failed view, `hasURL: true` → `(true, false, .error)`; the working view with no text → `(false, false, .normal)`.
  - `fitMirror(replyContent: 100, promptHeight: 18, chips: 0, visibleHeight: 900)` → `replyY 68`, `replyHeight 100`, `scrolls false`, `panelHeight 260`. `replyContent: 1000` → `replyHeight 420`, `scrolls true`, `panelHeight 580`. `replyContent: 1000, visibleHeight: 400` → `replyHeight 224`, `panelHeight 384`. `replyContent: 10` → `replyHeight 44`, `scrolls false`. `replyContent: 500, visibleHeight: 100` → `replyHeight 44`, `scrolls true`. `replyContent: 100, promptHeight: 36, chips: 24` → `replyY 110`, `panelHeight 302`.
  - `followsBottom(visibleMaxY: 500, documentHeight: 510)` → `true`; `(300, 510)` → `false`; `(200, 100)` → `true`.
- [x] Run `swift test --filter 'DecisionTests|LayoutTests|MirrorTests'`, see red.
- [x] Implement in `Decisions.swift`:
  - `captureAction` gets a trailing `mirroring: Bool = false`: when set, `editable ? (count < maxCaptures ? .addImage : .full) : .ignore`, before the `hasText` guard.
  - `public func emptyPanelCloses(hasText: Bool, menuOpen: Bool, popupOpen: Bool, sent: Bool, mirroring: Bool) -> Bool`
  - `textCommand` gets a trailing `mirroring: Bool = false`; Tab opens the popup only when `hasPicker && !mirroring`.
  - `public func mirrorClickFocuses(keyable: Bool, onButton: Bool) -> Bool`
  - `public func captureNumber(index: Int, hasFirst: Bool) -> Int`
  - `public func mirrorCaptureCount(mirroring: Bool, extra: Int) -> Int` (`mirroring ? extra : 1 + extra`, the `count` that `captureAction` gets).
- [x] Implement in `Mirror.swift`:
  - `public func followupPayload(typed: String, context: CaptureContext, images: [URL], extra: [URL], mirroring: Bool) -> (prompt: String, images: [URL])`: not mirroring, `(promptWithContext(typed, context, captures: 1 + extra.count), images + extra)`, which is what `send()` builds today; mirroring, `(typed, extra)`.
  - `public func statusHeld(sending: Bool, failed: Bool, typedSinceFailure: Bool) -> Bool` (`sending || (failed && !typedSinceFailure)`): while a follow-up is being sent, and while its failure shows and you have not typed since, a poll of the earlier turn must not overwrite the status line.
  - `public enum StatusTone: Equatable { case normal, attention, error }`, `public struct ReplyChrome: Equatable { public let showsOpen: Bool; public let showsCopy: Bool; public let tone: StatusTone }` and `public func replyChrome(view: ReplyView, hasURL: Bool) -> ReplyChrome`: `showsOpen = view.offersOpen && hasURL`; `showsCopy = !view.markdown.isEmpty`; `tone` is `.attention` for `.waiting`, `.error` for `.stopped`, else `.normal`.
- [x] Implement in `Layout.swift`:
  - `public enum MirrorMetrics { header = 84 (the thumbnail row: PanelMetrics.thumb + 20), gap = 8, minReply = 44, maxReply = 420, followSlack = 24 }`
  - `public struct MirrorFit: Equatable { public let replyY: CGFloat; public let replyHeight: CGFloat; public let scrolls: Bool; public let panelHeight: CGFloat }`
  - `public func fitMirror(replyContent: CGFloat, promptHeight: CGFloat, chips: CGFloat, visibleHeight: CGFloat) -> MirrorFit`: `replyY = PanelMetrics.bottom + chips + promptHeight + gap`; `room = visibleHeight - 16 - replyY - gap - header`; `cap = max(minReply, min(maxReply, room))`; `replyHeight = min(max(ceil(replyContent), minReply), cap)`; `scrolls = ceil(replyContent) > cap`; `panelHeight = replyY + replyHeight + gap + header`.
  - `public func followsBottom(visibleMaxY: CGFloat, documentHeight: CGFloat) -> Bool` (`documentHeight - visibleMaxY <= MirrorMetrics.followSlack`).
- [x] Verify: `swift test --filter 'DecisionTests|LayoutTests|MirrorTests'` → pass; `swift build` → `Build complete!`.
- [x] Commit: `Add the panel rules and layout for a reply that stays open`

### Verification
- [x] `scripts/coverage.sh` ends with `coverage: 100.00% >= 100%` and lists `Mirror.swift` and `Markdown.swift` with 0 missed lines.
- [x] `swift build -c release --product ShotPrompt` → `Build complete!`.
- [x] `git diff main --stat -- Sources/ShotPrompt/main.swift` → no output (the shell is untouched and behaves as before).
- [x] `git push`, then `gh pr checks --watch` on the draft PR from Task 1.6 → `pass` on the Task 1.7 commit (coverage 100% and the release build on `macos-15`). **Phase 3 run:** CI was green on Phase 2's head, which carries the Task 1.7 code.

## Phase 2: AppKit shell (stay open, show the reply, follow up)

Shell tasks have no unit tests. Each ends with `swift build -c release --product ShotPrompt` plus named live checks on the fixture from Task 2.1. Take the screen lease once before the first live check, the way `~/.claude/conventions/visual-verification.md` ("Take a screen lease first") says: run `screen-lease request --est 90m --why "ShotPrompt reply mirror live checks"` in Bash with `run_in_background: true` and `timeout: 7200000`, call `t3_background_wait` with that task id and end the turn; the thread is re-invoked when the command exits. On `granted`, do the screen work, keep the pointer and the panel on the built-in laptop display, and run `screen-lease release` after the last check of the session; on `timeout`, end the turn as waiting on Ali. Never run the request in the foreground: it blocks until Ali answers. Send special keys with `osascript -e 'tell application "System Events" to key code N'` (Return 36, Esc 53, Tab 48); for Shift+Return use `key code 36 using shift down`. Open the panel with `cliclick kp:space` on the icon, never a real letter.

### Task 2.1: Fixture database, a dispatcher that prints a URL, and a feeder
**Files:** Create (outside the repo, in a scratch folder `$S`): `$S/make-fixture.sh`, `$S/fake-dispatch`, `$S/feed.sh`, `$S/fixture.sqlite`, `$S/projects/*`, `$S/caps/`, `$S/neutral.png`
- [x] Time stamps in all three scripts come from SQLite, never from `date` (BSD `date` has no milliseconds): `strftime('%Y-%m-%dT%H:%M:%fZ','now')` gives `2026-11-30T18:50:41.991Z`, T3's own shape. Every inserted row sets its `thread_id` and its time column (`created_at` on messages, `updated_at` on turn items and threads); every turn item and the message row also set `run_id`. An `UPDATE` of a turn item sets `updated_at` again.
- [x] `make-fixture.sh`: 8 empty folders under `$S/projects/` with invented names (`notes`, `web-shop`, `blog`, `cli-tool`, `ios-app`, `docs`, `infra`, `playground`), `$S/projects/blog/draft.txt` (two invented lines), and an SQLite file in WAL mode (`PRAGMA journal_mode=WAL`, as the real one) with five tables: `projection_projects` and `orchestration_v2_projection_threads` (columns from `ThreadTests.schema`), plus the three tables of Task 1.4's test schema. Insert the 8 projects and 3 open threads with invented titles, one of them `Proofread my draft` with id `11111111-1111-4111-8111-111111111111`. Each thread row has `payload_json = '{}'` (`loadThreads` skips a row whose payload is not valid JSON) and `updated_at = strftime('%Y-%m-%dT%H:%M:%fZ','now','-5 minutes')`.
- [x] `fake-dispatch` (`#!/bin/sh`): reads `--thread ID` when given (else the id `22222222-2222-4222-8222-222222222222`, inserting a thread row `Fixture reply` for it once, with a project id, `payload_json = '{}'` and `updated_at` now), takes the last argument as the prompt, appends its whole argument list to `$S/dispatch.log`, and exits 1 with `boom` on stderr when the prompt is `fail`. It then sleeps `${FEED_DELAY:-0}` seconds (so `FEED_DELAY=2` holds the panel on `launching…` long enough to capture). With `FEED_MODE=silent` it writes nothing more and only prints the URL. Otherwise it reads one time stamp (`NOW=$(sqlite3 :memory: "select strftime('%Y-%m-%dT%H:%M:%fZ','now')")`) and inserts, in one transaction: a user message row (new id from `uuidgen`, `thread_id`, `run_id` = the new run's id, `role = 'user'`, `created_at = $NOW`, payload `json_object('text', <prompt>, 'createdBy', 'user')`), the run row (`running`, or `queued` when `FEED_MODE=queued`) and the run's `user_message` item (ordinal `<n>000001`, `status = 'completed'`, `updated_at = $NOW`, the same as the message's `created_at`, payload `json_object('messageId', <message id>)`), as T3 does for an idle thread. Then it starts `feed.sh <thread> <message id> <run id>` detached with stdin, stdout and stderr on `/dev/null` (an open stdout would keep `dispatch()` waiting for the pipe to close), prints `http://127.0.0.1:3773/env-fixture/<thread>` and exits 0.
- [x] `feed.sh <thread> <message id> <run id>`: fills the run `fake-dispatch` made, one row at a time with `sleep` between, picked by `FEED_MODE` (read from the environment `fake-dispatch` was started in):
  - default: 1 s `command_execution` `running`; 2 s it becomes `completed` and a `dynamic_tool` `running` is added; 3 s the tool completes and an `assistant_message` arrives with a paragraph holding bold, italic, inline code and a `[link](https://example.com)`, then a three-item list; 5 s a `web_search` `running`; 6 s it completes and a second `assistant_message` arrives with a fenced `swift` code block and a two-line quote; 7 s the run becomes `completed`.
  - `queued`: after 3 s the run row goes from `queued` to `running`, then the default.
  - `grow`: one `assistant_message` row. Its text starts as one fixed paragraph, a blank line and a first sentence; the second paragraph is then updated in place eight times, a sentence longer each 0.4 s.
  - `long`: 40 `assistant_message` rows of two sentences each, 0.3 s apart.
  - `waiting`: the default up to the first text, then a `user_input_request` item with status `waiting`; the run stays `running`.
  - `fail`: one tool, then an `error` item `failed` with `{"failure":{"message":"Usage limit reached"}}` and the run `failed`.
  - `silent`: `feed.sh` is not started (see `fake-dispatch`).
  The run ordinal `<n>` is 1 + the number of run rows of the thread, so a follow-up gets its own run.
- [x] Create `$S/neutral.png` (a plain shape on a flat colour): no personal or work data. Open `$S/projects/blog/draft.txt` in TextEdit on the laptop display; TextEdit with that document in front is the stock app for every live check.
- [x] Live-run command, used by every later live check (change only the environment and the launch arguments):
  ```bash
  swift build && SHOT_PROMPT_CAPTURE_DIR=$S/caps SHOT_PROMPT_T3_DB=$S/fixture.sqlite SHOT_PROMPT_CWD=$S/projects/notes SHOT_PROMPT_DISPATCH=$S/fake-dispatch .build/debug/ShotPrompt -showMenuBarIcon NO -contextURL NO -target command
  ```
  A capture is `cp $S/neutral.png $S/caps/SCR-$(date +%s).png` with TextEdit in front and the pointer on the laptop display. An unbundled debug binary keeps its settings under the `ShotPrompt` defaults domain; launch arguments override them for one run.
- [x] Verify: `$S/fake-dispatch --cwd /tmp --image $S/neutral.png "hello"` prints `http://127.0.0.1:3773/env-fixture/22222222-2222-4222-8222-222222222222` and returns at once; 8 s later `sqlite3 $S/fixture.sqlite "select status from orchestration_v2_projection_runs"` → `completed` and `select count(*) from orchestration_v2_projection_turn_items` → `6`; `select count(*) from orchestration_v2_projection_turn_items where run_id is null or thread_id is null or updated_at not like '20__-__-__T__:__:__.___Z'` → `0`; `select m.run_id = i.run_id and m.created_at = i.updated_at from orchestration_v2_projection_messages m join orchestration_v2_projection_turn_items i on json_extract(i.payload_json,'$.messageId') = m.message_id` → `1`. `FEED_DELAY=2 $S/fake-dispatch --cwd /tmp "x"` takes 2 s to print. On the current commit, the live-run command plus a capture and Enter closes the panel at once (today's behaviour).
- [x] Commit: none (scratch files outside the repo).

### Task 2.2: Stay open after Enter, give the keys back, poll, close on X or Esc (decisions 1, 2, 5, 6, 7)
**Files:** Modify: `Sources/ShotPrompt/main.swift`; if the Shift check below says so: `Sources/ShotPromptCore/Decisions.swift`, `Tests/ShotPromptCoreTests/DecisionTests.swift`
- [x] Add `final class FirstMouseButton: NSButton` (`acceptsFirstMouse` → `true`, `refusesFirstResponder = true`) at file scope next to `ClickView`, above `Controller`, so every later use compiles. Buttons of this class work on the first click while the panel does not have the keys.
- [x] `PromptPanel`: add `var onMouseDown: ((NSEvent) -> Void)?` and override `sendEvent(_:)` to call it for `.leftMouseDown` before `super.sendEvent`.
- [x] `Controller` state: `private struct MirrorState { let threadID: String; var url: URL?; var toThread: Bool; var since: String; var prompt: String; var started: Date; var typed: String; var turns: [MirrorTurn] }`, `private var mirror: MirrorState?` (the name `Mirror` would hide Swift's own `Mirror` type), `private var mirrorGen = 0`, `private var mirrorView: ReplyView?`, `private let mirrorQueue = DispatchQueue(label: "ShotPrompt.mirror", qos: .utility)`. Declare here, too, what Tasks 2.3 and 2.4 fill in, so `dismiss()` can reset all of it from the start: the views `sentLabel: NSTextField?`, `closeButton: NSButton?`, `replyScroll: NSScrollView?`, `replyStack: NSStackView?`, `copyButton: NSButton?`, `openButton: NSButton?`, and `shownBlocks: [MarkdownBlock] = []`, `followUpSending = false`, `followUpFailed = false`, `typedSinceFailure = false`.
- [x] `textView(_:doCommandBy:)`: pass `mirroring: mirror != nil` to `textCommand`, and call `send(shift: NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false)`.
- [x] `send(shift:)`: take `let started = Date()` before `deliver` runs; `let mirrors = mirrorsReply(setting: mirrorRepliesSetting(UserDefaults.standard.object(forKey: mirrorRepliesKey)), shift: shift, app: app)`. In the completion, after the `lastTarget` bookkeeping and the `self.field === f` check: `if let m = mirrorStart(ok: ok, output: out, target: sentTo, mirrors: mirrors) { self.startMirror(m, typed: typed, prompt: prompt, started: started, toThread: <sentTo is .thread>); return }`, then the existing `switch outcome` unchanged.
- [x] `startMirror(_:typed:prompt:started:toThread:)`, first turn:
  - Set `mirror` first (`since: mirrorSince(sendStarted: started)`, `turns: []`), `mirrorGen += 1`, `mirrorView = nil`, `idleTimer?.invalidate()`. The panel's resign-key observer fires during the hand-back below and must already see the mirror, the same trap as the popup.
  - `picked = .thread(id: m.threadID)` and `target = picked!`, so a follow-up goes through the existing `--thread` path and `lastTarget` names the thread. Hide `chip` and `gear`.
  - Drop what was sent: `contextReads += 1` first (a window read still running must not put its context and chips back), then `Self.discard(window?.windowShot)`, `window = nil`, `context = CaptureContext()`, `removedKinds = []`, `extraImages = []`, `layoutChips()`. `image` stays: it is the thumbnail and keeps `send()`'s guard true.
  - Header: `sentLabel` right of the thumbnail (12 pt, `secondaryLabelColor`, two lines, tail truncation, `typed` as text and toolTip) and `closeButton` (`FirstMouseButton`, `xmark` symbol, top right, action `closeMirror` → `dismiss()`), both with `autoresizingMask = [.minYMargin]` so they keep to the top edge. The top 24 pt is the transparent title bar (`PanelMetrics.top`): if a click on the `×` there drags the panel instead of closing it, move the button just below that strip.
  - The prompt view becomes the follow-up box: `f.string = ""`, `f.placeholder = "Type a follow-up"`, `f.isEditable = true`, `chipViews` enabled. It stays `field`, so `hasText`, `refocus()`, the `self.field === f` checks and dictation keep working.
  - Status label: the text of `replyView(nil, waited: 0, toThread: toThread).status` (`waiting for T3…` for a new thread, `queued in T3…` for an open one; no status string is written in the shell) in `secondaryLabelColor`, toolTip nil, moved left to the gear's x and widened to the row.
  - Keys back to the app in front, as `showNotice` does: `p.keyable = false`, `p.animationBehavior = .none`, `p.orderOut(nil)`, `p.orderFrontRegardless()`.
  - `p.onMouseDown = { [weak self] e in self?.mirrorClicked(e) }`, then `fitPrompt()` and `pollMirror()`.
- [x] `mirrorClicked(_:)`: `let onButton = p.contentView?.hitTest(e.locationInWindow) is NSButton`; when `mirrorClickFocuses(keyable: p.keyable, onButton: onButton)`: `p.keyable = true`, `refocus()`.
- [x] `pollMirror()`: capture `mirrorGen`, the mirror's `threadID`, `since`, `prompt` and `config.t3Database`; on `mirrorQueue` call `loadReply`; back on the main queue return when the generation changed or `mirror` is nil; `let view = replyView(snapshot, waited: Date().timeIntervalSince(started), toThread: mirror.toThread)`; `let again = mirrorKeepsPolling(view, last: mirrorView)`; when `view != mirrorView`, store it and call `showReply(view)` (in this task: status text only); when `again`, schedule the next `pollMirror()` `mirrorPollSeconds` later with the same generation check. The next poll is always scheduled after the last one returned, never on a repeating timer.
- [x] `dismissIfEmpty()`: replace the `if hasText || menuOpen || popup != nil || sent` line with `guard emptyPanelCloses(hasText: hasText, menuOpen: menuOpen, popupOpen: popup != nil, sent: sent, mirroring: mirror != nil) else { return }`. This one guard covers the idle timer, the resign-key observer, the app-switch observer and the popup's lost-key path.
- [x] `layoutStatus()` returns at once while `mirror != nil` (the chip is hidden, and `retarget()` still runs on a settings change). The panel's resign-key observer also sets `keyable = false` while a mirror is open, so a later click on a button does not take the keys from your app.
- [x] `fitPrompt()`: when `mirror != nil`, after the follow-up box's own fit, take `let m = fitMirror(replyContent: replyScroll?.documentView?.frame.height ?? 0, promptHeight: fit.height, chips: chipsHeight, visibleHeight: (p.screen ?? NSScreen.main!).visibleFrame.height)` and use `m.panelHeight` in place of `fit.panelHeight` for `panelTarget` and `grownFrame` (the existing animation and popup placement stay). In this task there is no reply view yet, so the content is 0 and the reply area is `MirrorMetrics.minReply` tall: the header (thumbnail, sent prompt, `×`) and the follow-up box get their own rows and do not overlap.
- [x] `dismiss()`: `mirrorGen += 1`, `mirror = nil`, `mirrorView = nil`, `shownBlocks = []`, `followUpSending = false`, `followUpFailed = false`, `typedSinceFailure = false`, `panel?.onMouseDown = nil` (before `panel = nil`), and `replyScroll`, `replyStack`, `copyButton`, `openButton`, `sentLabel`, `closeButton` all set to nil.
- [x] Shift check: add a temporary `NSLog("selector %@", NSStringFromSelector(selector))` in `textView(_:doCommandBy:)`, run once, press Shift+Return in the prompt and read `/tmp/shot-prompt.log` or the terminal. Expected `insertNewline:`. If another selector arrives, add it to `textCommand`'s `.send` case in Core with a test in this same commit. Remove the log line.
- [x] Verify: `swift build -c release --product ShotPrompt` → `Build complete!`; `scripts/coverage.sh` → `coverage: 100.00% >= 100%`. Live (fixture):
  1. Capture, type `hello`, Return (target `+ notes`): the panel stays and grows by the reply row, the header shows `hello` clear of the follow-up box, and the status goes `thinking…` (the first label, `waiting for T3…`, is replaced by the first poll within milliseconds here; checks 7 and 8 prove the first labels) → `running 1 tool…` → `running 2 tools…` → `thinking…` (the first text is in) → `running 1 tool…` → `thinking…` (the second text is in) → `done · 3 tools`. During it, `osascript -e 'tell application "System Events" to get name of first application process whose frontmost is true'` prints `TextEdit`, and three typed letters land in `draft.txt` (undo them).
  2. Wait 15 s, click another app's window and come back: the panel is still there.
  3. Click the panel's `×`: it closes and TextEdit stays frontmost.
  4. Again as in 1, then click the follow-up box and press Esc: the panel closes.
  5. Shift+Return with the setting on: the panel closes at once (new thread), as before this change. Relaunch with `-mirrorReplies NO`: Return closes at once; Shift+Return stays open and shows the status line.
  6. Pick the thread `Proofread my draft` in the popup, Return: no `✓ Added to` notice; the panel stays and the status runs as in 1 (its first label, `queued in T3…` for a send into an open thread, is too short to see here and is proven by check 7).
  7. `FEED_MODE=silent` in the launch environment (the URL is printed, no rows are written): a send to a project stays on `waiting for T3…` and after 20 s shows `T3 has not shown this message yet`; a send to `Proofread my draft` stays on `queued in T3…`. Relaunch with `SHOT_PROMPT_DISPATCH=/usr/bin/true` (prints no URL): a send to a project closes at once, as today.
  8. `FEED_MODE=queued` in the launch environment: the status reads `queued in T3…` for about 3 s, then runs as in 1.
- [x] Commit: `Keep the panel open after a send to T3 and follow the reply's status`

### Task 2.3: Show the reply: markdown, growth, scrolling, copy, Open in T3 (decisions 3, 8 and the defaults)
**Files:** Modify: `Sources/ShotPrompt/main.swift`
- [x] Views, built in `startMirror` on the first turn (their properties and their reset in `dismiss()` are in Task 2.2): `replyScroll` (an `NSScrollView` with `ThinScroller`, no background, `x = 12`, width `PanelMetrics.width - 24`), its document view (a flipped container) holding `replyStack` (a vertical `NSStackView`, spacing 8, leading alignment, pinned to the container's top, leading and trailing edges, so its width is the scroll view's content width), `copyButton` (`FirstMouseButton` titled `Copy`, at the right end of the status row where the chip was) and `openButton` (`FirstMouseButton` titled `Open in T3`, link-coloured, left of `copyButton`).
- [x] `func blockView(_ block: MarkdownBlock) -> NSView`, one small view per block:
  - No reply label is selectable: a click anywhere on the reply must leave the follow-up box as the first responder (decision 10), and the copy buttons cover copying.
  - Every wrapping label gets `preferredMaxLayoutWidth = replyScroll.contentSize.width - indent`, where `indent` is what its box takes on the sides (0 for a paragraph, a heading and a list item; the padding and the copy button's column for a code box; the bar and its gap for a quote). Without it a wrapping label reports a one-line height and the reply's height comes out wrong.
  - Paragraph, heading, list item: a wrapping label whose attributed text comes from `inlineSpans(text)`: 13 pt system; bold and italic through font traits; `code` spans in 12 pt monospaced on a faint background; a link arrives from Core already as `text (url)` and is drawn as plain text. Heading: 14 pt semibold for levels 1 and 2, 13 pt semibold below. List item: `"<marker>\t"` in front, with a paragraph style whose `firstLineHeadIndent` is `depth * 14` and `headIndent` is `depth * 14 + 16`.
  - Code: a rounded box (`labelColor` at 0.08 alpha, radius 6) holding a 12 pt monospaced label with the text as written, and a copy `FirstMouseButton` (`doc.on.doc` symbol) at its top right.
  - Quote: a 3 pt bar on the left, the text in `secondaryLabelColor`, and the same copy button at the top right.
  - Prompt: a hairline, then `You: <text>` in 11 pt `secondaryLabelColor`.
  - A copy button carries its text (`copyText(block)`) in a small `FirstMouseButton` subclass property; its action puts that string on `NSPasteboard.general` and shows a checkmark for a second.
- [x] `showReply(_ view: ReplyView)`:
  - `let stick = followsBottom(visibleMaxY: replyScroll.contentView.bounds.maxY, documentHeight: replyScroll.documentView!.frame.height)`, read before anything changes.
  - `let blocks = mirrorBlocks(mirror.turns + [MirrorTurn(prompt: mirror.typed, markdown: view.markdown)])`; `let from = firstChange(shownBlocks, blocks)`; remove the arranged subviews from index `from` on and append `blockView` for `blocks[from...]`; `shownBlocks = blocks`. Unchanged blocks keep their views.
  - After the subviews changed: `replyStack.layoutSubtreeIfNeeded()`, then set the document container's frame to the content width by `replyStack.fittingSize.height`. That frame height is the one document height everywhere: for `followsBottom` above and for `fitMirror` in `fitPrompt()`.
  - `let chrome = replyChrome(view: view, hasURL: mirror.url != nil)`: `openButton.isHidden = !chrome.showsOpen`, `copyButton.isHidden = !chrome.showsCopy`, and the status colour from `chrome.tone` (`.attention` `systemOrange`, `.error` `systemRed`, `.normal` `secondaryLabelColor`).
  - Status text: `view.status`, unless `statusHeld(sending: followUpSending, failed: followUpFailed, typedSinceFailure: typedSinceFailure)` (always false until Task 2.4 sets the flags).
  - Status width, set again on every `showReply` because the buttons come and go: `status.frame.size.width = openButton.frame.minX - status.frame.minX - 8` while `openButton` shows; with it hidden, the same from `copyButton.frame.minX`; with both hidden, from the row's right edge (content width − 12).
  - `fitPrompt()`, then scroll the reply to its end when `stick`.
- [x] `fitPrompt()`: the `MirrorFit` that Task 2.2 already takes now also places the reply: `replyScroll.frame` = (12, `m.replyY`, width − 24, `m.replyHeight`) and `replyScroll.hasVerticalScroller = m.scrolls`. Its `replyContent` is the document container's frame height that `showReply` just set.
- [x] `copyButton` action: the latest reply's markdown source (`mirrorView?.markdown`) goes on the pasteboard; the title reads `Copied` for a second.
- [x] `openButton` action: open `mirror.url` with the T3 app when it is installed (`NSWorkspace.shared.urlForApplication(withBundleIdentifier: t3BundleID)`, then `NSWorkspace.shared.open([url], withApplicationAt:configuration:)`; T3 registers as a viewer for `http` links), else `NSWorkspace.shared.open(url)`.
- [x] Verify: `swift build -c release --product ShotPrompt` → `Build complete!`. Live (fixture), one screenshot per check, cropped to the panel, and looked at:
  1. Default feed: the first text block shows bold, italic, inline code, the link as `link (https://example.com)` and a three-item list, each wrapped line fully visible (no label cut to one line); the second adds a grey code box and a barred quote, each with a copy button; the panel grows downward from its top edge with each block; the status ends on `done · 3 tools`.
  2. Click the code block's copy button: `pbpaste` prints the code as written; the quote's button gives the quote's two lines without `>`; `Copy` gives the whole reply's markdown source (both text blocks, a blank line between). After the three clicks, three typed letters land in `draft.txt` (undo them): the clicks did not take the keys.
  3. `FEED_MODE=long`: the panel stops growing at the cap and the reply scrolls, staying on the newest text. Scroll up with the wheel (post a scroll-wheel `CGEvent` at the panel, or hand it to Codex computer use with the laptop-display rectangle): the view stays where it is while rows keep arriving; scroll back to the end and it follows again.
  4. `FEED_MODE=grow`: the second paragraph grows in place while the first keeps its view. Proof: a temporary `NSLog("block0 %@", String(describing: ObjectIdentifier(replyStack.arrangedSubviews[0])))` at the end of `showReply` prints the same identifier for all eight updates. Remove the log line afterwards.
  5. `FEED_MODE=waiting`: orange `T3 is waiting for you` with `Open in T3`; the status still reads so 10 s later.
  6. `FEED_MODE=fail`: red `T3 failed: Usage limit reached` with `Open in T3`.
  7. Near the bottom of the screen (drop the capture low on the display): the panel moves up instead of leaving the screen.
  8. With a finished reply and TextEdit in front, click in the middle of the reply text and type three letters: they land in the follow-up box, not in TextEdit and not nowhere.
- [x] Commit: `Show the T3 reply under the prompt with markdown and copy buttons`

### Task 2.4: Follow-ups and captures that join the open reply (decisions 4, 9, 10)
**Files:** Modify: `Sources/ShotPrompt/main.swift`
- [x] `send(shift:)`: replace the two lines that build `prompt` and `images` with `let payload = followupPayload(typed: typed, context: context, images: [url] + [context.windowShot].compactMap { $0 }, extra: extraImages, mirroring: mirror != nil)` and use `payload.prompt` and `payload.images`. A first send gets what it gets today; a follow-up sends the typed text alone and only the captures added since (none is fine). `sentTo` is the stored `.thread(id:)` target, so `sendArguments` yields `--thread` and the status reads `sending…`. At the start of a send: `followUpSending = mirror != nil`, `followUpFailed = false`, `typedSinceFailure = false`.
- [x] `startMirror` for a later turn (`mirror != nil`): append `MirrorTurn(prompt: old.typed, markdown: mirrorView?.markdown ?? "")` to `turns`; set `since`, `prompt`, `typed`, `started` from the new send and `toThread = true`; keep `url` unless the new `MirrorStart` carries one; `mirrorGen += 1` (the earlier turn's polling stops), `mirrorView = nil`, `followUpSending = false`. Make the box ready for the next follow-up, because `send()` left it locked: `f.string = ""`, `f.isEditable = true`, `f.placeholder = "Type a follow-up"`, `chipViews` enabled, `extraImages = []`, `layoutChips()`. Set the status from `replyView(nil, waited: 0, toThread: true).status`, give the keys back (`keyable = false`, `orderOut`, `orderFrontRegardless`) and call `pollMirror()`.
- [x] A failed follow-up takes the existing `.failure` branch: red `failed: …` in the status row, the box editable again with its text; also `followUpSending = false`, `followUpFailed = true`. The mirror is untouched, so the reply on screen stays and its polling goes on; `showReply` asks `statusHeld(…)` (Task 2.3), so a poll of the earlier turn does not overwrite `sending…` or `failed: …`. `textDidChange`: when `followUpFailed`, set `typedSinceFailure = true` and put the last view's status text and colour back (`mirrorView`, through the same code `showReply` uses).
- [x] A follow-up that does not mirror (Shift+Enter with the setting on, or plain Enter with it off): `mirrorStart` gives nil, so the completion reaches the existing `switch outcome`, and `.notice` shows `✓ Added to <thread>` for a second and closes the panel. Before `showNotice` in that branch, `mirrorGen += 1` when `mirror != nil`, so a late poll cannot write over the notice.
- [x] `show(_:)`: call `captureAction(hasText: hasText && !sent, editable: field?.isEditable ?? true, count: mirrorCaptureCount(mirroring: mirror != nil, extra: extraImages.count), pasteIntoT3: toT3, mirroring: mirror != nil)`. The `.addImage` and `.full` branches are unchanged.
- [x] `layoutChips()`: both kinds of chip are built as `FirstMouseButton` instead of `NSButton` (the context chips at `NSButton(title: chip.label, …)` and the capture chips at `NSButton(title: "Capture \(i + 2)", …)`, lines 772 and 790 today), so a chip can be removed with one click while the panel does not have the keys. The capture chips' title and toolTip use `captureNumber(index: i, hasFirst: mirror == nil)`.
- [ ] Verify: `swift build -c release --product ShotPrompt` → `Build complete!`. Live (fixture):
  1. After a reply is done, click the follow-up box (it takes typing; TextEdit stays frontmost), type `shorter`, Return: the first reply stays, a `You: shorter` line follows, the new reply arrives under it, and the keys are back in TextEdit. `tail -1 $S/dispatch.log` shows `--thread 22222222-2222-4222-8222-222222222222`, no `--image`, and `shorter` as the last argument.
  2. Two more follow-ups in a row, `again` and then `third`, each after the reply before it is done: each time the box is empty, editable and shows `Type a follow-up`, a `You: …` line and a reply are added, and `grep -c -- '--thread' $S/dispatch.log` goes up by one.
  3. With the panel open and not focused, drop a capture: no icon appears; a `Capture 1` chip shows over the follow-up box. Drop four more: the fifth is refused with `4 captures at most; remove one to add another`. Click a chip once, with TextEdit still holding the keys: it goes. Type `and these`, Return: the log line has `--thread` and three `--image` paths.
  4. Type `fail`, Return: red `failed: boom`, the earlier reply still on screen, the box editable with `fail` in it; the red text stays for 5 s; typing one more letter puts the reply's own status line back.
  5. Send a follow-up while a reply is still arriving (`FEED_MODE=long`): the earlier reply stops where it was, the status reads from the new turn.
  6. **Unverified (Phase 2 run):** skipped, because it takes over Ali's live T3 window and needs his OK first. Relaunch with `-pasteIntoT3 YES`, open a mirror, bring T3 Code to the front and drop a capture: it joins the panel as a chip and nothing is pasted into T3. (Ask before taking T3's window over, as the live-test memory note says; skip this check if T3 is busy and say so.)
  7. Shift+Return on a follow-up, setting on: `✓ Added to …` shows for a second and the panel closes; the log has the `--thread` line. Relaunch with `-mirrorReplies NO`: Shift+Return on the first send opens the reply; a plain Return follow-up closes with the notice; a Shift+Return follow-up keeps the panel and shows its reply.
- [x] Commit: `Send follow-ups and new captures into the thread from the open reply`

### Task 2.5: The setting in the menus, and the header comment
**Files:** Modify: `Sources/ShotPrompt/main.swift`
- [x] `SettingsMenu.menuNeedsUpdate`: after the "Paste captures taken in T3 into its chat" item add `toggle("Show T3 replies", mirrorRepliesKey, mirrorRepliesSetting(UserDefaults.standard.object(forKey: mirrorRepliesKey)))` with the toolTip `After a send to T3 Code the panel stays open and shows the reply. Shift+Enter does the opposite for one send.` The existing `flip` writes the Bool and posts `settingsChangedNotification`.
- [x] Update the header comment at the top of `main.swift`: after a send to T3 the panel stays, hands the keys back, shows the reply from T3's database, takes follow-ups and captures, and closes on Esc or the `×`.
- [ ] Verify: `swift build -c release --product ShotPrompt` → `Build complete!`. Live (fixture, without `-showMenuBarIcon NO`): the menu bar menu and the panel's gear menu both list `Show T3 replies`, checked; unchecking it makes the next Return close the panel at once and `defaults read ShotPrompt mirrorReplies` prints `0`. Clean up with `defaults delete ShotPrompt mirrorReplies`. **Phase 2 run:** seen in the panel's gear menu (`Show T3 replies` checked; unchecking wrote `0`; the next Return closed the panel at once; cleaned up). The menu bar menu was not opened: the debug build's icon could not be told apart from the installed app's. Both menus come from the same `menuNeedsUpdate`, but this box stays open until the menu bar one is seen.
- [x] Commit: `Add the Show T3 replies setting to the menus`

### Verification
- [x] `scripts/coverage.sh` → `coverage: 100.00% >= 100%`; `swift build -c release --product ShotPrompt` → `Build complete!`.
- [ ] Each decision and default was seen on the fixture in the check named here, and that check is ticked: **Phase 2 run:** open only because Task 2.4 check 6 (paste-into-T3 capture) and the menu bar half of Task 2.5 were not run; every other check named below passed.

  | Decision or default | Seen in |
  |---|---|
  | 1. Only the reply to a send from ShotPrompt, new or open thread | Task 2.2 checks 1 and 6; the run scoping by Task 1.4's tests |
  | 2. The panel stays open and grows, reply under the prompt | Task 2.2 check 1; Task 2.3 check 1 |
  | 3. Text live, tool calls as one status line | Task 2.2 check 1; Task 2.3 checks 1 and 4 |
  | 4. Follow-up into the same thread, mirrored | Task 2.4 checks 1 and 2 |
  | 5. `Show T3 replies`, default on; Shift+Enter inverts one send | Task 2.2 check 5; Task 2.4 check 7; Task 2.5 |
  | 6. Keys go back to your app after Enter | Task 2.2 check 1; Task 2.4 check 1 |
  | 7. Closes only on Esc while focused or the `×`; never by itself | Task 2.2 checks 2, 3 and 4 |
  | 8. Markdown, `Copy`, a copy button per code block and quote | Task 2.3 checks 1 and 2 |
  | 9. A new capture joins the follow-up, up to 4 | Task 2.4 check 3 |
  | 10. Click the panel to focus and type | Task 2.2 check 4; Task 2.3 check 8 |
  | Default: only the Custom command (T3 Code) target mirrors | Task 1.1's tests; the regression line below |
  | Default: `T3 is waiting for you` with `Open in T3` | Task 2.3 check 5 (the link's action: Task 3.2) |
  | Default: a long reply scrolls and follows the end unless you scrolled up | Task 2.3 check 3 |
- [x] Regression on the fixture with `-mirrorReplies NO`: a send to a project closes at once, a send to a thread shows `✓ Added to …` for a second, an empty panel still closes after 5 s idle and on an app switch.
- [x] `pgrep -f .build/debug/ShotPrompt` → no output after the last check; the screen lease is released.

## Phase 3: Docs, real T3 check, media and PR

### Task 3.1: README
**Files:** Modify: `README.md`
- [x] First paragraph: add that with T3 Code the reply shows in the panel.
- [x] Behaviour bullets: replace the "A send into an existing thread shows `✓ Added to <thread>`…" bullet with the new flow for the Custom command (T3 Code) target: the panel stays open after Enter, the keyboard goes back to your app, the reply shows under the prompt as it arrives (text live, tool calls as one status line such as `running 3 tools…`), basic markdown, `Copy` plus a copy button on each code block and quote, a long reply scrolls and follows the newest text unless you scrolled up, `T3 is waiting for you` with `Open in T3`, click the panel to type a follow-up into the same thread, a new capture joins the follow-up (up to 4), and it closes only on Esc while focused or the `×`. Say that Shift+Enter does the opposite of the setting for one send, a follow-up included (with the setting on, Shift+Enter on a follow-up sends it, shows `✓ Added to <thread>` and closes the panel), that a link shows as `text (url)`, that with the setting off the old behaviour (`✓ Added to <thread>`, or closing at once) applies, and that the other targets are unchanged.
- [x] The "Before you type in the panel, Esc, switching to another app, or 5 seconds idle closes it" bullet: add that a panel showing a reply is not closed by idle time or an app switch.
- [x] Settings table: add `| Show T3 replies | on | `mirrorReplies` |`.
- [x] "Dispatch command": the database is also read for the reply (the thread's messages, turn items and run status, read-only, about three times a second while a reply shows); to get the reply shown for a new thread, the command prints the thread's URL (`http://127.0.0.1:<port>/<environment id>/<thread id>`, or `localhost`; other hosts are ignored) as its last line, and T3 records the message as made by the user (`createdBy` `user`); a follow-up runs `$SHOT_PROMPT_DISPATCH --thread ID --cwd DIR [--image PATH…] PROMPT` and can carry no image.
- [x] "Tests": add to the Core list the reply mirror (thread id from the dispatch output, the snapshot read from SQLite, the status line, the markdown blocks and spans, the reply layout and scroll follow); add to the shell list the reply view, its poller and the copy buttons.
- [x] Verify: `grep -c "mirrorReplies" README.md` → `1` or more; `grep -c "T3 is waiting for you" README.md` → `1`; `grep -c "Shift+Enter" README.md` → `1` or more; `grep -c "Other sends close the panel at once" README.md` → `0`.
- [x] Commit: `Describe the T3 reply in the panel`

### Task 3.2: One real send, reply and follow-up on a scratch T3 thread
**Files:** none in the repo
- [x] Run the debug build against the real database and the real dispatcher, still with the scratch capture folder: `SHOT_PROMPT_CAPTURE_DIR=$S/caps SHOT_PROMPT_CWD=$HOME/Downloads/Coding/personal/shot-prompt SHOT_PROMPT_DISPATCH=$HOME/.local/bin/t3-dispatch .build/debug/ShotPrompt -showMenuBarIcon NO -contextURL NO -target command`. Drop `neutral.png`, type `Reply with one bold word, a two-item list and a one-line code block. Use no tools.`, Return (a new thread in the default project; do not open the popup, it lists real thread titles). **Phase 3 run:** run with `SHOT_PROMPT_CWD=$HOME/.t3/scratch` (T3's registered "No project" folder, not a git repo, so no new project and no worktree), `-contextAutoProject NO -lastTargetMinutes 0`, and `SHOT_PROMPT_DISPATCH` set to a guard that ran the real `t3-dispatch` only for that folder or the scratch thread. Prompt: `Write 25 numbered lines, each a short sentence about trail running. Then three bullet points with one bold word, then a one-line code block. Use no tools.` Scratch thread `0782c718-09fa-43d7-83b0-60c4fc576a4b`.
- [x] Note the stored message under Decisions (an observation, no code follows from it): `sqlite3 -readonly "file:$HOME/.t3/userdata/statev2.sqlite?mode=ro" "select length(json_extract(payload_json,'$.text')), json_extract(payload_json,'$.createdBy') from orchestration_v2_projection_messages where thread_id='<id>' and role='user' order by created_at limit 1"` → `user`, and whether the length equals the prompt as sent (typed text plus the `<capture-context>` block; log its length once with a temporary `NSLog`). `<id>` is in the dispatcher's URL in the debug build's output. **Phase 3 run:** `352|user`; the panel logged a prompt of 352 Unicode scalars (typed text plus the `<capture-context>` block), the same length.
- [x] Measure how far the panel lags T3: add a temporary `NSLog("mirror %@ %@", t3Timestamp(Date()), view.status)` where `pollMirror()` stores a changed view. After the reply, read the assistant items' times (`select updated_at from orchestration_v2_projection_turn_items where thread_id='<id>' and type='assistant_message' order by ordinal`) and write under Decisions the delta between each `updated_at` and the first log line after it. Expected: under 0.6 s (one poll interval plus the read). Note also whether the status went through `waiting for T3…` or `queued in T3…` first, whether text arrived block by block or grew in place, and that bold, list and code rendered and the status ended on `done`. Remove the log line. **Phase 3 run:** see Decisions. Lag 0.16 to 0.26 s. The first poll (172 ms after the message row) already read `running 1 tool…` (T3's workspace preparation item), so `waiting for T3…` never showed; text grew in place in one `assistant_message` item; bold, the list and the code box rendered; the status ended on `done · 1 tool`, which led to the workspace-preparation fix. A 25-item numbered list showed only the numbers for items 10 and 12 to 25, which led to the list-marker fix.
- [x] Click the follow-up box, type `Now answer only: done`, Return: `You: Now answer only: done` and the second reply show. `sqlite3 -readonly "file:$HOME/.t3/userdata/statev2.sqlite?mode=ro" "select role, substr(json_extract(payload_json,'$.text'),1,40) from orchestration_v2_projection_messages where thread_id='<id>' order by created_at"` → two user rows and the assistant rows, all on the one thread. **Phase 3 run:** the follow-up was `Write 25 numbered lines about trail shoes.` (it also served as the reply that the next check interrupts). `You: Write 25 numbered lines about trail shoes.` and its reply showed; the messages table has the user rows and the assistant rows on the one thread.
- [x] Send a follow-up while a reply is still arriving: type `Count slowly from 1 to 30, one number per line.`, Return, and while the numbers come, click the box, type `Now say: second`, Return. Record under Decisions what the panel showed and when: the status right after the second Return (expected `queued in T3…`), whether the second message's row was in `orchestration_v2_projection_messages` at once or only when its run started (`select created_at, run_id from … where thread_id='<id>' and role='user' order by created_at`, read during the wait), whether a `queued` run row existed meanwhile (`select status from orchestration_v2_projection_runs where thread_id='<id>'`), and that the second reply then showed under `You: Now say: second`. **Phase 3 run:** see Decisions: `Now say: second` sent while the shoes reply was at its 7th line; `queued in T3…` 0.1 s after Return; the message row and a `queued` run row (ordinal 3) existed at once; the earlier reply stopped at line 7 in the panel; `thinking…` 4.8 s later when the run started, then `second` under `You: Now say: second` and `done`.
- [ ] Send a prompt that makes T3 ask: `Use your ask-user tool to ask me one yes/no question.` Expected: `T3 is waiting for you` in orange; `Open in T3` brings the T3 app forward on that thread. If the link opens somewhere else, switch the action to plain `NSWorkspace.shared.open(url)` and note it under Decisions. If the model answers without asking, note that the waiting state was seen on the fixture only. **Phase 3 run:** not run. The run brief forbade bringing T3's window forward (the only real-T3 part of this check is clicking `Open in T3`), and a pending request would sit in Ali's inbox. The waiting state was seen on the fixture only (Task 2.3 check 5); the link's action on the real app is unverified.
- [x] Clean up: close the panel, archive the scratch thread (`t3_thread_organize` with `action: "archive"` and `threadId: "<id>"`; T3's tools have no delete), `pkill -f .build/debug/ShotPrompt`. **Phase 3 run:** panel closed, debug app killed, thread archived through T3's MCP tool.
- [x] Verify: the five check bullets above are ticked with what was seen; `pgrep -f .build/debug/ShotPrompt` → no output; `sqlite3 -readonly "file:$HOME/.t3/userdata/statev2.sqlite?mode=ro" "select archived_at is not null from orchestration_v2_projection_threads where thread_id='<id>'"` → `1`. **Phase 3 run:** four of five ticked (the ask-user check was not run); `pgrep` empty; `archived_at is not null` → `1`.
- [x] Commit: none.

### Task 3.3: Before/after screenshots and recording
**Files:** Create (scratch): `$S/media/before.png`, `after.png`, `side.png`, `before.mp4`, `after.mp4`, `compare.mp4`, `compare.gif`
- [x] Build "before" from `main` in a throwaway worktree: `git worktree add --detach $S/base main && (cd $S/base && swift build)`. Run both builds only against the fixture (Task 2.1's live-run command; default `FEED_MODE`), one at a time, with TextEdit's `draft.txt` behind the panel on the built-in laptop display, under a screen lease taken the way Phase 2's first paragraph says (background request, `t3_background_wait`, continue on `granted`). Read the laptop display's rectangle from `NSScreen`, and crop every capture to it. **Phase 3 run:** base build from `main` (4b81fb9); TextEdit's `draft.txt` on the laptop display (872,1440,1512,982).
- [x] Stills (`screencapture -x -R<x>,<y>,<w>,<h>`): before = the panel on `launching…` just before it closes (run the "before" build with `FEED_DELAY=2`, which holds that state for 2 s, and take the still 1 s after Return); after = the panel with the finished reply (markdown, code box, quote, `done · 3 tools`). Join them side by side (`ffmpeg … hstack`) into `side.png`. **Phase 3 run:** `before.png`, `after.png`, joined and labelled as `side.jpg` (cropped to the panel's region, menu bar out).
- [x] Recordings (`screencapture -x -v -V <secs> -R…`, let each run to its end): before = capture, type, Return, the panel closes; after = capture, type, Return, the reply arrives, a click on the code block's copy button, a click on the box, a follow-up, its reply, Esc. Build `compare.mp4` (hstack) and `compare.gif` with the ffmpeg lines in `~/.claude/conventions/visual-verification.md`. **Phase 3 run:** `before.mp4` (14 s), `after.mp4` (40 s: reply, code copy button, follow-up `shorter` and its reply, Esc), `compare.mp4`, `compare.gif`.
- [x] Verify: pull one frame from each video (`ffmpeg -ss 3 -i after.mp4 -frames:v 1 f.png`) and read every still: only fixture names, the neutral image, invented reply text and TextEdit are in frame. Then `git worktree remove $S/base` and `screen-lease release`. **Phase 3 run:** frames read: fixture names, the neutral image, invented text and TextEdit only. Base worktree removed, lease released.
- [x] Commit: none in the PR branch. Push the media to the orphan `pr-media` branch under `pr-<number>/` once the PR exists (recipe in `visual-verification.md`, "The PR gets the same media"); `curl -sIL` each `https://github.com/aliir74/shot-prompt/raw/pr-media/pr-<number>/<file>` → the last status line is `200`. **Phase 3 run:** pushed to `pr-media` under `pr-28/`; all five URLs → `200`.

### Task 3.4: Move the plan, push and finish the PR
**Files:** Move: `docs/plans/2026-11-30-mirror-t3-replies.md` → `docs/plans/done/2026-11-30-mirror-t3-replies.md` (this plan, with its boxes ticked and its Decisions filled in); Create (scratch): `$S/pr-body.md`
- [x] `git mv docs/plans/2026-11-30-mirror-t3-replies.md docs/plans/done/` and commit it (`Add the plan for showing T3 replies in the panel`), then `git push`. **Phase 3 run:** the commit is `Move the mirror plan to done with the Phase 3 results`.
- [x] Write `$S/pr-body.md` with the Write tool in its own call: the `> [!NOTE]` / `> Claude writing on behalf of Ali.` callout first, a blank line, then **What** (the 10 decisions as shipped, the dispatch contract's one addition, the other targets unchanged), `## Verification` (how the media was made: fixture database, fake dispatcher; `side.png`; `compare.gif`; links to the three mp4 files; the coverage line; the real scratch-thread run from Task 3.2 in words, with no media), the repo's three-item checklist, and the Claude Code footer line.
- [x] In the next call, fill in the draft PR that Task 1.6 opened: `GH_TOKEN=$(gh auth token --user aliir74) gh pr edit --title "Show the T3 reply in the panel after a send" --body-file $S/pr-body.md`, then `GH_TOKEN=$(gh auth token --user aliir74) gh pr ready`. Push the media (Task 3.3's last step) under the PR's number before writing the body, so its URLs are final.
- [x] Verify: `gh pr view --json title,body` shows the callout as the first line and the `## Verification` section with the embedded media URLs; `gh pr checks` → every check `pass`. **Phase 3 run:** callout first, `## Verification` with the media; checks: see the PR (the run on this commit).
- [x] Commit: none beyond the plan commit.

### Verification
- [ ] `gh pr checks` → all pass (coverage 100% and the release build on CI). **Phase 3 run:** checked on the final push; reported in the PR thread, not ticked here (a tick would need one more push).
- [x] The PR description shows the side-by-side still and the GIF inline, and each media URL returns 200.
- [ ] The final message of the job embeds the before/after screenshots and the before/after recording inline, and names what was run and seen. **Phase 3 run:** the media paths went to the parent thread, which writes the final message.
- [x] No open scratch thread (it is archived), debug ShotPrompt process, base worktree or screen lease is left behind (`pgrep -f .build/debug/ShotPrompt` → no output; `git worktree list` shows no `$S/base`). **Phase 3 run:** the scratch thread is archived, no debug ShotPrompt runs, the base worktree is removed, the lease is released.
- [ ] After the checks pass, the repo's standing notes apply: merge and tag a minor release (`merge-and-release`), then pull `main`, run `build.sh` and reload the LaunchAgent (`install-after-merge`). **Phase 3 run:** not done: the run brief said not to merge.

---

## Decisions Made

| Decision | Rationale |
|---|---|
| The reply is scoped to the send's run and to the items after its user message, not to "assistant messages created after the send" | A follow-up into a busy thread is queued (`queue_after_active`); queued messages in the real database waited 40 to 187 s while the earlier run kept writing assistant text, which a time filter would show as the reply. The time filter (`created_at >= send start - 2 s`) only finds the anchor message, among rows the user made (`createdBy` `user`, which is what the dispatcher's rows carry; agent-made user rows were 45% of a week's user rows); the prompt text breaks a tie |
| The anchor is looked up again on every poll, with no cached run id | A queued message can move into another run (`promoted_queued_to_steer` rows exist), and a queued run can be cancelled. The lookup is deterministic, so it cannot flip between polls |
| Waiting on the user is read from the run's own request items, and is checked before the run's status | `runtime_requests` holds a stale `pending` row under a `completed` run; `orchestration_v2_events` is empty |
| Polling stops only when a settled view comes back unchanged a second time | T3 wrote a run's last item 0.1 s after it marked the run `completed`; stopping on the first settled read could drop the last text block |
| Owner ruling: a send into an open thread with no anchor yet reads `queued in T3…`, not `waiting for T3…`. The plan's reading of it: the same holds while the message is there but has no run, and such a send never reaches `T3 has not shown this message yet` (it keeps `queued in T3…` and offers the link after 20 s). A new thread reads `waiting for T3…`; a run with status `queued` reads `queued in T3…` either way | An open thread may be busy, and whether T3 writes the message row and a `queued` run row at once was not seen while the schema was read. Task 3.2 sends a follow-up into a running reply and records what the real app does |
| Reply text is not selectable; copying goes through `Copy` and the per-block buttons | A selectable label would take the first responder on a click, and typing after "click the panel" would go nowhere (decision 10) |
| Status line wording: `waiting for T3…`, `queued in T3…`, `thinking…`, `running N tools…` (tools since the last text block), `done · N tools`, `T3 is waiting for you`, `T3 failed: <message>`, `stopped in T3` | Decision 3 gives only the example `running 3 tools…`; the rest is the draft's wording |
| Headings are rendered (semibold) although decision 8 does not list them; a link shows as `text (url)` (owner ruling) | Replies use headings often and `## Title` as plain text reads badly. A link's address must stay readable and copyable in a view with no clickable text. Tables, rules and images stay plain text |
| Inline bold, italic and code come from Foundation's `AttributedString(markdown:)`, called inside Core | No hand-written inline tokenizer to keep at 100% coverage; an unclosed `**` stays literal while a reply is arriving |
| Owner ruling: Shift+Enter inverts the setting for each send, follow-ups included (decision 5 is literal); with the setting on, Shift+Enter on a follow-up sends it and closes the panel through the existing `✓ Added to` notice. The plan's reading of it: `mirrorsReply` loses its "already mirroring" input altogether, so with the setting off a plain Enter follow-up also sends and closes | A literal decision 5 leaves no case where "already mirroring" changes the answer. The cost: with the setting off, a panel that Shift+Enter opened needs Shift+Enter on each follow-up to keep showing replies. If that is not wanted, bring back `mirroring: Bool` so that `(setting: false, shift: false, mirroring: true)` is `true` |
| Earlier turns stay on screen above a `You: …` line; `Copy` copies the latest reply's markdown source | Proofreading needs the first version in view when asking for a second. The copy text is what the assistant wrote |
| A follow-up sent while a reply is still arriving stops mirroring the earlier reply | One poller, one anchor. T3 still finishes the earlier turn; it is in the thread |
| A capture taken while a reply panel is open joins it, also with "Paste captures taken in T3" on and T3 in front | Decision 9; the panel never closes on its own, so this is worth knowing when it is left open |
| While a reply shows, the target chip and the gear are hidden, and the target is fixed to the thread | The follow-up can only go to that thread; the settings stay reachable from the menu bar icon |
| `loadReply` opens and closes its own read-only connection per poll | Same shape as `loadThreads`, no connection lifetime to manage; three opens a second on a local WAL file |
| `Open in T3` opens the dispatcher's `http://127.0.0.1:3773/<env>/<thread>` URL with the T3 app | The app registers as a viewer for `http`; it also has a `t3code://` scheme whose path shape is not documented. Task 3.2 checks it live and falls back to the default browser |
| Owner ruling: only a `127.0.0.1` or `localhost` URL in the dispatch output is a thread link, and for a send into an open thread the target's id wins over a URL that names another thread. The plan's reading of it: that other URL is dropped, so `Open in T3` is not offered for it | A dispatcher may print other web addresses (a GitHub link has the same two-part path), and the panel must never follow or open the wrong thread |
| Inline tests pin exact spans only for cases the CommonMark spec documents; CI on `macos-15` must pass on a draft PR before the shell work starts | `inlineSpans` runs Foundation's parser, whose run splitting and whitespace handling can differ between macOS versions |
| The panel keeps its 420 pt width | The popup, the chips and the status layout all assume it |
| No timeout on a reply that never appears | The status line says `T3 has not shown this message yet` after 20 s and offers the link (a new thread; a send into an open thread keeps `queued in T3…` and offers the link after 20 s); polling stops when the panel closes |
| Commit subjects use the repo's plain-sentence style | `git log` |
| Task 1.5: `snap(nil)` with `toThread: true` offers the link after 20 s, like the no-snapshot case; with `toThread: false` it never does (the plan's test) | The owner ruling's reading says "the same holds while the message is there but has no run"; the plan pins only the `toThread: false` case. Pinned in `ReplyViewMirrorTests.testNoRunYet` |
| Task 1.5: the view tests live in `ReplyViewMirrorTests` (in `MirrorTests.swift`), not `ReplyViewTests` | `swift test --filter MirrorTests` is a regex on the class name, so the plan's Verify command would otherwise skip them |
| Task 1.6: `inlineSpans("see [a **b**](https://x.y) now")` pins only the joined text and the address once; `b` is not asserted bold | Foundation on this Mac (macOS 27.2) returns the link text as one plain run `"a b"`: it drops emphasis inside link text. Same fallback the plan names for a CI-only Foundation difference |
| Task 1.4: the anchor ordinal is bound as text and compared with `CAST(?3 AS INTEGER)`; all binds are text | Removes an unreachable `?? 0` fallback. `EXPLAIN QUERY PLAN` on the real database still gives `SEARCH i USING INDEX orchestration_v2_projection_turn_items_run_ordinal_idx (run_id=? AND ordinal>?)` |
| Task 1.6: the draft PR is titled "Mirror T3 replies in the prompt panel" and was opened with the run brief's body (callout, summary, draft note, Claude Code line) | The run brief named that title and body; the plan's title "Show the T3 reply in the panel after a send" can replace it in Task 3.4 |
| Task 2.1: the scratch folder `$S` is `<session scratchpad>/mirror`; `fake-dispatch` passes the run ordinal to `feed.sh` as a fourth argument, runs its `sqlite3` writes with `.timeout 3000` and exits 1 when one fails; `make-fixture.sh` leaves an existing `draft.txt` alone (TextEdit keeps it open) | A locked fixture would otherwise print the URL with no rows written and look like an app bug; rewriting the open file under TextEdit would disturb the stock app |
| Task 2.2: `FirstMouseButton` is a non-final class that sets `refusesFirstResponder` in its initializers | Task 2.3's copy buttons subclass it to carry their text |
| Task 2.2 live checks: the fixture target was `+ blog`, not `+ notes` | The capture reads TextEdit's `draft.txt` under `projects/blog`, and the project match picks that folder. The status flow is the same |
| Task 2.3: the `Copy` button is an `.inline` bezel, which AppKit draws dimmed while the panel is not key; it still copies on the first click | Seen in check 2; the colour follows the system's inactive-window look, not a disabled state |
| Task 2.4 check 7: a non-mirrored follow-up shows `✓ Added to thread` | The panel's open-thread list is read when it opens, before the fixture's new thread exists, so the notice uses the generic name; same as today's notice for an unknown thread |
| Phase 3, real T3 (scratch thread `0782c718…`, archived): the panel lags T3 by 0.16 to 0.26 s | Assistant item `updated_at` → first changed view logged: turn 1 `20:35:44.009` → `44.198` (0.19 s); turn 3 `20:44:30.719` → `30.879` (0.16 s); turn 3's run start (`user_message` item `29.985`) → `thinking…` `30.243` (0.26 s). Under the expected 0.6 s |
| Phase 3, real T3: a follow-up into a busy thread gets its message row and a `queued` run row at once | `Now say: second` at `20:44:25.391Z` with `run_id` ordinal 3 while ordinal 2 was `running`; ordinal 3 was `queued` until the earlier run ended. The panel read `queued in T3…` 0.1 s after Return, as the owner ruling planned. The `user_message` turn item's `updated_at` is the run start (`29.985`), not the dispatch time |
| Phase 3, real T3: the stored message is the prompt as sent, `createdBy` `user` | 352 characters in the table, 352 Unicode scalars logged by the panel |
| T3's workspace-preparation item (`command_execution` whose id contains `:workspace-preparation`) is not a tool | The real run's first turn showed `running 1 tool…` and `done · 1 tool` for a reply that used no tools. 235 of 16,663 `command_execution` items of the week were this item. `itemsSQL` leaves it out; `testWorkspacePreparationIsNotATool` fails without the filter |
| A list item's text column is the marker's measured width (tabular digits, at least two digits) plus 6 pt, never under 16 pt | The real run's 25-item list showed `10.` and `12.` to `25.` with no text: those markers were wider than the 16 pt tab stop. Seen fixed on the fixture (`FEED_MODE=list`, 14 items) |
| The real-T3 scratch thread was started in `~/.t3/scratch`, through a guard around `t3-dispatch` | It is T3's registered "No project" folder and not a git repo: no new project and no worktree. The guard refused any other folder and any thread but the scratch one |
| Review fix: an open request item counts only while the run is not settled (replaces "checked before the run's status" above) | The real database has a `user_input_request` left `waiting` under a `completed` run; it showed `T3 is waiting for you` forever |
| Review fix: polling stops once a settled view has stayed the same for 1.5 s (`mirrorSettleSeconds`), not after one repeat; a failed read after the reply showed keeps it on screen and does not count toward the 1.5 s | T3 writes rows after it settles a run and the status and items are read in separate statements; a failed read used to blank the reply |
| Review fix: a follow-up's anchor lookup skips the earlier turn's message and starts no earlier than it | Two identical follow-ups ("yes") inside the 2 s skew picked the earlier one |
---

## Errors Encountered

| Error | Attempt | Resolution |
|---|---|---|
| `scripts/coverage.sh` at 99.84%: an unexecuted `??` fallback or a same-line `else { … }` still counts as a missed line on this toolchain (Swift 6.4.2), so the ground rule "keep a fallback on the same line" does not hold | 1 | Made each fallback reachable from a test (`http:e/t`, a database without the runs table) or removed it (`CAST` bind; `var parsed = AttributedString(text)` then `if let`; link suffix under `if lastOfLink && …`). Coverage back to 100.00% |
| Phase 1 Verification CI run 46493114569 (commit `73858cd`, all Task 1.7 code): the `test` job never got a `macos-15` runner and GitHub cancelled it after 15 min with no step run, twice (first run and one rerun). The Task 1.6 run 46492661694 passed | 2 | Stopped: no runner. Rerun or push again later; the last item of Phase 1 Verification stays unticked until a run on the Task 1.7 code is green |
| `screen-lease request --est 90m` (Phase 2 intro) fails: `estimate must be between 30s and 30m` | 1 | One 30-minute lease per batch of checks. The run is a subagent, so it waits on the background request instead of `t3_background_wait` and ending the turn |
| Scripted Tab (`osascript … key code 48`) did not open the target popup on the Task 2.2 build (two tries); this path is unchanged by the task (`mirroring` is false on a first send) | 2 | Check 6 opened the popup with a click on the target chip, then typed and pressed Return as planned |
| Scripted typing right after the panel opens dropped trailing letters (`hello` sent as `hel`), on the base build too | 2 | Harness timing, not a regression: the driver now types one key per `osascript` call |
| Scripted typing after `set text of document 1` went nowhere: TextEdit's text view had lost the first responder, so check 2's letters seemed lost | 1 | Harness: the driver clicks inside TextEdit (outside the panel) before typing into it. Rerun passed |
| With `-showMenuBarIcon YES`, a scripted space key on the capture icon did not open the panel (three tries: the Task 2.5 check and the regression's empty-panel cases) | 2 | Opened the panel with a click on the icon; both checks then ran. Not investigated (that path is unchanged in Phase 2) |
| Task 2.4 check 3: the driver's follow-up click hit the chip row (chips push the box up), removing a second chip and typing into TextEdit; one later click on the box also did not focus it and could not be reproduced (three more tries focused it) | 2 | Clicked the box at its measured position; the send carried `--thread` and three `--image` paths. The non-reproduced miss is recorded here in case it shows up in real use |
| Phase 3: the first real follow-up typed into Ali's T3 window and sent `Now say: second` into one of the owner's open T3 threads at 13:35:41 (T3 replied `second`) | 1 | Harness bug: `real.sh` ran under bash, and `lib.sh`'s `followup` read the panel frame with zsh's 1-based array indexes, so the click landed at (1678, 369) on the main display instead of the follow-up box. Fixed: frames are read with `read -r`, every click goes through a guard that refuses points off the laptop display, and typing checks that TextEdit is the front app (every 5 keys and before Return) and that `draft.txt` did not change. The guard later stopped one recording when T3 came to the front. The stray message stays in that thread (nothing deletes it) |
| Phase 3 `media.sh` stopped by the front-app guard (T3 came to the front mid-recording) | 1 | Re-ran the recording; it passed |

## Diagrams

```mermaid
sequenceDiagram
    participant U as You
    participant P as Panel (main.swift)
    participant C as Core
    participant D as Dispatch command
    participant DB as T3 SQLite (read-only)
    U->>P: Enter (Shift inverts the setting)
    P->>C: mirrorsReply(setting, shift, app)
    P->>D: [--thread id] --cwd --image… prompt
    D-->>P: exit 0, thread URL on the last line
    P->>C: mirrorStart(ok, output, target)
    C-->>P: thread id and link, or nil (close as today)
    P-->>U: keys go back to your app, panel stays
    loop every 0.3 s while polling
        P->>C: loadReply(thread, since, prompt)
        C->>DB: anchor message, run status, turn items
        DB-->>C: rows
        P->>C: replyView(snapshot), mirrorBlocks, firstChange
        C-->>P: markdown, status line, polling or done
        P-->>U: changed blocks drawn, status line updated
    end
    U->>P: click, type a follow-up, Enter
    P->>D: --thread id --cwd [--image…] follow-up
    Note over P,DB: a new anchor and the same loop for the follow-up's reply
```

The send decides once whether the panel mirrors; after that the panel only asks Core what the database says and draws the difference, until Esc or the close button stops the loop.
