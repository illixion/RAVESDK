---
paths:
  - "Sources/RAVELauncher/**"
  - "Tests/RAVELauncherTests/**"
---

# RAVELauncher

| Target | Purpose |
|---|---|
| `RAVELauncher` | A launcher screen: `RAVELauncherView` lays out `RAVELauncherSection`s of `RAVELauncherItem` tiles whose `RAVELauncherAction`s the app defines (open by URL through `.open(_:name:)`, a menu of choices, anything async that returns a status line). Plus the shortcuts other apps ask to pin: `RAVELauncherShortcutRequest` (parse and build `<scheme>://launcher-shortcut?…`, bounded, an icon required), `RAVELauncherShortcutStore` (UserDefaults JSON + icon files, observable), `RAVELauncherShortcutRequestView` (the approve sheet) and `RAVELaunchLinkEditor`. Lifted from Apparition's visionOS Home tab; the super-app host is meant to be its second consumer. Builds on every declared platform |

### RAVELauncher — the screen is shared, what a tile does is not

Lifted from Apparition's visionOS Home tab (2026-11-05) because a second launcher is planned:
a host app that runs Longwave, Hypnos and spatial-ai-character as modules in one process so they
share one immersive space (`~/Memory/Projects/project/super-app-module-host-scoping.md`). The
two disagree on everything a tile *does*. Apparition opens installed apps by URL and starts JIT
sessions; the host opens a module in its own process. So a tile is just buttons:
`RAVELauncherAction.perform` is async, gets a `RAVELauncherContext` (its `open` is SwiftUI's
`openURL`, so the screen builds on macOS and tvOS too), and returns the status line to show.

Things that look arbitrary and aren't:

- **The shortcut JSON is Apparition's** (`launcher.shortcuts.v1`, field names, `Date` as the
  default `JSONEncoder` double, icons as `<uuid>.img` files beside the list). Apparition passes its
  old key and folder; a test decodes a stored blob. Rename nothing.
- **A request must carry an icon** (https `icon` or `icon-data` ≤ 128 KB, ≤ 1024 px). A bare
  letter tile is indistinguishable from another app's, and the owner is only a claim: a custom URL
  can't authenticate its sender, so the sheet says "this request says it will open with …" and
  shows the destination behind a wrapper link (`raven://open?url=…`).
- **A target may not use the launcher's own scheme**, so a shortcut can't drive the launcher
  (Apparition's JIT launch). The link editor doesn't forbid it: the person typing it is the owner.
- **No cross-app scene activation exists.** Apparition's spike found `activateSceneSession`
  addresses only the caller's own scenes; a tile reaches another app's main window only through a
  URL that app routes itself (`docs/LAUNCHERS_PLAN.md` in Apparition).
