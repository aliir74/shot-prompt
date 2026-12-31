import io
import json
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import coverage_gate as gate

from coverage_gate import ROOT, add_xcode, check, missed


def summary(lines, functions=(1, 1), branches=(0, 0), regions=(1, 1)):
    names = ("lines", "functions", "branches", "regions")
    return {n: {"covered": c, "count": t} for n, (c, t) in zip(names, (lines, functions, branches, regions))}


def function(runs, covered=1):
    return {"name": "body", "lineNumber": 7, "executionCount": runs, "coveredLines": covered, "executableLines": 1}


class GateTests(unittest.TestCase):
    def test_export_and_check_require_every_tracked_file(self):
        with TemporaryDirectory() as folder:
            products = Path(folder)
            output = products / "summary.json"
            codecov = products / "codecov/report.json"
            with patch.object(gate, "run", return_value=str(codecov)):
                with self.assertRaisesRegex(SystemExit, "Missing instrumented binaries"):
                    gate.export(output)
            bundle = products / "Suite.xctest/Contents/MacOS/Suite"
            bundle.parent.mkdir(parents=True)
            bundle.touch()
            (products / gate.SETTINGS["app"]).touch()
            item = {"filename": str(ROOT / "A.swift"), "summary": summary((1, 1)), "segments": []}
            llvm = json.dumps({"data": [{"files": [item]}]})
            with patch.object(gate, "run", side_effect=[str(codecov), llvm]) as run:
                with patch("sys.argv", ["gate", "export", str(output)]):
                    gate.main()
                self.assertIn(f"-object={products / gate.SETTINGS['app']}", run.call_args.args)
            with patch("sys.argv", ["gate", "check", str(output)]), redirect_stdout(io.StringIO()) as log:
                with patch.object(gate, "run", return_value="A.swift\0"):
                    gate.main()
                self.assertIn("PASS: 1 files", log.getvalue())
                with patch.object(gate, "run", return_value="A.swift\0B.swift\0"):
                    with self.assertRaisesRegex(SystemExit, "B.swift: missing instrumentation"):
                        gate.main()
                self.assertIn("1 of 2 files unmeasured", log.getvalue())

    def test_full_coverage_passes(self):
        self.assertEqual(check({"A.swift": summary((3, 3))}, ["A.swift"]), [])

    def test_each_gap_fails(self):
        cases = {
            "lines 2/3": summary((2, 3)),
            "functions 0/1": summary((3, 3), functions=(0, 1)),
            "branches 1/2": summary((3, 3), branches=(1, 2)),
            "regions 1/2": summary((3, 3), regions=(1, 2)),
            "no line data": summary((0, 0)),
        }
        for message, data in cases.items():
            with self.subTest(message):
                self.assertEqual(check({"A.swift": data}, ["A.swift"]), [f"A.swift: {message}"])

    def test_missing_file_and_empty_list_fail(self):
        self.assertEqual(check({}, ["A.swift"]), ["A.swift: missing instrumentation"])
        self.assertTrue(check({"A.swift": summary((3, 3))}, []))

    def test_missing_llvm_counters_cannot_pass_as_xcode(self):
        path = "Apps/macOS/Sources/main.swift"
        data = {"lines": {"covered": 1, "count": 1}, "functions": {"covered": 1, "count": 1}}
        self.assertEqual(check({path: data}, [path]), [f"{path}: no branches data", f"{path}: no regions data"])
        ios = "Apps/iOS/App/ShotPromptApp.swift"
        self.assertEqual(check({ios: data}, [ios]), [])
        for metric in ("regions", "functions"):
            empty = summary((1, 1))
            empty[metric] = {"covered": 0, "count": 0}
            self.assertEqual(check({path: empty}, [path]), [f"{path}: no {metric} data"])

    def test_names_uncovered_ranges(self):
        segments = [
            [1, 1, 5, True, True, False],
            [3, 1, 0, True, True, False],
            [6, 2, 5, True, False, False],
            [9, 1, 0, True, True, True],
            [10, 1, 0, True, True, False],
            [10, 9, 0, False, False, False],
        ]
        self.assertEqual(missed(segments), "3-6, 10")
        data = summary((2, 3)) | {"missed": "3-6"}
        self.assertEqual(check({"A.swift": data}, ["A.swift"]), ["A.swift: lines 2/3", "    uncovered: 3-6"])

    def test_new_phone_run_replaces_old_data_and_exposes_missing_files(self):
        app, share = "Apps/iOS/App/A.swift", "Apps/iOS/Share/B.swift"
        mac = "Apps/macOS/Sources/main.swift"
        files = {mac: summary((4, 4))}
        def result(path, covered):
            return {"path": str(ROOT / path), "executableLines": 2, "coveredLines": covered,
                    "functions": [function(covered)]}

        add_xcode({"targets": [{"files": [result(app, 1), result(share, 2)]}]}, files)
        add_xcode({"targets": [{"files": [result(app, 2)]}]}, files)
        self.assertEqual(check(files, [mac, app, share]), [f"{share}: missing instrumentation"])
        add_xcode({"targets": [{"files": [result(app, 2)]}, {"files": [result(app, 0)]}]}, files)
        self.assertEqual(files[app]["lines"]["covered"], 0)

    def test_xcode_report_cannot_hide_a_missing_target(self):
        def target(covered, runs):
            functions = [function(runs)]
            path = str(ROOT / "App/A.swift")
            return {"files": [{"path": path, "executableLines": 4, "coveredLines": covered, "functions": functions}]}

        files = {}
        add_xcode({"targets": [target(3, 1), target(0, 0)]}, files)
        self.assertEqual(files["App/A.swift"]["lines"], {"count": 4, "covered": 0})
        self.assertEqual(files["App/A.swift"]["functions"], {"count": 1, "covered": 0})
        self.assertEqual(check(files, ["App/A.swift"])[-1], "    uncovered: 7 body")

        llvm = summary((4, 4))
        files = {"App/A.swift": llvm}
        extra = target(5, 1)
        extra["files"][0]["executableLines"] = 10
        add_xcode({"targets": [extra]}, files)
        self.assertEqual(files["App/A.swift"], llvm)


if __name__ == "__main__":
    unittest.main()
