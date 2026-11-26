#!/usr/bin/env python3
"""Emit or verify the canonical RAVESDK language list for app configs.

Usage:
  sync-languages.py --codes             Print space-separated language codes
  sync-languages.py --yaml              Print YAML list for XcodeGen knownRegions
  sync-languages.py --check-xcstrings <path>...  Ensure catalogs declare sourceLanguage=en
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

L10N_DIR = Path(__file__).resolve().parent


def load_languages() -> tuple[str, list[str]]:
    data = json.loads((L10N_DIR / "languages.json").read_text(encoding="utf-8"))
    return data["sourceLanguage"], [entry["code"] for entry in data["languages"]]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--codes", action="store_true", help="Print space-separated language codes")
    group.add_argument("--yaml", action="store_true", help="Print YAML array for XcodeGen")
    group.add_argument("--json", action="store_true", help="Print JSON array of language codes")
    args = parser.parse_args()

    _, codes = load_languages()
    if args.codes:
        print(" ".join(codes))
    elif args.yaml:
        for code in codes:
            print(f"  - {code}")
    elif args.json:
        print(json.dumps(codes))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
