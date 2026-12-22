# Swift API coverage over the native room backend

## Local Room/media integration

This SDK uses the host-transport package from the [Rust media branch](https://github.com/livekit/rust-sdks/tree/blaze/swift-to-rust-media) at [def11e2d](https://github.com/livekit/rust-sdks/commit/def11e2dc48305e4f9f51593bee70325877ad866). It has the Room boundary of rust-sdks #1739 at `0a724360`, and adds the capture and frame-delivery APIs that the Swift SDK uses. [Local build](#local-build) explains how to generate matching Swift bindings and an XCFramework.

The SDK edits the value returned by `defaultRoomOptions()` and inherits the Rust defaults
for continual ICE gathering and SCTP SNAP. Local publishing,
remote controls, frame subscriptions and statistics use the generated
`LiveKitFFI.TrackPublication` directly. Each v2 publication holds its core
publication and a weak reference to its v2 participant. Regenerate the bindings
with the library. Data events carry the packet's encryption type. RPC events carry the
method and request data by value. The driver uses the single-use `RpcReply` handle
to return the application result.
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

The FlexFEC API (`FECProtection`, `VideoPublishOptions.fecProtection`,
`RemoteTrackPublication.set(fecProtection:)` and `LiveKitSDK.setFlexFECEnabled`) is
`compile-only`. A value other than `FECProtection.disabled` throws `LiveKitError`.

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
git checkout --detach def11e2dc48305e4f9f51593bee70325877ad866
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

`LiveKitFFI.Room`, `LiveKitFFI.Participant`, `LiveKitFFI.TrackPublication` and
`LiveKitFFI.Track` are the objects of the Rust core. The bindings use plain names, so Swift
code writes the module name where a v2 type has the same name. A getter returns the current values as a core record: `info()` on the room and
on a participant, `values()` on a publication and on a track. `observe()` returns
`Changes`, the wait for the changes of one object. It holds no value:

```swift
let changes = participant.observe()
while await changes.next() { apply(participant.info()) }
```

`next()` returns `true` when the object changed after the last call of this reader. The
first call returns at once. Changes between two calls are one result. The end of the object
is one last change, and then `next()` returns `false`. `cancel()` ends only its reader. Each
iterator of the internal `LiveKitFFI.Room.states` sequence has its own reader.
Native cancellation remains deferred through the existing helper to avoid the
pinned UniFFI cancellation-handler deadlock.

State and events are different pulls. State returns the latest values and can
skip intermediate ones. The event stream (`RoomEvents`) is the event receiver of the
Rust core: `next()` returns each event in order, and `nil` at the end. It has no item
or byte limit.

Each record owns its values. A publication and its track are separate objects: read the
track with `currentTrack()`.
`Room.connect` façade still awaits native teardown in its preexisting catch path.

`LiveKitFFI.Room` is the room of the Rust core. No room exists before the connection:
`connectRoom` returns the room, its events, the local publications and each remote
participant paired with its initial publications. The v2 dictionaries hold the roster. After the join, the driver
routes events to the existing objects. A delayed aggregate update may refresh
capabilities or join time. It cannot insert a participant or replace queued name,
metadata, attribute, permission, quality or mute transitions. Speaker updates
visit current and previously active speakers. Room observations supply the SID,
creation time and counts, while delegates use ordered events. A `Cancellation` cancels a connect in progress.
If a join finishes during disconnect, the driver closes the result before reuse.
`shutdown()` asks the room to close and
returns at once. `closed()` waits for the end. The v2 `disconnect()` calls both and has
no time limit of its own. A room that Swift releases without `shutdown()` closes itself.
Foreign callback cancellation is bounded separately by Rust's signaling deadline.

The generated `LiveKitFFI.Room` is usable with `LiveKitTransport` alone. For the integrated
package, edit the `defaultRoomOptions()` record for RTC and encryption settings.
Pass startup tracks to `connectRoom`. `defaultTrackPublishOptions()` supplies authoritative core defaults
for the complete generated core publishing record. Participant, publication, track
and data-track handles retain core objects; property reads are live and may be
newer than the ordered event carrying the handle. Every event comes after the
membership that `connectRoom` returns.

The public NSObject entities store the fields used by v2 in one `StateSync` each.
The driver and synchronous v2 accessors share one session handle.
`Compatibility/` handles option conversion, SID validation and cancellation.
Direct UniFFI callers must supply valid core SID strings. Malformed custom types
fail lifting before a command runs.

The native backend still rejects disabling encryption after connect for
encrypted outgoing operations. A data track's encryption provider is selected
when Rust creates its manager. The two v1 RPC fallback tests also require a
client protocol option the native backend rejects.

Current-source validation and limitations are recorded in
`research-v3/core-type-boundary` in the parent workspace; earlier Apple evidence
in this document does not validate this migration.
