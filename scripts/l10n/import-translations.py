#!/usr/bin/env python3
"""Validate a translator's answers and write them into the catalogs.

Usage:
  import-translations.py --config l10n.json --work build/l10n/work/de.json --answers de.answers.json
                         [--state needs_review|translated] [--accept-unchanged] [--dry-run]

`--work` is the file export-untranslated.py wrote, `--answers` maps its item ids to
translations (a string, or for a plural item an object with one form per plural
category). Several --work/--answers pairs may be given, in the same order.

Every answer is checked before it is written:
- the same format specifiers as the English (positional indices may reorder them;
  a reordering without them is refused);
- a plural answer has exactly the language's categories; the "one" form may leave
  out the count only where "one" means exactly 1 (not in ru/uk/pl, where 21 is "one");
- glossary terms that must stay in English are still there, and app-forbidden
  words are not;
- not empty.
Answers that pass are written; the rest are listed, and the exit status is 1 so they
can be fixed and imported again. Short UI strings that grew a lot are listed as
warnings (they may truncate on a button or tab).

New translations are written as needs_review (they ship, and check-l10n.py reports
them). A review pass exports them with --review and imports its corrections with
--state translated --accept-unchanged, which marks the items it left alone as
translated too.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from l10n_common import (  # noqa: E402
    FORMAT_SPEC_RE,
    INTEGER_CONVERSIONS,
    NAMED_PLACEHOLDER_RE,
    PLURAL_CATEGORIES,
    format_specs,
    load_app_config,
    load_glossary,
    load_languages,
    read_catalog,
    source_text,
    term_problems,
    write_catalog,
)

ONE_MEANS_EXACTLY_ONE = {"en", "de", "nl", "es", "it", "pt-BR", "fr"}


def has_positional(text: str) -> bool:
    return any(m.group(1) for m in FORMAT_SPEC_RE.finditer(text))


def check_value(value, en: str, lang: str, terms: list[str], forbidden: list[str],
                category: str | None, kind: str = "xcstrings") -> list[str]:
    problems: list[str] = []
    if not isinstance(value, str) or not value.strip():
        return ["empty translation"]
    if kind == "json":
        src = sorted(NAMED_PLACEHOLDER_RE.findall(en))
        got = sorted(NAMED_PLACEHOLDER_RE.findall(value))
        if got != src:
            problems.append(f"named placeholders {got} != English {src}")
        return problems + term_problems(value, en, terms, forbidden)
    src = format_specs(en)
    got = format_specs(value)
    if category == "one" and lang in ONE_MEANS_EXACTLY_ONE:
        # "one" may say the number in words: drop integer specifiers from both sides.
        src_cmp = sorted(s for s in src if s[-1] not in INTEGER_CONVERSIONS)
        got_cmp = sorted(s for s in got if s[-1] not in INTEGER_CONVERSIONS)
    else:
        src_cmp, got_cmp = sorted(src), sorted(got)
    if src_cmp != got_cmp:
        problems.append(f"format specifiers {got} != English {src}")
    elif len(set(src)) > 1 and got != src and not has_positional(value):
        problems.append(f"specifiers reordered {got} without positional indices (%1$@, %2$lld)")
    return problems + term_problems(value, en, terms, forbidden)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--config", required=True)
    parser.add_argument("--work", action="append", required=True)
    parser.add_argument("--answers", action="append", required=True)
    parser.add_argument("--state", default="needs_review", choices=["needs_review", "translated"])
    parser.add_argument("--accept-unchanged", action="store_true",
                        help="Review import: mark items without an answer as --state, keeping their translation")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    if len(args.work) != len(args.answers):
        parser.error("give one --answers per --work")

    config, repo = load_app_config(args.config)
    source_lang, _ = load_languages()
    glossary = load_glossary()
    terms = glossary.get("doNotTranslate", []) + config.get("doNotTranslate", [])
    forbidden = glossary.get("forbiddenByApp", {}).get(config.get("app", "").lower(), [])

    catalogs: dict[str, dict] = {}
    kinds = {cat["path"]: cat.get("kind", "xcstrings") for cat in config["catalogs"]}
    errors: list[str] = []
    warnings: list[str] = []
    written = accepted = 0
    missing: list[int] = []

    for work_path, answers_path in zip(args.work, args.answers):
        work = json.loads(Path(work_path).read_text(encoding="utf-8"))
        answers = json.loads(Path(answers_path).read_text(encoding="utf-8"))
        lang = work["lang"]
        categories = PLURAL_CATEGORIES[lang]
        for item in work["items"]:
            cat_path = item["catalog"]
            if cat_path not in kinds:
                errors.append(f"{cat_path}: catalog no longer configured")
                continue
            kind = kinds[cat_path]
            if cat_path not in catalogs:
                catalogs[cat_path] = read_catalog(repo / cat_path, kind)
            entry = catalogs[cat_path]["strings"].get(item["key"])
            label = f"{lang} #{item['id']} {item['key'][:70]!r}"
            if entry is None:
                errors.append(f"{label}: key no longer in {cat_path} (sync again and re-export)")
                continue
            if kind == "json" and (lang == source_lang or item["en"] != source_text(item["key"], entry)
                                   or item.get("plural") or item.get("phrases")):
                errors.append(f"{label}: invalid or outdated JSON work item (re-export)")
                continue
            answer = answers.get(str(item["id"]))
            locs = entry.setdefault("localizations", {})

            if answer is None:
                if args.accept_unchanged and lang in locs:
                    def mark(node):
                        for unit_kind in ("stringUnit", "stringSet"):
                            if isinstance(node.get(unit_kind), dict):
                                node[unit_kind]["state"] = args.state
                        for group in (node.get("variations") or {}).values():
                            for sub in group.values():
                                mark(sub)
                    mark(locs[lang])
                    accepted += 1
                else:
                    missing.append(item["id"])
                continue

            en = item["en"]
            if item.get("phrases"):
                tokens = set(re.findall(r"\$\{\w+\}", " ".join(en)))
                if not isinstance(answer, list) or not answer or not all(isinstance(a, str) and a.strip() for a in answer):
                    errors.append(f"{label}: phrases answer must be a non-empty list of strings")
                    continue
                bad = [a for a in answer if "${applicationName}" not in a
                       or not set(re.findall(r"\$\{\w+\}", a)) <= tokens]
                if bad:
                    errors.append(f"{label}: each phrase needs ${{applicationName}} and only {sorted(tokens)}: {bad}")
                    continue
                locs[lang] = {"stringSet": {"state": args.state, "values": answer}}
                written += 1
                continue
            if item.get("plural"):
                if not isinstance(answer, dict) or set(answer) != set(categories):
                    errors.append(f"{label}: plural answer needs exactly {categories}, got "
                                  f"{sorted(answer) if isinstance(answer, dict) else type(answer).__name__}")
                    continue
                en_other = en.get("other", item["key"]) if isinstance(en, dict) else en
                problems = []
                for case in categories:
                    en_form = en.get(case, en_other) if isinstance(en, dict) else en
                    problems += [f"[{case}] {p}" for p in check_value(answer[case], en_form if case != "one" else en_other,
                                                                       lang, terms, forbidden, case)]
                if problems:
                    errors.append(f"{label}: " + "; ".join(problems))
                    continue
                locs[lang] = {"variations": {"plural": {
                    case: {"stringUnit": {"state": args.state if lang != source_lang else "translated",
                                          "value": answer[case]}} for case in categories}}}
            else:
                if not isinstance(answer, str):
                    errors.append(f"{label}: answer must be a string")
                    continue
                problems = check_value(answer, en, lang, terms, forbidden, None, kind)
                if problems:
                    errors.append(f"{label}: " + "; ".join(problems))
                    continue
                if len(en) <= 25 and len(answer) > max(len(en) * 1.6, len(en) + 12):
                    warnings.append(f"{label}: {len(en)} -> {len(answer)} chars: {answer!r}")
                locs[lang] = {"stringUnit": {"state": args.state, "value": answer}}
            written += 1

    if not args.dry_run:
        for cat_path, data in catalogs.items():
            write_catalog(repo / cat_path, data, kinds[cat_path])

    for w in warnings:
        print(f"WARNING (length): {w}")
    for e in errors:
        print(f"ERROR: {e}", file=sys.stderr)
    if missing and not args.accept_unchanged:
        print(f"import-translations: no answer for ids {missing[:40]}{' …' if len(missing) > 40 else ''}")
    print(f"import-translations: {written} written, {accepted} accepted unchanged, {len(errors)} refused, "
          f"{len(missing)} unanswered{' (dry run)' if args.dry_run else ''}")
    return 1 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
