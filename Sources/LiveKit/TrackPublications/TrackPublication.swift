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

#if !COCOAPODS && !LK_XCFRAMEWORK
import LiveKitNanopb
#endif
import Combine
import Foundation

@objcMembers
public class TrackPublication: NSObject, @unchecked Sendable, ObservableObject, Loggable {
    // MARK: - Public properties

    public var sid: Track.Sid { _state.sid }

    public var kind: Track.Kind { _state.kind }

    public var source: Track.Source { _state.source }

    public var name: String { _state.name }

    public var track: Track? { _state.track }

    public var isMuted: Bool { track?._state.isMuted ?? false }

    public var streamState: StreamState { _state.streamState }

    /// video-only
    public var dimensions: Dimensions? { _state.dimensions }

    public var isSimulcasted: Bool { _state.isSimulcasted }

    /// MIME type of the ``Track``.
    public var mimeType: String { _state.mimeType }

    public var isSubscribed: Bool { _state.track != nil }

    public var encryptionType: EncryptionType { _state.encryptionType }

    /// The frame metadata the publisher declared it sends with this video track. Values this SDK
    /// does not recognize are omitted. Objective-C callers can use ``frameMetadataFeatureNumbers``.
    public var frameMetadataFeatures: [FrameMetadataFeature] {
        (_state.latestInfo?.packetTrailerFeatures ?? []).compactMap(FrameMetadataFeature.init)
    }

    /// Objective-C accessor for ``frameMetadataFeatures``: each feature as its
    /// ``FrameMetadataFeature`` raw value.
    @objc(frameMetadataFeatures) public var frameMetadataFeatureNumbers: [NSNumber] {
        frameMetadataFeatures.map { NSNumber(value: $0.rawValue) }
    }

    /// Whether the publisher declared any frame metadata, including features this SDK does not
    /// recognize: their trailers still have to be stripped.
    var declaresFrameMetadata: Bool {
        !(_state.latestInfo?.packetTrailerFeatures.isEmpty ?? true)
    }

    // MARK: - Internal

    let queue = DispatchQueue(label: "LiveKitSDK.publication", qos: .default)

    /// Reference to the ``Participant`` this publication belongs to.
    weak var participant: Participant?

    struct State: Equatable, Hashable {
        let sid: Track.Sid
        let kind: Track.Kind
        let source: Track.Source

        var track: Track?
        var name: String
        var mimeType: String
        var isSimulcasted: Bool = false
        var dimensions: Dimensions?
        // subscription permission
        var isSubscriptionAllowed = true
        //
        var streamState: StreamState = .paused
        var trackSettings = TrackSettings()
        //
        var isSendingTrackSettings: Bool = false

        // Only for RemoteTrackPublications
        // user's preference to subscribe or not
        var isSubscribePreferred: Bool?
        var isMetadataMuted: Bool = false
        var encryptionType: EncryptionType = .none

        var latestInfo: Livekit_TrackInfo?

        var audioTrackFeatures: Set<Livekit_AudioTrackFeature>?
    }

    let _state: StateSync<State>

    init(info: Livekit_TrackInfo, participant: Participant) {
        _state = StateSync(State(
            sid: Track.Sid(from: info.sid),
            kind: info.type.toLKType(),
            source: info.source.toLKType(),
            name: info.name,
            mimeType: info.mimeType,
            isSimulcasted: info.simulcast,
            dimensions: info.type == .video ? Dimensions(width: Int32(info.width), height: Int32(info.height)) : nil,
            isMetadataMuted: info.muted,
            encryptionType: info.encryption.toLKType(),
            // owned: `info` is a view into the decoded signal message, which a
            // stored view would pin for this publication's whole lifetime
            latestInfo: info.owned(),
            audioTrackFeatures: Set(info.audioFeatures),
        ))

        self.participant = participant

        super.init()

        // trigger events when state mutates
        _state.onDidMutate = { [weak self] newState, oldState in
            guard let self else { return }

            if newState.streamState != oldState.streamState,
               let participant = self.participant as? RemoteParticipant,
               let room = participant._room,
               let trackPublication = self as? RemoteTrackPublication
            {
                participant.delegates.notify(label: { "participant.didUpdate \(trackPublication) streamState: \(newState.streamState)" }) {
                    $0.participant?(participant, trackPublication: trackPublication, didUpdateStreamState: newState.streamState)
                }
                room.delegates.notify(label: { "room.didUpdate \(trackPublication) streamState: \(newState.streamState)" }) {
                    $0.room?(room, participant: participant, trackPublication: trackPublication, didUpdateStreamState: newState.streamState)
                }
            }

            notifyObjectWillChange()
        }
    }

    func notifyObjectWillChange() {
        // Notify UI that the object has changed
        Task { @MainActor in
            // Notify TrackPublication
            self.objectWillChange.send()

            if let participant = self.participant {
                // Notify Participant
                participant.objectWillChange.send()

                if let room = participant._room {
                    // Notify Room
                    room.objectWillChange.send()
                }
            }
        }
    }

    func updateFromInfo(info: Livekit_TrackInfo) {
        _state.mutate {
            // only muted and name can conceivably update
            $0.name = info.name
            $0.isSimulcasted = info.simulcast
            $0.mimeType = info.mimeType
            $0.dimensions = info.type == .video ? Dimensions(width: Int32(info.width), height: Int32(info.height)) : nil

            // store the whole info (owned: `info` is a view into the decoded
            // signal message, which it would otherwise pin in memory)
            $0.latestInfo = info.owned()
        }
    }

    @discardableResult
    func set(track newValue: Track?) async -> Track? {
        // keep ref to old value
        let oldValue = track
        // continue only if updated
        guard track != newValue else { return oldValue }
        log("\(String(describing: oldValue)) -> \(String(describing: newValue))")

        // listen for visibility updates
        track?.remove(delegate: self)
        newValue?.add(delegate: self)

        _state.mutate { $0.track = newValue }

        // An unsubscribed track's lookups return nil, rather than stale frames from its cache.
        (oldValue as? RemoteVideoTrack)?.frameMetadataTransformer.mutate { $0 = nil }

        return oldValue
    }
}

// MARK: - TrackDelegate

extension TrackPublication: TrackDelegateInternal {
    func track(_ track: Track, didMutateState newState: Track.State, oldState: Track.State) {
        // Notify on UI updating changes
        if newState.isMuted != oldState.isMuted {
            log("Track didMutateState newState: \(newState), oldState: \(oldState), kind: \(track.kind)")
            notifyObjectWillChange()
        }
    }

    public func track(_: Track, didUpdateIsMuted isMuted: Bool, shouldSendSignal: Bool) {
        log("isMuted: \(isMuted) shouldSendSignal: \(shouldSendSignal)")

        Task.detachedDiscarding {
            let participant = try await self.requireParticipant()
            let room = try participant.requireRoom()

            if shouldSendSignal {
                try await room.signalClient.sendMuteTrack(trackSid: self.sid, muted: isMuted)
            }

            participant.delegates.notify {
                $0.participant?(participant, trackPublication: self, didUpdateIsMuted: isMuted)
            }
            room.delegates.notify {
                $0.room?(room, participant: participant, trackPublication: self, didUpdateIsMuted: self.isMuted)
            }

            // TrackPublication.isMuted is a computed property depending on Track.isMuted
            // so emit event on TrackPublication when Track.isMuted updates
            Task { @MainActor in
                self.objectWillChange.send()
            }
        }
    }
}

// MARK: - Internal helpers

extension TrackPublication {
    func requireParticipant() async throws -> Participant {
        guard let participant else {
            log("Participant is nil", .error)
            throw LiveKitError(.invalidState, message: "Participant is nil")
        }

        return participant
    }
}
