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

    public var isSimulcasted: Bool { _state.simulcasted }

    /// MIME type of the ``Track``.
    public var mimeType: String { _state.mimeType }

    public var isSubscribed: Bool { _state.track != nil }

    public var encryptionType: EncryptionType { _state.encryptionType }

    // MARK: - Internal

    let queue = DispatchQueue(label: "LiveKitSDK.publication", qos: .default)

    /// Reference to the ``Participant`` this publication belongs to.
    weak var participant: Participant?

    struct State: Equatable, Hashable {
        let sid: Track.Sid
        let kind: Track.Kind
        let source: Track.Source

        var name: String
        var mimeType: String
        var simulcasted: Bool
        var track: Track?
        var dimensions: Dimensions?
        // subscription permission
        var isSubscriptionAllowed = true
        //
        var streamState: StreamState = .paused
        var trackSettings = TrackSettings()
        /// `true` once settings were sent without adaptive stream. These are the user's choices and
        /// are kept when a new track attaches.
        var hasManualTrackSettings: Bool = false
        /// The FlexFEC protection requested for this track, `nil` until requested.
        /// Kept apart from ``trackSettings`` so that every update sends the latest request.
        var fecProtection: FECProtection?
        //
        var isSendingTrackSettings: Bool = false

        // Only for RemoteTrackPublications
        // user's preference to subscribe or not
        var isSubscribePreferred: Bool?
        var isMetadataMuted: Bool = false
        var encryptionType: EncryptionType = .none
    }

    let nativePublication: LiveKitFFI.TrackPublication?
    let _state: StateSync<State>

    init(info: LiveKitFFI.PublicationValues, participant: Participant, native: LiveKitFFI.TrackPublication? = nil) {
        nativePublication = native
        _state = StateSync(State(
            sid: Track.Sid(from: info.sid),
            kind: info.kind == .audio ? .audio : .video,
            source: info.source.lkType,
            name: info.name,
            mimeType: info.mimeType,
            simulcasted: info.simulcasted,
            dimensions: info.kind == .video ? Dimensions(width: Int32(info.width), height: Int32(info.height)) : nil,
            isMetadataMuted: participant is LocalParticipant ? native?.isMuted() ?? info.muted : info.muted,
            encryptionType: info.encryptionType.lkType,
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

            // An attached track invalidates its publication when the effective mute changes.
            if newState.track == nil || newState.isMetadataMuted == oldState.isMetadataMuted {
                notifyObjectWillChange()
            }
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

    func applyMuted(_ muted: Bool) {
        (self as? RemoteTrackPublication)?.set(metadataMuted: muted)
        track?.set(muted: muted)
    }

    func updateFromInfo(info: LiveKitFFI.PublicationValues) {
        let dimensions = info.kind == .video ? Dimensions(width: Int32(info.width), height: Int32(info.height)) : nil
        guard _state.read({ $0.name != info.name || $0.mimeType != info.mimeType || $0.simulcasted != info.simulcasted || $0.dimensions != dimensions }) else { return }
        _state.mutate {
            $0.name = info.name
            $0.mimeType = info.mimeType
            $0.simulcasted = info.simulcasted
            $0.dimensions = dimensions
        }
    }

    @discardableResult
    func set(track newValue: Track?) -> Track? {
        // keep ref to old value
        let oldValue = track
        // continue only if updated
        guard track != newValue else { return oldValue }
        log("\(String(describing: oldValue)) -> \(String(describing: newValue))")

        // listen for visibility updates
        track?.remove(delegate: self)
        newValue?.add(delegate: self)

        _state.mutate { $0.track = newValue }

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

        guard shouldSendSignal else {
            notifyMute(isMuted)
            return
        }
        Task.detachedDiscarding {
            guard let native = self.nativePublication else { throw LiveKitError(.invalidState) }
            do { try await native.setMuted(muted: isMuted) } catch { throw LiveKitError.mappingNative(error) }
            self.notifyMute(isMuted)
        }
    }

    private func notifyMute(_ muted: Bool) {
        guard let participant, let room = participant._room else { return }
        participant.delegates.notify {
            $0.participant?(participant, trackPublication: self, didUpdateIsMuted: muted)
        }
        room.delegates.notify {
            $0.room?(room, participant: participant, trackPublication: self, didUpdateIsMuted: muted)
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
