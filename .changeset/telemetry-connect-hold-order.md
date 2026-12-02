---
"client-sdk-swift": patch
---

Open the telemetry connect span before a Room gives telemetry its URL and token, so no cached upload starts during connection setup. Document what the telemetry opt-out waits for.
