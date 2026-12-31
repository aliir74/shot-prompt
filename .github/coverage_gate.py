#!/usr/bin/env python3
"""Require 100% of executable lines and functions in every tracked production Swift file.

usage: coverage_gate.py export <summary.json>   merge test bundles and the app binary (macOS)
       coverage_gate.py xcode <summary.json> <result.xcresult>   add an Xcode test result
       coverage_gate.py check <summary.json>    enforce the gate (any OS)

Swift emits no branch counters, so a 0/0 branch count is reported as unmeasured.
Regions are the closest measure LLVM offers. They must be complete wherever LLVM provides them.
"""

import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SETTINGS = json.loads((ROOT / ".github/coverage.json").read_text())
METRICS = ("lines", "functions", "branches", "regions")


def run(*command: str) -> str:
    return subprocess.check_output(command, cwd=ROOT, text=True)


def missed(segments: list) -> str:
    """Name the uncovered line ranges, so a failure says where to look."""
    ranges = []
    for start, end in zip(segments, segments[1:]):
        line, _, count, has_count, _, is_gap = start[:6]
        if has_count and count == 0 and not is_gap:
            if ranges and line <= ranges[-1][1] + 1:
                ranges[-1][1] = max(ranges[-1][1], end[0])
            else:
                ranges.append([line, end[0]])
    return ", ".join(f"{a}-{b}" if a != b else str(a) for a, b in ranges)


def export(output: Path) -> None:
    codecov = Path(run("swift", "test", "--show-codecov-path").strip())
    products = codecov.parent.parent
    # Swift 6.4 and later build one bundle per test target. Older versions build one in total.
    bundles = sorted(products.glob("*.xctest"))
    binaries = [b / "Contents/MacOS" / b.stem for b in bundles]
    binaries.append(products / SETTINGS["app"])
    absent = [str(b) for b in binaries if not b.exists()]
    if not bundles or absent:
        sys.exit(f"Missing instrumented binaries under {products}: {absent}")
    objects = [f"-object={b}" for b in binaries[1:]]
    profile = f"-instr-profile={codecov.parent / 'default.profdata'}"
    report = json.loads(
        run("xcrun", "llvm-cov", "export", str(binaries[0]), *objects, profile)
    )
    files = {}
    for block in report["data"]:
        for item in block["files"]:
            path = Path(item["filename"]).resolve()
            if path.is_relative_to(ROOT):
                files[str(path.relative_to(ROOT))] = item["summary"] | {"missed": missed(item["segments"])}
    output.write_text(json.dumps(files, indent=1, sort_keys=True))


def add_xcode(report: dict, files: dict) -> None:
    """Add files from an xccov report. It has lines and functions, never branches.

    Keep LLVM data intact. For iOS require all instrumented targets to pass.
    """
    # A rerun must not inherit a passing file or a missed line from a previous simulator run.
    for name in list(files):
        if name.startswith("Apps/iOS/") and "regions" not in files[name]:
            del files[name]
    for target in report["targets"]:
        for item in target["files"]:
            path = Path(item["path"]).resolve()
            if not path.is_relative_to(ROOT):
                continue
            functions = item["functions"]
            summary = {
                "lines": {"count": item["executableLines"], "covered": item["coveredLines"]},
                "functions": {
                    "count": len(functions),
                    "covered": sum(f["executionCount"] > 0 for f in functions),
                },
            }
            gaps = [f for f in functions if f["coveredLines"] < f["executableLines"] or not f["executionCount"]]
            if gaps:
                summary["missed"] = "; ".join(f"{f['lineNumber']} {f['name']}" for f in gaps)
            name = str(path.relative_to(ROOT))
            known = files.get(name)
            if known is None:
                files[name] = summary
            elif "regions" not in known:
                # Keep the least complete target. Never combine counts from separate builds.
                def rank(data: dict) -> tuple:
                    return tuple(
                        data[key]["covered"] / data[key]["count"] if data[key]["count"] else 0
                        for key in ("lines", "functions")
                    )

                files[name] = min(known, summary, key=rank)


def check(files: dict, expected: list) -> list:
    """Return one message for each gap. An empty list means the gate passes."""
    if not expected:
        return ["No tracked production Swift files"]
    errors = []
    for path in expected:
        summary = files.get(path)
        if summary is None:
            errors.append(f"{path}: missing instrumentation")
            continue
        before = len(errors)
        for metric in METRICS:
            counts = summary.get(metric)
            if counts is None:
                if metric in ("lines", "functions") or not path.startswith("Apps/iOS/") or "branches" in summary:
                    errors.append(f"{path}: no {metric} data")
            elif metric != "branches" and not counts["count"]:
                label = "line" if metric == "lines" else metric
                errors.append(f"{path}: no {label} data")
            elif counts["covered"] != counts["count"]:
                errors.append(f"{path}: {metric} {counts['covered']}/{counts['count']}")
        if len(errors) > before and summary.get("missed"):
            errors.append(f"    uncovered: {summary['missed']}")
    return errors


def main() -> None:
    arguments = {"export": 3, "xcode": 4, "check": 3}
    if len(sys.argv) < 2 or len(sys.argv) != arguments.get(sys.argv[1]):
        sys.exit(__doc__)
    target = Path(sys.argv[2])
    if sys.argv[1] == "export":
        export(target)
        return
    files = json.loads(target.read_text())
    if sys.argv[1] == "xcode":
        add_xcode(json.loads(run("xcrun", "xccov", "view", "--report", "--json", sys.argv[3])), files)
        target.write_text(json.dumps(files, indent=1, sort_keys=True))
        return
    tracked = run("git", "ls-files", "-z", "--", *SETTINGS["sources"]).split("\0")
    expected = sorted(p for p in tracked if p.endswith(".swift"))
    missing = sum(not files.get(p, {}).get("lines", {}).get("count") for p in expected)
    print(f"{missing} of {len(expected)} files unmeasured. Percentages cover measured files only.")
    for metric in METRICS:
        counts = [files[p][metric] for p in expected if metric in files.get(p, {})]
        covered, count = sum(c["covered"] for c in counts), sum(c["count"] for c in counts)
        print(f"{metric}: {covered}/{count} ({100 * covered / count:.2f}%)" if count else f"{metric}: not measured")
    errors = check(files, expected)
    if errors:
        sys.exit("\n".join(errors))
    print(f"PASS: {len(expected)} files")


if __name__ == "__main__":
    main()
