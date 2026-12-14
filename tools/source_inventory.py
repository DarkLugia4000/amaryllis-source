"""Generate a deterministic source tree, ownership and import inventory."""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUTPUT = Path("codex/reorganization/INVENTORY.md")
LUA_SUFFIXES = {".lua"}
IGNORED_PARTS = {".git", ".cache", "__pycache__"}
STATIC_REQUIRE = re.compile(r"\brequire\s*\(\s*(['\"])([^'\"]+)\1\s*\)")
REQUIRE_CALL = re.compile(r"\brequire\s*\(")
DYNAMIC_LOADER = re.compile(r"\b(?:dofile|loadfile|load)\s*\(")


def owner_for(path: Path) -> str:
    """Return the narrowest directory-based responsibility label for a source path."""
    parts = path.parts
    if len(parts) < 2 or parts[0] != "source":
        return "source"
    directories = parts[:-1]
    if parts[1] == "core":
        if len(directories) >= 3:
            return "/".join(directories[1:4])
        return "/".join(directories[:2])
    if parts[1] == "library" and len(directories) >= 3 and parts[2] == "packages":
        if len(directories) >= 4:
            return "/".join(directories[1:5])
        return "/".join(directories[1:4])
    if len(directories) >= 3:
        return "/".join(directories[:3])
    return "/".join(directories) or "source"


def _active_lua(text: str) -> str:
    """Return Lua lines excluding full-line comments for lightweight token searches."""
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("--"))


def _commentless_lines(text: str) -> list[str]:
    """Remove Lua line comments for rough executable-line metrics, retaining strings approximately."""
    # This intentionally stays lightweight: full Lua lexing is outside inventory scope.
    return [line for line in text.splitlines() if line.strip() and not line.lstrip().startswith("--")]


def _is_dynamic_lua(text: str) -> bool:
    """Flag Lua loader calls that cannot be represented by literal require edges."""
    code = _active_lua(text)
    calls = len(REQUIRE_CALL.findall(code))
    literals = len(STATIC_REQUIRE.findall(code))
    return calls > literals or bool(DYNAMIC_LOADER.search(code))


def _resolve_import(name: str, lua_paths: set[str]) -> str | None:
    """Resolve a conventional dotted Lua module name to a tracked source path."""
    stem = name.replace(".", "/")
    choices = (f"source/core/{stem}.lua", f"source/core/{stem}/init.lua",
               f"source/library/packages/{stem}.lua", f"source/library/packages/{stem}/init.lua")
    return next((candidate for candidate in choices if candidate in lua_paths), None)


def inventory(root: Path = ROOT) -> tuple[list[dict[str, object]], dict[str, object]]:
    """Collect tracked-tree candidates, metadata and reproducible summary metrics."""
    files = sorted(path for path in (root / "source").rglob("*")
                   if path.is_file() and not (set(path.relative_to(root).parts) & IGNORED_PARTS))
    records: list[dict[str, object]] = []
    for path in files:
        rel = path.relative_to(root).as_posix()
        data = path.read_bytes()
        ext = path.suffix.lower() or "(none)"
        text = data.decode("utf-8", errors="replace") if ext in LUA_SUFFIXES else ""
        imports = sorted({match.group(2) for match in STATIC_REQUIRE.finditer(_active_lua(text))})
        records.append({
            "path": rel,
            "owner": owner_for(Path(rel)),
            "type": ext,
            "bytes": len(data),
            "lines": len(text.splitlines()) if text else "-",
            "code_lines": len(_commentless_lines(text)) if text else "-",
            "imports": imports,
            "dynamic": _is_dynamic_lua(text) if text else False,
        })

    lua_paths = {str(record["path"]) for record in records if record["type"] in LUA_SUFFIXES}
    edges = 0
    unresolved: set[tuple[str, str]] = set()
    dynamic_files = []
    for record in records:
        if record["type"] not in LUA_SUFFIXES:
            continue
        path = str(record["path"])
        if record["dynamic"]:
            dynamic_files.append(path)
        for name in record["imports"]:
            edges += 1
            if _resolve_import(name, lua_paths) is None:
                unresolved.add((path, str(name)))

    by_owner: dict[str, Counter[str]] = defaultdict(Counter)
    for record in records:
        counts = by_owner[str(record["owner"])]
        counts["files"] += 1
        counts["bytes"] += int(record["bytes"])
        if record["type"] in LUA_SUFFIXES:
            counts["lua_files"] += 1
            counts["lua_lines"] += int(record["lines"])
    metrics: dict[str, object] = {
        "file_count": len(records),
        "byte_count": sum(int(record["bytes"]) for record in records),
        "lua_files": sum(1 for record in records if record["type"] in LUA_SUFFIXES),
        "lua_lines": sum(int(record["lines"]) for record in records if record["type"] in LUA_SUFFIXES),
        "lua_code_lines": sum(int(record["code_lines"]) for record in records if record["type"] in LUA_SUFFIXES),
        "static_import_edges": edges,
        "unresolved_imports": sorted(unresolved),
        "dynamic_files": sorted(dynamic_files),
        "owners": by_owner,
    }
    return records, metrics


def render(root: Path = ROOT) -> str:
    """Render the inventory as stable Markdown, including known static-analysis limits."""
    records, metrics = inventory(root)
    owners: dict[str, Counter[str]] = metrics["owners"]  # type: ignore[assignment]
    lines = [
        "# Source inventory", "",
        "Generated by `python tools/source_inventory.py`; run `python tools/source_inventory.py --check` to detect drift.",
        "", "## Summary", "",
        f"- Source files: {metrics['file_count']} ({metrics['byte_count']:,} bytes)",
        f"- Lua modules: {metrics['lua_files']} ({metrics['lua_lines']:,} physical lines; {metrics['lua_code_lines']:,} nonblank, non-comment lines)",
        f"- Literal `require` edges: {metrics['static_import_edges']}",
        f"- Unresolved literal imports: {len(metrics['unresolved_imports'])}",
        f"- Lua files with dynamic loader expressions: {len(metrics['dynamic_files'])}",
        "", "## Ownership by directory", "", "| Owner | Files | Lua files | Lua lines | Bytes |", "| --- | ---: | ---: | ---: | ---: |",
    ]
    for owner, counts in sorted(owners.items()):
        lines.append(f"| `{owner}` | {counts['files']} | {counts['lua_files']} | {counts['lua_lines']} | {counts['bytes']:,} |")
    lines += ["", "## Files", "", "Imports list distinct literal Lua `require` module names. `dynamic` marks calls that static literal matching cannot fully resolve.",
              "", "| Path | Owner | Type | Bytes | Lines | Imports | Dynamic |", "| --- | --- | --- | ---: | ---: | --- | --- |"]
    for record in records:
        imports = ", ".join(f"`{name}`" for name in record["imports"]) or "-"
        dynamic = "yes" if record["dynamic"] else "-"
        lines.append(f"| `{record['path']}` | `{record['owner']}` | `{record['type']}` | {record['bytes']:,} | {record['lines']} | {imports} | {dynamic} |")
    lines += ["", "## Static analysis limits", "",
              "Ownership is a directory-derived starting point for review, not an asserted human owner. Import extraction recognizes literal `require(\"module.name\")` and single-quoted equivalents and checks direct paths under `source/core` and `source/library/packages`. It does not evaluate concatenation, variables, aliases, filesystem lookup, environment paths, `source/baseline.json` shared-module expansion, package manifest destinations or builder `SOURCE_RUNTIME_PATHS` aliases. The moved destinations module retains runtime ID `avionics.destinations` through that builder mapping, so the static scanner reports this import as unresolved by direct path. Other unresolved imports can be supplied by asset-backed or generated modules or role-specific package manifests; this list is a review queue rather than a missing-module diagnosis. Dynamic-loader flags identify nonliteral `require` and `dofile`/`loadfile`/`load` calls after full-line Lua comments are skipped, but this lightweight scan is not a Lua parser and may miss multiline, inline-comment or string edge cases. The nonblank, non-comment line metric excludes full-line comments only, so comments following code remain included.", ""]
    unresolved = metrics["unresolved_imports"]
    if unresolved:
        lines += ["### Unresolved literal imports", ""]
        lines.extend(f"- `{path}` → `{name}`" for path, name in unresolved)
        lines.append("")
    dynamic_files = metrics["dynamic_files"]
    if dynamic_files:
        lines += ["### Dynamic loader candidates", ""]
        lines.extend(f"- `{path}`" for path in dynamic_files)
        lines.append("")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    """Write the generated inventory or return failure when check mode detects drift."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT, help="repository root (defaults to this checkout)")
    parser.add_argument("--output", type=Path, default=None, help="inventory path, relative to root unless absolute")
    parser.add_argument("--check", action="store_true", help="compare generated content with the existing inventory")
    args = parser.parse_args(argv)
    output = args.output or args.root / DEFAULT_OUTPUT
    if not output.is_absolute():
        output = args.root / output
    expected = render(args.root)
    if args.check:
        if not output.is_file():
            print(f"Inventory is missing: {output}", file=sys.stderr)
            return 1
        if output.read_text(encoding="utf-8") != expected:
            print(f"Inventory is stale: {output}", file=sys.stderr)
            return 1
        print(f"Inventory is current: {output}")
        return 0
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(expected, encoding="utf-8", newline="\n")
    print(f"Wrote {output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
