---
"client-sdk-swift": patch
---

Fix overlapping camera switches leaving `CameraCapturer` unable to switch or restart again. Each `switchCameraPosition()` call now flips the camera once.
