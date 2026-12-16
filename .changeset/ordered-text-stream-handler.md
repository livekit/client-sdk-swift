---
"client-sdk-swift": minor
---

Add `Room.registerTextStreamHandler(for:ordered:onNewStream:)`. With `ordered: true`, a stream that opens after an earlier stream on the same topic has closed waits for the earlier handler to return, so streams sent one after another are processed in the order they arrived
