"""Preview vessel tuning imports, with explicit source writes and optional Git publication."""
import copy
from datetime import datetime, timezone
import json
import math
from pathlib import Path
import re
import subprocess
import uuid

from tools import config_registry

CONFIG = "source/core/avionics/config.json"
NAVIGATION = "source/core/avionics/navigation_settings.lua"
CALIBRATION = "source/calibration/avionics/data/"
PROTECTED = {"command_ttl_seconds", "status_stale_seconds", "primary_input_rpm",
             "input_interval_seconds", "input_stale_seconds", "maximum_input_gap_seconds"}


def git(root, *args):
    """Run a Git operation in the selected repository, surfacing its exact failure."""
    result = subprocess.run(["git", *args], cwd=root, capture_output=True, text=True)
    if result.returncode:
        raise ValueError(result.stderr.strip() or result.stdout.strip() or "Git command failed")
    return result.stdout.strip()


def read_json(path):
    """Read a bounded JSON object and reject duplicate keys or non-finite constants."""
    def pairs(items):
        result = {}
        for key, value in items:
            if key in result:
                raise ValueError("Duplicate JSON key: " + key)
            result[key] = value
        return result
    raw = Path(path).read_bytes()
    if len(raw) > 262144:
        raise ValueError("JSON exceeds 256 KiB: " + str(path))
    def invalid(value):
        raise ValueError("Non-finite JSON number: " + value)
    value = json.loads(raw, object_pairs_hook=pairs, parse_constant=invalid)
    if not isinstance(value, dict):
        raise ValueError("Expected a JSON object: " + str(path))
    return value


def read_learning(data):
    """Read the active vessel calibration, falling back only for older saves."""
    names = {"hoverOffset": "hover-offset.json", "steamLevelBias": "steam-level-bias.json"}
    for name in ("vessel-state.json", "persistent-state.json"):
        state_path = data / name
        candidates = [path for path in (state_path, data / (name + ".bak")) if path.exists()]
        if not candidates:
            continue
        for path in candidates:
            try:
                state = read_json(path)
            except ValueError:
                continue
            sections = state.get("sections")
            if state.get("schemaVersion") == 1 and isinstance(sections, dict) and isinstance(state.get("previous"), dict):
                values = {name: sections[key] for key, name in names.items() if key in sections}
                if not all(isinstance(value, dict) for value in values.values()):
                    raise ValueError("Saved calibration sections must be JSON objects in " + str(path))
                steam_seed = data / names["steamLevelBias"]
                if steam_seed.name not in values and steam_seed.is_file():
                    values[steam_seed.name] = read_json(steam_seed)
                return values
        raise ValueError("No valid vessel state in " + str(state_path))
    return {name: read_json(data / name) for name in names.values() if (data / name).exists()}


def find_core(selection):
    """Resolve a save, computer directory, core folder or config to one unambiguous core."""
    selection = Path(selection).resolve()
    if selection.is_file():
        candidates = [selection]
    else:
        candidates = []
        for base in (selection, selection / "computercraft/computer", selection / "computer"):
            direct = base / "avionics/config.json"
            if direct.is_file():
                candidates.append(direct)
            if base.is_dir():
                candidates.extend(p / "avionics/config.json" for p in base.iterdir()
                                  if p.is_dir() and p.name.isdecimal() and (p / "avionics/config.json").is_file())
    cores = []
    for path in sorted(set(candidates)):
        config = read_json(path)
        if config.get("role") == "core":
            cores.append((path, config))
    if len(cores) != 1:
        raise ValueError("Expected exactly one core configuration; found " + str(len(cores)) +
                         ". Select its numeric computer folder or config.json directly.")
    config = cores[0][1]
    if config.get("schema_version") != 1 or not all(isinstance(config.get(k), dict)
                                                  for k in ("altitude_control", "cockpit", "thrust")):
        raise ValueError("Source is not a supported schema-1 Amaryllis core configuration")
    return cores[0]


def get_path(node, path):
    """Read a registered dotted setting from a Python dictionary or Lua table."""
    for part in path.split("."):
        if isinstance(node, dict):
            node = node.get(part)
        elif node is not None:
            node = node[part]
        if node is None:
            return None
    return node


def set_path(node, path, value):
    """Assign a registered dotted setting in the copied destination configuration."""
    parts = path.split(".")
    for part in parts[:-1]:
        node = node.setdefault(part, {})
        if not isinstance(node, dict):
            raise ValueError("Setting parent is not an object: " + path)
    node[parts[-1]] = value


def number(value, label):
    """Accept finite JSON numbers while rejecting booleans and malformed tuning."""
    if type(value) not in (int, float) or not math.isfinite(value):
        raise ValueError("Expected finite numeric tuning: " + label)
    return value


def encoded(value, original):
    """Serialize changed JSON using the destination's existing newline convention."""
    text = json.dumps(value, indent=2, ensure_ascii=False, allow_nan=False) + "\n"
    if original is not None and b"\r\n" in original:
        text = text.replace("\n", "\r\n")
    return text.encode("utf-8")


def read_optional_bytes(path):
    """Distinguish a missing calibration file from a read failure."""
    try:
        return path.read_bytes()
    except FileNotFoundError:
        return None


class ImportPlan:
    """Hold reviewed source bytes and apply them with backups and stale-plan checks."""

    def __init__(self, root, source):
        self.root = Path(root).resolve()
        self.source = source
        self.changes = []
        self.files = {}
        self.originals = {}
        self.backup = None

    def stage(self, relative, data, expected):
        """Retain the original bytes or absence of each changed source file."""
        original = read_optional_bytes(self.root / relative)
        if original != expected:
            raise ValueError("Source changed during preview: " + relative)
        if original != data:
            self.originals[relative] = original
            self.files[relative] = data

    def apply(self):
        """Back up all originals, replace changed source files and roll back on failure."""
        if not self.files:
            return
        for name, original in self.originals.items():
            if read_optional_bytes(self.root / name) != original:
                raise ValueError("Source changed after preview: " + name)
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ") + "-" + uuid.uuid4().hex[:8]
        self.backup = self.root / "output/tuning-imports" / stamp
        for name, original in self.originals.items():
            if original is None:
                continue
            backup = self.backup / name
            backup.parent.mkdir(parents=True, exist_ok=True)
            backup.write_bytes(original)
        written = []
        try:
            for name, data in self.files.items():
                target = self.root / name
                # Recheck immediately before replacement as well as before the backup.
                if read_optional_bytes(target) != self.originals[name]:
                    raise ValueError("Source changed during import: " + name)
                temporary = target.with_name(target.name + ".tuning-import-" + uuid.uuid4().hex + ".tmp")
                created = False
                try:
                    with temporary.open("xb") as stream:
                        created = True
                        stream.write(data)
                    temporary.replace(target)
                finally:
                    if created:
                        temporary.unlink(missing_ok=True)
                written.append(name)
        except Exception:
            for name in reversed(written):
                target = self.root / name
                # Preserve any newer edit made after this importer wrote its bytes.
                if read_optional_bytes(target) == self.files[name]:
                    original = self.originals[name]
                    if original is None:
                        target.unlink()
                    else:
                        target.write_bytes(original)
            raise


def plan_import(root, selection, include_learning=True):
    """Build a validated tuning-only plan using the current Lua setting definitions."""
    root = Path(root).resolve()
    source, imported = find_core(selection)
    plan = ImportPlan(root, source)
    config_raw = (root / CONFIG).read_bytes()
    current = read_json(root / CONFIG)
    candidate = copy.deepcopy(current)
    try:
        lua = config_registry.runtime(root)
    except ImportError as error:
        raise ValueError("Install importer dependencies: python -m pip install -r requirements-dev.txt") from error
    registry = lua.globals().require("avionics.config_registry")
    navigation = lua.globals().require("avionics.navigation_settings")
    storage = lua.globals().require("avionics.storage")
    supported = []
    # The runtime registry supplies optional PID/limit settings as well as shipped ones.
    for entry in registry.entries.values():
        if entry.kind in ("number", "integer") and entry.path not in PROTECTED:
            supported.append((entry.section, entry.path, entry))
    # Cockpit response fields come from current defaults, excluding reader scheduling/freshness.
    for key, value in current.get("cockpit", {}).items():
        if type(value) in (int, float) and key not in PROTECTED:
            supported.append(("cockpit", key, None))
    for section, path, entry in supported:
        value = get_path(imported.get(section, {}), path)
        if value is None:
            continue
        value = number(value, section + "." + path)
        if entry is not None:
            if entry.kind == "integer" and value % 1:
                raise ValueError("Expected integer: " + section + "." + path)
            if ((entry.min is not None and (value < entry.min or entry.minExclusive and value == entry.min)) or
                    (entry.max is not None and (value > entry.max or entry.maxExclusive and value == entry.max))):
                raise ValueError("Tuning outside registered bounds: " + section + "." + path)
        old = get_path(candidate.get(section, {}), path)
        if old != value:
            set_path(candidate.setdefault(section, {}), path, value)
            plan.changes.append({"setting": section + "." + path, "before": old, "after": value})

    # Normalize only supported navigation settings; obsolete AP fields stay out.
    imported_lua = config_registry.lua_value(lua, copy.deepcopy(imported))
    result = navigation.ensure(imported_lua)
    if isinstance(result, tuple) and result[0] is False:
        raise ValueError(str(result[1]))
    nav_raw = (root / NAVIGATION).read_bytes()
    nav_text = nav_raw.decode("utf-8")
    # Validate navigation against the resulting candidate even though its editing
    # location is navigation_settings.lua rather than a second config.json copy.
    candidate_for_validation = copy.deepcopy(candidate)
    candidate_for_validation["navigation"] = {}
    for field in navigation.fields.values():
        value = number(imported_lua.navigation[field.group][field.key], "navigation." + field.key)
        candidate_for_validation["navigation"].setdefault(field.group, {})[field.key] = value
        if value != field.default:
            pattern = r'(field\("' + re.escape(field.group) + r'","' + re.escape(field.key) + r'","[^"]*",)(-?\d*\.?\d+)'
            nav_text, count = re.subn(pattern, lambda m: m[1] + str(value), nav_text)
            if count != 1:
                raise ValueError("Cannot locate navigation default: " + field.key)
            plan.changes.append({"setting": "navigation." + field.group + "." + field.key,
                                 "before": field.default, "after": value})
    result = storage.validateConfig(config_registry.lua_value(lua, candidate_for_validation))
    if isinstance(result, tuple) and result[0] is False:
        raise ValueError("Imported configuration invalid: " + str(result[1]))
    if candidate != current:
        plan.stage(CONFIG, encoded(candidate, config_raw), config_raw)
    plan.stage(NAVIGATION, nav_text.encode("utf-8"), nav_raw)
    if include_learning:
        from project import builder_module
        values = read_learning(source.parent / "data")
        if values:
            builder = builder_module()
            try:
                builder.validate_learning(values.get("hover-offset.json"), values.get("steam-level-bias.json"))
            except builder.BuildError as error:
                raise ValueError(str(error)) from error
            for name, value in values.items():
                relative = CALIBRATION + name
                original = read_optional_bytes(root / relative)
                before = read_json(root / relative) if original is not None else None
                if value != before:
                    plan.stage(relative, encoded(value, original), original)
                    plan.changes.append({"setting": "calibration." + name,
                                         "before": before, "after": value})
    return plan


def run(root, selection, apply=False, push=False, include_learning=True):
    """Preview/import tuning, optionally committing and pushing only from a clean checkout."""
    root = Path(root).resolve()
    if push:
        if git(root, "status", "--porcelain"):
            raise ValueError("Commit or stash pending changes before --push; unrelated edits must stay out of the tuning commit")
        branch = git(root, "symbolic-ref", "--quiet", "--short", "HEAD")
        git(root, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}")
        if git(root, "rev-list", "--left-right", "--count", "HEAD...@{upstream}").split() != ["0", "0"]:
            raise ValueError("Synchronize the current branch with its upstream before --push")
        remote = git(root, "config", "--get", "branch." + branch + ".remote")
        merge = git(root, "config", "--get", "branch." + branch + ".merge")
        if not remote or not merge.startswith("refs/heads/"):
            raise ValueError("Expected one configured upstream branch for --push")
    plan = plan_import(root, selection, include_learning)
    print(json.dumps({"source": str(plan.source), "changes": plan.changes,
                      "files": list(plan.files), "mode": "push" if push else "apply" if apply else "preview"}, indent=2))
    if apply or push:
        if push and git(root, "status", "--porcelain"):
            raise ValueError("Checkout changed during preview; refusing publication")
        plan.apply()
        if plan.backup and plan.backup.exists():
            print("Original source backed up to " + str(plan.backup))
        if push and plan.files:
            for name, data in plan.files.items():
                if (root / name).read_bytes() != data:
                    raise ValueError("Imported source changed before commit: " + name)
            git(root, "add", "--", *plan.files)
            git(root, "commit", "--only", "-m", "Update shipped Amaryllis tuning", "--", *plan.files)
            # A failed push leaves the local commit available for an ordinary retry.
            commit = git(root, "rev-parse", "--short", "HEAD")
            try:
                git(root, "push", "--", remote, "HEAD:" + merge)
            except ValueError as error:
                raise ValueError("Tuning committed as " + commit + "; push failed. Retry git push. " + str(error)) from error
            print("Pushed tuning commit " + commit)
    return plan
