---
"client-sdk-swift": minor
---

Default to a single peer connection, so the publisher offer rides with the JOIN request. After a fallback to the legacy path, keep it for the rest of the session, including resume and full reconnect. A new `connect` probes `/rtc/v1` again.
