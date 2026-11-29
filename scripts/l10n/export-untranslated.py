#!/usr/bin/env python3
"""Write the strings one language still needs into small work files for a translator.

Each work file is a JSON object holding the language, its plural categories, the
glossary, and a list of items. Each item has a numeric `id`, the English (`en`, a
plural dictionary for plural strings), the developer `comment`, where the string
is used (`where`, file:line from build/l10n/locations.json, written by
sync-catalog.py) and that source line (`code`), so a short string such as "Sign"
or "Stopping…" can be read in place.

The translator writes an answers file: a JSON object mapping each id (as a
string) to the translation, or for a plural item to an object with one form per
plural category. import-translations.py validates the answers and writes them
into the catalogs.

Usage:
  export-untranslated.py --config l10n.json --lang de [--out-dir DIR] [--chunk 200]
  export-untranslated.py --config l10n.json --lang de --review    # needs_review strings, with their translation
  export-untranslated.py --config l10n.json --lang en             # English plural forms still missing

Items are selected per language: with no localization yet, or in state "new"
(and, with --review, "needs_review" instead).
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from l10n_common import (  # noqa: E402
    PLURAL_CATEGORIES,
    format_specs,
    integer_spec_count,
    is_translatable,
    load_app_config,
    load_glossary,
    load_languages,
    read_catalog,
    source_plural,
    source_text,
    string_units,
)

INSTRUCTIONS = """\
Translate each item's `en` into the target language for the app's user interface.
Write an answers file: {"<id>": "<translation>", ...}. For an item with `plural`,
the answer is an object with exactly the listed categories, e.g.
{"one": "...", "few": "...", "many": "...", "other": "..."}.
- Keep every format specifier (%@, %lld, %1$@, %.1f, %%). Reorder them with positional
  indices (%2$@ ... %1$@) when the sentence needs another order.
- Keep every named placeholder ({name}) unchanged. You may reorder them.
- Keep `doNotTranslate` terms exactly as written.
- Match the platform's own wording for system UI the text points to (Settings paths,
  Developer Mode, Trust This Computer, Wi-Fi, Shortcuts, Face ID).
- Use the app's register: concise, friendly, the formal/polite form where the language
  has one in software UI (German "Sie", Japanese desu/masu, Russian "вы" lowercase).
- An item with `phrases` is a list of Siri / App Shortcuts phrases: answer with a list of
  natural spoken phrases in the language (as many as fit, at least one), each containing
  ${applicationName}, and ${...} parameters only where the English used them.
- An item without `plural` that contains a count (%lld next to other arguments) gets one
  form only: phrase it so it reads right for any number ("Apps: %lld").
- Keep the length close to the English on buttons, tabs and titles.
- Keep a trailing ellipsis (…) and the English punctuation style otherwise native to
  the language (Japanese uses 。 and full-width brackets in sentences).
"""


def single_count(text: str) -> bool:
    """A string whose only specifier is one integer: the shape a top-level plural
    variation covers. Strings with more arguments would need substitutions; their
    translators phrase around the count instead ("Apps: %lld")."""
    return integer_spec_count(text) == 1 and len(format_specs(text)) == 1


def code_line(repo: Path, where: str, cache: dict[str, list[str]]) -> str:
    file, _, line = where.rpartition(":")
    if not line.isdigit():
        return ""
    if file not in cache:
        try:
            cache[file] = (repo / file).read_text(encoding="utf-8", errors="ignore").splitlines()
        except OSError:
            cache[file] = []
    lines = cache[file]
    n = int(line)
    return lines[n - 1].strip()[:240] if 0 < n <= len(lines) else ""


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--config", required=True)
    parser.add_argument("--lang", required=True)
    parser.add_argument("--out-dir", help="Default: build/l10n/work in the repo")
    parser.add_argument("--chunk", type=int, default=0, help="Split into files of this many items")
    parser.add_argument("--review", action="store_true", help="Export needs_review strings with their translation")
    args = parser.parse_args()

    config, repo = load_app_config(args.config)
    source_lang, _ = load_languages()
    glossary = load_glossary()
    languages = json.loads((Path(__file__).resolve().parent / "languages.json").read_text())["languages"]
    names = {l["code"]: l["name"] for l in languages}
    lang = args.lang
    if lang not in PLURAL_CATEGORIES:
        print(f"export-untranslated: unknown language {lang!r}", file=sys.stderr)
        return 1

    loc_path = repo / "build" / "l10n" / "locations.json"
    locations = json.loads(loc_path.read_text(encoding="utf-8")) if loc_path.exists() else {}
    cache: dict[str, list[str]] = {}
    items = []
    for cat in config["catalogs"]:
        if not (repo / cat["path"]).exists():
            print(f"export-untranslated: {cat['path']} doesn't exist yet, skipped", file=sys.stderr)
            continue
        kind = cat.get("kind", "xcstrings")
        catalog = read_catalog(repo / cat["path"], kind)
        where_map = locations.get(cat["path"], {})
        for key in sorted(catalog.get("strings", {})):
            entry = catalog["strings"][key]
            if not isinstance(entry, dict) or (kind == "xcstrings" and not is_translatable(key, entry)):
                continue
            en = source_text(key, entry, source_lang)
            en_plural = source_plural(entry, source_lang)
            en_set = ((entry.get("localizations") or {}).get(source_lang) or {}).get("stringSet")
            loc = (entry.get("localizations") or {}).get(lang)
            states = {u.get("state") for _, u in string_units(loc)} if loc else set()
            if loc and isinstance(loc.get("stringSet"), dict):
                states.add(loc["stringSet"].get("state"))

            if lang == source_lang:
                # English pass: only strings counting one integer that have no plural forms yet.
                if kind != "xcstrings" or en_plural or not single_count(key) or not cat.get("sync", True):
                    continue
                if (entry.get("localizations") or {}).get(source_lang, {}).get("stringUnit"):
                    continue  # English differs from the key on purpose; leave it
            elif args.review:
                if "needs_review" not in states:
                    continue
            elif loc and states and states <= {"translated", "reviewed", "needs_review"}:
                continue

            if en_set and lang == source_lang:
                continue
            plural = kind == "xcstrings" and not en_set and (
                lang == source_lang or bool(en_plural) or single_count(en)
            )
            item = {
                "id": len(items) + 1,
                "catalog": cat["path"],
                "key": key,
                "en": en_set["values"] if en_set else (en_plural if en_plural else en),
            }
            if en_set:
                item["phrases"] = True
            if entry.get("comment"):
                item["comment"] = entry["comment"]
            where = where_map.get(key, [])[:3]
            if where:
                item["where"] = where
                item["code"] = code_line(repo, where[0], cache)
            if plural:
                item["plural"] = PLURAL_CATEGORIES[lang]
            if args.review and loc and isinstance(loc.get("stringSet"), dict):
                item["current"] = loc["stringSet"].get("values", [])
            elif args.review and loc:
                units = string_units(loc)
                if len(units) == 1 and units[0][0] == "":
                    item["current"] = units[0][1].get("value", "")
                else:
                    item["current"] = {p.split(".")[-1]: u.get("value", "") for p, u in units if p.startswith("plural.")}
            items.append(item)

    out_dir = Path(args.out_dir) if args.out_dir else repo / "build" / "l10n" / "work"
    out_dir.mkdir(parents=True, exist_ok=True)
    chunks = [items] if not args.chunk else [items[i:i + args.chunk] for i in range(0, len(items), args.chunk)] or [[]]
    suffix = ".review" if args.review else ""
    written = []
    for n, chunk in enumerate(chunks, 1):
        name = f"{lang}{suffix}.json" if len(chunks) == 1 else f"{lang}{suffix}.{n:03d}.json"
        doc = {
            "app": config.get("app", ""),
            "lang": lang,
            "languageName": names.get(lang, lang),
            "pluralCategories": PLURAL_CATEGORIES[lang],
            "doNotTranslate": glossary.get("doNotTranslate", []) + config.get("doNotTranslate", []),
            "forbidden": glossary.get("forbiddenByApp", {}).get(config.get("app", "").lower(), []),
            "appNotes": config.get("translatorNotes", ""),
            "instructions": INSTRUCTIONS,
            "items": chunk,
        }
        if args.review:
            doc["instructions"] += (
                "\nREVIEW: each item has `current`, a machine translation. Answer only the ids whose "
                "translation is wrong, unnatural, inconsistent with the rest, or too long; omit the rest. "
                "Then import with --accept-unchanged so the omitted ones are marked reviewed.\n"
            )
        p = out_dir / name
        p.write_text(json.dumps(doc, indent=1, ensure_ascii=False), encoding="utf-8")
        written.append(p)
    def english_words(en) -> int:
        if isinstance(en, str):
            return len(en.split())
        if isinstance(en, list):
            return sum(len(v.split()) for v in en)
        return len(en.get("other", "").split())

    words = sum(english_words(i["en"]) for i in items)
    print(f"export-untranslated: {len(items)} items (~{words} English words) for {lang} -> {', '.join(map(str, written))}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
