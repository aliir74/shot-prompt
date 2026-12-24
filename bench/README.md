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
- **End**: the app has drawn the result and is ready for the next key. `probe.m` reads this inside the unchanged release build: the main thread is about to sleep, the frame is committed, and no view is left to draw.
- **First use**: the first capture and send of a fresh launch, 2.5 s after it started.
- **Warm**: both builds run side by side and take turns, so both meet the same load. Each sample has the load average with it.
- **One send, all waits together**: the first letter typed at once, Tab, the first and the last letter of a search, Return to pick and Return to send. Each sample is added up by itself.
- **T3's time** is not the app's. The fake T3 takes 50 ms for a send (`--send-ms`), and the app's time after it is measured apart. Lookups are answered at once unless you set `--t3-ms`.

Not measured, and the same for both builds:

- macOS writing the screenshot file. With the floating thumbnail on, that is about 5 s.
- The way from the keyboard to the app, and from the app's frame to the display (up to 17 ms at 60 Hz).
- Reading the captured window through Accessibility.
- The real T3, the model and the network.

## Data

`fixture.py` makes 120 projects and 2,000 threads with about 1.3 KB of JSON each. 40 threads are open and the rest settled, since T3 settles old ones. `--open-threads 2000` is the stress test. `capture.swift` draws the screenshot, a 2560×1440 PNG.

## Results

`125f8bf` → `6af3d83` on an M1 Pro (8 cores, 16 GB, macOS 27.3), with the screen locked and a load average of 3 to 7 from other work. Median / p95 in ms, from 5 fresh launches and 12 warm pairs, or 10 pairs for the stress test. With so few samples, p95 is close to the slowest one.

| | First use | Warm | Warm, 2,000 open threads |
|---|---|---|---|
| Screenshot lands → icon takes the keys | 53.4 / 80.0 → 12.5 / 16.3 | 41.8 / 58.8 → 9.7 / 16.8 | 44.5 / 57.2 → 6.7 / 16.6 |
| Screenshot lands → composer shows a key typed at once | 144.5 / 181.1 → 70.9 / 80.9 | 92.5 / 110.5 → 20.7 / 33.9 | 101.8 / 116.5 → 25.1 / 37.7 |
| Screenshot lands → composer shows that key and the picture | 144.5 / 181.1 → 70.9 / 82.9 | 92.5 / 110.5 → 43.0 / 59.9 | 101.8 / 116.5 → 46.3 / 55.9 |
| Tab → picker ready | 43.3 / 58.1 → 23.2 / 30.9 | 23.6 / 42.5 → 12.4 / 21.0 | 32.0 / 42.3 → 11.0 / 24.2 |
| First letter → its matches | 19.6 / 22.5 → 13.0 / 15.3 | 19.5 / 26.1 → 13.7 / 19.6 | 43.1 / 45.5 → 14.0 / 26.1 |
| Last letter → open thread selected | 301.8 / 307.5 → 6.4 / 8.0 | 256.9 / 304.0 → 6.1 / 8.2 | 245.5 / 310.7 → 6.0 / 7.1 |
| Last letter → settled thread selected | 293.2 / 300.2 → 6.0 / 7.2 | 242.1 / 299.4 → 5.5 / 7.7 | 228.4 / 292.4 → 5.7 / 6.3 |
| Return in the picker → composer has the keys | 16.4 / 26.3 → 9.7 / 12.2 | 14.2 / 19.7 → 9.6 / 14.7 | 987.2 / 1,006 → 14.2 / 24.0 |
| Return → “Sending…” drawn | 10.5 / 14.7 → 7.6 / 12.3 | 12.7 / 19.7 → 5.3 / 8.4 | 1,095 / 1,124 → 10.8 / 12.8 |
| Return → dispatch command running | 11.3 / 14.7 → 7.0 / 7.6 | 13.3 / 20.7 → 4.8 / 7.1 | 1,087 / 1,119 → 6.6 / 7.5 |
| **One send to a settled thread, all waits together** | 526.8 / 582.6 → 136.1 / 146.2 | 428.4 / 463.4 → 98.1 / 109.4 | 2,516 / 2,556 → 106.1 / 121.6 |

The raw data is in `results/`. `everyday.jsonl` and `2000-open-threads.jsonl` are the table. In `slow-t3.jsonl` T3 takes 250 ms for a lookup: the settled thread is then selected after 6 ms instead of 506, since titles no longer wait for T3.

`routes.py` found no difference in 68 steps, with a quick T3 and with one that takes 300 ms: the same rows, pixels and dispatcher arguments.

### What it costs

- Memory: 2.6 MB more after launch (19.1 → 21.7) and 4 MB more after the warm samples (52.1 → 56.1), for windows made ahead of use.
- Reading all threads from T3's database takes 14 ms instead of 11, in the background: the text to search in is prepared there.
- Two small waits are longer in some runs. Each later key: 1.6 → 2.1 ms warm, but 1.7 → 1.4 on first use, and the code for it is the same in both builds. Command ends → panel closed: 7.4 → 10.3 ms in the stress test, but 11.2 → 8.9 in the everyday run.

### What you may notice

- The icon and the composer show about 25 ms before the picture in them, which still takes about 31 ms to decode.
- A thread whose title holds every word you typed is selected as you type, so Return right after the last letter picks it. The old build had no row selected yet. Other matches, such as one for a typo, still wait for T3's answer.
- Until T3 answers, the model menu shows its last answer for that project. A send before that carries the same arguments as before.
