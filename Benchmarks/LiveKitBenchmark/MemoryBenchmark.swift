/*
 * Copyright 2026 LiveKit
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import Benchmark
import Foundation
import LiveKit

// BM-MEM: Heap cost of the receive path.
//
// The malloc metrics count every allocation in the process, WebRTC's included, and the
// publishers run in this process too. So each benchmark brackets exactly one phase with
// `startMeasurement()` / `stopMeasurement()`, while the publishers are in steady state: after
// they have settled and before they are torn down. Read the "Malloc / free Δ" rows: the bytes
// still allocated when the window closes, and the number of allocations behind them. Both rows
// stop at zero, so a window that released more than it allocated reads 0.
//
//   BM-MEM-TRACK-<resolution>-<N>Pub   A connected subscriber subscribes to N tracks and receives
//                                      full-resolution frames on each for a second. The rows are
//                                      the cost of N subscribed tracks, with no renderer attached.
//   BM-MEM-CYCLE-Subscribe             `memoryCycleCount` subscribe/unsubscribe cycles of one track.
//   BM-MEM-CYCLE-Publish               `memoryCycleCount` publish/unpublish cycles of one track,
//                                      counting the publisher and its subscriber.
//   BM-MEM-TEARDOWN                    Connect, subscribe, receive a frame, disconnect, release the
//                                      `Room`. The window opens before the `Room` exists.
//
// The cycle and teardown rows are what the phase left behind, so the expected value is about zero.
// A failed iteration still adds a row sample, taken over a window that includes its cleanup.

/// Cycles per measured window. Divide the cycle rows by it for the cost of one cycle.
private let memoryCycleCount = 10

/// One full-resolution VP8 layer per publisher.
///
/// VP8 because it decodes in software: H.264 decodes in VideoToolbox, which does not charge the
/// decoder's memory to this process. No simulcast and no resolution scaling so the subscriber
/// receives the resolution that was fed, and so a publisher has nothing to start or resume when
/// the subscriber arrives inside the window.
private let memoryPublishOptions = VideoPublishOptions(simulcast: false,
                                                       preferredCodec: .vp8,
                                                       degradationPreference: .maintainResolution)

/// Time for a session to finish what `connect()` and `disconnect()` leave running when they
/// return: a connected `Room` keeps allocating for about two seconds, and a teardown hands its
/// releases to WebRTC's own threads.
private let settle: UInt64 = 2_000_000_000

let memoryBenchmarks: @Sendable () -> Void = {
    for (resolution, dimensions, publisherCount) in [("720p", Dimensions.h720_169, 1),
                                                     ("1080p", Dimensions.h1080_169, 1),
                                                     ("720p", Dimensions.h720_169, 4)]
    {
        memoryBenchmark("BM-MEM-TRACK-\(resolution)-\(publisherCount)Pub") { benchmark, context in
            try await measureSubscribedTracks(benchmark, context, dimensions: dimensions, publisherCount: publisherCount)
        }
    }
    memoryBenchmark("BM-MEM-CYCLE-Subscribe", measureSubscribeCycles)
    memoryBenchmark("BM-MEM-CYCLE-Publish", measurePublishCycles)
    memoryBenchmark("BM-MEM-TEARDOWN", measureTeardown)
}

/// What every iteration needs to reach the server, with a room name of its own.
private struct MemoryContext {
    let config: BenchmarkConfig
    let tokenGen: TokenGenerator
    let roomName = "benchmark-mem-\(UUID().uuidString.prefix(8))"

    func connect(_ room: Room, identity: String, autoSubscribe: Bool = true) async throws {
        try await room.connect(url: config.url,
                               token: tokenGen.generate(roomName: roomName, identity: identity),
                               connectOptions: ConnectOptions(autoSubscribe: autoSubscribe))
    }

    func seed(publisherCount: Int = 1, dimensions: Dimensions = .h720_169) async throws -> SeededRoom {
        try await seedRoom(named: roomName,
                           publisherCount: publisherCount,
                           roomOptions: RoomOptions(),
                           config: config,
                           tokenGen: tokenGen,
                           dimensions: dimensions,
                           publishOptions: memoryPublishOptions)
    }
}

private func memoryBenchmark(_ name: String,
                             _ iteration: @escaping (Benchmark, MemoryContext) async throws -> Void)
{
    Benchmark(
        name,
        configuration: .init(
            metrics: memoryMetrics + [mFailed],
            // Kilobytes: the retained rows are well under a megabyte, which would print as 0 or 1.
            units: [mFailed: .count, .mallocBytesCount: .kilo, .memoryLeakedBytes: .kilo],
            warmupIterations: 2,
            scalingFactor: .one,
            maxDuration: .seconds(300),
            maxIterations: 6,
        ),
    ) { benchmark in
        let config = BenchmarkConfig.fromEnvironment()
        let tokenGen = TokenGenerator(apiKey: config.apiKey, apiSecret: config.apiSecret)

        try await runIterations(benchmark, variant: name) { _ in
            try await iteration(benchmark, MemoryContext(config: config, tokenGen: tokenGen))
        }
    }
}

/// Runs `body`, then `cleanup` whether or not it threw. `defer` cannot await.
private func withCleanup(_ cleanup: () async -> Void, _ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch {
        await cleanup()
        throw error
    }
    await cleanup()
}

/// The remote track publications `room` knows about, which must be exactly `count`.
private func remotePublications(in room: Room, count: Int) throws -> [RemoteTrackPublication] {
    let publications = room.remoteParticipants.values
        .flatMap(\.trackPublications.values)
        .compactMap { $0 as? RemoteTrackPublication }
    guard publications.count == count else { throw BenchmarkTimeout(milestone: "publications_announced") }
    return publications
}

private func measureSubscribedTracks(_ benchmark: Benchmark,
                                     _ context: MemoryContext,
                                     dimensions: Dimensions,
                                     publisherCount: Int) async throws
{
    let seeded = try await context.seed(publisherCount: publisherCount, dimensions: dimensions)
    let observer = LateJoinObserver(expectedTracks: publisherCount, expectedDimensions: dimensions)
    let subscriber = Room()
    subscriber.delegates.add(delegate: observer)
    // Keep the observer alive for the whole iteration; `delegates` holds it weakly.
    defer { _ = observer }

    try await withCleanup {
        await subscriber.disconnect()
        await seeded.teardown()
    } _: {
        try await context.connect(subscriber, identity: "bench-sub", autoSubscribe: false)
        let publications = try remotePublications(in: subscriber, count: publisherCount)
        // The window opens on a settled session, so the rows are the tracks and not the connect.
        try await Task.sleep(nanoseconds: settle)

        benchmark.startMeasurement()
        for publication in publications {
            try await publication.set(subscribed: true)
        }
        _ = try await observer.allFrames.wait()
        // The decoder's frame pool reaches its working size a frame or two after the first one.
        try await Task.sleep(nanoseconds: 1_000_000_000)
        benchmark.stopMeasurement()
    }
}

/// Brings a track to the subscriber and takes it away again, `memoryCycleCount` times inside the
/// window. Each step waits for the subscriber to reach the state rather than for a fixed time.
private func measureCycles(_ benchmark: Benchmark,
                           observer: SubscriberObserver,
                           add: () async throws -> Void,
                           remove: () async throws -> Void) async throws
{
    func cycle() async throws {
        observer.subscribed.reset()
        try await add()
        _ = try await observer.subscribed.wait()
        // Reset only now, so a late frame from the previous cycle's track cannot satisfy the wait.
        observer.firstFrame.reset()
        _ = try await observer.firstFrame.wait()

        observer.unsubscribed.reset()
        try await remove()
        _ = try await observer.unsubscribed.wait()
    }

    // Outside the window: what the first use of a receive section allocates is kept for reuse,
    // and the SFU alternates between two sections.
    for _ in 0 ..< 2 {
        try await cycle()
    }

    benchmark.startMeasurement()
    for _ in 0 ..< memoryCycleCount {
        try await cycle()
    }
    try await Task.sleep(nanoseconds: settle)
    benchmark.stopMeasurement()
}

private func measureSubscribeCycles(_ benchmark: Benchmark, _ context: MemoryContext) async throws {
    let seeded = try await context.seed()
    let observer = SubscriberObserver()
    let subscriber = Room()
    subscriber.delegates.add(delegate: observer)
    defer { _ = observer }

    try await withCleanup {
        await subscriber.disconnect()
        await seeded.teardown()
    } _: {
        try await context.connect(subscriber, identity: "bench-sub", autoSubscribe: false)
        let publication = try remotePublications(in: subscriber, count: 1)[0]

        try await measureCycles(benchmark, observer: observer) {
            try await publication.set(subscribed: true)
        } remove: {
            try await publication.set(subscribed: false)
            // The SDK drops the track when asked, before the SFU has acted, and no event reports
            // that the SFU has. A subscribe that reaches the SFU together with the unsubscribe
            // is folded into no change, and the track never comes back.
            try await Task.sleep(nanoseconds: 500_000_000)
        }
    }
}

private func measurePublishCycles(_ benchmark: Benchmark, _ context: MemoryContext) async throws {
    let observer = SubscriberObserver()
    let publisher = Room()
    let subscriber = Room()
    subscriber.delegates.add(delegate: observer)
    defer { _ = observer }

    let track = await LocalVideoTrack.createBufferTrack(name: "camera", source: .camera, options: BufferCaptureOptions())
    let feeder = startFeedingFrames(into: track, dimensions: .h720_169)

    try await withCleanup {
        feeder.cancel()
        await feeder.value
        await publisher.disconnect()
        await subscriber.disconnect()
    } _: {
        try await context.connect(publisher, identity: "bench-pub")
        try await context.connect(subscriber, identity: "bench-sub")

        var publication: LocalTrackPublication?
        try await measureCycles(benchmark, observer: observer) {
            publication = try await publisher.localParticipant.publish(videoTrack: track, options: memoryPublishOptions)
        } remove: {
            guard let publication else { return }
            try await publisher.localParticipant.unpublish(publication: publication)
        }
    }
}

private func measureTeardown(_ benchmark: Benchmark, _ context: MemoryContext) async throws {
    let seeded = try await context.seed()

    try await withCleanup(seeded.teardown) {
        benchmark.startMeasurement()
        try await runSubscriberSession(context)
        try await Task.sleep(nanoseconds: settle)
        benchmark.stopMeasurement()
    }
}

/// A whole subscriber session. Its `Room` and observer are released when this returns, which is
/// what puts the release inside the caller's window.
private func runSubscriberSession(_ context: MemoryContext) async throws {
    let observer = LateJoinObserver(expectedTracks: 1)
    let subscriber = Room()
    subscriber.delegates.add(delegate: observer)
    defer { _ = observer }

    try await withCleanup(subscriber.disconnect) {
        try await context.connect(subscriber, identity: "bench-sub")
        _ = try await observer.allFrames.wait()
    }
}
