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

internal import LiveKitWebRTC
import Foundation

extension VideoCapturer {
    /// The state ``stampFrameMetadata(rtcFrame:frame:)`` reads, taken under one lock.
    private struct FrameMetadataStamping {
        let options: FrameMetadataPublishOptions
        let provider: FrameMetadataProvider?
        let frameId: UInt32
    }

    /// Starts (non-`nil` options with a feature on) or stops stamping frame metadata.
    func set(frameMetadataOptions: FrameMetadataPublishOptions?) {
        _state.mutate { $0.frameMetadataOptions = frameMetadataOptions }
    }

    /// Sets the frame metadata the video source sends: the frame's own values, with the enabled
    /// defaults filled into fields that are 0, then replaced by the provider's if it returns any.
    /// Runs after all processors, so one that builds new frames can't drop the defaults.
    func stampFrameMetadata(rtcFrame: LKRTCVideoFrame, frame: VideoFrame) -> LKRTCVideoFrame {
        let stamping = _state.mutate { state -> FrameMetadataStamping? in
            guard let options = state.frameMetadataOptions, options.hasFeatures else { return nil }
            var frameId: UInt32 = 0
            if options.frameId {
                frameId = state.nextFrameId
                state.nextFrameId = state.nextFrameId == .max ? 1 : state.nextFrameId + 1
            }
            return FrameMetadataStamping(options: options, provider: state.frameMetadataProvider, frameId: frameId)
        }
        guard let stamping else { return rtcFrame }

        let own = frame.metadata
        let ownTimestampUs = own?.userTimestampUs ?? 0
        let ownFrameId = own?.frameId ?? 0
        let current = FrameMetadata(
            userTimestampUs: ownTimestampUs != 0 ? ownTimestampUs
                : stamping.options.timestamp ? Self.wallClockUs(forTimeStampNs: frame.timeStampNs) : 0,
            frameId: ownFrameId != 0 ? ownFrameId : stamping.frameId,
            userData: own?.userData,
        )
        let metadata = stamping.provider?.provide(frame: frame, current: current) ?? current
        return rtcFrame.withMetadata(metadata.isEmpty ? nil : metadata.toRTCType())
    }

    /// The wall-clock time in microseconds of a capture timestamp. Capturers stamp frames with the
    /// system uptime clock, which is also WebRTC's clock on Apple platforms.
    static func wallClockUs(forTimeStampNs timeStampNs: Int64) -> UInt64 {
        let ageNs = createTimeStampNs() - timeStampNs
        let wallClockUs = Int64(Date().timeIntervalSince1970 * 1_000_000) - ageNs / 1000
        return UInt64(max(wallClockUs, 0))
    }
}
