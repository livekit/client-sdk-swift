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
// stop at zero, and a free inside the window counts whenever its allocation was made, so a
// window that released more than it allocated reads 0.
//
//   BM-MEM-TRACK-<resolution>-<N>Pub   A connected subscriber subscribes to N tracks and receives
//                                      full-resolution frames on each for a second. The rows are
//                                      the cost of N subscribed tracks. No view is attached, only
//                                      the probe that reports the frames.
//   BM-MEM-CYCLE-Subscribe             `memoryCycleCount` subscribe/unsubscribe cycles of one track.
//   BM-MEM-CYCLE-Publish               `memoryCycleCount` publish/unpublish cycles of one track,
//                                      counting the publisher and its subscriber.
//   BM-MEM-TEARDOWN                    Connect, subscribe, receive a frame, disconnect, release the
//                                      `Room`. The window opens before the `Room` exists.
//
// The cycle and teardown rows are what the phase left behind, so the expected value is about zero.
// A failed iteration counts in `failed_iterations` and adds no sample to the malloc rows.

/// Cycles per measured window. Divide the cycle rows by it for the cost of one cycle.
private let memoryCycleCount = 10

/// The resolution of every benchmark that does not sweep it.
private let memoryDimensions = Dimensions.h720_169

/// One full-resolution VP8 layer per publisher.
///
/// VP8 because it decodes in software: H.264 decodes in VideoToolbox, which does not charge the
/// decoder's memory to this process. No simulcast and no resolution scaling so the subscriber
/// receives the resolution that was fed, and so a publisher has nothing to start or resume when
/// the subscriber arrives inside the window.
private let memoryPublishOptions = VideoPublishOptions(simulcast: false,
                                                       preferredCodec: .vp8,
                                                       degradationPreference: .maintainResolution)

/// Time for a session to finish what `connect()` leaves running when it returns: a connected
/// `Room` keeps allocating for about two seconds.
private let settle: UInt64 = 2_000_000_000

/// Time for a released `Room` to give back what its teardown handed to other threads. The
/// retained bytes keep falling for about ten seconds.
private let releaseSettle: UInt64 = 10_000_000_000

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

    func seed(publisherCount: Int = 1, dimensions: Dimensions = memoryDimensions) async throws -> SeededRoom {
        try await seedRoom(named: roomName,
                           publisherCount: publisherCount,
                           roomOptions: RoomOptions(),
                           config: config,
                           tokenGen: tokenGen,
                           dimensions: dimensions,
                           publishOptions: memoryPublishOptions,
                           // The publishers must not receive each other's tracks.
                           connectOptions: ConnectOptions(autoSubscribe: false))
    }
}

private func memoryBenchmark(_ name: String,
                             _ iteration: @escaping (Benchmark, MemoryContext) async throws -> Void)
{
    // The library takes one malloc sample per call of the benchmark closure, at the first
    // `stopMeasurement()` or else when the closure returns, and has no call that drops one. A
    // failed iteration would add the sample of an unfinished window, so the hook that records
    // the sample is taken away until the next call. Nothing after `stopMeasurement()` may throw.
    var record: Benchmark.BenchmarkMeasurementSynchronization?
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
        record = record ?? benchmark.measurementPostSynchronization
        benchmark.measurementPostSynchronization = record
        let config = BenchmarkConfig.fromEnvironment()
        let tokenGen = TokenGenerator(apiKey: config.apiKey, apiSecret: config.apiSecret)

        try await runIterations(benchmark, variant: name) { _ in
            do {
                try await iteration(benchmark, MemoryContext(config: config, tokenGen: tokenGen))
            } catch {
                benchmark.measurementPostSynchronization = nil
                throw error
            }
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

/// Polls `condition` until it holds, for state that has no event to await.
private func waitUntil(_ milestone: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
    let deadline = nowMs() + timeout * 1000
    while !condition() {
        guard nowMs() < deadline else { throw BenchmarkTimeout(milestone: milestone) }
        try await Task.sleep(nanoseconds: 50_000_000)
    }
}

private struct CodecCheckFailed: Error, CustomStringConvertible {
    let description: String
}

/// Fails unless `room` is subscribed to exactly `count` tracks and each arrives as VP8. The
/// publish options only ask for the codec, so this reads the one that was negotiated from the
/// inbound statistics, which takes the second until the track's first report.
private func requireVP8(in room: Room, tracks count: Int) async throws {
    let tracks = room.remoteParticipants.values.flatMap(\.trackPublications.values).compactMap(\.track)
    guard tracks.count == count else {
        throw CodecCheckFailed(description: "Expected \(count) subscribed tracks, found \(tracks.count)")
    }
    for track in tracks {
        await track.set(reportStatistics: true)
    }
    for track in tracks {
        var mimeType: String?
        try await waitUntil("inbound_statistics") {
            guard let statistics = track.statistics,
                  let codecId = statistics.inboundRtpStream.first?.codecId else { return false }
            mimeType = statistics.codec.first { $0.id == codecId }?.mimeType
            return true
        }
        await track.set(reportStatistics: false)
        guard mimeType?.lowercased() == "video/vp8" else {
            throw CodecCheckFailed(description: "Expected video/VP8, received \(mimeType ?? "no codec")")
        }
    }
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
        // Inside the window, so that a wrong codec leaves no sample. Its second of frames is
        // also what brings the decoder's frame pool to its working size.
        try await requireVP8(in: subscriber, tracks: publisherCount)
        benchmark.stopMeasurement()
    }
}

/// Brings a track to the subscriber and takes it away again, `memoryCycleCount` times inside the
/// window. The first cycle checks the codec, and so does the last one when every cycle negotiates
/// a new publication.
private func measureCycles<Added>(_ benchmark: Benchmark,
                                  subscriber: Room,
                                  verifyingLastCycle: Bool = false,
                                  add: () async throws -> Added,
                                  remove: (Added) async throws -> Void) async throws
{
    func cycle(verifyingCodec: Bool = false) async throws {
        // New for every cycle, so its frame can only come from the track this cycle attached.
        let observer = LateJoinObserver(expectedTracks: 1, expectedDimensions: memoryDimensions)
        subscriber.delegates.add(delegate: observer)
        defer { _ = observer }

        let added = try await add()
        _ = try await observer.allFrames.wait()
        if verifyingCodec { try await requireVP8(in: subscriber, tracks: 1) }
        try await remove(added)
    }

    // Outside the window: what the first use of a receive section allocates is kept for reuse,
    // and the SFU alternates between two sections.
    try await cycle(verifyingCodec: true)
    try await cycle()

    benchmark.startMeasurement()
    for index in 1 ... memoryCycleCount {
        try await cycle(verifyingCodec: verifyingLastCycle && index == memoryCycleCount)
    }
    try await Task.sleep(nanoseconds: settle)
    benchmark.stopMeasurement()
}

private func measureSubscribeCycles(_ benchmark: Benchmark, _ context: MemoryContext) async throws {
    let seeded = try await context.seed()
    let subscriber = Room()

    try await withCleanup {
        await subscriber.disconnect()
        await seeded.teardown()
    } _: {
        try await context.connect(subscriber, identity: "bench-sub", autoSubscribe: false)
        let publication = try remotePublications(in: subscriber, count: 1)[0]

        try await measureCycles(benchmark, subscriber: subscriber) {
            try await publication.set(subscribed: true)
        } remove: {
            try await publication.set(subscribed: false)
            // Pacing: the SFU drops a subscribe that arrives together with the unsubscribe.
            try await Task.sleep(nanoseconds: 500_000_000)
        }
    }
}

private func measurePublishCycles(_ benchmark: Benchmark, _ context: MemoryContext) async throws {
    let publisher = Room()
    let subscriber = Room()

    let track = await LocalVideoTrack.createBufferTrack(name: "camera", source: .camera, options: BufferCaptureOptions())
    let feeder = startFeedingFrames(into: track, dimensions: memoryDimensions)

    try await withCleanup {
        feeder.cancel()
        await feeder.value
        await publisher.disconnect()
        await subscriber.disconnect()
    } _: {
        try await context.connect(publisher, identity: "bench-pub", autoSubscribe: false)
        try await context.connect(subscriber, identity: "bench-sub")

        try await measureCycles(benchmark, subscriber: subscriber, verifyingLastCycle: true) {
            try await publisher.localParticipant.publish(videoTrack: track, options: memoryPublishOptions)
        } remove: { publication in
            try await publisher.localParticipant.unpublish(publication: publication)
            // Not matched by sid: the publication of a republished track carries the sid of its first publish.
            try await waitUntil("unpublished") {
                subscriber.remoteParticipants.values.allSatisfy(\.trackPublications.isEmpty)
            }
        }
    }
}

private func measureTeardown(_ benchmark: Benchmark, _ context: MemoryContext) async throws {
    let seeded = try await context.seed()

    try await withCleanup(seeded.teardown) {
        benchmark.startMeasurement()
        let isReleased = try await runSubscriberSession(context)
        try await waitUntil("room_released", isReleased)
        try await Task.sleep(nanoseconds: releaseSettle)
        benchmark.stopMeasurement()
    }
}

/// A whole subscriber session. Nothing here outlives the call, so the `Room` can be released
/// inside the caller's window.
///
/// - Returns: Whether the `Room` has been released.
private func runSubscriberSession(_ context: MemoryContext) async throws -> () -> Bool {
    let observer = LateJoinObserver(expectedTracks: 1, expectedDimensions: memoryDimensions)
    let subscriber = Room()
    subscriber.delegates.add(delegate: observer)
    defer { _ = observer }

    try await withCleanup(subscriber.disconnect) {
        try await context.connect(subscriber, identity: "bench-sub")
        _ = try await observer.allFrames.wait()
        try await requireVP8(in: subscriber, tracks: 1)
    }
    return { [weak subscriber] in subscriber == nil }
}
