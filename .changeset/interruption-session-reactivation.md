---
"client-sdk-swift": patch
---

Reapply the audio session configuration and reactivate the session when the audio engine restarts after an interruption on iOS, tvOS and visionOS, with automatic audio session configuration enabled. The engine restart only called `engineWillStart`, so the session observer never reasserted the category, mode or activation. A failed activation is logged and the engine restarts as before.
