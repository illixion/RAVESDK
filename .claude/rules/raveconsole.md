---
paths:
  - "Sources/RAVEConsole/**"
  - "Tests/RAVEConsoleTests/**"
---

# RAVEConsole

| Target | Purpose |
|---|---|
| `RAVEConsole` | On-device log viewer over DebugTrace's log buffer, plus a GPU/process/thermal memory monitor |

### RAVEConsole — separate from RAVEUI on purpose

Two of the five consuming apps want a log viewer and have **no tab bar at all** to hang one
off (Spatialcraft; Lambda renders through CompositorServices). Hence a
separate target rather than a corner of `RAVEUI`.

**The console tails DebugTrace's `DebugLogBuffer`, not `OSLogStore`.** Every RAVE target
that logs, and every app, logs through `DebugLogger`, a drop-in for `os.Logger` with the same
methods and `privacy:` spelling. It keeps each line in an in-memory ring and forwards it to
the unified log. Don't go back to `OSLogStore` for the live view, for two reasons measured
on 2026-09-29:
- Every read makes `logd` scan the whole system archive (~1.9 s flat on macOS 27, charged to
  `logd`). A 1 s poll slowed visionOS apps to a crawl.
- The OS keeps no `.debug` lines and drops `.info` ones within minutes, so a console opened
  late showed almost nothing.

Lines from code still on plain `os.Logger` (Apple frameworks, anything unmigrated) don't
appear in the console. Debug traces carry them in `system-log.txt`, in development builds.

- **Polling is reference-counted.** `addViewer()`/`removeViewer()` gate the twice-a-second
  pull from the buffer. The store's copy is released when the last viewer leaves; the shared
  buffer is not, because traces read it.
- **The screen and the clipboard differ.** Rows show `message` (private values in full in
  development mode). Copy exports `exportMessage` (private values withheld, redactor
  applied), because a clipboard usually ends up in an LLM chat.

The toolbar carries DebugTrace's `DebugTraceButton`. `RAVEConsole` links the whole DebugTrace
product (it reads `DebugLogBuffer` and the redactor, and hosts `DebugTraceUI`), and so does
`RAVEBrowser` (its tool surface is a set of `DebugEndpoint`s). **The other logging targets
(`RAVENet`, `RAVEMedia`, `RAVECamera`, `RAVESpatialAudio`, `RAVEFilm`, `RAVEDeviceSetup`,
`RAVEConsent`, `RAVECompanion`, `RAVEGitHub`) link only DebugTrace's `DebugLog` product**: `DebugLogger`, the privacy labels
and the sink hub, with no dependencies. Their lines reach the in-app console and traces
because the app links DebugTrace, which adds its sinks to the same hub; a new target that
only logs does the same, and one that needs `DebugSurface`, the redactor or the UI links
`DebugTrace`. This is why `RAVEConsent` is not weighed down by the trace builder. Neither
product links a RAVE package, so this adds no cycle.

**`RAVESystemMonitor`/`RAVESystemMonitorView` are Spatial Stash's GPU memory monitor,
generalised.** That app built it to compare lossy against lossless texture storage — a
question only `MTLDevice.currentAllocatedSize` answers — and it lived there as an
app-specific window. It moved here, not into Engine's `RAVEDiagnostics` (which stays
scoped to frame timing), because "how much memory does this feature actually cost" is a
question every app with a log viewer eventually asks, and every app that wants this
already links `RAVEConsole`. `RAVESystemReading` adds two facts the original monitor did
not read: `physicalMemory` (so a gauge is sized to what is actually installed rather than
a hardcoded per-model constant) and `thermalState` (so a decode/encode-heavy feature that
looks like a memory problem is not mistaken for one when it is actually throttling). Raven
is the first consumer without its own Metal renderer to hand over — it passes a fresh
`MTLCreateSystemDefaultDevice()` rather than nil, since on a single-GPU platform that still
reads the same process-wide allocation everything else is charged against.

`RAVESystemMonitorScreen` takes `onPopOut` as well as `onClose`, in that order, so it is
called exactly like `RAVEConsoleScreen`: a tab passes `onPopOut`, the pop-out window
passes neither, a section switcher passes `onClose`. Spatial Home added it — it had bound
a pop-out action to `onClose` and got a button labelled "Close" that opened a window. A
monitor is most useful *beside* the thing it measures, so the pop-out belongs here as much
as it does on the console.
