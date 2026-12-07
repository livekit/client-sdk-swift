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

/// Metadata sent along with a single video frame.
///
/// A field set to 0, or a `nil` or empty ``userData``, isn't sent.
@objcMembers
public final class FrameMetadata: NSObject, Sendable {
    /// A timestamp in microseconds. By default, the publisher's capture time as wall-clock time.
    /// See ``FrameMetadataPublishOptions/timestamp``.
    public let userTimestampUs: UInt64

    /// A frame ID. By default, a counter. See ``FrameMetadataPublishOptions/frameId``.
    public let frameId: UInt32

    /// Bytes supplied by the publishing app. See ``FrameMetadataPublishOptions/userData``.
    public let userData: Data?

    public init(userTimestampUs: UInt64 = 0, frameId: UInt32 = 0, userData: Data? = nil) {
        self.userTimestampUs = userTimestampUs
        self.frameId = frameId
        self.userData = userData
    }

    var isEmpty: Bool {
        userTimestampUs == 0 && frameId == 0 && (userData?.isEmpty ?? true)
    }

    override public func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? Self else { return false }
        return userTimestampUs == other.userTimestampUs &&
            frameId == other.frameId &&
            userData == other.userData
    }

    override public var hash: Int {
        var hasher = Hasher()
        hasher.combine(userTimestampUs)
        hasher.combine(frameId)
        hasher.combine(userData)
        return hasher.finalize()
    }
}

/// Declares which frame metadata to send with a published video track. Subscribers read it with
/// ``RemoteVideoTrack/lookupFrameMetadata(rtpTimestamp:)``.
///
/// Each option turns on the associated ``FrameMetadata`` field, which the SDK fills in by default.
/// To send your own values, use ``LocalVideoTrack/frameMetadataProvider``. They're sent even for a
/// field whose option is off, as long as at least one option is on.
@objcMembers
public final class FrameMetadataPublishOptions: NSObject, Sendable {
    /// Send a timestamp with each frame. By default it's the frame's capture time, in wall-clock
    /// microseconds. If your video processor changes frame timestamps, supply your own.
    ///
    /// For a broadcast screen share (the ReplayKit extension), the default is the time the frame
    /// reached the app, not when it was captured. Frames passed to ``BufferCapturer`` with their own
    /// timestamps need those timestamps to use the system uptime clock.
    public let timestamp: Bool

    /// Send a frame ID with each frame. By default it's a counter kept by the track's
    /// ``LocalVideoTrack/capturer``: it starts at 1, keeps counting across an unpublish and
    /// republish, and is shared by tracks made with `clone()`. IDs skip frames that are dropped, and
    /// can repeat when a subscriber switches simulcast layers.
    public let frameId: Bool

    /// Send user data, which you supply. **It isn't encrypted, even with end-to-end encryption.**
    /// Each frame can carry up to 232 bytes, or 248 with the other options off. User data that
    /// doesn't fit, or that would form an H.264 or H.265 start code, is dropped from that frame.
    public let userData: Bool

    public init(timestamp: Bool = false, frameId: Bool = false, userData: Bool = false) {
        self.timestamp = timestamp
        self.frameId = frameId
        self.userData = userData
    }

    var hasFeatures: Bool { timestamp || frameId || userData }

    var packetTrailerFeatures: [Livekit_PacketTrailerFeature] {
        var features: [Livekit_PacketTrailerFeature] = []
        if timestamp { features.append(.ptfUserTimestamp) }
        if frameId { features.append(.ptfFrameID) }
        if userData { features.append(.ptfUserData) }
        return features
    }

    override public func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? Self else { return false }
        return timestamp == other.timestamp &&
            frameId == other.frameId &&
            userData == other.userData
    }

    override public var hash: Int {
        var hasher = Hasher()
        hasher.combine(timestamp)
        hasher.combine(frameId)
        hasher.combine(userData)
        return hasher.finalize()
    }
}

/// A frame metadata field that a publisher declared for a video track, so that subscribers know
/// to expect it. See ``TrackPublication/frameMetadataFeatures``.
@objc
public enum FrameMetadataFeature: Int, Sendable {
    /// Frames carry a timestamp. See ``FrameMetadata/userTimestampUs``.
    case timestamp
    /// Frames carry a frame ID. See ``FrameMetadata/frameId``.
    case frameId
    /// Frames carry user data. See ``FrameMetadata/userData``.
    case userData

    /// `nil` for a value this SDK build doesn't know, so a publisher declaring a newer feature isn't
    /// an error.
    init?(_ feature: Livekit_PacketTrailerFeature) {
        switch feature {
        case .ptfUserTimestamp: self = .timestamp
        case .ptfFrameID: self = .frameId
        case .ptfUserData: self = .userData
        default: return nil
        }
    }
}

/// Supplies frame metadata for a local video track, through
/// ``LocalVideoTrack/frameMetadataProvider``.
///
/// It's called for every frame on the capturer's processing queue, so keep it fast and
/// non-blocking.
@objc
public protocol FrameMetadataProvider: AnyObject, Sendable {
    /// - Parameters:
    ///   - frame: The frame about to be encoded. Its properties are only visible from Swift.
    ///   - current: The values so far: any metadata a ``VideoProcessor`` set on the frame, with the
    ///     defaults turned on in ``FrameMetadataPublishOptions`` filled into fields that are 0.
    /// - Returns: New values to send instead of `current`, or `nil` to send `current`. A field set
    ///   to 0 isn't sent.
    func provide(frame: VideoFrame, current: FrameMetadata) -> FrameMetadata?
}

// MARK: - Conversion

extension FrameMetadata {
    func toRTCType() -> LKRTCFrameMetadata {
        LKRTCFrameMetadata(userTimestampUs: userTimestampUs, frameId: frameId, userData: userData)
    }
}

extension LKRTCFrameMetadata {
    func toLKType() -> FrameMetadata {
        FrameMetadata(userTimestampUs: userTimestampUs, frameId: frameId, userData: userData)
    }
}
