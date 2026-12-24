#!/usr/bin/env python3
"""Compile and run the repeatable macOS ShotPrompt release benchmark (Core + AppKit UI).

Works on any ShotPrompt checkout (including untouched origin/main 125f8bf) by
compiling ShotPromptCore/ShotPromptKit + Apps/macOS/Sources in release (-O) mode
with the harness spliced in place of `app.run()`, using isolated fixtures and a
fast compiled fake `t3-dispatch`.
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

LOCK_PATH = "/tmp/shotprompt-mac-speed-3628523e.lock"
SPLICE_MARKER = "// build.sh's LaunchAgent starts this app"


def run_locked(cmd: list[str], *, env: dict[str, str] | None = None, cwd: Path | None = None) -> subprocess.CompletedProcess:
    fd = os.open(LOCK_PATH, os.O_CREAT | os.O_RDWR, 0o666)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        return subprocess.run(cmd, env=env, cwd=cwd, check=True)
    finally:
        try:
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)


def build_appkit_bench(repo_root: Path, release_bin_dir: Path, out_bin: Path) -> None:
    bench_dir = Path(__file__).resolve().parent
    harness_src = (bench_dir / "appkit_harness.swift").read_text()
    main_src = (repo_root / "Apps/macOS/Sources/main.swift").read_text()
    idx = main_src.find(SPLICE_MARKER)
    if idx < 0:
        raise RuntimeError(f"Could not find splice marker in main.swift")
    combined_main = main_src[:idx] + "\n" + harness_src

    # Build in a temp directory so the repo checkout stays 100% untouched.
    with tempfile.TemporaryDirectory(prefix="shotprompt-appkit-build-") as td:
        tdir = Path(td)
        spliced = tdir / "main.swift"
        spliced.write_text(combined_main)
        mac_sources = sorted(
            p for p in (repo_root / "Apps/macOS/Sources").glob("*.swift") if p.name != "main.swift"
        )
        # Note: TargetPopup.selected and TargetPopup.pending are private in TargetPopup;
        # expose them internally only via a tiny extension inside main.swift (same file!).
        cmd = [
            "swiftc", "-O",
            "-I", str(release_bin_dir),
            str(spliced),
            *[str(p) for p in mac_sources],
            str(release_bin_dir / "ShotPromptCore.o"),
            str(release_bin_dir / "ShotPromptKit.o"),
            "-lsqlite3",
            "-framework", "AppKit",
            "-framework", "Carbon",
            "-framework", "CoreAudio",
            "-framework", "ServiceManagement",
            "-framework", "QuartzCore",
            "-o", str(out_bin),
        ]
        run_locked(cmd)


def run_appkit_bench(bench_bin: Path, fixtures: Path, label: str, warm: int, out_json: Path, visual_dir: Path | None) -> None:
    with tempfile.TemporaryDirectory(prefix=f"shotprompt-run-{label}-") as td:
        tdir = Path(td)
        cap_dir = tdir / "captures"
        cap_dir.mkdir()
        dispatch_log = tdir / "dispatch.jsonl"
        env = os.environ.copy()
        env.update({
            "SHOT_PROMPT_CAPTURE_DIR": str(cap_dir),
            "SHOT_PROMPT_T3_DB": str(fixtures / "statev2.sqlite"),
            "SHOT_PROMPT_DISPATCH": str(fixtures / "bin/t3-dispatch"),
            "SHOT_PROMPT_CWD": str(fixtures / "projects/alpha/checkout-web"),
            "SHOT_PROMPT_BENCH_FIXTURES": str(fixtures),
            "SHOT_PROMPT_BENCH_DISPATCH_LOG": str(dispatch_log),
            "SHOT_PROMPT_BENCH_OUT": str(out_json),
            "SHOT_PROMPT_BENCH_LABEL": label,
            "SHOT_PROMPT_BENCH_WARM": str(warm),
        })
        if visual_dir is not None:
            visual_dir.mkdir(parents=True, exist_ok=True)
            env["SHOT_PROMPT_BENCH_VISUAL_DIR"] = str(visual_dir)
        args = [
            str(bench_bin),
            "-welcomed", "YES",
            "-showMenuBarIcon", "NO",
            "-target", "command",
            "-mirrorReplies", "NO",
            "-typeToOpen", "YES",
            "-pasteIntoT3", "NO",
            "-contextApp", "NO",
            "-contextTitle", "NO",
            "-contextURL", "NO",
            "-contextElement", "NO",
            "-contextWindowShot", "NO",
            "-contextAutoProject", "NO",
            "-lastTargetMinutes", "0",
        ]
        run_locked(args, env=env)


def print_summary(path: Path) -> None:
    rep = json.loads(path.read_text())
    print(f"\n=== AppKit UI Benchmark: {rep['label']} (warm={rep['warm_count']}, warm_hitches={rep['total_hitches_warm']}, max_hitch={rep['max_hitch_warm_ms']:.1f} ms) ===")
    print(f"{'Metric':<36} {'Cold ms':>9} {'Med ms':>9} {'p95 ms':>9}")
    print("-" * 68)
    for k in [
        "capture_to_icon_ms",
        "key_to_composer_immediate_ms",
        "capture_to_composer_immediate_ms",
        "key_to_composer_settled_ms",
        "typing_median_key_ms",
        "typing_max_key_ms",
        "picker_open_to_usable_ms",
        "query_typo_sync_ui_ms",
        "query_typo_selectable_ms",
        "query_direct_sync_ui_ms",
        "query_direct_selectable_ms",
        "query_nomatch_sync_ui_ms",
        "query_nomatch_complete_ms",
        "pick_thread_chip_ms",
        "enter_thread_ui_lock_ms",
        "enter_thread_dispatch_handoff_ms",
        "enter_thread_feedback_ms",
        "enter_new_ui_lock_ms",
        "enter_new_dispatch_handoff_ms",
        "enter_new_feedback_ms",
    ]:
        s = rep["summary"][k]
        print(f"{k:<36} {s['cold_ms']:>9.2f} {s['median_ms']:>9.2f} {s['p95_ms']:>9.2f}")
    all_ok = all(x["routed_thread_ok"] and x["routed_new_ok"] for x in rep["samples"])
    print(f"Routing & payload verification: {'ALL PASSED' if all_ok else 'FAILED'}")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", type=Path, required=True)
    ap.add_argument("--release-bin-dir", type=Path, required=True)
    ap.add_argument("--fixtures", type=Path, required=True)
    ap.add_argument("--out-bin", type=Path, required=True)
    ap.add_argument("--out-json", type=Path, required=True)
    ap.add_argument("--label", default="baseline")
    ap.add_argument("--warm", type=int, default=10)
    ap.add_argument("--visual-dir", type=Path, default=None)
    ap.add_argument("--skip-build", action="store_true")
    args = ap.parse_args()

    if not args.skip_build:
        build_appkit_bench(args.repo, args.release_bin_dir, args.out_bin)
    run_appkit_bench(args.out_bin, args.fixtures, args.label, args.warm, args.out_json, args.visual_dir)
    print_summary(args.out_json)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
