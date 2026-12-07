---
"client-sdk-swift": patch
---

Fix a `Session` whose microphone capture finishes before its credentials reporting itself as disconnected while it is still joining, which could dismiss a connecting or listening UI mid-startup.
