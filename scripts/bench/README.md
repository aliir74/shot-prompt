# ShotPrompt macOS Speed Benchmark Suite

Repeatable, isolated release (`-O`) benchmarks for ShotPrompt's native macOS capture-to-send workflow. All fixtures use synthetic demo data and a compiled C fake `t3-dispatch` binary; nothing touches the installed `ShotPrompt.app`, Ali's real T3 database, or real dispatch endpoints.

## Fixtures (`fixtures.py`)
- `capture_2560x1440.png`: realistic 2560x1440 8-bit RGBA desktop UI screenshot (~3.1 MB).
- `projects/{alpha,beta,gamma,delta}/*`: 120 real project directories on disk, including duplicate basenames across parents and sibling project names that trigger chip disambiguation.
- `statev2.sqlite`: T3 production table schema and indexes (`orchestration_v2_projection_threads_active_shell_idx`, `orchestration_v2_projection_threads_project_updated_idx`, `orchestration_v2_projection_messages_thread_created_idx`, `orchestration_v2_projection_turn_items_thread_run_ordinal_idx`) populated with 2,000 active threads, 20 snoozed threads, 200 settled threads, 150 excluded rows (subagents, side chats, workflow steps, delegated, departed, archived, deleted), and mirrored reply rows.
- `bin/t3-dispatch`: compiled C fake dispatcher (`fake_t3_dispatch.c`) that logs exact `CLOCK_UPTIME_RAW` arrival timestamps and serves `--list-models`, `--list-threads`, `--search-threads=`, `--settle`, and thread/new-thread sends in ~1.5 ms with zero network or AI latency.

## Timing boundaries
- **Core micro-benchmark (`core_bench.swift`)**: isolates internal `ShotPromptCore` work (PNG header/thumbnail, SQLite project/thread/reply queries, fuzzy search, O(N) chip disambiguation, `posix_spawn` dispatch handoff and wall time). Cold sample 0 plus N warm samples (median and p95).
- **AppKit UI benchmark (`run_appkit_bench.py` + `appkit_harness.swift`)**: compiles `Apps/macOS/Sources/*.swift` in `-O` mode against release `ShotPromptCore.o` and `ShotPromptKit.o`, replacing only `app.run()` with an in-process offscreen driver that exercises the real `CaptureWatcher`, `Controller`, `TargetPopup`, `ModelBar`, `PromptPanel`, and `PromptTextView`. Measures:
  - `capture_to_icon_ms`: atomic file rename (`CLOCK_UPTIME_RAW`) to icon panel visible.
  - `key_to_composer_immediate_ms` / `capture_to_composer_immediate_ms`: immediate expand + first keystroke + layout/display before prefetch settles.
  - `key_to_composer_settled_ms`: expand + text change + layout/display after prefetch settles.
  - `typing_median_key_ms` / `typing_max_key_ms`: per-character `textDidChange` + `fitPrompt` + layout.
  - `picker_open_to_usable_ms`: `openPopup()` to >=4 rows laid out and displayed.
  - `query_*_sync_ui_ms` / `query_*_selectable_ms` / `query_nomatch_complete_ms`: search text change to immediate UI paint vs selectable thread match (or remote search completion).
  - `pick_thread_chip_ms`: `pick(.thread)` + sibling disambiguation across 2,000 threads + composer layout/display.
  - `enter_*_ui_lock_ms` / `enter_*_dispatch_handoff_ms` / `enter_*_feedback_ms`: `send()` to composer locked, to fake `t3-dispatch` `main()` arrival (`CLOCK_UPTIME_RAW`), and to visible sent notice or panel close.
  - Main-runloop hitches >20 ms (8 ms timer probe) and routing/payload assertions on every sample.

## Running
```bash
FIXTURES=$(mktemp -d)
python3 scripts/bench/fixtures.py "$FIXTURES"

swift build -j 2 -c release --product ShotPrompt
REL=.build/release

# Core micro-benchmark (12 warm samples)
swiftc -O -I "$REL" scripts/bench/core_bench.swift "$REL/ShotPromptCore.o" "$REL/ShotPromptKit.o" \
  -lsqlite3 -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers -o "$FIXTURES/core_bench"
"$FIXTURES/core_bench" "$FIXTURES" 12 > "$FIXTURES/core.json"

# AppKit UI benchmark (12 warm samples)
python3 scripts/bench/run_appkit_bench.py \
  --repo "$PWD" --release-bin-dir "$REL" --fixtures "$FIXTURES" \
  --out-bin "$FIXTURES/appkit_bench" --out-json "$FIXTURES/appkit.json" \
  --label after --warm 12
```
