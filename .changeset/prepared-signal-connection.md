---
"client-sdk-swift": patch
---

prepareConnection now opens the network connection that the next connect to the same server uses for its signal connection, so that connect skips the TCP and TLS handshakes. It throws `LiveKitError(.cancelled)` when the calling task is cancelled, at entry or, with LiveKit Cloud and a token, after the region lookup.
