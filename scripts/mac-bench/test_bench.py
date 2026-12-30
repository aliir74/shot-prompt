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
            self.assertFalse("orderFrontRegardless" in source)
