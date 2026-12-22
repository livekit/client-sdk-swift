---
"client-sdk-swift": patch
---

Reapply the audio session configuration and reactivate the session in `AudioSessionEngineObserver` when the audio engine restarts after an interruption in `.automatic` mode.
