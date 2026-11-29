#!/usr/bin/env python3
"""Fill an app's String Catalogs from its source, from the command line.

Xcode's editor copies the strings the compiler extracts into the catalogs as you
build; `xcodebuild` doesn't. This does the same from a repo's `l10n.json`:

  1. Builds each destination the config lists, in the shipping configuration, into
     build/dd-l10n, with SWIFT_EMIT_LOC_STRINGS=YES, so the compiler writes a
     .stringsdata file per source file. Every platform is built because strings
     inside `#if os(...)` exist only in their own platform's build, and a string
     absent from every build passed in is marked stale.
  2. Runs `xcrun xcstringstool sync` on each catalog with the .stringsdata files of
     the targets that own it. (The tool merges a table only into the catalog whose
     file name matches it: Localizable strings into Localizable.xcstrings.)
  3. Removes stale entries, because a catalog's stale strings still ship, and
     internal or sideload-only words must not reach a public bundle.
  4. Writes build/l10n/locations.json (key -> file:line) for export-untranslated.py.

Usage:
  sync-catalog.py --config l10n.json [--no-build] [--keep-stale] [--destination D ...]

Sync only from the build configuration and flags that ship publicly: a catalog
synced from a sideload or internal build carries that build's strings into the
public one.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from l10n_common import load_app_config, read_catalog, write_catalog  # noqa: E402


def run_build(repo: Path, sync: dict, destination: str, derived: Path, log: Path) -> bool:
    cmd = ["xcodebuild", "build"]
    if "workspace" in sync:
        cmd += ["-workspace", str(repo / sync["workspace"])]
    else:
        cmd += ["-project", str(repo / sync["project"])]
    cmd += [
        "-scheme", sync["scheme"],
        "-configuration", sync.get("configuration", "Release"),
        "-destination", destination,
        "-derivedDataPath", str(derived),
        "-skipPackagePluginValidation",
        "-skipMacroValidation",
        "CODE_SIGNING_ALLOWED=NO",
        "SWIFT_EMIT_LOC_STRINGS=YES",
    ]
    for key, value in (sync.get("buildSettings") or {}).items():
        cmd.append(f"{key}={value}")
    print(f"sync-catalog: building {sync['scheme']} for {destination} (log: {log})", flush=True)
    with log.open("w") as fh:
        result = subprocess.run(cmd, cwd=repo, stdout=fh, stderr=subprocess.STDOUT)
    if result.returncode != 0:
        tail = log.read_text(errors="ignore").splitlines()[-30:]
        print("\n".join(tail), file=sys.stderr)
        print(f"sync-catalog: build for {destination} failed (exit {result.returncode})", file=sys.stderr)
        return False
    return True


SDK_DIRS = {
    "iOS": "iphoneos", "iOS Simulator": "iphonesimulator",
    "visionOS": "xros", "visionOS Simulator": "xrsimulator",
    "tvOS": "appletvos", "tvOS Simulator": "appletvsimulator",
    "watchOS": "watchos", "watchOS Simulator": "watchsimulator",
    "macOS": "", "macOS,variant=Mac Catalyst": "maccatalyst",
}


def product_dirs(configuration: str, destinations: list[str]) -> list[str]:
    """The `<Config>-<sdk>` folder names the destinations build into. Only these are read,
    so a Debug or simulator build someone else left in build/dd-l10n can't add strings."""
    dirs = []
    for dest in destinations:
        platform = dest.split("platform=", 1)[1].split(",name=")[0] if "platform=" in dest else ""
        sdk = SDK_DIRS.get(platform)
        if sdk is None:
            return [f"{configuration}*"]
        dirs.append(f"{configuration}-{sdk}" if sdk else configuration)
    return dirs


def stringsdata_for(derived: Path, targets: list[str], dirs: list[str]) -> list[Path]:
    root = derived / "Build" / "Intermediates.noindex"
    found: list[Path] = []
    for target in targets:
        for d in dirs:
            # <Project>.build/<Config>-<sdk>/<Target>.build/Objects-normal/<arch>/*.stringsdata
            found.extend(sorted(root.glob(f"*.build/{d}/{target}.build/Objects-normal/*/*.stringsdata")))
    return found


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--config", required=True, help="The repo's l10n.json")
    parser.add_argument("--no-build", action="store_true", help="Reuse build/dd-l10n from an earlier run")
    parser.add_argument("--keep-stale", action="store_true", help="Leave stale entries in the catalogs")
    parser.add_argument("--destination", action="append", help="Build only these destinations (default: all in the config)")
    args = parser.parse_args()

    config, repo = load_app_config(args.config)
    sync = config["sync"]
    derived = repo / "build" / "dd-l10n"
    out_dir = repo / "build" / "l10n"
    out_dir.mkdir(parents=True, exist_ok=True)
    derived.mkdir(parents=True, exist_ok=True)
    # Hold the tree against build-and-sign's prune of other DerivedData folders in build/
    # while this process runs (see "Build output goes inside the checkout" in ~/Projects/CLAUDE.md).
    (derived / ".in-use").write_text(str(os.getpid()))

    destinations = args.destination or sync["destinations"]
    if not args.no_build:
        for i, dest in enumerate(destinations):
            settings = {**sync, "scheme": sync.get("destinationSchemes", {}).get(dest, sync["scheme"])}
            if not run_build(repo, settings, dest, derived, out_dir / f"xcodebuild-{i}.log"):
                return 1

    locations: dict[str, dict[str, list[str]]] = {}
    status = 0
    for cat in config["catalogs"]:
        if cat.get("kind", "xcstrings") != "xcstrings" or not cat.get("sync", True):
            continue
        path = repo / cat["path"]
        files = stringsdata_for(
            derived, cat["targets"],
            product_dirs(sync.get("configuration", "Release"), destinations),
        )
        if not files:
            print(f"sync-catalog: no .stringsdata for {cat['targets']} under {derived}", file=sys.stderr)
            status = 1
            continue
        cmd = ["xcrun", "xcstringstool", "sync", str(path)]
        for f in files:
            cmd += ["--stringsdata", str(f)]
        result = subprocess.run(cmd, capture_output=True, text=True)
        if result.returncode != 0:
            print(result.stdout + result.stderr, file=sys.stderr)
            status = 1
            continue

        table = path.stem
        keyed: dict[str, set[str]] = {}
        for f in files:
            data = json.loads(f.read_text(encoding="utf-8"))
            source = data.get("source", "")
            try:
                rel = str(Path(source).resolve().relative_to(repo))
            except ValueError:
                rel = source
            for entry in (data.get("tables") or {}).get(table, []):
                line = (entry.get("location") or {}).get("startingLine")
                keyed.setdefault(entry["key"], set()).add(f"{rel}:{line}" if line else rel)
        locations[cat["path"]] = {k: sorted(v) for k, v in keyed.items()}

        catalog = read_catalog(path)
        strings = catalog.get("strings", {})
        stale = [k for k, v in strings.items() if isinstance(v, dict) and v.get("extractionState") == "stale"]
        if stale and not args.keep_stale:
            for k in stale:
                del strings[k]
            write_catalog(path, catalog)
        translatable = sum(1 for v in strings.values() if isinstance(v, dict) and v.get("shouldTranslate") is not False)
        print(
            f"sync-catalog: {cat['path']}: {len(strings)} keys ({translatable} translatable), "
            f"{len(stale)} stale {'kept' if args.keep_stale else 'removed'}"
        )
        for k in stale[:20]:
            print(f"  stale: {k[:100]!r}")

    (out_dir / "locations.json").write_text(json.dumps(locations, indent=1, ensure_ascii=False), encoding="utf-8")
    return status


if __name__ == "__main__":
    raise SystemExit(main())
