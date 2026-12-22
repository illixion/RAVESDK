---
paths:
  - "Sources/RAVELLM/**"
  - "Tests/RAVELLMTests/**"
---

# RAVELLM

| Target | Purpose |
|---|---|
| `RAVELLM` | A language model as the apps use one: `RAVEChatModel` (messages in, text out, JSON schema, streaming) and `RAVEOllama` behind it (`Host: localhost` for `tailscale serve`). Foundation only. PCC or the on-device model become further implementations; `RAVEBrowser`'s `RAVEChatPageModel` runs the page agent on any of them |
