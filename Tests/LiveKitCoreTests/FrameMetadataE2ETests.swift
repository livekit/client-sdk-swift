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

import CoreVideo
import Foundation
@testable import LiveKit
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

/// Frame metadata between two rooms on a real server, with locally generated frames.
@Suite(.serialized, .tags(.media, .e2e), TestLimits.e2e)
struct FrameMetadataE2ETests {
    static let dimensions = Dimensions(width: 640, height: 360)
    static let allFeatures = FrameMetadataPublishOptions(timestamp: true, frameId: true, userData: true)

    /// Keeps the timestamp and frame ID defaults and adds user data chosen by frame ID.
    final class UserDataProvider: FrameMetadataProvider, @unchecked Sendable {
        let userData: @Sendable (UInt32) -> Data?

        init(_ userData: @escaping @Sendable (UInt32) -> Data?) {
            self.userData = userData
        }

        func provide(frame _: VideoFrame, current: FrameMetadata) -> FrameMetadata? {
            FrameMetadata(userTimestampUs: current.userTimestampUs, frameId: current.frameId, userData: userData(current.frameId))
        }
    }

    /// Looks up the metadata of every rendered frame.
    final class MetadataWatcher: VideoRenderer, @unchecked Sendable {
        let track: RemoteVideoTrack
        private let _rendered = StateSync(0)
        private let _found = StateSync([FrameMetadata]())

        var rendered: Int { _rendered.copy() }
        var found: [FrameMetadata] { _found.copy() }

        init(track: RemoteVideoTrack) {
            self.track = track
        }

        var isAdaptiveStreamEnabled: Bool { true }
        var adaptiveStreamSize: CGSize { CGSize(width: 1920, height: 1080) }

        func render(frame: VideoFrame) {
            let metadata = track.lookupFrameMetadata(rtpTimestamp: frame.rtpTimestamp)
            _rendered.mutate { $0 += 1 }
            if let metadata { _found.mutate { $0.append(metadata) } }
        }
    }

    /// Feeds the capturer frames of changing color at about 30 fps until cancelled.
    static func startFrames(_ capturer: BufferCapturer) throws -> Task<Void, Never> {
        let buffers = try [0x20, 0x90, 0xE0].map { try makePixelBuffer(gray: UInt8($0)) }
        return Task.detached {
            var index = 0
            while !Task.isCancelled {
                capturer.capture(buffers[index % buffers.count])
                index += 1
                try? await Task.sleep(nanoseconds: 33_000_000)
            }
        }
    }

    static func makePixelBuffer(gray: UInt8) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        CVPixelBufferCreate(kCFAllocatorDefault, Int(dimensions.width), Int(dimensions.height),
                            kCVPixelFormatType_32BGRA, attributes, &pixelBuffer)
        let buffer = try #require(pixelBuffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), Int32(gray), CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    /// Publishes a buffer track from the first room and returns the second room's view of it.
    static func publish(rooms: [Room],
                        codec: VideoCodec = .vp8,
                        frameMetadata: FrameMetadataPublishOptions?,
                        provider: FrameMetadataProvider?) async throws -> (frames: Task<Void, Never>, publication: RemoteTrackPublication)
    {
        let track = await LocalVideoTrack.createBufferTrack(options: BufferCaptureOptions(dimensions: dimensions))
        track.frameMetadataProvider = provider
        let frames = try startFrames(#require(track.capturer as? BufferCapturer))

        let options = VideoPublishOptions(simulcast: false,
                                          preferredCodec: codec,
                                          degradationPreference: .maintainResolution,
                                          frameMetadata: frameMetadata)
        try await rooms[0].localParticipant.publish(videoTrack: track, options: options)

        let identity = try #require(rooms[0].localParticipant.identity)
        try await poll(timeout: 30, for: "remote video track") {
            rooms[1].remoteParticipants[identity]?.videoTracks.first?.track is RemoteVideoTrack
        }
        let publication = try #require(rooms[1].remoteParticipants[identity]?.videoTracks.first as? RemoteTrackPublication)
        return (frames, publication)
    }

    static func watch(_ publication: RemoteTrackPublication, untilFound count: Int) async throws -> MetadataWatcher {
        let track = try #require(publication.track as? RemoteVideoTrack)
        let watcher = MetadataWatcher(track: track)
        track.add(videoRenderer: watcher)
        try await poll(timeout: 60, interval: 0.1, for: "\(count) frames with metadata") { watcher.found.count >= count }
        track.remove(videoRenderer: watcher)
        return watcher
    }

    // MARK: - Tests

    // No AV1 with E2EE: it renders no frames even without frame metadata (the cryptor encrypts the
    // whole AV1 frame).
    @Test(arguments: zip([VideoCodec.vp8, .vp8, .h264, .h264, .vp9, .vp9, .av1],
                         [false, true, false, true, false, true, false]))
    func metadataArrivesWithEveryFrame(codec: VideoCodec, e2ee: Bool) async throws {
        let userData = Data([0xAB, 0xCD, 0x01])
        let provider = UserDataProvider { _ in userData }
        let start = UInt64(Date().timeIntervalSince1970 * 1_000_000)

        try await TestEnvironment.withRooms([RoomTestingOptions(isE2eeEnabled: e2ee, canPublish: true),
                                             RoomTestingOptions(isE2eeEnabled: e2ee, canSubscribe: true)])
        { rooms in
            let (frames, publication) = try await Self.publish(rooms: rooms, codec: codec, frameMetadata: Self.allFeatures, provider: provider)
            defer { frames.cancel() }
            #expect(publication.frameMetadataFeatures == [.timestamp, .frameId, .userData])

            let watcher = try await Self.watch(publication, untilFound: 30)
            let found = watcher.found
            // The receive transformer is in place before the first frame, so nearly every frame
            // finds its metadata.
            #expect(Double(found.count) >= Double(watcher.rendered) * 0.9, "\(found.count) of \(watcher.rendered) frames had metadata")
            #expect(found.allSatisfy { $0.userData == userData })
            #expect(zip(found, found.dropFirst()).allSatisfy { $0.frameId < $1.frameId }, "frame IDs \(found.map(\.frameId))")
            let now = UInt64(Date().timeIntervalSince1970 * 1_000_000)
            #expect(found.allSatisfy { $0.userTimestampUs > start - 1_000_000 && $0.userTimestampUs < now })
            withExtendedLifetime(provider) {}
        }
    }

    @Test func noMetadataWithoutPublishOptions() async throws {
        let provider = UserDataProvider { _ in Data([1]) }
        try await TestEnvironment.withRooms([RoomTestingOptions(isE2eeEnabled: false, canPublish: true),
                                             RoomTestingOptions(isE2eeEnabled: false, canSubscribe: true)])
        { rooms in
            let (frames, publication) = try await Self.publish(rooms: rooms, frameMetadata: nil, provider: provider)
            defer { frames.cancel() }
            #expect(publication.frameMetadataFeatures.isEmpty)

            let track = try #require(publication.track as? RemoteVideoTrack)
            let watcher = MetadataWatcher(track: track)
            track.add(videoRenderer: watcher)
            try await poll(timeout: 60, interval: 0.1, for: "30 rendered frames") { watcher.rendered >= 30 }
            track.remove(videoRenderer: watcher)
            #expect(watcher.found.isEmpty)
            withExtendedLifetime(provider) {}
        }
    }

    /// User data that doesn't fit, or that would form an H.264 start code once XORed, is dropped
    /// from its frame; the rest of the metadata still arrives.
    @Test func userDataOverTheLimitOrFormingAStartCodeIsDropped() async throws {
        let largest = Data(repeating: 0x42, count: 232)
        let provider = UserDataProvider { frameId in
            switch frameId % 3 {
            case 0: largest
            case 1: Data(repeating: 0x42, count: 233)
            default: Data([0xFF, 0xFF, 0xFE])
            }
        }
        try await TestEnvironment.withRooms([RoomTestingOptions(isE2eeEnabled: false, canPublish: true),
                                             RoomTestingOptions(isE2eeEnabled: false, canSubscribe: true)])
        { rooms in
            let (frames, publication) = try await Self.publish(rooms: rooms, frameMetadata: Self.allFeatures, provider: provider)
            defer { frames.cancel() }

            let found = try await Self.watch(publication, untilFound: 30).found
            #expect(found.filter { $0.frameId % 3 == 0 }.allSatisfy { $0.userData == largest })
            #expect(found.filter { $0.frameId % 3 != 0 }.allSatisfy { $0.userData == nil && $0.userTimestampUs != 0 })
            withExtendedLifetime(provider) {}
        }
    }

    /// With E2EE, so the receiver gets the metadata transformer and the cryptor installed again on
    /// resubscribe. Resubscribes after a short fixed gap, like ResubscribeCycleTests: waiting for the
    /// unsubscribe to settle first wedges the resubscribe on a local server, with or without frame
    /// metadata.
    @Test func resubscribingKeepsMetadataComing() async throws {
        try await TestEnvironment.withRooms([RoomTestingOptions(canPublish: true),
                                             RoomTestingOptions(canSubscribe: true)])
        { rooms in
            let (frames, publication) = try await Self.publish(rooms: rooms, frameMetadata: FrameMetadataPublishOptions(frameId: true), provider: nil)
            defer { frames.cancel() }

            let oldWatcher = try await Self.watch(publication, untilFound: 10)
            let oldTrack = oldWatcher.track
            let lastFrameId = try #require(oldWatcher.found.last?.frameId)

            try await publication.set(subscribed: false)
            try await Task.sleep(nanoseconds: 200_000_000)
            try await publication.set(subscribed: true)
            try await poll(timeout: 30, for: "resubscribed") {
                (publication.track as? RemoteVideoTrack).map { $0 !== oldTrack } ?? false
            }

            let newWatcher = try await Self.watch(publication, untilFound: 10)
            #expect(try #require(newWatcher.found.first?.frameId) > lastFrameId)
            // The replaced track's lookups return nil rather than stale frames.
            #expect(oldTrack.frameMetadataTransformer.read { $0 } == nil)
            #expect(oldTrack.lookupFrameMetadata(rtpTimestamp: 0) == nil)
        }
    }
}
