# LiveKit Swift SDK

## Commands

Supported platforms: macOS (use for platform-agnostic code), macOS Catalyst, iOS, visionOS, tvOS.
Platform destinations: `macOS`, `macOS,variant=Mac Catalyst`, `iOS Simulator`, `visionOS Simulator`, `tvOS Simulator`.

```zsh
# Build
xcodebuild build -scheme LiveKit -destination 'platform=macOS'

# Run tests (requires local server, install via brew install livekit). Data track schema tests
# need participant data blobs, which --dev alone leaves off:
#   printf 'enable_participant_data_blob: true\n' > lk.yaml && livekit-server --dev --config lk.yaml
xcodebuild test -scheme LiveKit -only-testing LiveKitCoreTests -destination 'platform=macOS'

# Build benchmarks
cd Benchmarks && swiftly run +xcode swift build

# Run benchmarks (requires local server: livekit-server --dev)
cd Benchmarks && LK_BENCHMARK=1 swiftly run +xcode swift package --disable-sandbox benchmark

# List available simulators for platform-specific builds
xcrun simctl list devices
```

## Architecture

```
Sources/LiveKit/
├── Core/                  # Room and RTC factory
├── Compatibility/         # Removable LiveKitFFI.Room-to-v2 state/delegate/error adapters
├── Participant/           # LocalParticipant, RemoteParticipant
├── Track/                 # LocalAudioTrack, LocalVideoTrack, RemoteTrack, Capturers
├── TrackPublications/     # TrackPublication, LocalTrackPublication, RemoteTrackPublication
├── Audio/                 # AudioManager, AudioDeviceModule integration
├── Broadcast/             # Screen sharing via ReplayKit (iOS/macOS)
├── DataStream/            # Reliable/unreliable data channels, byte/text streams
├── E2EE/                  # End-to-end encryption
├── Agent/                 # AI agent integration (transcription, speech activity)
├── Token/                 # TokenSource implementations for auth
├── Types/                 # Public types, options, enums
├── Protocols/             # RoomDelegate, ParticipantDelegate, TrackDelegate, etc.
├── Support/
│   ├── Async/             # AsyncCompleter, AsyncTimer, AsyncSequence+Subscribe
│   ├── Sync/              # StateSync, Locks (thread-safe state management)
│   ├── Schedulers/        # SerialRunnerActor (ordered execution)
│   ├── Network/           # HTTP connection prewarm
│   └── Audio/Video/       # Audio converters, device management
├── SwiftUI/               # SwiftUIVideoView, LocalMedia
└── Views/                 # VideoView, SampleBufferVideoRenderer
```

Key components:

- `Room` - main entry point; manages connection state, participants, and tracks via `StateSync`
- `Participant` - base class for `LocalParticipant`/`RemoteParticipant`; holds track publications
- `NativeRoomDriver` - adapts the ordered events of the Rust core room (`LiveKitFFI.Room`) to v2 `Room` state and delegates; Rust owns signaling, peer connections, data and region failover
- `StateSync<T>` - thread-safe state container with `@dynamicMemberLookup`; triggers `onDidMutate` callbacks
- `MulticastDelegate<T>` - weak-reference delegate collection for event broadcasting

Dependencies: LiveKitWebRTC (local capture/render), LiveKitFFI (room session).

## Native backend

The Rust core owns the connection, wire protocol and teardown. Seed the v2 objects from
`RoomConnection` once. Apply ordered events to their target and use `room.states` for
coalescible room properties. Keep one `StateSync` per v2 object and call commands on the
generated handles. Regenerate the matching bindings using `API_COV.md`.

## Compile-Time Flags

- `LK_BENCHMARK` — set when building benchmarks (`Benchmarks/`); skips `DeviceManager`/`AudioManager` init in `Room.init` to allow headless benchmark runs
- `LK_SIGNPOSTS` — enables `os.signpost` instrumentation in `StateSync` for profiling lock contention in Instruments

## WebRTC

WebRTC handles the actual media transport (audio/video/data) between participants. The SDK abstracts WebRTC complexity behind `Room`, `Participant`, and `Track` APIs while LiveKit server coordinates signaling.

Key files:

- `Core/RTC.swift` - factory for local WebRTC objects (sources, tracks, audio device module)
- `Audio/Manager/` - `AudioManager` and `AudioDeviceModule` integration
- `Extensions/RTC*.swift` - convenience extensions on WebRTC types

Threading:

- libwebrtc's API objects are proxies: every call — and the release of the last reference — is a
  `BlockingCall` onto WebRTC's signaling/worker/network thread, which can stall. libwebrtc
  serializes those calls itself; the SDK adds no caller-side serialization for thread safety
- Thread-safety is not liveness: a blocking WebRTC call must never run on Swift Concurrency's
  width-limited cooperative pool. It runs inside the `@RTC` global actor (`Core/RTC.swift`), whose
  executor is a private dispatch queue that is allowed to block. Async code wraps such calls in
  `await RTC.run { }`. `DispatchQueue.liveKitWebRTC` is
  deprecated public API
- Releases and teardown (`deinit`) go to `RTC.park`, which runs them on a
  *concurrent* queue — not the serial `@RTC` executor. A release flood is a flood of blocking
  destructors; routing it through the one serial executor head-of-lines all other RTC work and
  wedged CI under the sanitizers
- Public synchronous APIs that reach WebRTC (the deprecated `create*Track` creators, `AudioManager`,
  `volume`, renderer attach) block their caller by documented contract — say so in the docstring;
  new API should be `async` and hop instead
- The `@RTC` executor carries no priority: every hop runs at the queue's `.default` QoS
- Do not enable the `NonisolatedNonsendingByDefault` upcoming feature (SE-0461) without auditing the
  `@RTC` callers first: under it a `nonisolated async` function runs on its caller's executor, so
  code awaited from `@RTC` would start running on the WebRTC queue and would need `@concurrent`
- Completion handlers written inside `@RTC` code must be `@Sendable`: a non-Sendable closure
  inherits `@RTC` isolation, and WebRTC invokes it on its own threads — Swift 6.1-built binaries
  enforce that in the closure prologue and trap (Xcode 16.4 CI caught exactly this)
- WebRTC types are accessed via `internal import LiveKitWebRTC` to keep them private from public API

## Testing

- `LiveKitCoreTests` - unit tests and E2E tests; run on macOS or simulators
- `LiveKitAudioTests` - audio tests requiring real device with microphone access
- `LiveKitObjCTests` - Obj-C interoperability validation
- `LiveKitTestSupport` - test utilities including `withRooms` helper for multi-participant E2E tests
- E2E tests use `withRooms([...]) { rooms in ... }` to spawn multiple connected rooms/participants
- E2E tests should cover reconnects, partial updates, edge cases, and stress scenarios
- `@Test(.spec("https://..."))` cross-references a test to an upstream spec case via a pinned URL (commit + line anchor)

## Using Swift

### Language Version

- Minimum supported Xcode is Xcode 26.0 (Swift 6.2); see Apple's [App Store submission requirements](https://developer.apple.com/news/upcoming-requirements/)
- `Package.swift` (`swift-tools-version:6.2`) declares the **oldest** supported version
- Keep `Package.swift`, `.swiftformat`'s `--swiftversion`, and `.github/tuist-check/Tuist/Package.swift` in sync when changing the minimum; `LiveKitClient.podspec` and `scripts/LiveKitClient-XCFramework.podspec.stencil` keep `swift_versions = ["5.9"]`, which is the language mode CocoaPods compiles in, not the toolchain floor
- Both language modes stay supported (`swiftLanguageModes: [.v5, .v6]`): `#if swift(...)` tests the language mode, `#if compiler(...)` tests the toolchain — do not confuse the two when guarding
- New code should use the latest stable Swift version
- Some constructs require `#if compiler` directives to support newer-than-minimum toolchains:

```swift
#if compiler(>=6.3)
// API that only a newer toolchain provides
#else
// fallback for the minimum toolchain
#endif
```

### Concurrency and State

- The SDK uses Swift 6 concurrency and data-race safety
- Most features (excluding UI like `VideoView`) perform async work on **background** threads
- Internal entities communicate via `async` calls, `AsyncSequence`/`AsyncStream`, and `actor` for synchronization
- Network connections and async sources can be modeled as `AsyncSequence`
- Delegates and closures should only bridge to public APIs (e.g., `RoomDelegate`)
- `actor` can use `nonisolated` entry points to integrate with `public` code
- A common pattern is an internal "event loop" to process incoming data in FIFO order
- For synchronous/`nonisolated` APIs (getters), use `StateSync` with locking and `@unchecked Sendable` (see `Support/Sync`)
- Do not add any new synchronization primitives (locks, queues)
- Minimize lock contention by grouping reads/writes under one `state.mutate { ... }` call
- `@unchecked Sendable` on a class requires reviewing its internals for synchronization
- Avoid `@MainActor` for synchronization of static members in non-UI components
- Long-running `Task` requires cooperative cancellation to avoid memory leaks (e.g., `AsyncSequence.subscribe`)
- Use `AnyTaskCancellable` (via `task.cancellable()`) instead of manual `Task` management (enforced by SwiftLint)
- Fire-and-forget unstructured tasks that may throw must use `Task.discarding` / `Task.detachedDiscarding`; bare `Task { try await ... }` silently drops errors and is flagged under Swift main-snapshot (`#NoUseUnstructuredThrowingTask`)
- Only `Task.discarding` preserves caller actor isolation in its closure; other `Support/Async/` helpers (`Task.retrying`, `AsyncSerialDelegate.notifyAsync`, etc.) run their bodies nonisolated — hop explicitly with `await MainActor.run { ... }` when UI-bound work is needed
- Use async primitives in `Support/Async` and `Support/Schedulers` when operation order matters
- Prefer native Swift async/await over `Combine` for new code
- Until the minimum supported compiler is Swift 6.3, wrap calls to imported Objective-C completion-handler methods made via their synthesized `async` overload in an explicit `withCheckedThrowingContinuation`, since the bare auto-bridge hits a mixed Swift 5/6 thunk-coalescing crash (swiftlang/swift#81846) fixed in 6.3

### Error Handling

- Crashing consumer code via `fatalError()` and similar assertions is **not allowed**
- `assert()`/`precondition()` should be avoided
- For recoverable errors, consider defensive programming first (retry, backoff, graceful failure)
- For non-recoverable errors, propagate with `throws` using `LiveKitError` with proper type/code
- Anticipate invalid states at compile time using algebraic data types, typestates, etc.
- Unsafe APIs like subscript `[0]` should be wrapped and leverage optional `?`

### Coding Style

- Consistency across features is more important than latest syntactic sugar
- Run `swiftlint` (see `.swiftlint.yml`); **do not** introduce new warnings
- Try to remove `// swiftlint:disable` in legacy files by refactoring
- Deprecation warnings are allowed in public APIs; do not fix them
- `// Code comments` should be used sparingly; prefer better naming/structuring
- Do not add trivial "what" comments like `// Here is the change`
- `/// Docstrings` for **every** public API using Swift markdown (`- Note`, `- Warning`, `- SeeAlso`, etc.)
- Add short code examples for new APIs to the entry point (e.g., `Room` class)
- `Loggable` logs use `.debug` by default; `.warning`/`.error` only for consumer-facing issues
- Remove `_privateFields` naming inconsistencies when touching surrounding code

### SwiftUI

- If an object conforms to `ObservableObject`, make sure changes are published
- It may require manually calling `objectWillChange.send()` combined with `StateSync` on `@MainActor`

### Obj-C Support

- **Public** APIs should support Obj-C with `@objc` at class level
- This restricts Swift types (no enums with associated values, structs, async primitives)
- Internal/private APIs should **not** support Obj-C unless required; use Swift's type system
- If Obj-C leads to awkward patterns, wrap Swift in additional layers rather than sacrificing Swift APIs

<skills_system priority="1">

## Available Skills

<!-- SKILLS_TABLE_START -->
<usage>
When users ask you to perform tasks, check if any of the available skills below can help complete the task more effectively. Skills provide specialized capabilities and domain knowledge.

How to use skills:
- Invoke: `npx openskills read <skill-name>` (run in your shell)
  - For multiple: `npx openskills read skill-one,skill-two`
- The skill content will load with detailed instructions on how to complete the task
- Base directory provided in output for resolving bundled resources (references/, scripts/, assets/)

Usage notes:
- Only use skills listed in <available_skills> below
- Do not invoke a skill that is already loaded in your context
- Each skill invocation is stateless
</usage>

<available_skills>

<skill>
<name>swift-concurrency</name>
<description>'Diagnose data races, convert callback-based code to async/await, implement actor isolation patterns, resolve Sendable conformance issues, and guide Swift 6 migration. Use when developers mention: (1) Swift Concurrency, async/await, actors, or tasks, (2) "use Swift Concurrency" or "modern concurrency patterns", (3) migrating to Swift 6, (4) data races or thread safety issues, (5) refactoring closures to async/await, (6) @MainActor, Sendable, or actor isolation, (7) concurrent code architecture or performance optimization, (8) concurrency-related linter warnings (SwiftLint or similar; e.g. async_without_await, Sendable/actor isolation/MainActor lint).'</description>
<location>global</location>
</skill>

<skill>
<name>swift-testing-expert</name>
<description>'Expert guidance for Swift Testing: test structure, #expect/#require macros, traits and tags, parameterized tests, test plans, parallel execution, async waiting patterns, and XCTest migration. Use when writing new Swift tests, modernizing XCTest suites, debugging flaky tests, or improving test quality and maintainability in Apple-platform or Swift server projects.'</description>
<location>global</location>
</skill>

</available_skills>
<!-- SKILLS_TABLE_END -->

</skills_system>
