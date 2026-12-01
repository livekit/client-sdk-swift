---
"client-sdk-swift": minor
---

Report audio session interruptions and media services resets on iOS, tvOS and visionOS. `AudioManager.onAudioSessionEvent` delivers `AudioSessionEvent`, `AudioManager.isAudioSessionInterrupted` reports the interruption state, and `AudioEngineObserver` gains `audioSessionDidBeginInterruption(reason:)`, `audioSessionDidEndInterruption(shouldResume:)` and `audioSessionMediaServicesWereReset()`, with default implementations that forward to the next observer.
