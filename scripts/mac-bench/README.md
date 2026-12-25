# Mac capture and picker benchmark

Compare the current source with the original base on macOS. Use a fresh output directory.

```bash
python3 scripts/mac-bench/bench.py "$TMPDIR/shotprompt-$(uuidgen)" \
    --warm 10 --frames
python3 scripts/mac-bench/bench.py "$TMPDIR/shotprompt-$(uuidgen)" \
    --warm 10 --direct
```

The default base is `125f8bfcc72e3cc996c128bbbca81cc77b2a07b9`, the original `origin/main`. Use `--candidate REV` for another available revision. Omit `--frames` to skip separate offscreen captures. The driver depends on the Mac source layout at these revisions. The checked-in CSVs and tables below are historical measurements of development build `57d48c7`. The commands above produce new measurements and work after a squash merge.

- The runner copies each version to a temporary directory and builds with `swift build -c release -j 2 --product ShotPrompt`. [lock.py](lock.py) takes an exclusive lock on the shared lock file separately for each build, timed run and capture.
- Each executable runs the real AppKit views and controller offscreen. The runner substitutes [Driver.swift](Driver.swift) for normal startup in the disposable copy. It disables ordering windows onto the display, taking keys, capture animations and accessibility announcements. It supplies no foreground app. The installed app, capture directories, clipboard, live database, login items and receiver are outside the test.
- The fixture is a synthetic 2560 × 1440 RGB PNG with charts. Its SHA-256 is `9e2451513c6675fd7f94a61c1e0cf9824b0805be1ff5a9a62c6a3832ee91880a`. SQLite holds 120 existing project folders, 2,000 active threads with ISO timestamps and an index on project and update time. The unique checkout hit is at position 1,835 in recency order.
- A local shell executable named `t3-dispatch` returns demo model data and empty live results during timing. It records arguments as NUL-separated fields. Each sample checks the thread, folder, prompt, image path and PNG bytes. Separate checks exercise project selection, rapid query replacement, a message hit ahead of a typo, a linked thread, two images and a multiline Unicode prompt beginning with hyphens.
- Hardware was an 8-core Apple M1 Pro with 16 GB RAM, macOS 27.3 and Apple Swift 6.4.4. The shared machine had other work running. Each row includes the one-minute system load at the start of that sample. Timing uses monotonic uptime with a 0.5 ms run-loop polling interval for asynchronous state.

## How to read the samples

[Raw samples](samples.csv) use milliseconds except for the identifiers and load. The run order was base, candidate, candidate, base. Pair by block and iteration. Iteration 0 is the first interaction of a fresh process after the normal panel warm-up. It excludes launch. Filesystem caches were left intact. The two first-use observations are shown separately. Warm summaries pool the next ten iterations from each process, with the arithmetic median of the middle pair and the 19th sorted value for nearest-rank p95. The ratio divides the old median by the new one.

## One uninterrupted local send

The [direct run](direct.csv) inserts the prompt, opens the picker, types `checkout` and takes the first selectable match immediately. It sends as soon as the composer regains focus. Each total is a single elapsed interval starting with the file rename. There is no scripted pause, query refinement or human typing time. Both commands export `samples.csv` in their respective output directories. The direct file is named `direct.csv` here.

| Measurement | First use, before | First use, after | Warm before, median / p95 | Warm after, median / p95 | Median ratio |
| :--- | ---: | ---: | ---: | ---: | ---: |
| File rename to local launch | 1458.4 / 1454.4 | 135.0 / 234.2 | 1368.2 / 1404.1 | 80.1 / 94.0 | 17.08× |
| File rename to success notice | 1528.0 / 1581.1 | 142.3 / 242.6 | 1405.4 / 1472.9 | 87.4 / 106.3 | 16.08× |
| One-minute system load | 4.95 / 4.70 | 4.36 / 5.08 | 4.88 / 5.63 | 4.59 / 4.83 | n/a |

All 20 warm pairs finished at least 10× faster. The two blocks had median ratios of 15.87× and 16.37×. First-use ratios were 10.74× and 6.52×. The gain applies to picking this existing thread. The run does not measure a new project send or an AI reply.

## Individual steps

| Measurement | First use, before | First use, after | Warm before, median / p95 | Warm after, median / p95 | Median ratio |
| :--- | ---: | ---: | ---: | ---: | ---: |
| File rename to watcher callback | 81.0 / 33.5 | 89.1 / 70.0 | 4.46 / 17.1 | 3.88 / 5.12 | 1.15× |
| File rename to icon ready | 135.6 / 68.7 | 147.4 / 107.2 | 28.7 / 55.8 | 27.4 / 32.8 | 1.05× |
| File rename to first character | 188.2 / 100.2 | 193.2 / 140.5 | 45.7 / 93.7 | 38.7 / 44.9 | 1.18× |
| Icon expansion through first character | 52.6 / 31.5 | 45.8 / 33.2 | 17.0 / 37.9 | 11.3 / 16.2 | 1.51× |
| Repeat capture to first character in last thread¹ | 465.6 / 475.3 | 53.0 / 64.9 | 466.6 / 618.3 | 35.6 / 45.0 | 13.11× |
| Tab to usable destinations | 33.7 / 17.0 | 31.5 / 18.8 | 11.1 / 22.6 | 10.9 / 13.5 | 1.02× |
| Search field change handler | 31.4 / 25.8 | 4.14 / 5.24 | 24.4 / 30.7 | 3.48 / 5.75 | 7.02× |
| Query to first matching row | 31.4 / 25.8 | 34.6 / 30.6 | 24.4 / 30.7 | 20.9 / 23.2 | 1.17× |
| Query to selectable direct hit | 228.1 / 289.0 | 34.6 / 30.6 | 277.7 / 309.4 | 20.9 / 23.2 | 13.31× |
| Query through both fake searches | 228.1 / 289.1 | 197.7 / 214.8 | 277.7 / 309.4 | 197.9 / 202.5 | 1.40× |
| Refinement to selectable hit | 420.1 / 280.1 | 6.41 / 18.5 | 275.2 / 303.5 | 7.88 / 9.32 | 34.91× |
| Choose thread to composer ready | 477.2 / 445.4 | 4.43 / 6.10 | 446.8 / 619.8 | 3.86 / 4.90 | 115.89× |
| Enter to sending state | 587.0 / 666.1 | 4.43 / 7.06 | 595.5 / 1009.2 | 4.18 / 5.34 | 142.52× |
| Enter to local process launch | 587.7 / 666.7 | 5.19 / 8.64 | 596.1 / 1010.7 | 4.81 / 6.13 | 123.84× |
| Enter to success notice | 602.6 / 738.9 | 12.9 / 25.2 | 645.1 / 1031.6 | 12.1 / 19.1 | 53.45× |
| Project read | 1.36 / 1.88 | 1.39 / 1.53 | 1.46 / 2.71 | 1.42 / 3.40 | 1.03× |
| Full thread read | 3.43 / 4.49 | 3.57 / 5.06 | 3.59 / 7.18 | 3.52 / 5.32 | 1.02× |
| One complete local search, including preparation | 21.0 / 24.1 | 11.9 / 17.9 | 19.9 / 26.3 | 12.0 / 17.0 | 1.65× |
| One thread label | 139.7 / 180.1 | 0.43 / 0.45 | 142.6 / 219.4 | 0.42 / 0.53 | 341.64× |
| One-minute system load | 9.38 / 10.9 | 7.30 / 7.07 | 10.2 / 28.3 | 7.14 / 7.30 | n/a |

¹ The repeat begins at the file watcher callback with the previous thread remembered. The standard capture starts immediately before the completed file moves into the watched directory. The driver expands the icon at the first opportunity and inserts a character into the editable first responder. The rest of the prompt and a 100 ms typing interval fall outside the measurements.

Tab ends once the popup has the expected rows and a selection. The query is one field change to `checkout`. Matching measures when the target row exists. Selectable measures when Return chooses it. Complete includes the 180 ms debounce and both fake responses. The driver then refines to `checkout sp` and presses Return as soon as the hit is selected. Pick ends when the popup closes with the right thread and the prompt intact.

Sending ends on return from the Enter handler, with editing disabled and the status set. Handoff ends when the local child's `Process.run()` returns successfully. A timestamp written immediately after launch adds a small file write to the later notice measurement. The notice requires a successful process exit. Project, catalog, ranking and label measurements run separately after dismissal.

These are native control state timings. They omit physical keyboard delivery, window-server presentation, animation, screen capture by the originating app, accessibility lookups, real T3 startup, uploads, network latency and model inference. Offscreen recordings sample the native views at 12 fps in separate runs with pauses for readability. They are unsuitable for timing.

## Regressions and limits

In the step-by-step run, typing the first character took 5 and 40 ms longer on first use. The watcher callback came 8 and 36 ms later. In the direct run, first-use typing took 82 and 81 ms before, then 77 and 159 ms after. The first matching row appeared later on first use in all four comparisons, though it became selectable sooner. Warm Tab latency changed little.

In the direct run, warm p95 rose from 31.6 to 42.2 ms for the icon and from 24.7 to 26.6 ms for the first matching row. Project read p95 rose in both runs. The base had higher background load, especially in the second block of the step-by-step run. Ratios on short steps are sensitive to that noise.

## What changed

The baseline repeatedly compared a shortened thread label against the entire catalog during layout. The picker now checks possible collisions within matching project suffixes. The current build prepares an index per capture and checks the SQLite connection’s data version on each search. A direct match can take Return while the two external searches are pending. A guess waits for both live searches. A pending Enter chooses once when ranking finishes. The query length limits and 180 ms delay for sending queries outside the app stay in place.

The process helper drains output before waiting for the child’s termination callback. This avoids occasional extra run-loop waits after EOF. A successful launch alone cannot trigger the success notice.

This trades memory for less repeated work. A capture keeps normalized titles and split words until dismissal. One unused search window can remain ready between uses. Each fresh capture can start its local database read in parallel with the thumbnail. A miss still falls back to reading the destinations synchronously so Enter has a known route. Large groups of very similar titles in one project can still take longer to disambiguate.


## Keyboard regression check

Run `python3 scripts/mac-bench/bench.py "$TMPDIR/shotprompt-$(uuidgen)" --only after --direct --warm 1` from the repository root. The untimed checks call the registered key monitor with two keys, a prompt and a 1,024-character burst addressed to the icon. A different panel and an unfocused composer must both reject forwarding. The picker must consume one early Return after a message beats a typo. A separate composer Return must make one call with the expected thread, linked environment, Unicode prompt, ordered paths and distinct image bytes. The driver simulates key ownership in a hidden AppKit process. The timing tables above describe the historical runs at the pinned revisions.
