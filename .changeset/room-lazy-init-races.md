---
"client-sdk-swift": patch
---

Fix data races where two threads could create Room's local participant, data channels or pre-connect audio buffer at the same time, which could drop data channel callbacks or leave the room with two local participants.
