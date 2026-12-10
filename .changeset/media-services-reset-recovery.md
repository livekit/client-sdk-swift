---
"client-sdk-swift": patch
---

Recover audio after a media services reset on iOS, tvOS and visionOS. With automatic audio session configuration, the SDK reconfigures and reactivates the audio session and rebuilds the audio engine, keeping the engine availability the app set. Previously audio stayed dead for the rest of the session. Apps that disable automatic configuration get `AudioSessionEvent.mediaServicesWereReset` and recover themselves.
