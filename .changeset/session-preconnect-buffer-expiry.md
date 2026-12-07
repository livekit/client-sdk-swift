---
"client-sdk-swift": patch
---

Fix a `Session` whose pre-connect audio buffer times out before the room finishes joining telling the agent to expect buffered audio that will never be sent.
