# Speed of the Mac app

`run.py` times what you wait for between a screenshot and the send, on release builds of two commits. `routes.py` checks that the two commits still show and send the same.

```sh
bench/run.py --before origin/main --after HEAD --out today.jsonl
bench/run.py --show bench/results/everyday.jsonl    # the tables of a saved run
bench/routes.py --before origin/main --after HEAD
```

They need macOS, Swift, clang and Python 3.9 or later. The app's windows come up and take the keys for a few minutes, so leave the Mac alone meanwhile. The screen can be locked too, as long as it stays that way: no app gets the keys then, so a time ends when the window shows instead.

Your own data stays out of it. Each build runs on a throwaway capture folder, a made-up T3 database and a fake dispatcher that sends nothing. It has its own settings, with context reading and the iPhone receiver off. The installed app is not touched.

## What a time covers

- **Start**: the screenshot file is renamed into place, or the key event is in the app's queue.
- **End**: the app has drawn the result and is ready for the next key. `probe.m` reads this inside the unchanged release build: the main thread is about to sleep, the frame is committed, and nothing in that window is left to lay out or draw. AppKit can leave a view marked after its last drawing, so a time may be up to a refresh (17 ms) too long, but not too short.
- **First use**: the first capture and send of a fresh launch, 2.5 s after it started.
- **Warm**: both builds run side by side and take turns, so both meet the same load. Each sample has the load average with it.
- **One send, all waits together**: the first letter typed at once, Tab, the first and the last letter of a search, Return to pick and Return to send. Each sample is added up by itself.
- **The app's own work** behind the steps, such as searching the names, is timed apart, without windows (`core.swift`). `--show` prints it below the waits.
- **T3's time** is not the app's. The fake T3 takes 50 ms for a send (`--send-ms`), and the app's time after it is measured apart. Lookups are answered at once unless you set `--t3-ms`.

Not measured, and the same for both builds:

- macOS writing the screenshot file. With the floating thumbnail on, that is about 5 s.
- The way from the keyboard to the app, and from the app's frame to the display (up to 17 ms at 60 Hz).
- Reading the captured window through Accessibility.
- The real T3, the model and the network.

## Data

`fixture.py` makes 120 projects and 2,000 threads with about 1.3 KB of JSON each. 40 threads are open and the rest settled, since T3 settles old ones. `--open-threads 2000` is the stress test. `capture.swift` draws the screenshot, a 2560×1440 PNG.

## Results

`125f8bf` → `1dc550c` on an M1 Pro (8 cores, 16 GB, macOS 27.3), with the screen locked and a load average of 4 to 12 from other work. Median / p95 in ms, from 5 fresh launches and 12 warm pairs, or 10 pairs for the stress test. With so few samples, p95 is close to the slowest one.

| | First use | Warm | Warm, 2,000 open threads |
|---|---|---|---|
| Screenshot lands → icon takes the keys | 51.4 / 71.0 → 23.6 / 28.9 | 43.5 / 60.7 → 4.1 / 11.8 | 45.1 / 62.2 → 14.8 / 21.9 |
| Screenshot lands → its picture on the icon | not measured | 44.1 / 61.7 → 39.0 / 54.0 | 44.9 / 52.7 → 40.4 / 52.8 |
| Screenshot lands → composer shows a key typed at once | 134.6 / 177.9 → 93.1 / 114.3 | 96.3 / 111.1 → 28.5 / 40.4 | 113.2 / 122.4 → 37.5 / 61.1 |
| Screenshot lands → composer shows that key and the picture | 134.6 / 177.9 → 93.1 / 114.3 | 96.3 / 111.1 → 39.3 / 49.7 | 113.2 / 122.4 → 53.9 / 68.0 |
| First key, 0.3 s after the icon → composer shows it | not measured | 36.5 / 46.7 → 22.9 / 30.7 | 39.5 / 53.4 → 24.1 / 35.3 |
| Tab → picker ready | 39.2 / 72.7 → 22.5 / 23.0 | 23.3 / 42.2 → 12.5 / 22.8 | 23.7 / 36.3 → 13.2 / 20.5 |
| First letter → its matches | 22.2 / 24.8 → 14.3 / 17.4 | 22.2 / 27.9 → 15.9 / 22.0 | 36.6 / 44.3 → 16.2 / 21.3 |
| Last letter → open thread selected | 321.9 / 327.3 → 5.5 / 9.5 | 252.5 / 318.4 → 6.7 / 10.3 | 239.1 / 305.6 → 6.1 / 8.2 |
| Last letter → settled thread selected | 305.9 / 311.1 → 6.4 / 8.9 | 267.5 / 324.0 → 6.0 / 11.4 | 230.5 / 303.1 → 5.6 / 7.0 |
| Return in the picker → composer has the keys | 12.2 / 15.2 → 16.0 / 18.3 | 11.5 / 18.2 → 10.0 / 18.1 | 847.3 / 887.7 → 13.8 / 25.8 |
| Return → “Sending…” drawn | 12.9 / 14.8 → 8.0 / 9.4 | 12.4 / 16.0 → 8.3 / 10.3 | 1,108 / 1,155 → 6.7 / 12.2 |
| Return → dispatch command running | 12.5 / 14.9 → 6.5 / 9.2 | 12.3 / 17.2 → 6.6 / 8.2 | 1,102 / 1,150 → 3.6 / 6.4 |
| **One send to a settled thread, all waits together** | 525.0 / 598.9 → 159.1 / 169.2 | 432.9 / 514.2 → 94.8 / 115.9 | 2,388 / 2,464 → 114.2 / 129.8 |

The raw data is in `results/`. `everyday.jsonl` and `2000-open-threads.jsonl` are the table. In `slow-t3.jsonl` T3 takes 250 ms for a lookup: the settled thread is then selected after 4 ms instead of 514, since titles no longer wait for T3, and the whole send takes 80 ms instead of 675.

`everyday-earlier.jsonl` is the same run on the same app code five minutes before, with less load. Its warm sends agree (414 → 94 ms). First use depends more on the load: 523 → 121 ms there, 525 → 159 ms here.

Behind the waits, the app's own work in the everyday run: all names searched in 25 → 0.3 ms, the picker's rows made in 1.6 → 0.1 ms, a short label for the picked thread found in 13.6 → 0.4 ms (12.6 s → 2.3 ms with 2,000 open threads), and the small picture decoded in 31 ms as before.

`routes.py` found no difference in 68 steps, with a quick T3 and with one that takes 300 ms: the same rows, pixels and dispatcher arguments.

### What it costs

- Memory: 2.5 MB more after launch (18.8 → 21.3), for windows made ahead of use. After the warm samples it is the same (57 MB).
- Reading all threads from T3's database takes 14 ms instead of 11.5, in the background: the text to search in is prepared there.
- Two small waits are longer in some runs. Each later key: 1.7 → 2.4 ms warm, but 1.8 → 1.5 on first use, and the code for it is the same in both builds. Return in the picker on first use: 12 → 16 ms, but 13 → 10 in the earlier run.

### What you may notice

- The icon shows about 35 ms before the picture on it. If you type at once, the composer can show before its picture too.
- A thread whose title holds every word you typed is selected as you type, so Return right after the last letter picks it. The old build had no row selected yet. Other matches, such as one for a typo, still wait for T3's answer.
- Until T3 answers, the model menu shows its last answer for that project. A send before that carries the same arguments as before.
