---
"client-sdk-swift": patch
---

Fix data races in DeviceManager, AudioManager and CameraCapturer, where two threads could create the same internal object. This could crash at startup, or stop camera frames and audio processing callbacks.
