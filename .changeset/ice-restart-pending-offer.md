---
"client-sdk-swift": patch
---

A resume no longer fails when the publisher's last offer was never answered. The ICE restart returned to `stable` by re-applying the previous answer, which WebRTC rejects ("The order of m-lines in answer doesn't match order in offer") when that offer added a section, such as a track published just before the connection dropped. Every resume attempt then failed the same way. The restart offer is now made over the unanswered offer, keeping the sections and MIDs it assigned, so it fits whether or not the server applied that offer.
