---
"client-sdk-swift": patch
---

Fix a crash in `MixerEngineObserver.capture(appAudio:)` and remote `SoundPlayer` playback when audio buffers arrive after an `AVAudioEngine` release and recreation before input nodes are reconnected.
