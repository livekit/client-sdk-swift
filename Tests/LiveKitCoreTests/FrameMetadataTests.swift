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
import LiveKitWebRTC
import Testing

@Suite(.tags(.media))
struct FrameMetadataTests {
    /// Records what it was given and returns ``result``.
    final class Provider: FrameMetadataProvider, @unchecked Sendable {
        var result: FrameMetadata?
        private(set) var given: [FrameMetadata] = []

        init(result: FrameMetadata? = nil) {
            self.result = result
        }

        func provide(frame _: VideoFrame, current: FrameMetadata) -> FrameMetadata? {
            given.append(current)
            return result
        }
    }

    func makeCapturer() async throws -> VideoCapturer {
        await LocalVideoTrack.createBufferTrack().capturer
    }

    func makeFrame(timeStampNs: Int64 = VideoCapturer.createTimeStampNs(), metadata: FrameMetadata? = nil) throws -> LKRTCVideoFrame {
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixelBuffer)
        let buffer = try LKRTCCVPixelBuffer(pixelBuffer: #require(pixelBuffer))
        return LKRTCVideoFrame(buffer: buffer, rotation: ._0, timeStampNs: timeStampNs, metadata: metadata?.toRTCType())
    }

    /// The metadata the video source would receive for `frame`.
    func stamp(_ frame: LKRTCVideoFrame, with capturer: VideoCapturer) throws -> FrameMetadata? {
        try capturer.stampFrameMetadata(rtcFrame: frame, frame: #require(frame.toLKType())).metadata?.toLKType()
    }

    // MARK: - Stamping

    @Test func nothingIsStampedUntilPublishedWithFrameMetadata() async throws {
        let capturer = try await makeCapturer()
        let provider = Provider(result: FrameMetadata(frameId: 7))
        capturer._state.mutate { $0.frameMetadataProvider = provider }

        #expect(try stamp(makeFrame(), with: capturer) == nil)
        // No option on: still not stamped.
        capturer.set(frameMetadataOptions: FrameMetadataPublishOptions())
        #expect(try stamp(makeFrame(), with: capturer) == nil)
        #expect(provider.given.isEmpty)
    }

    @Test func stampingStopsWhenUnpublished() async throws {
        let capturer = try await makeCapturer()
        capturer.set(frameMetadataOptions: FrameMetadataPublishOptions(frameId: true))
        #expect(try stamp(makeFrame(), with: capturer)?.frameId == 1)
        capturer.set(frameMetadataOptions: nil)
        #expect(try stamp(makeFrame(), with: capturer) == nil)
    }

    @Test func onlyEnabledDefaultsAreFilled() async throws {
        let capturer = try await makeCapturer()
        capturer.set(frameMetadataOptions: FrameMetadataPublishOptions(frameId: true))
        let metadata = try #require(try stamp(makeFrame(), with: capturer))
        #expect(metadata.frameId == 1)
        #expect(metadata.userTimestampUs == 0)
        #expect(metadata.userData == nil)
    }

    /// The default timestamp is the capture time, converted from the uptime clock capturers use to
    /// the wall clock, not the time of stamping.
    @Test func defaultTimestampIsTheCaptureTimeOnTheWallClock() async throws {
        let capturer = try await makeCapturer()
        capturer.set(frameMetadataOptions: FrameMetadataPublishOptions(timestamp: true))
        let ageNs: Int64 = 500_000_000
        let metadata = try #require(try stamp(makeFrame(timeStampNs: VideoCapturer.createTimeStampNs() - ageNs), with: capturer))
        let expectedUs = Int64(Date().timeIntervalSince1970 * 1_000_000) - ageNs / 1000
        #expect(abs(Int64(metadata.userTimestampUs) - expectedUs) < 20000)
        #expect(metadata.frameId == 0)
    }

    @Test func frameIdsCountUpFromOneAndWrapToOne() async throws {
        let capturer = try await makeCapturer()
        capturer.set(frameMetadataOptions: FrameMetadataPublishOptions(frameId: true))
        #expect(try stamp(makeFrame(), with: capturer)?.frameId == 1)
        #expect(try stamp(makeFrame(), with: capturer)?.frameId == 2)

        capturer._state.mutate { $0.nextFrameId = .max }
        #expect(try stamp(makeFrame(), with: capturer)?.frameId == .max)
        // 0 means not sent, so the counter skips it.
        #expect(try stamp(makeFrame(), with: capturer)?.frameId == 1)
    }

    /// Values a processor set on the frame win over the defaults, field by field.
    @Test func frameValuesWinOverDefaults() async throws {
        let capturer = try await makeCapturer()
        capturer.set(frameMetadataOptions: FrameMetadataPublishOptions(timestamp: true, frameId: true))
        let own = FrameMetadata(frameId: 42, userData: Data([1, 2]))
        let metadata = try #require(try stamp(makeFrame(metadata: own), with: capturer))
        #expect(metadata.frameId == 42)
        #expect(metadata.userData == Data([1, 2]))
        #expect(metadata.userTimestampUs != 0)
    }

    @Test func providerSeesTheDefaultsAndReplacesThem() async throws {
        let capturer = try await makeCapturer()
        let replacement = FrameMetadata(userTimestampUs: 5, frameId: 6, userData: Data([7]))
        let provider = Provider(result: replacement)
        capturer._state.mutate { $0.frameMetadataProvider = provider }
        capturer.set(frameMetadataOptions: FrameMetadataPublishOptions(frameId: true))

        #expect(try stamp(makeFrame(), with: capturer) == replacement)
        #expect(provider.given == [FrameMetadata(frameId: 1)])
    }

    @Test func providerReturningNilKeepsTheCurrentValues() async throws {
        let capturer = try await makeCapturer()
        let provider = Provider(result: nil)
        capturer._state.mutate { $0.frameMetadataProvider = provider }
        capturer.set(frameMetadataOptions: FrameMetadataPublishOptions(frameId: true))
        #expect(try stamp(makeFrame(), with: capturer) == FrameMetadata(frameId: 1))
    }

    @Test func providerZeroingEverythingRemovesTheMetadata() async throws {
        let capturer = try await makeCapturer()
        let provider = Provider(result: FrameMetadata())
        capturer._state.mutate { $0.frameMetadataProvider = provider }
        capturer.set(frameMetadataOptions: FrameMetadataPublishOptions(frameId: true))
        #expect(try stamp(makeFrame(metadata: FrameMetadata(frameId: 3)), with: capturer) == nil)
    }

    /// App values go out even for a field whose option is off, as long as one option is on.
    @Test func appValuesAreSentForFieldsWhoseOptionIsOff() async throws {
        let capturer = try await makeCapturer()
        let provider = Provider(result: FrameMetadata(frameId: 9, userData: Data([1])))
        capturer._state.mutate { $0.frameMetadataProvider = provider }
        capturer.set(frameMetadataOptions: FrameMetadataPublishOptions(timestamp: true))
        let metadata = try #require(try stamp(makeFrame(), with: capturer))
        #expect(metadata.userData == Data([1]))
        #expect(metadata.frameId == 9)
    }

    // MARK: - Features

    @Test func publishOptionsDeclareTheirFeatures() {
        #expect(!FrameMetadataPublishOptions().hasFeatures)
        #expect(FrameMetadataPublishOptions().packetTrailerFeatures.isEmpty)
        let options = FrameMetadataPublishOptions(timestamp: true, userData: true)
        #expect(options.hasFeatures)
        #expect(options.packetTrailerFeatures == [.ptfUserTimestamp, .ptfUserData])
    }

    /// A feature from a newer publisher is skipped in the public list, but still counts for
    /// stripping its trailer.
    @Test func publicationFeaturesSkipUnknownValues() {
        let info = Livekit_TrackInfo.with {
            $0.sid = "TR_video"
            $0.type = .video
            $0.packetTrailerFeatures = [.ptfUserTimestamp, Livekit_PacketTrailerFeature(rawValue: 9), .ptfUserData]
        }
        let publication = RemoteTrackPublication(info: info, participant: Room().localParticipant)
        #expect(publication.frameMetadataFeatures == [.timestamp, .userData])
        #expect(publication.frameMetadataFeatureNumbers == [0, 2])
        #expect(publication.declaresFrameMetadata)

        let unknownOnly = RemoteTrackPublication(info: Livekit_TrackInfo.with {
            $0.sid = "TR_unknown"
            $0.packetTrailerFeatures = [Livekit_PacketTrailerFeature(rawValue: 9)]
        }, participant: Room().localParticipant)
        #expect(unknownOnly.frameMetadataFeatures.isEmpty)
        #expect(unknownOnly.declaresFrameMetadata)

        let none = RemoteTrackPublication(info: Livekit_TrackInfo.with { $0.sid = "TR_none" },
                                          participant: Room().localParticipant)
        #expect(none.frameMetadataFeatures.isEmpty)
        #expect(!none.declaresFrameMetadata)
    }

    // MARK: - Equality

    @Test func publishOptionsCompareByValue() {
        let options = FrameMetadataPublishOptions(timestamp: true, frameId: true)
        #expect(options == FrameMetadataPublishOptions(timestamp: true, frameId: true))
        #expect(options.hash == FrameMetadataPublishOptions(timestamp: true, frameId: true).hash)
        #expect(options != FrameMetadataPublishOptions(timestamp: true))

        let video = VideoPublishOptions(simulcast: false, frameMetadata: options)
        #expect(video == VideoPublishOptions(simulcast: false, frameMetadata: FrameMetadataPublishOptions(timestamp: true, frameId: true)))
        #expect(video.hash == VideoPublishOptions(simulcast: false, frameMetadata: FrameMetadataPublishOptions(timestamp: true, frameId: true)).hash)
        #expect(video != VideoPublishOptions(simulcast: false))
        #expect(VideoPublishOptions(simulcast: false).frameMetadata == nil)
    }

    @Test func frameMetadataComparesByValue() {
        #expect(FrameMetadata(userTimestampUs: 1, frameId: 2, userData: Data([3])) == FrameMetadata(userTimestampUs: 1, frameId: 2, userData: Data([3])))
        #expect(FrameMetadata(frameId: 2) != FrameMetadata(frameId: 3))
        #expect(FrameMetadata().isEmpty)
        #expect(FrameMetadata(userData: Data()).isEmpty)
        #expect(!FrameMetadata(userData: Data([0])).isEmpty)
    }
}
