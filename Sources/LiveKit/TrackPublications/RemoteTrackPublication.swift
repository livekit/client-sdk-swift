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

internal import LiveKitFFI
internal import LiveKitWebRTC

@objc
public enum SubscriptionState: Int, Codable {
    case subscribed
    case notAllowed
    case unsubscribed
}

@objcMembers
public class RemoteTrackPublication: TrackPublication, @unchecked Sendable {
    // MARK: - Public

    public var isSubscriptionAllowed: Bool { _localState.isSubscriptionAllowed }

    public var isEnabled: Bool { _localState.trackSettings.isEnabled }

    override public var isMuted: Bool { track?.isMuted ?? _localState.isMetadataMuted }

    // MARK: - Private

    // adaptiveStream
    // this must be on .main queue
    private var _asTimer = AsyncTimer(interval: 0.3)

    override func updateFromInfo(info: NativeTrackPublication) {
        super.updateFromInfo(info: info)
        track?.set(muted: info.isMuted)
        set(metadataMuted: info.isMuted)
    }

    override public var isSubscribed: Bool {
        if !isSubscriptionAllowed { return false }
        return _localState.isSubscribePreferred != false && super.isSubscribed
    }

    var isDesired: Bool {
        _localState.isSubscribePreferred != false
    }

    public var subscriptionState: SubscriptionState {
        if !isSubscriptionAllowed { return .notAllowed }
        return isSubscribed ? .subscribed : .unsubscribed
    }

    // swiftformat:disable unusedArguments

    /// Subscribe or unsubscribe from this track.
    public func set(subscribed newValue: Bool) async throws {
        let participant = try await requireParticipant()
        let room = try participant.requireRoom()
        guard let association = nativeAssociation else { throw LiveKitError(.invalidState) }
        do {
            let native = try room.requireNativeRoom()
            try await native.setPublicationSubscribed(publication: association, subscribed: newValue)
        } catch { throw LiveKitError.mappingNative(error) }
        _localState.mutate { $0.isSubscribePreferred = newValue }
    }

    // swiftformat:enable unusedArguments

    /// Enable or disable server from sending down data for this track.
    ///
    /// This is useful when the participant is off screen, you may disable streaming down their video to reduce bandwidth requirements.
    public func set(enabled newValue: Bool) async throws {
        // No-op if already the desired value
        let trackSettings = _localState.trackSettings
        guard trackSettings.isEnabled != newValue else { return }

        try await checkUserCanModifyTrackSettings()

        let settings = trackSettings.copyWith(isEnabled: .value(newValue))
        // Attempt to set the new settings
        try await send(trackSettings: settings)
    }

    /// Set preferred video FPS for this track.
    public func set(preferredFPS newValue: UInt) async throws {
        // No-op if already the desired value
        let trackSettings = _localState.trackSettings
        guard trackSettings.preferredFPS != newValue else { return }

        try await checkUserCanModifyTrackSettings()

        let settings = trackSettings.copyWith(preferredFPS: .value(newValue))
        // Attempt to set the new settings
        try await send(trackSettings: settings)
    }

    /// Set preferred video dimensions for this track.
    ///
    /// Based on this value, server will decide which layer to send.
    /// Use ``RemoteTrackPublication/set(videoQuality:)`` to explicitly set layer instead.
    public func set(preferredDimensions newValue: Dimensions) async throws {
        // No-op if already the desired value
        let trackSettings = _localState.trackSettings
        guard trackSettings.dimensions != newValue else { return }

        try await checkUserCanModifyTrackSettings()

        let settings = trackSettings.copyWith(dimensions: .value(newValue))
        // Attempt to set the new settings
        try await send(trackSettings: settings)
    }

    /// For tracks that support simulcasting, adjust subscribed quality.
    ///
    /// This indicates the highest quality the client can accept. if network
    /// bandwidth does not allow, server will automatically reduce quality to
    /// optimize for uninterrupted video.
    /// - Note: Completion means the request was accepted, not that the server selected this layer.
    ///   The native core ignores it for a track that is not simulcast.
    public func set(videoQuality newValue: VideoQuality) async throws {
        // No-op if already the desired value
        let trackSettings = _localState.trackSettings
        guard trackSettings.videoQuality != newValue else { return }

        try await checkUserCanModifyTrackSettings()

        let settings = trackSettings.copyWith(videoQuality: .value(newValue))
        // Attempt to set the new settings
        try await send(trackSettings: settings)
    }

    @discardableResult
    override func set(track newValue: Track?) -> Track? {
        set(track: newValue, notifyUnsubscribe: true)
    }

    @discardableResult
    func set(track newValue: Track?, notifyUnsubscribe: Bool) -> Track? {
        log("RemoteTrackPublication set track: \(String(describing: newValue))")

        let oldValue = super.set(track: newValue)
        if newValue != oldValue {
            // always suspend adaptiveStream timer first
            _asTimer.cancel()

            if let newValue {
                // Copy meta-data to track
                newValue._state.mutate {
                    $0.sid = sid
                    $0.dimensions = $0.dimensions == nil ? dimensions : $0.dimensions
                }

                // reset track settings, track is initially disabled only if adaptive stream and is a video track
                resetTrackSettings()

                log("[adaptiveStream] did reset trackSettings: \(_localState.trackSettings), kind: \(newValue.kind)")

                // start adaptiveStream timer only if it's a video track
                if isAdaptiveStreamEnabled {
                    _asTimer.setTimerBlock { [weak self] in
                        await self?.onAdaptiveStreamTimer()
                    }
                    _asTimer.restart()
                }

                // if new Track has been set to this RemoteTrackPublication,
                // update the Track's muted state from the latest info.
                newValue.set(muted: _localState.isMetadataMuted,
                             notify: false)
            }

            if notifyUnsubscribe, oldValue != nil, newValue == nil,
               let participant = participant as? RemoteParticipant,
               let room = participant._room
            {
                participant.delegates.notify(label: { "participant.didUnsubscribe \(self)" }) {
                    $0.participant?(participant, didUnsubscribeTrack: self)
                }
                room.delegates.notify(label: { "room.didUnsubscribe \(self)" }) {
                    $0.room?(room, participant: participant, didUnsubscribeTrack: self)
                }
            }
        }

        return oldValue
    }
}

// MARK: - Private

private extension RemoteTrackPublication {
    var isAdaptiveStreamEnabled: Bool { (participant?._room?._state.roomOptions ?? RoomOptions()).adaptiveStream && kind == .video }

    var engineConnectionState: ConnectionState {
        guard let participant, let room = participant._room else {
            log("Participant is nil", .warning)
            return .disconnected
        }

        return room._state.connectionState
    }

    func checkUserCanModifyTrackSettings() async throws {
        // adaptiveStream must be disabled and must be subscribed
        if isAdaptiveStreamEnabled || !isSubscribed {
            throw LiveKitError(.invalidState, message: "adaptiveStream must be disabled and track must be subscribed")
        }
    }
}

// MARK: - Internal

extension RemoteTrackPublication {
    func set(metadataMuted newValue: Bool) {
        guard _localState.isMetadataMuted != newValue else { return }

        guard let participant, let room = participant._room else {
            log("Participant is nil", .warning)
            return
        }

        _localState.mutate { $0.isMetadataMuted = newValue }

        // if track exists, track will emit the following events
        if track == nil {
            participant.delegates.notify(label: { "participant.didUpdatePublication isMuted: \(newValue)" }) {
                $0.participant?(participant, trackPublication: self, didUpdateIsMuted: newValue)
            }
            room.delegates.notify(label: { "room.didUpdatePublication isMuted: \(newValue)" }) {
                $0.room?(room, participant: participant, trackPublication: self, didUpdateIsMuted: newValue)
            }
        }
    }

    func set(subscriptionAllowed newValue: Bool) {
        guard _localState.isSubscriptionAllowed != newValue else { return }
        _localState.mutate { $0.isSubscriptionAllowed = newValue }

        guard let participant = participant as? RemoteParticipant, let room = participant._room else { return }
        participant.delegates.notify(label: { "participant.didUpdate permission: \(newValue)" }) {
            $0.participant?(participant, trackPublication: self, didUpdateIsSubscriptionAllowed: newValue)
        }
        room.delegates.notify(label: { "room.didUpdate permission: \(newValue)" }) {
            $0.room?(room, participant: participant, trackPublication: self, didUpdateIsSubscriptionAllowed: newValue)
        }
    }
}

// MARK: - TrackSettings

extension RemoteTrackPublication {
    // reset track settings
    func resetTrackSettings() {
        // track is initially disabled when adaptive stream is enabled
        let initiallyEnabled = !isAdaptiveStreamEnabled
        _localState.mutate { $0.trackSettings = TrackSettings(enabled: initiallyEnabled) }
    }

    // attempt to send track settings
    func send(trackSettings settings: TrackSettings) async throws {
        let previous = _localState.trackSettings
        guard settings.preferredFPS == previous.preferredFPS else {
            throw LiveKitError(.invalidParameter, message: "Native preferred FPS control is not exported")
        }
        let participant = try await requireParticipant()
        let room = try participant.requireRoom()
        guard let association = nativeAssociation else { throw LiveKitError(.invalidState) }
        do {
            let native = try room.requireNativeRoom()
            if settings.dimensions != previous.dimensions, settings.dimensions.width > 0, settings.dimensions.height > 0 {
                try await native.setPublicationVideoDimensions(publication: association, width: UInt32(settings.dimensions.width), height: UInt32(settings.dimensions.height))
            }
            // The server ignores quality for audio, so only video reaches the video-only native command.
            if settings.videoQuality != previous.videoQuality, kind == .video {
                try await native.setPublicationVideoQuality(publication: association, quality: settings.videoQuality.toNativeType())
            }
            if settings.isEnabled != previous.isEnabled {
                try await native.setPublicationEnabled(publication: association, enabled: settings.isEnabled)
            }
        } catch { throw LiveKitError.mappingNative(error) }
        _localState.mutate { $0.trackSettings = settings }
    }
}

// MARK: - Adaptive Stream

@MainActor
extension Collection<VideoRenderer> {
    func containsOneOrMoreAdaptiveStreamEnabledRenderers() -> Bool {
        // not visible if no entry
        if isEmpty { return false }
        // at least 1 entry should be visible
        return contains { $0.isAdaptiveStreamEnabled }
    }

    func largestSize() -> CGSize? {
        func maxCGSize(_ s1: CGSize, _ s2: CGSize) -> CGSize {
            CGSize(width: Swift.max(s1.width, s2.width),
                   height: Swift.max(s1.height, s2.height))
        }

        // use post-layout nativeRenderer's view size otherwise return nil
        // which results lower layer to be requested (enabled: true, dimensions: 0x0)
        return filter(\.isAdaptiveStreamEnabled)
            .compactMap { $0.adaptiveStreamSize != .zero ? $0.adaptiveStreamSize : nil }
            .reduce(into: nil as CGSize?) { previous, current in
                guard let unwrappedPrevious = previous else {
                    previous = current
                    return
                }
                previous = maxCGSize(unwrappedPrevious, current)
            }
    }
}

@MainActor
extension RemoteTrackPublication {
    // executed on .main
    private func onAdaptiveStreamTimer() async {
        // don't continue if the engine is disconnected
        guard engineConnectionState != .disconnected else {
            log("engine is disconnected")
            return
        }

        let videoRenderers = track?._state.videoRendererAdapters.objectEnumerator()?.allObjects.compactMap { ($0 as? VideoRendererAdapter)?.renderer } ?? []
        let isEnabled = videoRenderers.containsOneOrMoreAdaptiveStreamEnabledRenderers()
        var dimensions: Dimensions = .zero

        // compute the largest video view size
        if isEnabled, let maxSize = videoRenderers.largestSize() {
            dimensions = Dimensions(width: Int32(ceil(maxSize.width)),
                                    height: Int32(ceil(maxSize.height)))
        }

        let newSettings = _localState.trackSettings.copyWith(
            isEnabled: .value(isEnabled),
            dimensions: .value(dimensions),
        )

        guard _localState.trackSettings != newSettings else {
            // no settings updated
            return
        }

        // keep old settings
        let oldSettings = _localState.trackSettings
        // update state
        _localState.mutate { $0.trackSettings = newSettings }

        // log when flipping from enabled -> disabled
        if oldSettings.isEnabled, !newSettings.isEnabled {
            let viewsString = videoRenderers.enumerated().map { i, v in "videoRenderer\(i)(adaptiveStreamIsEnabled: \(v.isAdaptiveStreamEnabled), adaptiveStreamSize: \(v.adaptiveStreamSize))" }.joined(separator: ", ")
            log("[adaptiveStream] disabling sid: \(sid), videoRenderersCount: \(videoRenderers.count), \(viewsString)")
        }

        if let mediaTrack = track?.mediaTrack, mediaTrack.kind == kLKRTCMediaStreamTrackKindVideo {
            log("VideoTrack.shouldReceive: \(isEnabled)")
            await RTC.run { (mediaTrack.raw as? LKRTCVideoTrack)?.shouldReceive = isEnabled }
        }

        do {
            try await send(trackSettings: newSettings)
        } catch {
            // Revert to old settings on failure
            _localState.mutate { $0.trackSettings = oldSettings }
            log("[adaptiveStream] failed to send trackSettings, sid: \(sid) error: \(error)", .error)
        }
    }
}
