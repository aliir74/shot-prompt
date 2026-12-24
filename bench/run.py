#!/usr/bin/env python3
"""Paired before/after timings of the Mac app, on release builds of two commits.

    bench/run.py --before origin/main --after HEAD --out today.jsonl
    bench/run.py --show today.jsonl

Builds both commits, starts them on made-up data with a fake dispatcher, and
plays the same steps into each in turn, so both meet the same load. The app's
windows show and take the keyboard meanwhile: leave the Mac alone. What each
time covers is in bench/README.md.
"""
import argparse, json, os, platform, sqlite3, statistics, sys, time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fixture  # noqa: E402
from app import ESCAPE, RETURN, TAB, App, add_options, lock, prepare, sh  # noqa: E402

PROMPT = "Why is the total wrong?"
STEPS = {
    "capture_icon": "Screenshot file lands → icon takes the keys",
    "capture_picture": "Screenshot file lands → its picture on the icon",
    "capture_composer": "Screenshot file lands → composer shows a key typed at once",
    "composer_picture": "Screenshot file lands → composer shows that key and the picture",
    "first_key": "First key, 0.3 s after the icon → composer shows it",
    "typing": "Each later key → composer shows it",
    "picker_open": "Tab → picker drawn, ready to search",
    "query_first": "First letter in the picker → its matches drawn",
    "query_project": "Last letter → project drawn",
    "query_open": "Last letter → open thread drawn",
    "query_open_pick": "Last letter → open thread selected, Return picks it",
    "query_settled": "Last letter → settled thread drawn",
    "query_settled_pick": "Last letter → settled thread selected, Return picks it",
    "pick": "Return in the picker → composer has the keys",
    "thread_feedback": "Return, to a thread → “Sending…” drawn",
    "thread_dispatch": "Return, to a thread → dispatch command running",
    "thread_done": "The command ends → “✓ Added to” drawn",
    "new_feedback": "Return, new thread → “Launching…” drawn",
    "new_dispatch": "Return, new thread → dispatch command running",
    "new_done": "The command ends → panel closed",
    "send": "One send to a settled thread: all its waits together",
}

# What "send" adds up: every wait in one send to a thread you find by typing.
SEND = ("composer_picture", "picker_open", "query_first", "query_settled_pick", "pick", "thread_feedback")

# The app's own work behind them, timed by core.swift without the windows.
CORE = {
    "load_threads": "Read all threads from T3's database",
    "popup_rows": "Picker rows for “marigold”: open threads and projects",
    "search_names": "“lavender” in the names of all threads",
    "fit_label": "Short label for the picked thread",
    "picture": "Small picture of the screenshot",
}


def journey(app, picture, rect, pause=0.15):
    """A send to a thread found by search, then one to the default project.

    Returns the times and the main thread's longest stall in each step, and
    fails unless the dispatcher got exactly what was asked for."""
    ms, stall = {}, {}

    def note(answer, *names):
        for name, value in zip(names, answer["ms"]):
            ms[name], stall[name] = value, answer["stall"]
        return answer

    def start(*seen, wait=0):
        target, icon = app.capture(picture, rect, ["icon", ""], *seen)
        time.sleep(wait)
        first = app.key((PROMPT[0], 0), ["composer", PROMPT[0]], ["panelPicture", ""])
        return target, icon, first

    def send(kind, expected, *until):
        answer = note(app.key(RETURN, *until), f"{kind}_feedback", f"{kind}_done")
        sent = app.sent()
        if sent["argv"] != expected:
            raise SystemExit(f"sent {sent['argv']}\nexpected {expected}")
        ms[f"{kind}_dispatch"] = sent["at"] - answer["t0"]
        ms[f"{kind}_done"] -= sent["end"] - answer["t0"]  # T3's own time is not the app's

    target, icon, first = start()
    note(icon, "capture_icon")
    note(first, "capture_composer", "composer_picture")
    # A key pressed any sooner goes to the app in front, so this is the least wait before you type on.
    for name in ("capture_composer", "composer_picture"):
        ms[name] += ms["capture_icon"]
    ms["composer_picture"] = max(ms["capture_composer"], ms["composer_picture"])
    typed, keys = PROMPT[0], []
    for ch in PROMPT[1:]:
        typed += ch
        keys.append(app.key((ch, 0), ["composer", typed]))
        time.sleep(0.02)
    ms["typing"] = statistics.median(k["ms"][0] for k in keys)
    stall["typing"] = max(k["stall"] for k in keys)
    time.sleep(pause)
    note(app.key(TAB, ["popup", ""]), "picker_open")
    time.sleep(pause)

    def clear(text):
        time.sleep(pause)
        for _ in text:
            app.key(("\x7f", 51), ["popup", ""])
        time.sleep(pause)

    firsts = []

    def search(text, title, *names):
        firsts.append(app.key((text[0], 0), ["popup", ""]))
        time.sleep(0.06)
        note(app.type(text[1:], *[[kind, title] for kind in ("row", "selected")[:len(names)]]), *names)

    search("bluebell", fixture.QUIET_PROJECT, "query_project")
    clear("bluebell")
    search("marigold", fixture.OPEN_TITLE, "query_open", "query_open_pick")
    clear("marigold")
    search("lavender", fixture.SETTLED_TITLE, "query_settled", "query_settled_pick")
    ms["query_first"] = statistics.median(k["ms"][0] for k in firsts)
    stall["query_first"] = max(k["stall"] for k in firsts)
    time.sleep(pause)
    note(app.key(RETURN, ["composer", PROMPT]), "pick")
    app.wait(["label", "lavender"])
    time.sleep(pause)
    thread = ["--thread", app.data["ids"][fixture.SETTLED_TITLE], "--cwd", app.data["default"], "--image", str(target), PROMPT]
    send("thread", thread, ["label", "Sending…"], ["label", "Added to"])
    app.key(ESCAPE, ["closed", ""])
    target.unlink()
    time.sleep(pause)

    target, icon, first = start(["iconPicture", ""], wait=0.3)  # about as soon as anyone types on it
    ms["capture_picture"], stall["capture_picture"] = icon["ms"][1], icon["stall"]
    note(first, "first_key")
    app.type(PROMPT[1:], ["composer", PROMPT], gap=5)
    time.sleep(pause + app.t3_ms / 1000)  # a send names the model only once T3 has listed them
    fresh = ["--shot-model={}", "--cwd", app.data["default"], "--image", str(target), PROMPT]
    send("new", fresh, ["label", "Launching…"], ["closed", ""])
    target.unlink()
    time.sleep(pause)
    return {"ms": {k: round(v, 3) for k, v in ms.items()}, "stall": {k: round(v, 3) for k, v in stall.items()}}


def percentile(values, p):
    s = sorted(values)
    k = (len(s) - 1) * p / 100
    lo = int(k)
    return s[lo] + (s[min(lo + 1, len(s) - 1)] - s[lo]) * (k - lo)


def table(title, labels, times):
    """times(build, step) gives that build's samples."""
    lines = [title, f"{'':<64}{'before':>16}{'after':>16}{'faster':>9}"]
    for name, label in labels.items():
        got = [times(b, name) for b in ("before", "after")]
        if all(got):
            cells = [f"{statistics.median(v):.1f} / {percentile(v, 95):.1f}" for v in got]
            lines.append(f"{label:<64}{cells[0]:>16}{cells[1]:>16}{statistics.median(got[0]) / max(statistics.median(got[1]), 0.05):>8.1f}x")
    return "\n".join(lines) + "\n"


# What the app costs meanwhile: when it was asked, and which number.
COSTS = {
    "Memory 2.5 s after launch, MB": ("first use", "idle", "footprintMB"),
    "Memory after the warm samples, MB": ("warm", "used", "footprintMB"),
    "CPU time in the first 2.5 s, ms": ("first use", "idle", "cpuMs"),
    "CPU time from launch through the warm samples, ms": ("warm", "used", "cpuMs"),
}


def report(facts, samples):
    for s in samples:
        s["ms"]["send"] = sum(s["ms"][step] for step in SEND)
        s["stall"]["send"] = max(s["stall"][step] for step in SEND)

    def times(kind, measure):
        def pick(build, step):
            # In a fresh launch these come from the second capture, so they are no first use.
            if kind == "first use" and step in ("capture_picture", "first_key"):
                return []
            return [s[measure][step] for s in samples if s["build"] == build and s["kind"] == kind and step in s[measure]]
        return pick

    def costs(build, label):
        kind, when, number = COSTS[label]
        return [u[when][number] for u in facts["usage"] if u["build"] == build and u["kind"] == kind]

    for kind in ("first use", "warm"):
        print(table(f"{kind}, median / p95 ms", STEPS, times(kind, "ms")))
        print(table(f"{kind}, longest main-thread stall, median / p95 ms", STEPS, times(kind, "stall")))
    print(table("the app's own work alone, median / p95 ms", CORE, lambda build, step: facts["core"][build][step]))
    print(table("costs, median / p95", {label: label for label in COSTS}, costs))


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    add_options(p)
    p.add_argument("--samples", type=int, default=12, help="warm samples per build")
    p.add_argument("--launches", type=int, default=5, help="fresh launches per build, for first use")
    p.add_argument("--out", type=Path, help="write the raw data here: the run's facts, then a sample a line")
    p.add_argument("--show", type=Path, help="print the tables of such a file and stop")
    a = p.parse_args()
    if a.show:
        facts, *samples = map(json.loads, a.show.read_text().splitlines())
        return report(facts, samples)
    work, refs = prepare(a)
    picture, rect = work / "capture.png", [float(x) for x in a.rect.split(",")]
    samples, usage, locked = [], [], set()

    def sample(build, kind, i, app):
        state = app.ask(cmd="usage")["screenLocked"]
        got = journey(app, picture, rect)
        locked.update({state, app.ask(cmd="usage")["screenLocked"]})
        if len(locked) > 1:
            raise SystemExit("the screen was locked or unlocked during the run: the samples would not compare")
        samples.append({"build": build, "kind": kind, "i": i, "load": round(os.getloadavg()[0], 1), **got})
        print(f"{kind} {i} {build}", file=sys.stderr, flush=True)

    def order(i):
        return ("before", "after") if i % 2 == 0 else ("after", "before")

    with lock(a.lock):
        data = fixture.build(work / f"data-{a.projects}-{a.threads}-{a.open_threads}", a.projects, a.threads, a.open_threads)
        # T3 keeps its database open, and a read-only reader of a WAL database needs that.
        t3 = sqlite3.connect(data["db"])
        t3.execute("BEGIN IMMEDIATE")
        t3.execute("ROLLBACK")
        load = [os.getloadavg()[0]]
        for i in range(a.launches):
            for b in order(i):
                app = App(refs[b][1], data, work, a.t3_ms, a.send_ms)
                time.sleep(2.5)  # past the app's own warm-up
                idle = app.ask(cmd="usage")
                sample(b, "first use", i, app)
                usage.append({"build": b, "kind": "first use", "i": i, "idle": idle, "used": app.ask(cmd="usage")})
                app.close()
        if a.samples:
            apps = {b: App(refs[b][1], data, work, a.t3_ms, a.send_ms) for b in refs}
            time.sleep(2.5)
            for b in apps:
                journey(apps[b], picture, rect)  # its first use is measured above
            for i in range(a.samples):
                for b in order(i):
                    sample(b, "warm", i, apps[b])
            for b in apps:
                usage.append({"build": b, "kind": "warm", "used": apps[b].ask(cmd="usage")})
                apps[b].close()
        core = {b: {} for b in refs}
        for i in range(2):  # in turns too, so a busy moment does not hit one build alone
            for b in order(i):
                for step, ms in json.loads(sh(refs[b][2], data["db"], picture)).items():
                    core[b][step] = core[b].get(step, []) + ms
        load.append(os.getloadavg()[0])
        t3.close()
    options = {k: str(v) for k, v in vars(a).items() if k not in ("work", "lock", "out", "show", "before", "after")}
    facts = {"commits": {b: refs[b][0] for b in refs}, "options": options, "screenLocked": locked.pop(),
             "machine": {"cpu": sh("sysctl", "-n", "machdep.cpu.brand_string"), "cores": os.cpu_count(),
                         "memoryGB": int(sh("sysctl", "-n", "hw.memsize")) // 2**30, "macOS": platform.mac_ver()[0]},
             "load": [round(x, 1) for x in load], "core": core, "usage": usage}
    if a.out:
        a.out.parent.mkdir(parents=True, exist_ok=True)
        a.out.write_text("".join(json.dumps(line) + "\n" for line in [facts] + samples))
    report(facts, samples)


if __name__ == "__main__":
    main()
