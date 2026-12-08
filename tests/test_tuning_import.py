"""Tuning-only imports, backup/rollback behavior and scoped publication."""
import contextlib
import copy
import io
import json
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch

import project
from tools import tuning_import as tuning


class TuningImportTests(unittest.TestCase):
    def setUp(self):
        """Create isolated source defaults and a synthetic tuned installation."""
        self.temp = tempfile.TemporaryDirectory(dir=project.ROOT / ".cache", prefix="tuning-import-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / "project"
        shutil.copytree(project.ROOT / "source/core", self.root / "source/core")
        shutil.copytree(project.ROOT / "source/calibration", self.root / "source/calibration")
        self.save = Path(self.temp.name) / "world"
        self.core = self.save / "computercraft/computer/42"
        self.config = self.core / "avionics/config.json"
        self.config.parent.mkdir(parents=True)
        self.original = tuning.read_json(self.root / tuning.CONFIG)
        self.live = copy.deepcopy(self.original)
        self.live.update(computerId=42, app_core_id=42, label="another-core", role_labels={"core": "another-core"})
        self.live["altitude_control"].update(enabled=False, tuning_confirmed=True)
        self.live["thrust"]["enabled"] = True
        self.live["hardware"]["main_monitor"] = "private-monitor"
        self.live["network"]["sensor_stale_seconds"] = 3
        self.write_live()

    def write_live(self):
        """Write only the synthetic source installation's saved config."""
        self.config.write_text(json.dumps(self.live), encoding="utf-8")

    def tune(self):
        """Introduce numeric gains, cockpit response and normalized AP tuning differences."""
        self.live["altitude_control"]["altitude_pid"]["kp"] = .075
        self.live["thrust"]["heading_control"]["heading_rate_per_degree"] = .6
        self.live["cockpit"]["speed_selection_max_rate"] = 7
        self.live["cockpit"]["input_stale_seconds"] = 2
        self.live["navigation"] = {"autopilot": {"capture_settle_seconds": 4, "guidance_model": 1}}
        self.write_live()

    def test_preview_apply_and_repeat_preserve_installation_and_authority(self):
        self.tune()
        before = (self.root / tuning.CONFIG).read_bytes()
        source_before = self.config.read_bytes()
        plan = tuning.plan_import(self.root, self.save)
        self.assertEqual((self.root / tuning.CONFIG).read_bytes(), before)
        self.assertEqual(len(plan.changes), 4)
        plan.apply()
        result = tuning.read_json(self.root / tuning.CONFIG)
        self.assertEqual(result["altitude_control"]["altitude_pid"]["kp"], .075)
        self.assertEqual(result["cockpit"]["speed_selection_max_rate"], 7)
        self.assertEqual(result["hardware"], self.original["hardware"])
        self.assertEqual(result["network"], self.original["network"])
        self.assertEqual(result["label"], self.original["label"])
        self.assertNotIn("computerId", result)
        self.assertNotIn("navigation", result)
        self.assertFalse(result["thrust"]["enabled"])
        self.assertEqual(result["altitude_control"]["tuning_confirmed"], self.original["altitude_control"]["tuning_confirmed"])
        self.assertEqual(result["cockpit"]["input_stale_seconds"], self.original["cockpit"]["input_stale_seconds"])
        self.assertEqual((plan.backup / tuning.CONFIG).read_bytes(), before)
        self.assertEqual(self.config.read_bytes(), source_before)
        self.assertFalse(tuning.plan_import(self.root, self.core).files)

    def test_hover_import_does_not_require_a_steam_bias_or_use_legacy_bias(self):
        data = self.core / "avionics/data"
        data.mkdir()
        hover = tuning.read_json(self.root / tuning.CALIBRATION / "hover-offset.json")
        hover["bands"]["120"]["offset"] = .02
        (data / "hover-offset.json").write_text(json.dumps(hover))
        self.assertFalse(tuning.plan_import(self.root, self.core, False).files)
        (data / "level-bias.json").write_text(json.dumps({"schemaVersion": 1, "roll": 1, "pitch": -2}))
        plan = tuning.plan_import(self.root, self.core)
        self.assertEqual(set(plan.files), {tuning.CALIBRATION + "hover-offset.json"})
        hover["bands"]["120"]["offset"] = 4
        (data / "hover-offset.json").write_text(json.dumps(hover))
        with self.assertRaises(ValueError):
            tuning.plan_import(self.root, self.core)

    def test_invalid_numeric_tuning_is_rejected_before_any_write(self):
        before = (self.root / tuning.CONFIG).read_bytes()
        for value in (-1, True, "0.1"):
            with self.subTest(value=value):
                self.live["altitude_control"]["altitude_pid"]["kp"] = value
                self.write_live()
                with self.assertRaises(ValueError):
                    tuning.plan_import(self.root, self.core)
                self.assertEqual((self.root / tuning.CONFIG).read_bytes(), before)

    def test_learning_reads_current_vessel_state_before_standalone_defaults(self):
        data = self.core / "avionics/data"
        data.mkdir()
        hover_name = "hover-offset.json"
        level_name = "steam-level-bias.json"
        hover = tuning.read_json(self.root / tuning.CALIBRATION / hover_name)
        level = {"schemaVersion": 1, "roll": 3, "pitch": 0}
        (data / hover_name).write_text(json.dumps(hover), encoding="utf-8")
        (data / level_name).write_text(json.dumps(level), encoding="utf-8")
        hover["bands"]["120"]["offset"] = .02
        level["pitch"] = -2
        current = {"schemaVersion": 1, "sections": {"steamLevelBias": level, "hoverOffset": hover}, "previous": {}}
        (data / "vessel-state.json").write_text(json.dumps(current), encoding="utf-8")

        plan = tuning.plan_import(self.root, self.core)
        self.assertEqual(json.loads(plan.files[tuning.CALIBRATION + hover_name]), hover)
        self.assertEqual(json.loads(plan.files[tuning.CALIBRATION + level_name]), level)
        plan.apply()
        self.assertEqual(tuning.read_json(self.root / tuning.CALIBRATION / level_name), level)

    def test_core_discovery_refuses_ambiguity_and_accepts_exact_config(self):
        other = self.core.parent / "43/avionics/config.json"
        other.parent.mkdir(parents=True)
        other.write_bytes(self.config.read_bytes())
        with self.assertRaisesRegex(ValueError, "exactly one core"):
            tuning.find_core(self.save)
        self.assertEqual(tuning.find_core(self.config)[0], self.config.resolve())

    def test_source_edit_after_preview_is_not_overwritten(self):
        self.tune()
        plan = tuning.plan_import(self.root, self.core)
        target = self.root / tuning.CONFIG
        edited = target.read_bytes() + b"\n"
        target.write_bytes(edited)
        with self.assertRaisesRegex(ValueError, "changed after preview"):
            plan.apply()
        self.assertEqual(target.read_bytes(), edited)
        self.assertIsNone(plan.backup)

    def test_partial_apply_failure_restores_preexisting_source(self):
        self.tune()
        plan = tuning.plan_import(self.root, self.core)
        replace = Path.replace
        def fail_navigation(path, target):
            if Path(target).name == "navigation_settings.lua":
                raise OSError("simulated replacement failure")
            return replace(path, target)
        with patch.object(Path, "replace", new=fail_navigation):
            with self.assertRaises(OSError):
                plan.apply()
        for name, original in plan.originals.items():
            self.assertEqual((self.root / name).read_bytes(), original)
        self.assertFalse(list(self.root.rglob("*.tuning-import-*.tmp")))

    def test_push_refuses_dirty_checkout_before_import(self):
        self.tune()
        before = (self.root / tuning.CONFIG).read_bytes()
        with patch.object(tuning, "git", return_value=" M unrelated.lua") as command:
            with self.assertRaisesRegex(ValueError, "Commit or stash"):
                tuning.run(self.root, self.core, push=True)
        command.assert_called_once()
        self.assertEqual((self.root / tuning.CONFIG).read_bytes(), before)

    def test_push_commit_is_scoped_and_push_failure_retains_import(self):
        self.tune()
        commands = []
        def fake_git(root, *args):
            commands.append(args)
            if args[0] == "push":
                raise ValueError("remote unavailable")
            if args[0] == "symbolic-ref":
                return "main"
            if args[0] == "rev-list":
                return "0\t0"
            if args == ("config", "--get", "branch.main.remote"):
                return "origin"
            if args == ("config", "--get", "branch.main.merge"):
                return "refs/heads/main"
            if args == ("rev-parse", "--short", "HEAD"):
                return "abc1234"
            return ""
        with patch.object(tuning, "git", side_effect=fake_git), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(ValueError, "committed as abc1234; push failed"):
                tuning.run(self.root, self.core, push=True)
        commit = next(c for c in commands if c[0] == "commit")
        self.assertIn("--only", commit)
        self.assertEqual(set(commit[commit.index("--") + 1:]), {tuning.CONFIG, tuning.NAVIGATION})
        self.assertIn(("push", "--", "origin", "HEAD:refs/heads/main"), commands)
        self.assertEqual(tuning.read_json(self.root / tuning.CONFIG)["altitude_control"]["altitude_pid"]["kp"], .075)

    def test_push_refuses_unpublished_commits_before_import(self):
        self.tune()
        before = (self.root / tuning.CONFIG).read_bytes()
        def ahead(root, *args):
            return "1\t0" if args[0] == "rev-list" else ""
        with patch.object(tuning, "git", side_effect=ahead):
            with self.assertRaisesRegex(ValueError, "Synchronize"):
                tuning.run(self.root, self.core, push=True)
        self.assertEqual((self.root / tuning.CONFIG).read_bytes(), before)

    def test_duplicate_and_nonfinite_json_are_rejected(self):
        for text in ('{"role":"core","role":"core"}', '{"role":"core","x":NaN}'):
            self.config.write_text(text)
            with self.assertRaises(ValueError):
                tuning.find_core(self.config)
