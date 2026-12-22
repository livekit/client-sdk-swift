---
"client-sdk-swift": patch
---

Fix overlapping camera switches leaving `CameraCapturer` unable to switch or restart again. Overlapping switches now run in order. When its turn begins, each one chooses the opposite of the current position.
