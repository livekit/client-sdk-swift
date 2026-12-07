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
struct VideoEncoderFactoryTests {
    final class FakeEncoder: VideoEncoder, @unchecked Sendable {
        let implementationName = "FakeEncoder"
        private(set) var callback: VideoEncoderCallback?
        private(set) var setCallbackCount = 0
        private(set) var releaseCount = 0
        private(set) var lastFrameTypes: [EncodedVideoFrame.FrameType] = []

        func setCallback(_ callback: VideoEncoderCallback?) {
            self.callback = callback
            setCallbackCount += 1
        }

        func startEncode(with _: VideoEncoderSettings, numberOfCores _: Int) -> VideoEncoderStatus { .ok }

        func encode(_: VideoFrame, frameTypes: [EncodedVideoFrame.FrameType]) -> VideoEncoderStatus {
            lastFrameTypes = frameTypes
            return .ok
        }

        func setBitrate(_: UInt32, framerate _: UInt32) -> VideoEncoderStatus { .ok }

        func releaseEncoder() -> VideoEncoderStatus {
            releaseCount += 1
            return .ok
        }
    }

    final class FakeFactory: VideoEncoderFactory {
        let supportedCodecs: [VideoCodecInfo]
        let encoder: FakeEncoder

        init(_ codecs: [VideoCodecInfo], encoder: FakeEncoder = FakeEncoder()) {
            supportedCodecs = codecs
            self.encoder = encoder
        }

        func createEncoder(for _: VideoCodecInfo) -> (any VideoEncoder)? { encoder }
    }

    let h264 = VideoCodecInfo(name: "H264", parameters: ["packetization-mode": "1"])

    func makeEncodedFrame(packetizationMode: EncodedVideoFrame.PacketizationMode? = nil, qp: Int? = nil) -> EncodedVideoFrame {
        EncodedVideoFrame(data: Data([0, 0, 0, 1, 0x65]),
                          dimensions: Dimensions(width: 16, height: 16),
                          rtpTimestamp: 90000,
                          frameType: .key,
                          qp: qp,
                          packetizationMode: packetizationMode)
    }

    func makeRTCFrame() throws -> LKRTCVideoFrame {
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixelBuffer)
        let buffer = try LKRTCCVPixelBuffer(pixelBuffer: #require(pixelBuffer))
        let frame = LKRTCVideoFrame(buffer: buffer, rotation: ._0, timeStampNs: 1_000_000)
        frame.timeStamp = 90000
        return frame
    }

    // MARK: - set(videoEncoderFactory:) validation

    @Test func rejectsEmptyCodecList() {
        let error = #expect(throws: LiveKitError.self) {
            try LiveKitSDK.set(videoEncoderFactory: FakeFactory([]))
        }
        #expect(error?.type == .invalidParameter)
    }

    @Test(arguments: ["VP8", "VP9", "AV1"])
    func rejectsUnbridgeableCodec(name: String) {
        let error = #expect(throws: LiveKitError.self) {
            try LiveKitSDK.set(videoEncoderFactory: FakeFactory([VideoCodecInfo(name: name)]))
        }
        #expect(error?.type == .invalidParameter)
    }

    // MARK: - Codec normalization

    @Test func h264WithoutPacketizationModeAdvertisesModeOne() {
        let normalized = VideoCodecInfo(name: "H264").normalizedForAdvertising()
        #expect(normalized.parameters["packetization-mode"] == "1")
    }

    @Test func explicitPacketizationModeIsKept() {
        let codec = VideoCodecInfo(name: "H264", parameters: ["packetization-mode": "0"])
        #expect(codec.normalizedForAdvertising().parameters["packetization-mode"] == "0")
        #expect(codec.negotiatedPacketizationMode == .singleNalUnit)
        #expect(h264.negotiatedPacketizationMode == .nonInterleaved)
    }

    @Test func h265IsNotNormalized() {
        let codec = VideoCodecInfo(name: "H265")
        #expect(codec.normalizedForAdvertising().parameters.isEmpty)
    }

    // MARK: - Factory adapter

    @Test func adapterDeclinesCodecsItDidNotAdvertise() {
        let adapter = VideoEncoderFactoryAdapter(factory: FakeFactory([h264]), supportedCodecs: [h264])
        #expect(adapter.supportedCodecs().map(\.name) == ["H264"])
        #expect(adapter.createEncoder(h264.toRTCType()) != nil)
        #expect(adapter.createEncoder(VideoCodecInfo(name: "VP8").toRTCType()) == nil)
        #expect(adapter.createEncoder(VideoCodecInfo(name: "H265").toRTCType()) == nil)
    }

    @Test func adapterUsesSnapshotNotFactoryList() {
        // The factory claims H264 and VP8, but only the validated snapshot counts.
        let factory = FakeFactory([h264, VideoCodecInfo(name: "VP8")])
        let adapter = VideoEncoderFactoryAdapter(factory: factory, supportedCodecs: [h264])
        #expect(adapter.supportedCodecs().map(\.name) == ["H264"])
        #expect(adapter.createEncoder(VideoCodecInfo(name: "VP8").toRTCType()) == nil)
    }

    // MARK: - Encoder adapter

    @Test func frameTypesKeepArityAndMapUnknownToDelta() throws {
        let factory = FakeFactory([h264])
        let encoder = try #require(VideoEncoderFactoryAdapter(factory: factory, supportedCodecs: [h264]).createEncoder(h264.toRTCType()))
        // Key, an audio frame type WebRTC never sends for video, delta.
        let status = try encoder.encode(makeRTCFrame(), codecSpecificInfo: nil, frameTypes: [3, 1, 4])
        #expect(status == VideoEncoderStatus.ok.rawValue)
        #expect(factory.encoder.lastFrameTypes == [.key, .delta, .delta])
    }

    // MARK: - Capture time

    /// Encodes frames with these RTP timestamps and capture times, then returns the capture time
    /// each encoded frame with `deliveredRtpTimestamps` reports to WebRTC.
    func reportedCaptureTimes(encoding frames: [(rtpTimestamp: UInt32, timeStampNs: Int64)],
                              delivering deliveredRtpTimestamps: [UInt32]) throws -> [Int64]
    {
        let factory = FakeFactory([h264])
        let encoder = try #require(VideoEncoderFactoryAdapter(factory: factory, supportedCodecs: [h264]).createEncoder(h264.toRTCType()))
        let reported = StateSync([Int64]())
        encoder.setCallback { image, _ in reported.mutate { $0.append(image.captureTimeMs) }; return true }

        for frame in frames {
            let rtcFrame = try makeRTCFrame()
            let timed = LKRTCVideoFrame(buffer: rtcFrame.buffer, rotation: ._0, timeStampNs: frame.timeStampNs)
            timed.timeStamp = Int32(bitPattern: frame.rtpTimestamp)
            _ = encoder.encode(timed, codecSpecificInfo: nil, frameTypes: [3])
        }
        for rtpTimestamp in deliveredRtpTimestamps {
            let encoded = EncodedVideoFrame(data: Data([0, 0, 0, 1, 0x65]),
                                            dimensions: Dimensions(width: 16, height: 16),
                                            rtpTimestamp: rtpTimestamp,
                                            frameType: .key)
            _ = factory.encoder.callback?(encoded)
        }
        return reported.read { $0 }
    }

    /// The frame metadata send transformer finds its values by capture time, which app encoders
    /// don't set, so the adapter has to.
    @Test func encodedFramesReportTheCaptureTimeOfTheirInput() throws {
        let reported = try reportedCaptureTimes(encoding: [(90000, 5_000_000_000), (93000, 5_033_000_000)],
                                                delivering: [93000, 90000, 90000])
        // In ms, like the VideoToolbox encoders; a second output for the same input still finds it.
        #expect(reported == [5033, 5000, 5000])
    }

    @Test func unknownRtpTimestampReportsNoCaptureTime() throws {
        let reported = try reportedCaptureTimes(encoding: [(90000, 5_000_000_000)], delivering: [12345])
        #expect(reported == [0])
    }

    /// Frames the encoder drops never come back, so their entries leave by capacity.
    @Test func oldestCaptureTimesAreEvictedPastTheCap() throws {
        let capacity = VideoEncoderAdapter.CaptureTimes.capacity
        // Frame n has RTP timestamp n and capture time n ms.
        let frames: [(rtpTimestamp: UInt32, timeStampNs: Int64)] = (1 ... capacity + 1).map { n in
            let timeStampNs = Int64(n) * 1_000_000
            return (rtpTimestamp: UInt32(n), timeStampNs: timeStampNs)
        }
        let reported = try reportedCaptureTimes(encoding: frames, delivering: [1, 2, UInt32(capacity + 1)])
        #expect(reported == [0, 2, Int64(capacity + 1)])
    }

    @Test func callbackIsAttachedOnceAndDroppedAfterRelease() throws {
        let factory = FakeFactory([h264])
        let encoder = try #require(VideoEncoderFactoryAdapter(factory: factory, supportedCodecs: [h264]).createEncoder(h264.toRTCType()))
        let delivered = StateSync(0)

        encoder.setCallback { _, _ in delivered.mutate { $0 += 1 }; return true }
        encoder.setCallback { _, _ in delivered.mutate { $0 += 1 }; return true }
        // Consecutive registrations reuse the closure handed to the encoder.
        #expect(factory.encoder.setCallbackCount == 1)

        let frame = makeEncodedFrame()
        #expect(factory.encoder.callback?(frame) == true)
        #expect(delivered.read { $0 } == 1)

        // Release clears the box: a stale delivery is dropped without reaching WebRTC.
        _ = encoder.release()
        #expect(factory.encoder.callback?(frame) == false)
        #expect(delivered.read { $0 } == 1)

        // Registering again after release attaches a fresh closure.
        encoder.setCallback { _, _ in true }
        #expect(factory.encoder.setCallbackCount == 2)
        #expect(factory.encoder.callback?(frame) == true)

        // Clearing forwards nil to the encoder.
        encoder.setCallback(nil)
        #expect(factory.encoder.callback == nil)
    }

    // MARK: - Encoded frame conversion

    @Test func codecInfoFollowsEncoderCodec() {
        let (image, info) = makeEncodedFrame().toRTCType(codec: h264)
        #expect(image.timeStamp == 90000)
        #expect(image.frameType == .videoFrameKey)
        #expect(image.qp.intValue == -1)
        let h264Info = info as? LKRTCCodecSpecificInfoH264
        #expect(h264Info?.packetizationMode == .nonInterleaved)
    }

    @Test func packetizationModeFollowsNegotiatedParameterThenFrame() {
        let modeZero = VideoCodecInfo(name: "H264", parameters: ["packetization-mode": "0"])
        let (_, negotiated) = makeEncodedFrame().toRTCType(codec: modeZero)
        #expect((negotiated as? LKRTCCodecSpecificInfoH264)?.packetizationMode == .singleNalUnit)

        let (_, explicit) = makeEncodedFrame(packetizationMode: .singleNalUnit).toRTCType(codec: h264)
        #expect((explicit as? LKRTCCodecSpecificInfoH264)?.packetizationMode == .singleNalUnit)
    }

    @Test func h265GetsH265Info() {
        let (image, info) = makeEncodedFrame(qp: 30).toRTCType(codec: VideoCodecInfo(name: "H265"))
        #expect(info is LKRTCCodecSpecificInfoH265)
        #expect(image.qp.intValue == 30)
    }

    @Test func withUnsafePlanesExposesPlanesAndReturnsBodyResult() throws {
        let frame = try #require(makeRTCFrame().toLKType())
        let i420 = try #require(frame.buffer.toI420())

        let geometry = i420.withUnsafePlanes { planes in
            (Int(planes.width), Int(planes.height), Int(planes.strideY), planes.dataY[0])
        }

        #expect(geometry.0 == 16)
        #expect(geometry.1 == 16)
        #expect(geometry.2 >= 16)
    }

    @Test(arguments: [
        // Same profile at another level is still the same codec.
        (["profile-level-id": "42e034", "packetization-mode": "1"], true),
        // Absent profile-level-id means constrained baseline, as in WebRTC.
        (["packetization-mode": "1"], true),
        // A VideoToolbox high profile format the factory never advertised.
        (["profile-level-id": "640c1f", "packetization-mode": "1"], false),
        // Same profile but single NAL unit mode.
        (["profile-level-id": "42e01f", "packetization-mode": "0"], false),
    ])
    func adapterMatchesH264ByProfileAndPacketizationMode(parameters: [String: String], accepted: Bool) {
        let constrainedBaseline = VideoCodecInfo(name: "H264",
                                                 parameters: ["profile-level-id": "42e01f", "packetization-mode": "1"])
        let adapter = VideoEncoderFactoryAdapter(factory: FakeFactory([constrainedBaseline]),
                                                 supportedCodecs: [constrainedBaseline])

        let negotiated = VideoCodecInfo(name: "H264", parameters: parameters)
        #expect((adapter.createEncoder(negotiated.toRTCType()) != nil) == accepted)
    }

    @Test(arguments: [
        (["profile-id": "2"], ["profile-id": "1"], false),
        (["profile-id": "2"], [:], false),
        (["profile-id": "2", "level-id": "120"], ["profile-id": "2", "level-id": "93"], true),
        ([:], [:], true),
        ([:], ["profile-id": "1", "tier-flag": "0", "level-id": "93", "tx-mode": "SRST"], true),
        (["tier-flag": "1", "level-id": "120"], ["tier-flag": "0", "level-id": "120"], false),
        (["tier-flag": "1", "level-id": "120"], ["tier-flag": "1", "level-id": "150"], true),
        ([:], ["tx-mode": "MRST"], false),
        ([:], ["tx-mode": "srst"], true),
        (["profile-id": "01", "tier-flag": "00"], [:], true),
        (["profile-id": "invalid"], ["profile-id": "invalid"], false),
        (["profile-id": "0"], ["profile-id": "0"], false),
        (["tier-flag": "2"], ["tier-flag": "2"], false),
        (["level-id": "invalid"], [:], false),
        (["tier-flag": "1"], ["tier-flag": "1"], false),
    ])
    func adapterMatchesH265FormatParameters(advertised: [String: String], negotiated: [String: String], accepted: Bool) {
        let custom = VideoCodecInfo(name: "H265", parameters: advertised)
        let requested = VideoCodecInfo(name: "h265", parameters: negotiated)
        let adapter = VideoEncoderFactoryAdapter(factory: FakeFactory([custom]), supportedCodecs: [custom])

        #expect((adapter.createEncoder(requested.toRTCType()) != nil) == accepted)
        #expect(custom.isSameCodec(as: requested) == accepted)
        #expect(requested.isSameCodec(as: custom) == accepted)
        #expect(adapter.supportedCodecs().map { VideoCodecInfo(fromRTCType: $0) } == [custom])
    }

    @Test func exclusiveFactoryAdvertisesOnlyCustomCodecs() {
        let adapter = VideoEncoderFactoryAdapter(factory: FakeFactory([h264]), supportedCodecs: [h264])
        // Called through the protocol, as WebRTC's native factory wrapper does.
        let factory: any LKRTCVideoEncoderFactory = ExclusiveVideoEncoderFactory(adapter: adapter)

        #expect(factory.supportedCodecs().map(\.name) == ["H264"])
    }
}
