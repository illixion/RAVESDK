#!/usr/bin/env python3
"""Validate Xcode String Catalogs (.xcstrings) against RAVESDK l10n conventions.

Usage:
  check-l10n.py [--english-only] [--app <name>] <path-to.xcstrings-or-dir>...
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

L10N_DIR = Path(__file__).resolve().parent
FORMAT_SPEC_RE = re.compile(r"%(?:\d+\$)?(?:ll|l|h|hh|z|t|j)?[@dDuUxXoOfeEgGcCsSp]")


def load_config() -> tuple[str, list[str], dict]:
    langs_data = json.loads((L10N_DIR / "languages.json").read_text(encoding="utf-8"))
    glossary = json.loads((L10N_DIR / "glossary.json").read_text(encoding="utf-8"))
    source = langs_data["sourceLanguage"]
    codes = [entry["code"] for entry in langs_data["languages"]]
    return source, codes, glossary


def collect_catalogs(paths: list[str]) -> list[Path]:
    catalogs: list[Path] = []
    for raw in paths:
        p = Path(raw)
        if p.is_file() and p.suffix == ".xcstrings":
            catalogs.append(p)
        elif p.is_dir():
            for found in sorted(p.rglob("*.xcstrings")):
                if any(part in {".build", "build", ".git", "DerivedData"} for part in found.parts):
                    continue
                catalogs.append(found)
        else:
            print(f"warning: skipping {raw} (not a file or directory)", file=sys.stderr)
    return catalogs


def extract_values(loc: dict) -> list[str]:
    values: list[str] = []
    if "stringUnit" in loc:
        val = loc["stringUnit"].get("value")
        if isinstance(val, str):
            values.append(val)
    if "variations" in loc:
        for var_group in loc["variations"].values():
            if isinstance(var_group, dict):
                for variant in var_group.values():
                    if isinstance(variant, dict):
                        values.extend(extract_values(variant))
    if "substitutions" in loc:
        for sub in loc["substitutions"].values():
            if isinstance(sub, dict):
                values.extend(extract_values(sub))
    return values


def format_specs(text: str) -> list[str]:
    return sorted(FORMAT_SPEC_RE.findall(text))


def check_catalog(
    path: Path,
    source_lang: str,
    required_langs: list[str],
    forbidden: list[str],
    english_only: bool,
) -> list[str]:
    errors: list[str] = []
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception as exc:
        return [f"{path}: invalid JSON: {exc}"]

    if data.get("sourceLanguage") != source_lang:
        errors.append(f"{path}: sourceLanguage is {data.get('sourceLanguage')!r}, expected {source_lang!r}")

    strings = data.get("strings", {})
    target_langs = [c for c in required_langs if c != source_lang]

    for key, entry in strings.items():
        if not isinstance(entry, dict):
            continue
        if entry.get("extractionState") == "stale":
            errors.append(f"{path}: stale key {key!r} (remove stale entries so dead/internal strings do not ship)")
            continue
        if entry.get("shouldTranslate") is False:
            continue

        locs = entry.get("localizations", {})
        en_loc = locs.get(source_lang, {})
        en_values = extract_values(en_loc) or [key]

        for val in en_values:
            for term in forbidden:
                if re.search(rf"\b{re.escape(term)}\b", val, re.IGNORECASE):
                    errors.append(f"{path}: key {key!r} ({source_lang}) contains forbidden term {term!r}")

        if english_only:
            continue

        src_specs = format_specs(en_values[0])
        for lang in target_langs:
            loc = locs.get(lang)
            if not isinstance(loc, dict):
                errors.append(f"{path}: key {key!r} missing language {lang!r}")
                continue
            unit = loc.get("stringUnit")
            if isinstance(unit, dict):
                state = unit.get("state")
                if state not in {"translated", "reviewed"}:
                    errors.append(f"{path}: key {key!r} ({lang}) has state {state!r}")
                val = unit.get("value", "")
                if not val.strip():
                    errors.append(f"{path}: key {key!r} ({lang}) has empty translation")
                elif format_specs(val) != src_specs:
                    errors.append(
                        f"{path}: key {key!r} ({lang}) format specifiers {format_specs(val)} != source {src_specs}"
                    )
            for val in extract_values(loc):
                for term in forbidden:
                    if re.search(rf"\b{re.escape(term)}\b", val, re.IGNORECASE):
                        errors.append(f"{path}: key {key!r} ({lang}) contains forbidden term {term!r}")

    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--english-only", action="store_true", help="Only validate source language and stale/forbidden checks")
    parser.add_argument("--app", default="", help="App name for app-specific forbidden terms (e.g. hypnos)")
    parser.add_argument("paths", nargs="+", help="One or more .xcstrings files or directories")
    args = parser.parse_args()

    source_lang, required_langs, glossary = load_config()
    forbidden = glossary.get("forbiddenByApp", {}).get(args.app.lower(), [])
    catalogs = collect_catalogs(args.paths)

    if not catalogs:
        print("check-l10n: no .xcstrings files found", file=sys.stderr)
        return 1

    all_errors: list[str] = []
    for catalog in catalogs:
        all_errors.extend(check_catalog(catalog, source_lang, required_langs, forbidden, args.english_only))

    if all_errors:
        for err in all_errors:
            print(f"ERROR: {err}", file=sys.stderr)
        print(f"check-l10n: {len(all_errors)} issue(s) across {len(catalogs)} catalog(s)", file=sys.stderr)
        return 1

    print(f"check-l10n: OK ({len(catalogs)} catalog(s), {len(required_langs)} languages)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
