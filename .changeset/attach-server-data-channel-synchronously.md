---
"client-sdk-swift": patch
---

Fix the first messages on a server-opened data channel being dropped when they arrive before the channel's delegate is set (two-peer-connection mode).
