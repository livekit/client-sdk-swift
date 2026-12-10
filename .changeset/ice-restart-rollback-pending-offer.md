---
"client-sdk-swift": patch
---

A resume no longer fails when the publisher's last offer was never answered. The ICE restart rolled back to `stable` by re-applying the previous answer, which WebRTC rejects ("The order of m-lines in answer doesn't match order in offer") when that offer added a section, such as a track published just before the connection dropped. Every resume attempt then failed the same way. The restart now rolls the pending offer back instead. A video track the rolled-back offer added keeps its degradation preference and FlexFEC protection.
