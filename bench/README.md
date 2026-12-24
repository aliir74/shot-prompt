# Speed of the Mac app

`run.py` times what you wait for between a screenshot and the send, on release builds of two commits. `routes.py` checks that the two commits still show and send the same.

```sh
bench/run.py --before origin/main --after HEAD --out today.jsonl
bench/run.py --show bench/results/everyday.jsonl    # the tables of a saved run
bench/routes.py --before origin/main --after HEAD
```

They need macOS, Swift, clang and Python 3.9 or later. The app's windows come up and take the keys for a few minutes, so leave the Mac alone meanwhile. The screen can also be locked, but not or unlocked halfway.

Your own data stays out of it. Each build runs on a throwaway capture folder, a made-up T3 database and a fake dispatcher that sends nothing. It has its own settings, with context reading and the iPhone receiver off. The installed app is not touched.

## What a time covers

- **Start**: the screenshot file is renamed into place, or the key event is in the app's queue.
- **End**: the app has drawn the result and is ready for the next key. `probe.m` reads this inside the unchanged release build: the main thread is about to sleep, the frame is committed, and no view is left to draw.
- **First use**: the first capture and send of a fresh launch, 2.5 s after it started.
- **Warm**: both builds run side by side and take turns, so both meet the same load. Each sample has the load average with it.
- **T3's time** is not the app's. The fake T3 takes 50 ms for a send (`--send-ms`), and the app's time after it is measured apart. Lookups are answered at once unless you set `--t3-ms`.

Not measured, and the same for both builds:

- macOS writing the screenshot file. With the floating thumbnail on, that is about 5 s.
- The way from the keyboard to the app, and from the app's frame to the display (up to 17 ms at 60 Hz).
- Reading the captured window through Accessibility.
- The real T3, the model and the network.

## Data

`fixture.py` makes 120 projects and 2,000 threads with about 1.3 KB of JSON each. 40 threads are open and the rest settled, since T3 settles old ones. `--open-threads 2000` is the stress test. `capture.swift` draws the screenshot, a 2560×1440 PNG.
