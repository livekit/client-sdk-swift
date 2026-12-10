---
"client-sdk-swift": patch
---

Keep RPC and incoming stream handler errors, queued signaling, audio mix write and reconnect attempt diagnostics in the application logger and export only the error type and code for the latter two, preserve newer subscription telemetry across delayed unsubscribe callbacks, and validate reconnect retries and injected memory pressure transitions independently of host pressure in collector tests.
