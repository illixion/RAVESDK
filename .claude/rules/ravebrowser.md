---
paths:
  - "Sources/RAVEBrowser/**"
  - "Tests/RAVEBrowserTests/**"
  - "Sources/RAVEBrowserLab/**"
---

# RAVEBrowser

| Target | Purpose |
|---|---|
| `RAVEBrowser` | The browser tab core lifted from Raven: `RAVEBrowserTab` (owns its `WKWebView`, the WebKit quirk handling, hibernation), the `RAVEPageFeature` seam, `RAVETabHibernation`, `RAVEBrowserProfile`, `RAVEAddressInput`, and the opt-in call layer (`RAVECallFeatures`: identity, keyboard guard, WebRTC recovery, `RAVECameraProxy`). Plus a tool surface over a web view for a language model: navigate, read (bundled Readability), numbered elements, marked snapshots, click/type/keys/hover/drag/select/check/upload/scroll/find/wait, dismiss overlays, tiered JavaScript (`RAVEScriptPolicy`), real input on the Mac (`RAVENativeInput`, `RAVEBackgroundWindow`); built-in passkeys (`RAVEPasskeyFeature`: a `navigator.credentials` page script, a Secure Enclave key per passkey, rpId checked against the bundled Public Suffix List in `RAVEPasskeyRelyingParty`); `RAVEWebViewHost` (show and pause an app-owned web view); `RAVEPageAgent` (the model-driven loop); `RAVEBrowserLab` is its Mac bench |

### RAVEBrowser — a model uses pages the way Chrome MCP does, with nothing per site

`RAVEPageDriver` borrows a `WKWebView` and claims nothing on it — no navigation or UI
delegate, no user scripts — so it can sit on top of any host's view (spatial-ai-character's
`ScreenPanel`, Raven's assistant over its tabs). The rules that keep it site-agnostic and safe:

- **Everything runs in its own `WKContentWorld`.** The page can't see or redefine the
  helpers, and element refs live in that world's global, so a navigation (fresh document,
  fresh global) makes an old ref throw `stale ref N` rather than hit something else.
- **Running the caller's JavaScript is tiered, and the app decides** (`RAVEScriptPolicy`,
  fixed when it makes the driver, default `never`). Page text reaches the model, and a model
  talked into running script can do anything the page can, so: `never` for
  spatial-ai-character (unattended ambient browsing), `ask` for Raven's assistant
  (`RAVEScriptSessionConsent`: asked once per chat), `always` for Raven for Mac's agent
  harness. `evaluate` runs in the page world; JavaScriptCore parses the source first to tell an
  expression from statements, so nothing runs twice. An agent is offered the action only when
  the policy allows it.
- **Refs, not coordinates.** `elements()` numbers what is visible *and not covered* (it
  hit-tests each centre, walking open shadow roots), `snapshot(marks:)` draws those numbers
  in Core Graphics — never into the page, so nothing flashes on the user's screen — and a
  vision model answers "click 12". `click(x:y:)` exists only as a fallback.
- **Input is real on the Mac, synthetic elsewhere.** A macOS web view in a window gets
  `NSEvent`s straight to its responder methods (`RAVENativeInput`): clicks, keys and
  `insertText` arrive `isTrusted`, measured in the tests, also in a background window that
  is not key. Two exceptions, both measured or forced: WebKit ignores a pointer *move* into a
  window that is not key, so hover checks the page saw it and falls back (with a `note`); and a
  right click or a press on a `<select>` is always synthetic, because AppKit answers both
  with a menu it tracks modally on the main thread. visionOS and iOS have no public way to
  inject a touch, so there typing goes through the prototype's `value` setter (React-style
  inputs notice) and events are `isTrusted == false`. Each action reports `via`.
- **Mac windows for pages never take focus** (`RAVEBackgroundWindow`): an accessory process
  (Oneiros's harness mode), the window ordered behind everything, and WebKit's occlusion check
  off for the view (SPI, guarded) so a covered page still renders. The tests and
  `RAVEBrowserLab` run this way; `--watch` puts the Lab's window in front, still never key.
- **New-window links are followed in place**, because a web view with no UI delegate
  silently drops them.
- **Iframes, cross-origin included, through `RAVEPageFrames`** (every `RAVEBrowserTab` has
  one: `tab.frames`, and `tab.driver(scripting:)` wires it in). Each frame announces its
  `WKFrameInfo` from the driver's isolated world — WebKit offers no public frame list — so
  `elements` numbers what is inside iframes after the page's own (`inFrame` names the host),
  moved into the page's viewport, and every ref action runs in its frame; a real click in an
  iframe is trusted like any other. Placement matches a frame to its parent's iframe by
  `src`; an unmatched frame is listed only for `scope: page` and pressed synthetically.
- **`RAVEPageSupport` is for agent tabs only**: console, exceptions, `fetch`/XHR/resource
  timing, dialogs answered without UI (OK for alerts, Cancel otherwise unless
  `answerNextDialog`, once), downloads to a folder, file choosers from staged files, and an
  event list an action's result can quote. It wraps `console`/`fetch` in the page world, where
  a page can see them, so "off means absent" for people's tabs. An opaque-origin document
  (`loadHTMLString` with no base URL) reports its own errors as "Script error.".
- **`RAVEBrowserTab` answers what WebKit asks**: dialogs, downloads, file choosers (Mac),
  responses and new windows go first to features conforming to `RAVEPageEventHandler`, in
  order; then the Mac shows a sheet on the tab's window, elsewhere WebKit's no-delegate
  default stands. Downloads happen only with `downloadDirectory` or a handler, so an app that
  sets neither behaves as before. The delegate methods are pinned by a `responds(to:)` test.
- **`read()` is Mozilla's Readability** (`Resources/Readability.js`, Apache 2.0, v0.6.0 —
  Safari's Reader has no API). It reads a *copy* of the DOM, so overlays don't matter to it;
  `dismissOverlays()` is the heuristic for when the page itself has to be usable.

`swift test` runs the scripts against a real `WKWebView` on macOS (local fixtures, no
network). The driver needs WebKit, so tvOS gets the model types only.

**`RAVEPageAgent` is the loop, and every consumer runs the same one.** A model reaches a
goal one action at a time (click, type, scroll, find, read, back, navigate, done) through
the driver; the instructions, the step's JSON schema and the turn format live here, and the
consumer supplies only a `RAVEPageAgentModel` (Ollama, the on-device model, anything). Turns
are **self-contained and bounded**: the current page (outline, optional marked snapshot),
one line per earlier step, and the previous result. That is the fix for the first version,
which re-sent the whole conversation each turn and grew a 12B model's step time from 6 s to
50 s within one task. Also load-bearing: `read` continues where the last read stopped
("part 2 of 9"), because re-reading from the top never reaches what is further down and a
small model will keep trying; an action that changed nothing is said so; the same step with
the same result three times ends the run; and a ref whose element a feed re-rendered is found
again by role and link (`R.meta`) instead of failing.

**`RAVEPageAgent` offers `script` only when the driver's policy allows it** (the turn's
`actions` drive both the instructions and the step schema), and stops offering it for the run
once the person declines, so a small model never loops on a tool it cannot have.

**`RAVEBrowserTools` is the catalog every host serves** (decided 2026-10-20): the page tools
as DebugTrace `DebugEndpoint`s, so validation, did-you-mean, the envelope, hints and MCP
(images as image content) come from DebugTrace's registry rather than another copy of them.
A host passes what differs: a name prefix (spatial-ai-character's `web…`; none for Raven for
Mac's harness), the context parameters every tool takes to find its page (`tab`; `page` and
`wake`), a `resolve` from arguments to `Target(driver, support)`, and whether `evaluate` and
`upload` are offered. An action's reply carries `events` (dialogs, downloads, new windows,
console errors) when the target has `RAVEPageSupport`. `tabEndpoints(host:)` adds tab tools
over a `TabHost` (`tabs`, `tabOpen` with a `throwaway` profile, `tabClose`, `tabSelect`,
`resize`).

**`RAVEBrowserLab` measures that loop on the Mac**, no headset: `swift run RAVEBrowserLab
--model gemma3:12b [--task id] [--text-only] [--watch] --verbose`. The page runs in a real
window — WebKit treats a page in no window as hidden and stops rendering it, the same fact
the pause relies on — kept behind everything unless `--watch`, and success is judged from
the URL a task ends on, not from what the model says. Fixed tasks on Wikipedia and Reddit; `--list` names them.

**The tab core and the seam** (decided 2026-09-28, built 2026-10-17 by splitting Raven's
`BrowserTab`). Three apps want a web view, and each wants a different shell around it: Raven is
the full browser, spatial-ai-character has a screen in the room and a call window, Longwave
plans web panels pinned to the hand. So this target holds the web view **with nothing
spatial**, and nothing unique to a site:

- **`RAVEBrowserTab`** owns its `WKWebView` for its whole life and handles what every
  WebKit app runs into: KVO on url/title/back/forward/progress (same-document navigations
  fire no delegate callback), reload-when-visible after a content-process death (owed, not
  done, while hidden), the Safari UA tail and `.desktop` mode, hibernation and lazy restore
  (about:blank before release, never `stopLoading()` after it), capture state, media
  permission (`.prompt` unless the app answers). Its header carries Raven's measurements;
  read it before changing any of that. Shown through `RAVEWebViewHost`.
- **Browser-app hooks are opt-in**, so other consumers behave as before. `identity: .platform`
  (default `.desktop`) gives the device's own Safari user agent and content mode, with
  `prefersDesktopSite` per tab. `externalURLHandler` gets non-web schemes, `credentialPrompt`
  answers HTTP authentication, `onOpenPopup` returns a real child web view (so `window.opener`
  works; build it with `adopting:`), `onCloseRequested` is `window.close()`, and iOS
  `linkContextMenu` replaces WebKit's link menu.
- **`RAVEPageFeature`** is the seam. A tab's features install their scripts and handlers
  once, at birth, on the tab's one `WKUserContentController`, **in the order the app lists
  them**: that order is the script order, and the scripts that wrap `getUserMedia` chain in
  it. They get `attach(to:)` per web view, `pageWillNavigate()` at navigation and
  hibernation, may block hibernation with a reason, and `close()`.
- **`RAVETabHibernation`** (opt-in per tab, `hibernation: .shared`; only for an app that
  reports `setVisible`), **`RAVEBrowserProfile`** (the data-store half of a profile; the
  default id is persisted by apps and fixed), **`RAVEAddressInput`** (the address bar's
  security boundary; the search template is the app's).
- **The call layer**, opt-in features (decided 2026-10-17, when spatial-ai-character needed a
  Meet call inside its own app, since an open immersive space hides other apps' windows):
  `RAVEPlatformIdentityScript`, `RAVEKeyboardSuppressionScript`, `RAVEWebRTCRecoveryScript`
  and `RAVECameraProxy`, in that order (`RAVECallFeatures.make`). The reporting scripts post
  to a handler the app names; `RAVEPageReports` logs them for an app with no diagnostics.
  The `__raven…` page globals and the `ravenReplay` handler keep Raven's names on purpose:
  the app's other scripts and the moved tests key on them.

**`RAVECameraProxy` paints a page's camera from a `RAVECameraFeed`.** Three modes: the
Persona (device-exclusive, retries, and every failure falls back to WebKit's camera), the
avatar (fails closed: an offline card on the same track and a resubscribe every 2 s, never
the real camera), and **`.virtualDevice`**, which never asks WebKit for a camera at all. A
combined request sends WebKit the audio half only, and the page sees a device that exists
only in the script: listed by `enumerateDevices` (stable id, before and after permission, in
place of the real camera entries), `granted` by `permissions.query`, and named the same by
`getSettings`/`getCapabilities`/`getConstraints`/`label`, whatever `deviceId` the page asks
for. Meet rejects a track whose `deviceId` matches nothing in its device list (measured on a
synthesized microphone in Raven), which is why all of it has to agree. The relay is tuned
for lip sync (3 in flight, keyframe on drop, `callAsyncJavaScript` arguments). Raven's
instant replay rides on it through the extension point: `RAVECameraProxyTap` sees every
unit, configuration and feed start/stop, and `beginSubstitution`/`sendSubstitute`/
`endSubstitution` replace what the page receives. `RAVECameraProxyFailClosedTests` drives
the real script in JavaScriptCore, all three modes.

Still planned here, not built: **transparent pages** (a non-opaque view plus a page feature
that clears the page's own background, for overlays) and the **pausing** container below.

**Not here:** Raven's ad blocker (its filter-list converter, AdGuard's SafariConverterLib, is
GPL-3.0 and would carry GPL into every app linking this target), the native player, call
audio (EQ, leveler, relocation), camera replay, screen share and the broadcast extension,
page diagnostics, or anything else written for particular websites. Those stay Raven's,
attached through the seam. The panel that shows a page in the room is **not** here either.
It is RAVEEngine's `RAVEPanel`, content-agnostic, and the app puts a browser view into it;
neither package imports the other. Raven's UI shell (tab strip, toolbar, window model) has
not moved; it is still optional.

**Pausing: WebKit will not do it for us** (measured on the AVP, 2026-09-28, a page counting
its own `requestAnimationFrame` calls and 100 ms timer ticks). A page in a RealityKit
attachment runs at the full ~120 animation frames/s and reports `visibilityState ==
"visible"` while the screen is 2 m behind the user, while its entity is `isEnabled = false`,
and even after the entity is removed from the scene. `isHidden = true` on the `WKWebView`
changes nothing either. **Taking the web view out of its superview** is what WebKit honours:
animation frames drop to 0/s, timers throttle to ~0.4/s, the page gets a real
`visibilitychange` to hidden (which video and chat sites act on), and the page's JS can still
be read. Putting it back resumes at once (~130 frames in the next half second) and it draws
normally. So the pause API will be a container view this target owns: the representable
returns the container, pausing moves the `WKWebView` out of it and back, and SwiftUI never
sees a change. It also calls `setAllMediaPlaybackSuspended`, since whether a hidden page's
media keeps playing is not measured yet. Deciding *when* nobody can see the page is the
panel's job, not this target's.
