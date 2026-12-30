import unittest

from coverage_gate import ROOT, add_xcode, check, missed


def summary(lines, functions=(1, 1), branches=(0, 0)):
    names = ("lines", "functions", "branches")
    return {n: {"covered": c, "count": t} for n, (c, t) in zip(names, (lines, functions, branches))}


class GateTests(unittest.TestCase):
    def test_full_coverage_passes(self):
        self.assertEqual(check({"A.swift": summary((3, 3))}, ["A.swift"]), [])

    def test_each_gap_fails(self):
        cases = {
            "lines 2/3": summary((2, 3)),
            "functions 0/1": summary((3, 3), functions=(0, 1)),
            "branches 1/2": summary((3, 3), branches=(1, 2)),
            "no line data": summary((0, 0)),
        }
        for message, data in cases.items():
            with self.subTest(message):
                self.assertEqual(check({"A.swift": data}, ["A.swift"]), [f"A.swift: {message}"])

    def test_missing_file_and_empty_list_fail(self):
        self.assertEqual(check({}, ["A.swift"]), ["A.swift: missing instrumentation"])
        self.assertTrue(check({"A.swift": summary((3, 3))}, []))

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

    def test_xcode_report_keeps_the_best_target(self):
        def target(covered, runs):
            functions = [{"executionCount": runs}]
            path = str(ROOT / "App/A.swift")
            return {"files": [{"path": path, "executableLines": 4, "coveredLines": covered, "functions": functions}]}

        files = {}
        add_xcode({"targets": [target(3, 1), target(0, 0)]}, files)
        self.assertEqual(files["App/A.swift"]["lines"], {"count": 4, "covered": 3})
        self.assertEqual(files["App/A.swift"]["functions"], {"count": 1, "covered": 1})


if __name__ == "__main__":
    unittest.main()
