---
"client-sdk-swift": patch
---

Start a `Session`'s connection alongside microphone capture and credential fetching, so waiting for the microphone permission no longer delays joining the room. Startup failures, including a publication failure after joining, now disconnect the room and stop Session-owned capture before a retry. Pre-connect audio buffering starts when capture becomes available and can therefore begin after the room connects; audio from before capture exists still cannot be buffered.
