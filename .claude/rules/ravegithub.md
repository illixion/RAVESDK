---
paths:
  - "Sources/RAVEGitHub/**"
  - "Tests/RAVEGitHubTests/**"
---

# RAVEGitHub

| Target | Purpose |
|---|---|
| `RAVEGitHub` | GitHub sign-in without a browser redirect, a server or a secret (extracted from Longwave 2026-12-04, Apparition the second consumer). `GitHubDeviceFlow` (`requestCode(client:)` then `pollForToken(_:)`: show the person a short code, they approve it at github.com/login/device; honours `authorization_pending` and `slow_down`; `pause` is injectable for tests), `GitHubDeviceFlow.Client` (the public client id and scope: `.copilotCLI` is what Longwave has always used, `.readPrivateRepositories()` is `repo` alone; **the borrowed Copilot CLI id makes the approval screen say "GitHub Copilot CLI"**, so an app that is public should register its own OAuth app with device flow on), `GitHubTokenStore` (one Keychain slot per service, `AfterFirstUnlockThisDeviceOnly`), and `GitHubRedirectPolicy` (a private release asset redirects from `api.github.com` to a signed storage URL that has no use for the token; kept off it as least privilege, not because it was seen to fail: a request that kept it still downloaded on 2026-12-04, and the reported S3 HTTP 400 was not reproduced): `sanitized(_:)` keeps the token on `api.github.com`/`github.com` over https and nowhere else). Links only `DebugLog`. **Longwave still carries its own copy** (`Shared/Agents/GitHubDeviceFlow.swift`) until it links this target; moving it needs the package reference added to its Xcode project and a build of all three platforms. |
