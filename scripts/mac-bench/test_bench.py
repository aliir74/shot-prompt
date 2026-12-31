"""Check the disposable benchmark source without building or launching an app."""
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import bench


class PanelIsolationTests(unittest.TestCase):
    def test_local_names_are_irrelevant_and_unhandled_calls_stop_the_build(self):
        for name in ("p", "panel", "nextPanel"):
            self.assertEqual(bench.without_panel_ordering(f"    {name}.orderFrontRegardless()"), "    ()")
        with self.assertRaisesRegex(ValueError, "orderFrontRegardless"):
            bench.without_panel_ordering("owner.panel?.orderFrontRegardless()")

    def test_generated_driver_does_not_order_panels_in(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp) / "copy"
            with patch.object(bench, "locked"), patch.object(
                bench.subprocess, "check_output", return_value=temp
            ):
                bench.build(folder, "working")
            source = (folder / "Apps/macOS/Sources/main.swift").read_text()
            self.assertIn("Self.warmUp()", source)
            self.assertFalse((folder / "Apps/macOS/Sources/Launch.swift").exists())
            self.assertEqual(source.count("let config = Config("), 1)
            self.assertNotIn("Launch(.system)", source)
            self.assertFalse("orderFrontRegardless" in source)
            self.assertNotIn("animateCapture(p,", source)
            self.assertIn("_ = visible\n", source)
            self.assertEqual(source.count("testHasKeys, let f = "), 1)
            self.assertEqual(source.count("testHasKeys, let editor"), 1)
            self.assertEqual(source.count("= recordKeyMonitor"), 1)

    def test_key_monitor_and_both_focus_checks_must_match_once(self):
        panel_checks = (
            ("self.field", "p.isKeyWindow", "pop.window.isKeyWindow"),
            ("field", "p.isKeyWindow", "pop.window.isKeyWindow"),
            ("field", "display.hasKeys(p)", "display.hasKeys(pop.window)"),
        )
        for field, panel, popup in panel_checks:
            lines = [
                "NSEvent.addLocalMonitorForEvents(matching: .keyDown)",
                f"{panel}, let f = {field}",
                f"{popup}, let editor",
            ]
            source = "\n".join(lines)
            self.assertEqual(
                bench.simulate_key_focus(source),
                f"recordKeyMonitor\ntestHasKeys, let f = {field}\ntestHasKeys, let editor",
            )
            for line in lines:
                for invalid in (source.replace(line, ""), source + "\n" + line):
                    with self.assertRaisesRegex(ValueError, "expected one benchmark key handler"):
                        bench.simulate_key_focus(invalid)
