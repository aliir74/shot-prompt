#!/usr/bin/env python3
"""Compare the same offscreen Mac workflow in two disposable release builds."""
import argparse
import csv
import hashlib
import json
import math
from pathlib import Path
import re
import shutil
import sqlite3
import statistics
import struct
import subprocess
import sys
import tempfile
import zlib

from lock import locked

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
BASE = "125f8bfcc72e3cc996c128bbbca81cc77b2a07b9"


def fixture(home):
    # A repeatable, lossless dashboard with fine texture, no personal pixels.
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    width, height = 2560, 1440
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        for x in range(width):
            dx, dy = x % 640, y % 480
            v = (x * y + x * 31 + y * 17) % 11
            if dx < 20 or dy < 20:
                rgb = (238, 242, 248)
            elif dy < 105:
                rgb = (33, 55, 88)
            elif 55 < dx < 592 and dx % 68 < 49 and dy > 185 + (dx // 68 * 73 + y // 480 * 51 + x // 640 * 13) % 231:
                rgb = (35 + v, 114 + v, 201 + v)
            else:
                rgb = (244 + v, 245 + v, 245 + v)
            raw.extend(rgb)
    png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
    (home / "fixture.png").write_bytes(png)
    (home / "second.png").write_bytes(png[:-12] + chunk(b"tEXt", b"Capture\x00second") + png[-12:])
    db = sqlite3.connect(home / "demo.db")
    db.executescript("""
        CREATE TABLE projection_projects(project_id TEXT PRIMARY KEY, title, workspace_root,
                                         deleted_at, archived_at, pinned_at);
        CREATE TABLE orchestration_v2_projection_threads(thread_id TEXT PRIMARY KEY, title,
            project_id TEXT, updated_at, payload_json, archived_at, deleted_at);
        CREATE INDEX activity ON orchestration_v2_projection_threads(project_id, updated_at);
    """)
    for i in range(120):
        name = f"Atlas {i:03}"
        (home / name).mkdir()
        db.execute("INSERT INTO projection_projects VALUES (?,?,?,NULL,NULL,NULL)", (i, name, str(home / name)))
    for i in range(2000):
        title = ["Review dashboard filters", "Update sample charts", "Fix report margins",
                 "Draft launch checklist", "Investigate missing labels", "Compare monthly totals",
                 "Prepare export preview"][i % 7] + f" {i:04}"
        if i == 1834:
            title = "Improve checkout spacing"
        stamp = f"2026-12-20T12:{59-i//60:02}:{59-i%60:02}.000Z"
        db.execute("INSERT INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,NULL,NULL)",
                   (f"demo-{i}", title, i % 120, stamp, "{}"))
    db.commit()
    db.close()
    (home / "captures").mkdir()
    fake = home / "t3-dispatch"
    fake.write_text("""#!/bin/sh
case "$1" in
  --list-models) echo '{"models":[{"instance":"demo","provider":"Demo","id":"demo","name":"Example","efforts":[]}],"instance":"demo","model":"demo"}' ;;
  --list-threads)
    if [ -f "$HOME/fail-list" ]; then exit 7; fi
    case "$2" in
      --search-threads=harbor) echo '[{"environmentId":"peer","environment":"Demo Mac","id":"linked","title":"Harbor","project":"Atlas","updatedAt":"2026-12-20T12:00:00.000Z"}]' ;;
      *) echo '[]' ;;
    esac ;;
  --search-threads=checkuot) echo '["demo-6"]' ;;
  --search-threads=*) echo '[]' ;;
  --thread)
    if [ "$2" = linked ]; then
      [ "$3" = --environment ] && [ "$4" = peer ] || exit 11
      /usr/bin/cmp -s "$8" "$HOME/fixture.png" || exit 12
      /usr/bin/cmp -s "${10}" "$HOME/second.png" || exit 13
      echo sent >> "$HOME/linked-calls"
    fi
    printf '%s\\0' "$@" > "$HOME/received" ;;
  *) printf '%s\\0' "$@" > "$HOME/received" ;;
esac
""")
    fake.chmod(0o700)
    return hashlib.sha256(png).hexdigest()


def without_panel_ordering(code):
    # Only rewrite standalone calls on local variables. Refuse unfamiliar
    # expressions rather than accidentally ordering a benchmark window in.
    code = re.sub(r"(?m)^([ \t]*)\w+\.orderFrontRegardless\(\)[ \t]*$", r"\1()", code)
    if "orderFrontRegardless" in code:
        raise ValueError("benchmark still contains orderFrontRegardless")
    return code


def simulate_key_focus(code):
    # Preserve both the inline monitor in older revisions and the extracted handler.
    substitutions = (
        (r"NSEvent\.addLocalMonitorForEvents\(matching: \.keyDown\)", "recordKeyMonitor"),
        (r"\b(?:p\.isKeyWindow|display\.hasKeys\(p\))(?=, let f = (?:self\.)?field\b)", "testHasKeys"),
        (r"\b(?:pop\.window\.isKeyWindow|display\.hasKeys\(pop\.window\))(?=, let editor\b)", "testHasKeys"),
    )
    for pattern, replacement in substitutions:
        code, count = re.subn(pattern, replacement, code)
        if count != 1:
            raise ValueError(f"expected one benchmark key handler match for {pattern}, got {count}")
    return code


def build(folder, revision):
    folder.mkdir()
    paths = ["Package.swift", "Shared", "Sources", "Tests", "Apps/macOS/Sources"]
    if revision == "working":
        for name in paths:
            src = ROOT / name
            (folder / name).parent.mkdir(parents=True, exist_ok=True)
            (shutil.copytree if src.is_dir() else shutil.copy)(src, folder / name)
    else:
        data = subprocess.check_output(["git", "archive", revision, *paths], cwd=ROOT)
        subprocess.run(["tar", "-xf", "-"], cwd=folder, input=data, check=True)
    # Only instrument the copies. Never start the normal app, reach a real
    # target, post keystrokes, access a user's windows or order any panel in.
    main = folder / "Apps/macOS/Sources/main.swift"
    code, marker, _ = main.read_text().partition("// build.sh's LaunchAgent")
    assert marker
    # Newer revisions keep the startup globals in Launch.swift. The driver has its own.
    launch = folder / "Apps/macOS/Sources/Launch.swift"
    settings = code.index("// Where Enter sends:")
    before = code[:settings if launch.exists() else code.index("let config = Config")]
    launch.unlink(missing_ok=True)
    code = before + """
let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"]!)
let config = Config(environment: ProcessInfo.processInfo.environment, home: home,
                    screenshotLocation: home.appendingPathComponent("captures").path)
""" + code[settings:]
    code = code[:re.search(r" {8}let app =\s+appInFront\(", code).start()] + """
        let app: NSRunningApplication? = nil
""" + code[code.index("        let toT3 = pastesIntoT3"):]
    code = code.replace("p.makeKey()", "()")
    code = code.replace("self.panel?.makeKey()", "()").replace("panel?.makeKey()", "()").replace("pop.window.makeKey()", "()")
    code = code.replace("p.addChildWindow(pop.window, ordered: .above)", "()")
    code = code.replace("let moment = captureMoment(", "_ = captureMoment(")
    # Removing addChildWindow leaves the panel binding unused in both picker versions.
    for condition in ("chip != nil", "let pop = preparePopup()"):
        code = code.replace(f"guard let p = panel, {condition}", f"guard panel != nil, {condition}")
    code = code.replace("panel?.removeChildWindow(pop.window)", "()")
    code = re.sub(r"animateCapture\(p, visible: (\w+)(?:\.visibleFrame)?\)", r"_ = \1", code)
    code = re.sub(r"NSAccessibility\.post\(\s*element:", "if false { NSAccessibility.post(element:", code)
    code = code.replace("NSAccessibilityPriorityLevel.high.rawValue])", "NSAccessibilityPriorityLevel.high.rawValue]) }")
    code = code.replace("    private var pending = 0", "    fileprivate var pending = 0")
    code = code.replace("    private var selected: Int?", "    fileprivate var selected: Int?")
    assert not re.search(r"let app =\s+appInFront", code)
    driver = (HERE / "Driver.swift").read_text()
    # Older revisions construct the controller without arguments. Keep the
    # benchmark on its fixture directories and a private pasteboard on newer ones.
    if re.search(r"init\(\s*captureDirs:", code):
        original = "let controller = Controller()"
        assert driver.count(original) == 1
        driver = driver.replace(original, """
let benchmarkBoard = NSPasteboard.withUniqueName()
defer { benchmarkBoard.releaseGlobally() }
let controller = Controller(captureDirs: config.captureDirs, initialFolder: defaultFolder(),
                            replyPasteboard: { benchmarkBoard })""")
    if "private weak var retiredIcon" in code:
        # Only in this unordered test process, record the real key handler
        # and give its hidden composer simulated key-window ownership.
        code = simulate_key_focus(code)
        code = code.replace("    private var pending: Int", "    fileprivate var pending: Int")
        driver = driver.replace("// CHECK_HANDOFF", "try checkHandoff()\n        try checkRenamedDestination()")
        driver = driver.replace("// CHECK_QUEUED", "precondition(popup == nil)")
        driver = driver.replace("// CHECK_FAILED_LISTING", "try checkFailedListing()")
        code += (HERE / "Keyboard.swift").read_text()
    if "func decodeThenShow(" not in code:
        driver = driver.replace("decodeThenShow(", "show(")
        code = code.replace("decodeThenShow(", "show(")
    main.write_text(without_panel_ordering(code + driver))
    dispatch = folder / "Sources/ShotPromptCore/Dispatch.swift"
    anchor = "else { try task.run() }"
    assert dispatch.read_text().count(anchor) == 1
    dispatch.write_text(dispatch.read_text().replace(anchor, anchor[:-1] + """
            if task.arguments?.contains("--image") == true {
                let stamp = DispatchTime.now().uptimeNanoseconds
                let marker = URL(fileURLWithPath: task.environment!["HOME"]!).appendingPathComponent("handoff")
                try String(stamp).write(to: marker, atomically: false, encoding: .utf8)
            }
        }"""))
    locked("swift", "build", "-c", "release", "-j", "2", "--product", "ShotPrompt", cwd=folder)
    binary = subprocess.check_output(["swift", "build", "-c", "release", "-j", "2", "--show-bin-path"], cwd=folder, text=True)
    return Path(binary.strip()) / "ShotPrompt"


def run(binary, home, count, output, frames=None, mode="aqua", direct=False):
    env = {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "PATH": "/usr/bin:/bin",
           "SHOT_PROMPT_T3_DB": str(home / "demo.db"), "SHOT_PROMPT_CAPTURE_DIR": str(home / "captures"),
           "SHOT_PROMPT_DISPATCH": str(home / "t3-dispatch"), "SHOT_PROMPT_CWD": str(home / "Atlas 000")}
    if direct:
        env["DIRECT"] = "1"
    if frames:
        frames.mkdir(parents=True)
        env.update(FRAMES=str(frames), APPEARANCE=mode)
    with output.open("w") as stream:
        locked(binary, str(count), cwd=home, env=env, stdout=stream, timeout=360)
    return [json.loads(row) for row in output.read_text().splitlines()]


def export_samples(out, tags):
    rows = []
    for run_number, (name, block) in enumerate(tags, 1):
        lines = (out / f"{name}-{block}.jsonl").read_text().splitlines()
        for iteration, line in enumerate(lines):
            rows.append(dict(run=run_number, build=name, block=block, iteration=iteration, **json.loads(line)))
    with (out / "samples.csv").open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=list(rows[0]), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    parser.add_argument("--base", default=BASE)
    parser.add_argument("--candidate", default="working")
    parser.add_argument("--only", choices=["before", "after"])
    parser.add_argument("--warm", type=int, default=10, help="warm iterations per process")
    parser.add_argument("--frames", action="store_true", help="record a separate, paced workflow")
    parser.add_argument("--direct", action="store_true", help="pick the first selectable hit immediately and time the whole flow")
    args = parser.parse_args()
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="shotprompt-mac-") as tmp:
        root = Path(tmp).resolve()
        home = root / "demo"
        home.mkdir()
        sha = locked(sys.executable, "-c", "import bench, pathlib, sys; print(bench.fixture(pathlib.Path(sys.argv[1])))",
                     str(home), cwd=HERE, text=True, capture_output=True).stdout.strip()
        print("PNG SHA-256", sha, flush=True)
        names = [args.only] if args.only else ["before", "after"]
        binaries = {name: build(root / name, args.base if name == "before" else args.candidate) for name in names}
        data = {k: [] for k in names}
        tags = []
        for block, order in enumerate([names] if args.only else [names, names[::-1]]):
            for name in order:
                tags.append((name, block))
                tag = f"{name}-{block}"
                print(tag, flush=True)
                samples = run(binaries[name], home, args.warm, out / (tag + ".jsonl"), direct=args.direct)
                assert len(samples) == args.warm + 1
                print("first", samples[0], flush=True)
                data[name].extend(samples[1:])
        export_samples(out, tags)
        for name, rows in data.items():
            if not rows:
                continue
            for key in rows[0]:
                values = sorted(r[key] for r in rows)
                print(name, key, round(statistics.median(values), 3), round(values[math.ceil(.95 * len(rows))-1], 3))
        if args.frames:
            for name, binary in binaries.items():
                for mode in ["aqua", "darkAqua"]:
                    run(binary, home, 0, out / f"{name}-{mode}.log", out / name / mode, mode)


if __name__ == "__main__":
    main()
