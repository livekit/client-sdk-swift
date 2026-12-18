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

@objc
public enum SubscriptionState: Int, Codable {
    case subscribed
    case notAllowed
    case unsubscribed
}

@objcMembers
public class RemoteTrackPublication: TrackPublication, @unchecked Sendable {
    // MARK: - Public

    public var isSubscriptionAllowed: Bool { _state.isSubscriptionAllowed }

    public var isEnabled: Bool { _state.trackSettings.isEnabled }

    override public var isMuted: Bool { track?.isMuted ?? _state.isMetadataMuted }

    // MARK: - Private

    // adaptiveStream
    // this must be on .main queue
    private var _asTimer = AsyncTimer(interval: 0.3)

    /// Runs track settings updates one at a time.
    private let _trackSettingsSerialRunner = SerialRunnerActor<Void>()

    override func updateFromInfo(info: Livekit_TrackInfo) {
        super.updateFromInfo(info: info)
        track?.set(muted: info.muted)
        set(metadataMuted: info.muted)
    }

    override public var isSubscribed: Bool {
        if !isSubscriptionAllowed { return false }
        return _state.isSubscribePreferred != false && super.isSubscribed
    }

    var isDesired: Bool {
        _state.isSubscribePreferred != false
    }

    public var subscriptionState: SubscriptionState {
        if !isSubscriptionAllowed { return .notAllowed }
        return isSubscribed ? .subscribed : .unsubscribed
    }

    /// Subscribe or unsubscribe from this track.
    public func set(subscribed newValue: Bool) async throws {
        guard _state.isSubscribePreferred != newValue else { return }

        let participant = try await requireParticipant()
        let room = try participant.requireRoom()

        guard let participantSid = participant.sid else { return }

        _state.mutate { $0.isSubscribePreferred = newValue }

        if !newValue {
            // Proactively clear the track. In single PC mode the transceiver is
            // reused (direction changes) rather than removed, so the WebRTC
            // didRemove(rtpReceiver:) callback may never fire.
            await set(track: nil)
        }

        try await room.signalClient.sendUpdateSubscription(participantSid: participantSid,
                                                           trackSid: sid,
                                                           isSubscribed: newValue)
    }

    /// Enable or disable server from sending down data for this track.
    ///
    /// This is useful when the participant is off screen, you may disable streaming down their video to reduce bandwidth requirements.
    public func set(enabled newValue: Bool) async throws {
        // Attempt to set the new settings, a no-op if already the desired value
        try await send(trackSettings: { $0.copyWith(isEnabled: .value(newValue)) }, skipIfUnchanged: true, checkUserCanModify: true)
    }

    /// Set preferred video FPS for this track.
    public func set(preferredFPS newValue: UInt) async throws {
        // Attempt to set the new settings, a no-op if already the desired value
        try await send(trackSettings: { $0.copyWith(preferredFPS: .value(newValue)) }, skipIfUnchanged: true, checkUserCanModify: true)
    }

    /// Set preferred video dimensions for this track.
    ///
    /// Based on this value, server will decide which layer to send.
    /// Use ``RemoteTrackPublication/set(videoQuality:)`` to explicitly set layer instead.
    public func set(preferredDimensions newValue: Dimensions) async throws {
        // Attempt to set the new settings, a no-op if already the desired value
        try await send(trackSettings: { $0.copyWith(dimensions: .value(newValue)) }, skipIfUnchanged: true, checkUserCanModify: true)
    }

    /// For tracks that support simulcasting, adjust subscribed quality.
    ///
    /// This indicates the highest quality the client can accept. if network
    /// bandwidth does not allow, server will automatically reduce quality to
    /// optimize for uninterrupted video.
    public func set(videoQuality newValue: VideoQuality) async throws {
        // Attempt to set the new settings, a no-op if already the desired value
        try await send(trackSettings: { $0.copyWith(videoQuality: .value(newValue)) }, skipIfUnchanged: true, checkUserCanModify: true)
    }

    @discardableResult
    override func set(track newValue: Track?) async -> Track? {
        log("RemoteTrackPublication set track: \(String(describing: newValue))")

        let oldValue = await super.set(track: newValue)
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
                log("[adaptiveStream] did reset trackSettings: \(_state.trackSettings), kind: \(newValue.kind)")

                // a new server subscription starts from defaults, so send what was requested again
                let state = _state.copy()
                if Self.shouldReplayTrackSettings(adaptiveStream: isAdaptiveStreamEnabled, hasManualTrackSettings: state.hasManualTrackSettings, fecProtection: state.fecProtection) {
                    Task { [weak self] in await self?.replayTrackSettings() }
                }

                // start adaptiveStream timer only if it's a video track
                if isAdaptiveStreamEnabled {
                    _asTimer.setTimerBlock { [weak self] in
                        await self?.onAdaptiveStreamTimer()
                    }
                    _asTimer.restart()
                }

                // if new Track has been set to this RemoteTrackPublication,
                // update the Track's muted state from the latest info.
                newValue.set(muted: _state.isMetadataMuted,
                             notify: false)
            }

            if oldValue != nil, newValue == nil,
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
        guard _state.isMetadataMuted != newValue else { return }

        guard let participant, let room = participant._room else {
            log("Participant is nil", .warning)
            return
        }

        _state.mutate { $0.isMetadataMuted = newValue }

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
        guard _state.isSubscriptionAllowed != newValue else { return }
        _state.mutate { $0.isSubscriptionAllowed = newValue }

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
        let adaptiveStream = isAdaptiveStreamEnabled
        _state.mutate {
            // Without adaptive stream, settings the user sent are kept for the new track
            guard adaptiveStream || !$0.hasManualTrackSettings else { return }
            $0.trackSettings = .initial(adaptiveStream: adaptiveStream)
        }
    }

    /// Sends the track settings `update` derives from the current ones, along with `fecProtection`
    /// when given or the requested FEC protection otherwise.
    ///
    /// Updates run one at a time, and each derives its settings from the state the previous one
    /// left, so concurrent updates neither fail nor overwrite each other.
    ///
    /// With `skipIfUnchanged`, an update that changes nothing, judged against the state the previous
    /// update left, sends nothing.
    ///
    /// With `checkUserCanModify`, an update that changes something throws unless the user can modify
    /// the track settings. An update that changes nothing returns without the check.
    func send(trackSettings update: @escaping @Sendable (TrackSettings) -> TrackSettings = { $0 },
              fecProtection: ValueOrAbsent<FECProtection?> = .absent,
              skipIfUnchanged: Bool = false,
              checkUserCanModify: Bool = false) async throws
    {
        let participant = try await requireParticipant()
        let room = try participant.requireRoom()
        let isManual = !isAdaptiveStreamEnabled

        try await _trackSettingsSerialRunner.run { [weak self] in
            guard let self else { return }
            if checkUserCanModify {
                let changesNothing = _state.read {
                    update($0.trackSettings) == $0.trackSettings && fecProtection.value(ifAbsent: $0.fecProtection) == $0.fecProtection
                }
                if changesNothing { return }
                try await checkUserCanModifyTrackSettings()
            }
            let changes = _state.mutate { state -> TrackSettingsChange? in
                let previous = state
                let newSettings = update(state.trackSettings)
                let newFECProtection = fecProtection.value(ifAbsent: state.fecProtection)
                if skipIfUnchanged, newSettings == state.trackSettings, newFECProtection == state.fecProtection {
                    return nil
                }
                state.trackSettings = newSettings
                state.fecProtection = newFECProtection
                state.hasManualTrackSettings = state.hasManualTrackSettings || isManual
                return TrackSettingsChange(previous: previous, trackSettings: newSettings, fecProtection: newFECProtection)
            }
            guard let changes else { return }
            let previous = changes.previous
            let newValue = changes.trackSettings
            let newFECProtection = changes.fecProtection
            log("[adaptiveStream] sending \(newValue), fecProtection: \(String(describing: newFECProtection)), sid: \(sid)")

            do {
                try await room.signalClient.sendUpdateTrackSettings(trackSid: sid, settings: newValue, fecProtection: newFECProtection)
            } catch {
                // Revert track settings on failure
                _state.mutate {
                    $0.trackSettings = previous.trackSettings
                    $0.fecProtection = previous.fecProtection
                    $0.hasManualTrackSettings = previous.hasManualTrackSettings
                }

                log("Failed to send track settings: \(newValue), sid: \(sid), error: \(error)")
            }
        }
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

        let newSettings = _state.trackSettings.copyWith(
            isEnabled: .value(isEnabled),
            dimensions: .value(dimensions),
        )

        guard _state.trackSettings != newSettings else {
            // no settings updated
            return
        }

        // keep old settings
        let oldSettings = _state.trackSettings
        // update state
        _state.mutate { $0.trackSettings = newSettings }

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
            try await send { [dimensions] in $0.copyWith(isEnabled: .value(isEnabled), dimensions: .value(dimensions)) }
        } catch {
            // Revert to old settings on failure
            _state.mutate { $0.trackSettings = oldSettings }
            log("[adaptiveStream] failed to send trackSettings, sid: \(sid) error: \(error)", .error)
        }
    }
}
