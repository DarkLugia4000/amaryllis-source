"""Focused checks for deterministic source inventory generation and drift detection."""

from contextlib import redirect_stderr, redirect_stdout
import io
import tempfile
from pathlib import Path
import unittest

from tools import source_inventory


class SourceInventoryTests(unittest.TestCase):
    """Verify report content, stable output and check-mode behavior on a tiny tree."""

    def setUp(self):
        """Create a minimal synthetic repository for isolated inventory assertions."""
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        core = self.root / "source/core/avionics"
        core.mkdir(parents=True)
        (core / "main.lua").write_bytes(b'-- header\r\nlocal x = require("avionics.helper")\r\nrequire(name)\r\n')
        (core / "helper.lua").write_text("return {}\n", encoding="utf-8")
        (core / "config.json").write_text("{}\n", encoding="utf-8")

    def test_inventory_reports_owner_imports_dynamic_flags_and_sizes(self):
        """Check that generated tables expose source metadata and scan limitations."""
        report = source_inventory.render(self.root)
        self.assertIn("source/core/avionics/main.lua", report)
        self.assertIn("`core/avionics`", report)
        self.assertIn("`avionics.helper`", report)
        self.assertIn("Literal `require` edges: 1", report)
        self.assertIn("dynamic loader expressions: 1", report)
        self.assertIn("| `source/core/avionics/config.json`", report)
        record = next(item for item in source_inventory.inventory(self.root)[0]
                      if item["path"] == "source/core/avionics/main.lua")
        self.assertEqual(record["bytes"], len((self.root / record["path"]).read_bytes()))
        self.assertEqual(record["lines"], 3)

    def test_render_is_deterministic_and_check_detects_drift(self):
        """Ensure repeated renders match and command check mode distinguishes stale output."""
        first = source_inventory.render(self.root)
        self.assertEqual(source_inventory.render(self.root), first)
        output = self.root / "INVENTORY.md"
        output.write_text(first, encoding="utf-8")
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            self.assertEqual(source_inventory.main(["--root", str(self.root), "--output", str(output), "--check"]), 0)
        output.write_text(first + "stale\n", encoding="utf-8")
        error = io.StringIO()
        with redirect_stdout(io.StringIO()), redirect_stderr(error):
            self.assertEqual(source_inventory.main(["--root", str(self.root), "--output", str(output), "--check"]), 1)
        self.assertIn("Inventory is stale", error.getvalue())


if __name__ == "__main__":
    unittest.main()
