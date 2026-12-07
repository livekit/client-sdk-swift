---
"client-sdk-swift": patch
---

Fix a full reconnect that failed when the server has no `/rtc/v1` path. The room now falls back to the legacy `/rtc` path instead of disconnecting.
