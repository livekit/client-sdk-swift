---
"client-sdk-swift": patch
---

Start the microphone alongside the connection. `withPreConnectAudio` runs its operation while capture starts, so joining no longer waits for microphone permission, and recording can begin after the room joins. With `ConnectOptions.enableMicrophone`, the audio engine starts once the room is connected, so a slow engine start no longer delays joining or the connection. `Room.connect` still returns after the microphone is published. If capture or publication fails, it throws and the room disconnects. A disconnect while capture is starting publishes nothing. `Session` uses the same path, so a microphone failure without pre-connect audio now also ends the session's connection, and the agent reports buffering only once recording has started.
