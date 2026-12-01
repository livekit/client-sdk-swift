---
"client-sdk-swift": patch
---

Fix static screen shares appearing blank for subscribers who join after the last captured frame. All screen share capturers now resend the last frame once per second, including broadcast, in-app, and buffer capture.
