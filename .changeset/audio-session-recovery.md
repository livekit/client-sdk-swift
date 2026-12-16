---
"client-sdk-swift": minor
---

Add `AudioSessionManagementMode` (`.automatic`, `.externalCallSystem`, `.manual`) on `AudioSessionEngineObserver`, preserve audio session activation across media services reset rebuilds, and expose `AudioManager.mediaServicesResetRecovery`, `AudioManager.interruptionRecovery`, and `AudioManager.recoverAudioEngine()`.
