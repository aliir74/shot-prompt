#!/usr/bin/env python3
"""Checks that two commits of the Mac app show the same things and send to the same places.

    bench/routes.py --before origin/main --after HEAD

Plays the same searches, picks, captures and sends into each build and compares
the picker's rows, the selected row, every view of the composer, every pixel of
the app's windows and the dispatcher's arguments. It also presses Return at once
after each search: that may pick nothing yet, but never a row other than the one
a patient Return picks.
"""
import argparse, hashlib, json, sqlite3, sys, time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fixture  # noqa: E402
from app import DOWN, ESCAPE, RETURN, TAB, App, add_options, lock, prepare  # noqa: E402

PROMPT = "Check this, please"
QUERIES = ["bluebell", "marigold", "lavender", "quokka", "saffron", "refund", "chekout", "rfnd mobile", "tss",
           "demo mini", "MARIGOLD retries", "zzzz"]


def shown(app, folder, still=None):
    """The state once it has stayed the same for longer than a lookup takes, and its pictures."""
    still = still or 0.4 + app.t3_ms / 1000
    last, since = None, time.time()
    while time.time() - since < still:
        now = app.ask(cmd="state")
        if now != last:
            last, since = now, time.time()
        time.sleep(0.03)
    folder.mkdir(parents=True, exist_ok=True)
    pictures = app.ask(cmd="shoot", folder=str(folder))
    last["pixels"] = [f"{w} {hashlib.sha256(Path(pictures[w]).read_bytes()).hexdigest()[:16]}" for w in sorted(pictures)]
    return json.loads(json.dumps(last, ensure_ascii=False).replace(str(app.dir), "<run>"))


def played(app, picture, rect, pictures):
    """Everything the build showed and sent, by step."""
    seen, taken = {}, []

    def look(step, still=None):
        seen[step] = shown(app, pictures / step.replace(":", ""), still)
        return seen[step]

    def capture(*until):
        target, _ = app.capture(picture, rect, *until)
        taken.append(str(target))

    def compose(text=PROMPT):
        taken.clear()
        capture()
        app.key((text[0], 0), ["composer", text[0]])
        app.type(text[1:], ["composer", text], gap=3)

    def finish():
        while True:  # Esc closes what is on top: the picker, then the panel
            app.key(ESCAPE)
            now = app.ask(cmd="state")
            if "panel" not in now and not now["icon"]:
                return

    def argv():
        """What Return sent, with this prompt's captures by number: another one would show under its own name."""
        app.key(RETURN)
        return [f"<capture {taken.index(a) + 1}>" if a in taken else a for a in app.sent()["argv"]]

    capture()
    look("icon")
    app.key(ESCAPE, ["closed", ""])
    capture()
    app.type(PROMPT, ["composer", PROMPT], gap=0)
    look("typed at once on the icon")
    finish()
    compose()
    capture(["label", "Capture 2"])
    look("two captures")
    seen["two captures, sent"] = argv()
    app.wait(["closed", ""])
    compose()
    seen["sent at once"] = argv()  # with a slow T3, before it listed its models
    app.wait(["closed", ""])
    compose()
    app.key(TAB, ["popup", ""])
    look("picker")
    finish()
    for name, appearance in (("dark", "NSAppearanceNameDarkAqua"), ("light", "NSAppearanceNameAqua")):
        compose()
        app.key(TAB, ["popup", ""])
        app.ask(cmd="appearance", name=appearance)
        look(f"turned {name}: open picker")
        finish()
        # Windows made ahead of use were made before the turn.
        capture()
        look(f"turned {name}: icon")
        app.key((PROMPT[0], 0), ["composer", PROMPT[0]])
        look(f"turned {name}: composer")
        app.key(TAB, ["popup", ""])
        look(f"turned {name}: picker")
        finish()
    app.ask(cmd="appearance", name="")

    def search(q, then=None):
        compose()
        app.key(TAB, ["popup", ""])
        app.type(q, gap=15, then=then)
        return look(f"{q}: rows")

    for q in QUERIES:
        now = search(q, then=RETURN)
        hasty = None
        if "rows" not in now:  # it picked at once: send, then search again at leisure
            hasty = argv()
            finish()
            now = search(q)
        patient = None
        if now["selected"] >= 0:
            app.key(RETURN)
            look(f"{q}: picked")
            patient = seen[f"{q}: sent"] = argv()
            look(f"{q}: after the send", 0.1)
        finish()
        if hasty and hasty != patient:
            raise SystemExit(f"{q}: Return at once sent {hasty}, a patient one {patient}")
        print(f"  {q}: Return at once picks {'the same' if hasty else 'nothing yet'}", flush=True)

    search("sync")
    for _ in range(3):
        app.key(DOWN)
    look("sync, three down")
    app.key(RETURN)
    seen["sync, three down: sent"] = argv()
    finish()
    return seen


def glimpsed(app, picture, rect, pictures, target):
    """What the panel and its picker look like for a send target that is no T3. Nothing is sent."""
    seen = {}

    def look(step):
        seen[f"{target}: {step}"] = shown(app, pictures / f"{target} {step}")

    app.capture(picture, rect)
    app.key((PROMPT[0], 0), ["composer", PROMPT[0]])
    app.type(PROMPT[1:], ["composer", PROMPT], gap=3)
    look("composer")
    app.key(TAB)
    look("Tab")
    if "rows" in seen[f"{target}: Tab"]:
        app.type("bluebell", gap=15)
        look("bluebell")
        app.key(RETURN, ["composer", PROMPT])
        look("picked")
    return seen


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    add_options(p)
    p.add_argument("--save", type=Path, help="a folder for all each build showed, with pictures, and sent")
    a = p.parse_args()
    work, refs = prepare(a)
    results = {}
    if a.save:
        a.save.mkdir(parents=True, exist_ok=True)
    with lock(a.lock):
        for b, (sha, binary, _) in refs.items():
            print(f"{b} ({sha[:12]})", flush=True)
            # Made anew for each build, so both show the same ages of the threads.
            data = fixture.build(work / f"data-{a.projects}-{a.threads}-{a.open_threads}", a.projects, a.threads, a.open_threads)
            t3 = sqlite3.connect(data["db"])
            t3.execute("BEGIN IMMEDIATE")
            t3.execute("ROLLBACK")
            picture, rect, results[b] = work / "capture.png", [float(x) for x in a.rect.split(",")], {}
            for target in ("command", "claudeCode", "clipboard"):
                app = App(binary, data, work, a.t3_ms, a.send_ms, target=target)
                time.sleep(2.5)
                pictures = (a.save or app.dir) / b
                results[b] |= (played(app, picture, rect, pictures) if target == "command"
                               else glimpsed(app, picture, rect, pictures, target))
                app.close()
            t3.close()
            if a.save:
                (a.save / f"{b}.json").write_text(json.dumps(results[b], indent=1, ensure_ascii=False) + "\n")
    different = 0
    for step, before in results["before"].items():
        after = results["after"][step]
        if before == after:
            continue
        different += 1
        print(f"DIFFERENT: {step}")
        if isinstance(before, dict):
            for key in sorted(before.keys() | after.keys()):
                x, y = before.get(key), after.get(key)
                if x != y and isinstance(x, list) and isinstance(y, list):
                    print("\n".join([f"  {key}"] + [f"    - {l}" for l in x if l not in y] + [f"    + {l}" for l in y if l not in x]))
                elif x != y:
                    print(f"  {key}: {x} -> {y}")
        else:
            print(f"  {before}\n  {after}")
    print(f"{len(results['before'])} steps compared, {different} different")
    sys.exit(different > 0)


if __name__ == "__main__":
    main()
