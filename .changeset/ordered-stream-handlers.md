---
"client-sdk-swift": patch
---

Text and byte stream handlers now receive back-to-back streams on a topic in the order they were sent. The handler for the next stream runs after the handler for the earlier one returns.
