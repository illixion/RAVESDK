---
paths:
  - "scripts/l10n/**"
  - "Sources/**/*.xcstrings"
---

# Localization

**Localization (`scripts/l10n/`).** Shared localization tooling and conventions live in
`scripts/l10n/`: `languages.json` (the canonical 14-language list), `glossary.json`
(do-not-translate terms and app-specific forbidden words), and `check-l10n.py` (validates
`.xcstrings` catalogs for missing languages, stale entries, format specifier mismatches,
and forbidden terms; pass `--english-only` during English extraction). Every SwiftPM package
declares `defaultLocalization: "en"`, and each UI target owns its own `.xcstrings` catalog.
Consuming apps must declare the same languages in their main bundle for package translations
to take effect.

An app opts in with an `l10n.json` at its repo root (Apparition's is the reference): `app` (for
forbidden terms), `languages` (the subset it ships so far), `catalogs` (path, owning targets, and
`"sync": false` for catalogs Xcode doesn't fill from source, such as InfoPlist and AppShortcuts),
`sync` (project or workspace, scheme, configuration, destinations, extra build settings), and
`doNotTranslate` and `translatorNotes` for the translator. The workflow, all from the app's repo:

1. `sync-catalog.py --config l10n.json` builds every destination in the shipping configuration
   into `build/dd-l10n` and runs `xcrun xcstringstool sync`, which is what Xcode's editor does on
   build and `xcodebuild` doesn't. It removes stale entries (they ship otherwise) and writes
   `build/l10n/locations.json`. Sync only from the public build: a sideload or internal build's
   strings would land in the public catalog. `xcstringstool sync` merges a table only into the
   catalog whose file name matches it; with another name it exits 0 and adds nothing.
2. `export-untranslated.py --config l10n.json --lang de [--chunk 200]` writes work files under
   `build/l10n/work/`: each item has an id, the English, the comment, file:line and the source
   line. `--lang en` lists strings counting one number that still need English plural forms.
3. The translator writes an answers file `{"<id>": "...", "<id>": {"one": ..., "other": ...}}`.
4. `import-translations.py --config l10n.json --work W --answers A` checks specifiers (positional
   reordering allowed), plural categories, glossary terms and forbidden words, writes what passes
   as `needs_review`, and lists the rest. A review pass exports with `--review` and imports with
   `--state translated --accept-unchanged`.
5. `check-l10n.py --config l10n.json` must pass; `needs_review` is a warning unless
   `--require-reviewed`.

Each language's work and answers files are separate, and only the import writes the catalog, so
one agent per language can translate in parallel; run the imports one after another.

Non-Xcode surfaces use one plain JSON catalog each. Set `"kind": "json"` alongside its
path in `catalogs`. Xcode catalogs default to `"kind": "xcstrings"`. The JSON catalog
maps stable keys to English, optional translator context, and per-language translations.

```json
{
  "library.openDevice": {
    "en": "Open {device}",
    "comment": "Button that opens the selected device.",
    "translations": {
      "de": { "value": "{device} öffnen", "state": "translated" }
    }
  }
}
```

Keep each named placeholder, including repeated occurrences. Order can vary by language.
Export, import, and check use the same glossary and review workflow as Xcode. Sync skips
JSON catalogs. Ship the catalog with the surface and fall back to `en` for a missing
translation. A destination that needs a different Xcode scheme (such as a standalone
watchOS app) can override the default scheme using `sync.destinationSchemes` with the
destination string as its key.
