"""Shared helpers for the RAVESDK localization scripts (scripts/l10n/).

Imported by sync-catalog.py, export-untranslated.py, import-translations.py and
check-l10n.py. Nothing here runs on its own.
"""

from __future__ import annotations

import json
import re
from pathlib import Path

L10N_DIR = Path(__file__).resolve().parent

# A printf/String(format:) specifier as Xcode writes them into catalogs: optional
# positional index (%2$@), flags, width, precision, length modifier, conversion.
# `%%` is a literal percent and is not a specifier. The space and ' flags are left
# out: no UI string uses them, and with them "100% for" read as a `% f` specifier
# (a string with no arguments keeps its literal %, unescaped).
FORMAT_SPEC_RE = re.compile(
    r"%(?!%)(?:(\d+)\$)?[-+0#]*\d*(?:\.\d+)?(?:ll|l|hh|h|z|t|j|q|L)?[@dDiuUxXoOfFeEgGaAcCsSp]"
)
INTEGER_CONVERSIONS = set("dDiuUxXoO")

# CLDR plural categories Xcode offers per language (cardinal numbers).
PLURAL_CATEGORIES: dict[str, list[str]] = {
    "en": ["one", "other"],
    "de": ["one", "other"],
    "nl": ["one", "other"],
    "fr": ["one", "many", "other"],
    "es": ["one", "many", "other"],
    "it": ["one", "many", "other"],
    "pt-BR": ["one", "many", "other"],
    "ja": ["other"],
    "ko": ["other"],
    "zh-Hans": ["other"],
    "zh-Hant": ["other"],
    "ru": ["one", "few", "many", "other"],
    "uk": ["one", "few", "many", "other"],
    "pl": ["one", "few", "many", "other"],
}


def load_languages() -> tuple[str, list[str]]:
    data = json.loads((L10N_DIR / "languages.json").read_text(encoding="utf-8"))
    return data["sourceLanguage"], [entry["code"] for entry in data["languages"]]


def load_glossary() -> dict:
    return json.loads((L10N_DIR / "glossary.json").read_text(encoding="utf-8"))


def load_app_config(path: str | Path) -> tuple[dict, Path]:
    """Read a repo's l10n.json. Returns the config and the directory it lives in,
    which every relative path in it is resolved against."""
    p = Path(path).resolve()
    return json.loads(p.read_text(encoding="utf-8")), p.parent


def format_specs(text: str) -> list[str]:
    """The specifiers in `text`, in order, normalised so a translation may reorder
    them with positional indices: `%2$@` and `%@` both read as `@`, `%lld` as `lld`."""
    out = []
    for m in FORMAT_SPEC_RE.finditer(text):
        spec = m.group(0)
        spec = re.sub(r"^%(\d+\$)?[-+0#]*\d*(?:\.\d+)?", "", spec)
        out.append(spec)
    return out


def spec_multiset(text: str) -> list[str]:
    return sorted(format_specs(text))


def integer_spec_count(text: str) -> int:
    return sum(1 for s in format_specs(text) if s[-1] in INTEGER_CONVERSIONS)


def string_units(loc: dict) -> list[tuple[str, dict]]:
    """Every stringUnit under one localization, with a path naming its variation
    ("" for a plain string, "plural.few", "device.vision", "substitutions.n.plural.one")."""
    found: list[tuple[str, dict]] = []

    def walk(node: dict, path: str) -> None:
        if isinstance(node.get("stringUnit"), dict):
            found.append((path, node["stringUnit"]))
        for kind, group in (node.get("variations") or {}).items():
            if isinstance(group, dict):
                for case, sub in group.items():
                    if isinstance(sub, dict):
                        walk(sub, f"{path}{'.' if path else ''}{kind}.{case}")
        for name, sub in (node.get("substitutions") or {}).items():
            if isinstance(sub, dict):
                walk(sub, f"{path}{'.' if path else ''}substitutions.{name}")

    walk(loc, "")
    return found


def source_text(key: str, entry: dict, source_lang: str = "en") -> str:
    """The English a translator works from: the catalog's English value when it has a
    plain one (Info.plist keys, strings whose key differs from their text), else the key."""
    loc = (entry.get("localizations") or {}).get(source_lang) or {}
    unit = loc.get("stringUnit")
    if isinstance(unit, dict) and isinstance(unit.get("value"), str):
        return unit["value"]
    return key


def source_plural(entry: dict, source_lang: str = "en") -> dict[str, str] | None:
    loc = (entry.get("localizations") or {}).get(source_lang) or {}
    plural = (loc.get("variations") or {}).get("plural")
    if not isinstance(plural, dict):
        return None
    out = {}
    for case, sub in plural.items():
        unit = sub.get("stringUnit") if isinstance(sub, dict) else None
        if isinstance(unit, dict):
            out[case] = unit.get("value", "")
    return out or None


def is_translatable(key: str, entry: dict) -> bool:
    """False for entries that need no translation: marked shouldTranslate=false, stale,
    or with no letters at all once specifiers are removed ("%@ · %@", "%lld%%")."""
    if entry.get("shouldTranslate") is False:
        return False
    if entry.get("extractionState") == "stale":
        return False
    text = FORMAT_SPEC_RE.sub("", key).replace("%%", "")
    return any(ch.isalpha() for ch in text)


# --- Reading and writing catalogs the way Xcode does -------------------------------
#
# Xcode writes `"key" : value`, two-space indents, keys in sorted order, and an empty
# object as "{\n\n<indent>}". Writing the same shape keeps diffs to the lines that
# changed when Xcode later touches the file.


def read_catalog(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def _dump(value, indent: int) -> str:
    pad = "  " * indent
    inner = "  " * (indent + 1)
    if isinstance(value, dict):
        if not value:
            return "{\n\n" + pad + "}"
        items = [
            f"{inner}{json.dumps(k, ensure_ascii=False)} : {_dump(value[k], indent + 1)}"
            for k in sorted(value)
        ]
        return "{\n" + ",\n".join(items) + "\n" + pad + "}"
    if isinstance(value, list):
        if not value:
            return "[\n\n" + pad + "]"
        items = [f"{inner}{_dump(v, indent + 1)}" for v in value]
        return "[\n" + ",\n".join(items) + "\n" + pad + "]"
    return json.dumps(value, ensure_ascii=False)


def write_catalog(path: Path, data: dict) -> None:
    # No trailing newline: Xcode doesn't write one.
    path.write_text(_dump(data, 0), encoding="utf-8")
