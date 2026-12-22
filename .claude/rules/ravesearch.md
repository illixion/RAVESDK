---
paths:
  - "Sources/RAVESearch/**"
  - "Tests/RAVESearchTests/**"
---

# RAVESearch

| Target | Purpose |
|---|---|
| `RAVESearch` | Typo-tolerant, weighted search over a few text fields per item, in memory: `RAVEFuzzyIndex` (exact, prefix, one typo, substring, two typos; every query word must match; per-field weights; an inverted index, so tens of thousands of items search in milliseconds), `RAVEFuzzyOptions`, and `RAVEFuzzyText` (folding, HTML to text, highlighted excerpts). Lifted from Worldcast's episode search and Hypnos's music search. Foundation only, builds on Linux (excerpts lose their bold there). First consumer is Hypnos (music); Worldcast's own copy is pinned to its backend's JS and can adopt this one without a ranking change (`WorldcastParityTests` runs its fixtures through this index) once it can link RAVE |

### RAVESearch — one matcher, configured per corpus

Worldcast ranked episodes by title and description; Hypnos ranked a music library by name, artist and album. The
matcher was the same code twice, so it is here once and **what differs is configuration, not a fork**:

- **Weights** are per field, in the order of `RAVEFuzzyDocument.fields` (Worldcast `[3, 1]`, Hypnos `[3, 1.5, 1]`).
  A match scores its tier (0.3 to 1) times the weight of the best field it is in; the first field is the
  *primary* one (the title, the name).
- **`RAVEFuzzyOptions` defaults are Worldcast's**, because its ranking is pinned by parity tests against its backend's
  JS: no exact/prefix bonus, a +2 phrase bonus, no closed-up words. Hypnos turns on `primaryExactBonus` 6,
  `primaryPrefixBonus` 3 (typing a title, or its start, is what was meant) and `joinPrimaryWords` ("AC/DC" is also
  "acdc"). A new corpus picks its own; don't change a default to suit one.
- **`priority`** orders equal scores (lower first, then input order). Worldcast uses the negated date; Hypnos the kind
  (artist, album, song) and then name length.
- The ID type is a generic parameter, so a hit carries whatever the app keys items by.
- Candidates come from an inverted word → items list, so cost follows the matched vocabulary, not total text. Measured
  -O, 57k songs: ~0.4 s to build, 40–60 ms a search.
- `RAVEFuzzyText.snippet` highlights what `searchWithMatches` matched. On Linux Foundation has no
  `inlinePresentationIntent`, so the excerpt is the same without the bold.
- It is an in-memory index. Building from a server and saving it between launches is the app's job (Hypnos's
  `MusicSearchStore`); the index is cheap enough to rebuild from the saved names at launch.
