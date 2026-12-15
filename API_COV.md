# Swift API coverage over the native room backend

## Local Room/media integration

This SDK uses the host-transport package from the [Rust media branch](https://github.com/livekit/rust-sdks/tree/blaze/swift-to-rust-media) at [595ebe4d](https://github.com/livekit/rust-sdks/commit/595ebe4d527e1e84f947e548d05308d1c2c0c58c). It extends the Room boundary at `955b6818` with the capture and frame-delivery APIs used by the Swift SDK. [Local build](#local-build) explains how to generate matching Swift bindings and an XCFramework.

The SDK edits the value returned by `defaultRoomOptions()`. Local publishing
returns the core participant/publication association. Remote controls, frame
subscriptions and statistics use the association from the connect state or from a room event.
The Rust layer owns capture sources and decoded streams. Swift keeps its public
Room, participant, track, renderer and delegate APIs.

## Historical checkpoints

**Review update:** independent reviews approve Rust `6bda549` and Swift
`a7913381` within the tested scope. Automatic microphone activation on receive
is removed. Safe receive-only speaker output remains a core-API gap.
An explicitly created microphone anywhere in the process can still mix physical
input into later PCM tracks, including tracks in other rooms. This core limitation
prevents claiming isolated PCM input. The reviewed macOS privacy guard covers
receive-first followed by PCM without an explicit microphone, not all capture paths.

Checkpoint: production Room integration against Rust
`08da67f24b3c46219320f29d3415e1114a80e9dc` (safe `6bda549` plus DTMF, subscription
permission and video quality controls; packaging-only head `d03e2063`).
Package: a local `livekit-ffi-xcframework` build of that revision (see "Local build"),
archive SHA-256 `c9b559931a7a22255710ff3490f4329a77bfcb363f1dc4cfcd8beae4139699ce`.
Verified macOS arm64 binary SHA-256:
`bc6c8fef9fa3b6c6811ef0515051309437ba3766ec6e1f8ceb2c04a90a3f779b`.
Do not mix 6bda bindings or slices with this package: four room checksums changed.
Automatic PlatformAudio activation is removed; safe receive-only output remains
blocked on a capture-independent public core API. Matching device/simulator slices require iOS14 and the package manifest requires
macOS11. SDK declarations iOS13/macOS10.15 therefore remain incompatible: **these are
minor-release blockers**, not established support. No stand-ins or second Room engine.

**Conclusion:** production encrypted connection, microphone/synthetic PCM,
buffer-video capture and remote `VideoView` rendering work through Rust.
Original unchanged shared-key/statistics-enabled participant fixtures now pass.
**Drop-in/minor-version compatibility remains unestablished.** Camera capture
times out on both baseline and migration. The b3 receive-only output proof is
not accepted after the microphone-activation privacy finding above; safe output
needs a core API. Audible output and iOS runtime remain unverified.
Complete metadata/errors/options and the full Apple target matrix remain gaps.
Independent reviews passed for the frozen revisions above. The parent reran the
exact Rust snapshot with both pinned submodules: 52 room-API tests passed
(10 live tests ignored), and all 34 legacy core-modules tests passed.

`implemented` means working-backend/PoC behavior exercised by the evidence below,
not minor-version compatibility; `pending` means
native support still needs Swift integration/verification; `compile-only` means
the public declaration remains without equivalent native behavior; `blocked`
means the required native/core access is absent. Throwing unsupported activation
fails with LiveKitError; nonthrowing APIs cannot provide that failure contract.

## Local build

TODO: When a `livekit-ffi-xcframework` release ships the room API, replace the local
package in `Package.swift` with that release.

No published LiveKitFFI package has the room API. `Package.swift` reads the package
from `LIVEKIT_FFI_PACKAGE_PATH` when set, otherwise from `../livekit-ffi-xcframework`
relative to this package. This is a local package directory, not a published dependency.

To build for macOS arm64, start in a directory alongside your Swift SDK checkout. Use Xcode’s toolchain and the Rust checkout’s cargo-make task (pinned cargo-swift and UniFFI 0.31.1).

```sh
git clone --single-branch --branch blaze/swift-to-rust-media https://github.com/livekit/rust-sdks.git rust-sdks-media
cd rust-sdks-media
git checkout --detach 595ebe4d527e1e84f947e548d05308d1c2c0c58c
git submodule update --init --recursive
cd livekit-ffi
SPM_PLATFORMS=macos SPM_TARGET_FLAG='--target aarch64-apple-darwin' cargo make swift-room-host-package
export LIVEKIT_FFI_PACKAGE_PATH="$PWD/packages/swift/LiveKitFFI"
```

Build the Swift SDK from the same shell so SwiftPM sees `LIVEKIT_FFI_PACKAGE_PATH`. For Xcode launched from Finder, place or symlink that generated directory at `../livekit-ffi-xcframework` relative to the SDK checkout.

The generated package deliberately uses Swift 5; the consuming SDK supports
Swift 5 and Swift 6. Forcing Swift 6 onto the generated dependency exposes an
existing UniFFI 0.31.1 static-vtable concurrency diagnostic.

## Core-owned state observation

`FfiRoom`, `FfiParticipant`, `FfiTrackPublication`, and `FfiTrack` expose
`observation()`, which copies the current state. A `NativeStateWait` waits for a
newer state of one of them, for example `roomDidChange(room:since:)`; pass `nil`
for an immediate initial value and the last revision for a race-free wait. Its
`cancel()` ends only the waits that use that object. The internal generic
`NativeStateObservation` provides the corresponding `.states` async sequence:
each iterator keeps its own revision and each wait has its own cancellation.
Native cancellation remains deferred through the existing helper to avoid the
pinned UniFFI cancellation-handler deadlock.

State and events are different pulls. State returns the latest values and can
skip intermediate ones. The event stream (`FfiRoomEvents`) is the event receiver of the
Rust core: `next()` returns each event in order, and `nil` at the end. It has no item
or byte limit, and an event carries no revision.

Each snapshot owns its core values. Compare `.values` separately from revision;
live child handles are explicitly separate and have their own observations.
There is no atomic snapshot across objects. Revisions belong to one object
instance, may coalesce, and may advance without changing value content.
Removal publishes a terminal value before EOF; reconnect is not terminal and
unpublishing a local track leaves that reusable track alive.

WebRTC-owned enabled/codec properties remain live queries through the existing
Rust/UniFFI objects, outside snapshot revision and equality. Rust remains the
owner as WebRTC moves under Rust; future native notifications can extend that
boundary without introducing mobile ownership or a new Swift WebRTC dependency.
Existing dual-library compatibility is unchanged.

The v2 adapter reads coherent per-object values and observes room-only value
changes. After initial setup, that observation loop alone writes current room
identity/count/limit/time values; asynchronous event snapshots never apply a
copied RoomInfo. Metadata and recording values remain event-owned so every
ordered delegate transition is delivered. Membership/connection delegates, RPC,
data and media events come from the event stream: coalescing observation cannot
replace historical transitions.

## Host network transport

The current Swift source requires matching host-transport bindings and binary, including
`livekit_net.swift`, from Rust `20f8ae7fa746caf48bce8e7e808389f52b549860`.
The earlier artifact/checkpoint above records prior room validation, not this transport build.
Matching native macOS arm64, iOS device arm64 and iOS simulator arm64 packages are
validated in `/Users/blaze/livekit/research-v3/apple-host-validation/REPORT.txt`.
The combined Swift Release/library-evolution device and simulator builds pass at
iOS15 with Xcode27.2; native mobile slices declare iOS14 (macOS11 for macOS).
Xcode27.2 rejects the iOS14 Swift deployment target before compilation. This is
package/compile evidence, not a final app-link or device/simulator runtime proof.
Do not combine bindings or binaries from the older bundled-network package.

Module graph: `LiveKit → LiveKitTransport → LiveKitFFI`; transport otherwise uses
Foundation only and imports no LiveKit public models. Rust still owns signaling,
reconnection and WebRTC. The host artifact has no bundled HTTP/WebSocket/TLS fallback.

V2 registers the Foundation HTTP and WebSocket defaults once when its room driver is
created, or before token/prewarm networking. No new application connect step is needed.
Direct FFI consumers can use `import LiveKitTransport; LiveKitTransport.initialize()`
before networking. Custom transports must register **both** clients before v2 creates a room
or performs networking. Choose a single startup owner: Rust has two independent process-wide
first-wins slots, with no reset, overwrite, atomic pair registration, or identity query.
`initialize()` makes one registration attempt; it cannot prove that its clients won.
Registered clients retain no rooms. Requests and connections own their cleanup independently.

The socket fixture and separate-process registry tests are in `Tests/LiveKitTransportTests`.
Set `LIVEKIT_TRANSPORT_TEST_URL` and `LIVEKIT_TRANSPORT_TLS_URL` for socket tests.
Run `TransportRegistryTests` separately for each `LIVEKIT_TRANSPORT_REGISTRY_CASE`:
`roundtrip`, `pending-connect`, `foreign-timeout`, `ws-only`, `http-only`. Never run registry
scenarios by replacing clients in one process. Pending connect checks prompt return from
`connectRoom` with actual `FfiRoomError.Cancelled`. The v2
`Room.connect` façade still awaits native teardown in its preexisting catch path.

`FfiRoom` is the room of the Rust core. No room exists before the connection:
`connectRoom` returns the room, its events and the state at that moment, and a
`NativeStateWait` cancels a connect in progress. `shutdown()` asks the room to close and
returns at once. `closed()` waits for the end. The v2 `disconnect()` calls both and has
no time limit of its own. A room that Swift releases without `shutdown()` closes itself.
Foreign callback cancellation is bounded separately by Rust's signaling deadline.

Generated `FfiRoom` is usable with `LiveKitTransport` alone. For the integrated
package, edit the `defaultRoomOptions()` record for RTC and encryption settings.
Pass startup tracks to `connectRoom`. `defaultTrackPublishOptions()` supplies authoritative core defaults
for the complete generated core publishing record. Participant, publication, track
and data-track handles retain core objects; property reads are live and may be
newer than the ordered event carrying the handle. Every event comes after the
state that `connectRoom` returns.

The v2 NSObject surface uses composition. Its snapshots, option conversions and
SID validation belong to `Compatibility/`; the detached cancellation helper is
still required to avoid synchronous native cancellation in `onCancel`. Direct
UniFFI callers must supply valid core SID strings; malformed custom types fail
lifting before a command runs. Structured command errors remain unchanged.

Current-source validation and limitations are recorded in
`research-v3/core-type-boundary` in the parent workspace; earlier Apple evidence
in this document does not validate this migration.
