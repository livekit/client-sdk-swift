---
"client-sdk-swift": patch
---

prepareConnection now opens the network connection that the next connect to the same server uses for its signal connection, so that connect skips the TCP and TLS handshakes.
