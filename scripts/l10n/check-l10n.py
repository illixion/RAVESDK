#!/usr/bin/env python3
"""Validate Xcode and plain JSON catalogs against RAVESDK l10n conventions.

Usage:
  check-l10n.py --config <repo>/l10n.json [--english-only] [--require-reviewed]
  check-l10n.py [--english-only] [--app <name>] [--languages de,ja,ru] <path-to.xcstrings-or-dir>...

Translations an agent made are written as needs_review: they are reported as a
count, and fail only with --require-reviewed.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

L10N_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(L10N_DIR))
from l10n_common import (  # noqa: E402
    INTEGER_CONVERSIONS,
    NAMED_PLACEHOLDER_RE,
    PLURAL_CATEGORIES,
    is_translatable,
    load_app_config,
    read_catalog,
    source_text,
    spec_multiset,
    string_units,
    term_problems,
)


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


def check_catalog(
    path: Path,
    source_lang: str,
    required_langs: list[str],
    forbidden: list[str],
    english_only: bool,
    require_reviewed: bool = False,
    kind: str = "xcstrings",
    terms: list[str] = (),
) -> tuple[list[str], list[str]]:
    errors: list[str] = []
    warnings: list[str] = []
    try:
        data = read_catalog(path, kind)
    except Exception as exc:
        return [f"{path}: invalid JSON: {exc}"], []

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
        if kind == "xcstrings" and not is_translatable(key, entry):
            continue

        locs = entry.get("localizations", {})
        en_loc = locs.get(source_lang, {})
        en_values = extract_values(en_loc) or [key]

        for val in en_values:
            for problem in term_problems(val, val, (), forbidden):
                errors.append(f"{path}: key {key!r} ({source_lang}) {problem}")

        if english_only:
            continue

        src_specs = spec_multiset(source_text(key, entry, source_lang))
        src_non_int = sorted(s for s in src_specs if s[-1] not in INTEGER_CONVERSIONS)
        for lang in target_langs:
            loc = locs.get(lang)
            if not isinstance(loc, dict):
                errors.append(f"{path}: key {key!r} missing language {lang!r}")
                continue
            plural = (loc.get("variations") or {}).get("plural")
            if isinstance(plural, dict):
                want = set(PLURAL_CATEGORIES.get(lang, []))
                if want and set(plural) != want:
                    errors.append(f"{path}: key {key!r} ({lang}) plural categories {sorted(plural)} != {sorted(want)}")
            for vpath, unit in string_units(loc):
                state = unit.get("state")
                val = unit.get("value", "")
                where = f"{lang}{' ' + vpath if vpath else ''}"
                if state == "needs_review":
                    (errors if require_reviewed else warnings).append(f"{path}: key {key!r} ({where}) needs review")
                elif state not in {"translated", "reviewed"}:
                    errors.append(f"{path}: key {key!r} ({where}) has state {state!r}")
                if not isinstance(val, str) or not val.strip():
                    errors.append(f"{path}: key {key!r} ({where}) has empty translation")
                    continue
                if kind == "json":
                    actual = sorted(NAMED_PLACEHOLDER_RE.findall(val))
                    expected = sorted(NAMED_PLACEHOLDER_RE.findall(en_values[0]))
                    if actual != expected:
                        errors.append(f"{path}: key {key!r} ({where}) named placeholders {actual} != source {expected}")
                    for problem in term_problems(val, en_values[0], terms, forbidden):
                        errors.append(f"{path}: key {key!r} ({where}) {problem}")
                    continue
                got = spec_multiset(val)
                if vpath.startswith("substitutions"):
                    continue
                if vpath.endswith("plural.one") and lang in {"en", "de", "nl", "es", "it", "pt-BR", "fr"}:
                    ok = sorted(s for s in got if s[-1] not in INTEGER_CONVERSIONS) == src_non_int
                else:
                    ok = got == src_specs or "substitutions" in loc
                if not ok:
                    errors.append(f"{path}: key {key!r} ({where}) format specifiers {got} != source {src_specs}")
                for problem in term_problems(val, en_values[0], (), forbidden):
                    errors.append(f"{path}: key {key!r} ({where}) {problem}")

    return errors, warnings


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--english-only", action="store_true", help="Only validate source language and stale/forbidden checks")
    parser.add_argument("--app", default="", help="App name for app-specific forbidden terms (e.g. hypnos)")
    parser.add_argument("--config", help="A repo's l10n.json: its catalogs, app name and languages")
    parser.add_argument("--languages", help="Comma-separated languages to require (default: the config's, else languages.json)")
    parser.add_argument("--require-reviewed", action="store_true", help="Fail on needs_review translations instead of warning")
    parser.add_argument("paths", nargs="*", help="One or more .xcstrings files or directories")
    args = parser.parse_args()

    source_lang, required_langs, glossary = load_config()
    app = args.app
    catalogs = {path.resolve(): "xcstrings" for path in collect_catalogs(args.paths)}
    terms = glossary.get("doNotTranslate", [])
    if args.config:
        config, repo = load_app_config(args.config)
        app = app or config.get("app", "")
        catalogs.update({(repo / c["path"]).resolve(): c.get("kind", "xcstrings") for c in config["catalogs"]})
        terms += config.get("doNotTranslate", [])
        if config.get("languages"):
            required_langs = [source_lang] + [l for l in config["languages"] if l != source_lang]
    if args.languages:
        required_langs = [source_lang] + [l for l in args.languages.split(",") if l and l != source_lang]
    forbidden = glossary.get("forbiddenByApp", {}).get(app.lower(), [])

    if not catalogs:
        print("check-l10n: no catalogs found", file=sys.stderr)
        return 1

    all_errors: list[str] = []
    all_warnings: list[str] = []
    for catalog, kind in catalogs.items():
        errs, warns = check_catalog(catalog, source_lang, required_langs, forbidden,
                                    args.english_only, args.require_reviewed, kind, terms)
        all_errors.extend(errs)
        all_warnings.extend(warns)

    if all_warnings:
        print(f"check-l10n: {len(all_warnings)} translation(s) still need review", file=sys.stderr)
    if all_errors:
        for err in all_errors:
            print(f"ERROR: {err}", file=sys.stderr)
        print(f"check-l10n: {len(all_errors)} issue(s) across {len(catalogs)} catalog(s)", file=sys.stderr)
        return 1

    langs = "English only" if args.english_only else ", ".join(required_langs)
    print(f"check-l10n: OK ({len(catalogs)} catalog(s); {langs})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
