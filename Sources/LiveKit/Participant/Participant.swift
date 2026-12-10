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
internal import LiveKitWebRTC
import Combine
import Foundation

@objcMembers
public class Participant: NSObject, @unchecked Sendable, ObservableObject, Loggable {
    // MARK: - MulticastDelegate

    public let delegates = MulticastDelegate<ParticipantDelegate>(label: "ParticipantDelegate")

    public var sid: Sid? { _state.sid }

    public var identity: Identity? { _state.identity }

    public var name: String? { _state.name }

    public var audioLevel: Float { _state.audioLevel }

    public var isSpeaking: Bool { _state.isSpeaking }

    public var lastSpokeAt: Date? { _state.lastSpokeAt }

    public var metadata: String? { _state.metadata }

    public var attributes: [String: String] { _state.attributes }

    public var state: ParticipantState { _state.state }

    public var connectionQuality: ConnectionQuality { _state.connectionQuality }

    public var permissions: ParticipantPermissions { _state.permissions }

    public var joinedAt: Date? { _state.joinedAt }

    /// The kind of participant (i.e. a standard client participant, AI agent, etc.)
    public var kind: Kind { _state.kind }

    /// The client-to-client protocol version advertised by this participant.
    ///
    /// ``ClientProtocol/v0`` means the participant only supports RPC v1. ``ClientProtocol/v1``
    /// means it supports RPC v2 (data-stream-based payloads). An absent value reads as
    /// ``ClientProtocol/v0``, and a version newer than this SDK knows reads as the newest one it
    /// knows.
    public var clientProtocol: ClientProtocol { _state.clientProtocol }

    /// The optional feature capabilities advertised by this participant.
    ///
    /// Mirrored by the server from the participant's `ClientInfo`. The protocol's
    /// `CAP_UNUSED` placeholder and any value this SDK does not recognize are omitted,
    /// so an empty array means the participant advertised no usable capabilities.
    /// Objective-C callers can use ``capabilityNumbers``.
    public var capabilities: [ClientCapability] { _state.capabilities }

    /// Objective-C accessor for ``capabilities``: each capability as its ``ClientCapability`` raw
    /// value.
    @objc(capabilities) public var capabilityNumbers: [NSNumber] {
        capabilities.map { NSNumber(value: $0.rawValue) }
    }

    public var trackPublications: [Track.Sid: TrackPublication] { _state.trackPublications }

    public var audioTracks: [TrackPublication] {
        _state.trackPublications.values.filter { $0.kind == .audio }
    }

    public var videoTracks: [TrackPublication] {
        _state.trackPublications.values.filter { $0.kind == .video }
    }

    var info: Livekit_ParticipantInfo?

    // Reference to the Room this Participant belongs to
    weak var _room: Room?

    // MARK: - Internal

    struct State: Equatable, Hashable {
        var sid: Sid?
        var identity: Identity?
        var name: String?
        var audioLevel: Float = 0.0
        var isSpeaking: Bool = false
        var lastSpokeAt: Date?
        var metadata: String?
        var joinedAt: Date?
        var sessionJoinedAt: Int64 = 0
        var sessionJoinedAtMs: Int64 = 0
        var kind: Kind = .unknown
        var state: ParticipantState = .unknown
        var connectionQuality: ConnectionQuality = .unknown
        var permissions = ParticipantPermissions()
        var trackPublications = [Track.Sid: TrackPublication]()
        // Remote only. An array — the public accessor keys by name, derived from live track info
        // (SIDs rotate when the publisher republishes after a full reconnect).
        var dataTracks: [RemoteDataTrack] = []
        var attributes = [String: String]()
        var agentAttributes: AgentAttributes?
        // Mirrored out of `info` so they can be read off the signaling thread: the outgoing data
        // stream registry reads both per send, from the FFI's own threads.
        var clientProtocol: ClientProtocol = .v0
        var capabilities: [ClientCapability] = []
    }

    struct InternalState: Equatable, Hashable {
        var enabledPublishVideoCodecs: [VideoCodec] = []
    }

    let _state: StateSync<State>

    // States that do not require `objectWillChange` for Swift UI.
    let _internalState = StateSync(InternalState())

    let _publishSerialRunner = SerialRunnerActor<LocalTrackPublication?>()

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    init(room: Room, sid: Sid? = nil, identity: Identity? = nil) {
        _room = room

        // initial state
        _state = StateSync(State(sid: sid, identity: identity))

        super.init()

        // trigger events when state mutates
        _state.onDidMutate = { [weak self] newState, oldState in
            guard let self, let room = _room else { return }

            if newState.isSpeaking != oldState.isSpeaking {
                delegates.notify(label: { "participant.didUpdate isSpeaking: \(self.isSpeaking)" }) {
                    $0.participant?(self, didUpdateIsSpeaking: self.isSpeaking)
                }
            }

            // metadata updated
            if let newMetadata = newState.metadata, newMetadata != oldState.metadata,
               // don't notify if empty string (first time only)
               oldState.metadata == nil ? !newMetadata.isEmpty : true
            {
                delegates.notify(label: { "participant.didUpdate metadata: \(newMetadata)" }) {
                    $0.participant?(self, didUpdateMetadata: newMetadata)
                }
                room.delegates.notify(label: { "room.didUpdate metadata: \(newMetadata)" }) {
                    $0.room?(room, participant: self, didUpdateMetadata: newMetadata)
                }
            }

            // name updated
            if let newName = newState.name, newName != oldState.name {
                // notfy participant delegates
                delegates.notify(label: { "participant.didUpdateName: \(String(describing: newName))" }) {
                    $0.participant?(self, didUpdateName: newName)
                }
                // notify room delegates
                room.delegates.notify(label: { "room.didUpdateName: \(String(describing: newName))" }) {
                    $0.room?(room, participant: self, didUpdateName: newName)
                }
            }

            // attributes updated
            if newState.attributes != oldState.attributes {
                // Compute diff of attributes
                let attributesDiff = computeAttributesDiff(oldValues: oldState.attributes, newValues: newState.attributes)
                if !attributesDiff.isEmpty {
                    // Notfy ParticipantDelegate
                    delegates.notify(label: { "participant.didUpdateAttributes: \(String(describing: attributesDiff))" }) {
                        $0.participant?(self, didUpdateAttributes: attributesDiff)
                    }
                    // Notify RoomDelegate
                    room.delegates.notify(label: { "room.didUpdateAttributes: \(String(describing: attributesDiff))" }) {
                        $0.room?(room, participant: self, didUpdateAttributes: attributesDiff)
                    }
                }
            }

            // state updated
            if newState.state != oldState.state {
                delegates.notify(label: { "participant.didUpdate state: \(newState.state)" }) {
                    $0.participant?(self, didUpdateState: newState.state)
                }
                room.delegates.notify(label: { "room.didUpdate state: \(newState.state)" }) {
                    $0.room?(room, participant: self, didUpdateState: newState.state)
                }

                guard let identity = identity?.stringValue else { return }
                if oldState.state != .active, newState.state == .active {
                    Task {
                        await room.activeParticipantCompleters.resume(returning: (), for: identity)
                    }
                } else if oldState.state == .active, newState.state != .active {
                    Task {
                        await room.activeParticipantCompleters.resume(throwing: LiveKitError(.participantRemoved, message: "Participant removed \(identity)"), for: identity)
                    }
                }
            }

            // connection quality updated
            if newState.connectionQuality != oldState.connectionQuality {
                delegates.notify(label: { "participant.didUpdate connectionQuality: \(self.connectionQuality)" }) {
                    $0.participant?(self, didUpdateConnectionQuality: self.connectionQuality)
                }
                room.delegates.notify(label: { "room.didUpdate connectionQuality: \(self.connectionQuality)" }) {
                    $0.room?(room, participant: self, didUpdateConnectionQuality: self.connectionQuality)
                }
            }

            // Notify when state mutates
            Task { @MainActor in
                // Notify Participant
                self.objectWillChange.send()
                if let room = self._room {
                    // Notify Room
                    room.objectWillChange.send()
                }
            }
        }
    }

    func cleanUp(notify _notify: Bool = true) async {
        await unpublishAll(notify: _notify)

        if let self = self as? RemoteParticipant, let room = self._room {
            // Call async version of notify to wait delegates before resetting state
            await room.delegates.notifyAsync {
                $0.room?(room, participantDidDisconnect: self)
            }
        }

        // Reset state
        _state.mutate { $0 = State() }
    }

    func unpublishAll(notify _: Bool = true) async {
        fatalError("Unimplemented")
    }

    func add(publication: TrackPublication) {
        _state.mutate { $0.trackPublications[publication.sid] = publication }
        publication.track?._state.mutate { $0.sid = publication.sid }
    }

    /// Match the server's session order without losing seconds to the public Date's millisecond precision.
    func isOlderSession(_ info: Livekit_ParticipantInfo) -> Bool {
        _state.read {
            guard let sid = $0.sid?.stringValue, !sid.isEmpty, !info.sid.isEmpty, sid != info.sid else { return false }
            if info.joinedAt != $0.sessionJoinedAt {
                return info.joinedAt < $0.sessionJoinedAt
            }
            if info.joinedAtMs != 0, $0.sessionJoinedAtMs != 0, info.joinedAtMs != $0.sessionJoinedAtMs {
                return info.joinedAtMs < $0.sessionJoinedAtMs
            }
            return info.sid < sid
        }
    }

    func set(info: Livekit_ParticipantInfo, connectionState _: ConnectionState) {
        _state.mutate {
            $0.sid = Sid(from: info.sid)
            $0.sessionJoinedAt = info.joinedAt
            $0.sessionJoinedAtMs = info.joinedAtMs
            $0.identity = Identity(from: info.identity)
            $0.name = info.name
            $0.metadata = info.metadata
            $0.kind = info.kind.toLKType()
            $0.attributes = info.attributes
            $0.agentAttributes = info.attributes.mapped(to: AgentAttributes.self)
            $0.state = info.state.toLKType()
            // Each version extends the one before, so a peer newer than this SDK reads as the
            // newest version it knows, not as a legacy client.
            $0.clientProtocol = ClientProtocol(rawValue: min(Int(info.clientProtocol), ClientProtocol.v2.rawValue)) ?? .v0
            $0.capabilities = info.capabilities.compactMap { ClientCapability(rawValue: $0.rawValue) }

            // Attempt to get millisecond precision.
            if info.joinedAtMs != 0 {
                $0.joinedAt = Date(timeIntervalSince1970: TimeInterval(Double(info.joinedAtMs) / 1000))
            } else if info.joinedAt != 0 {
                $0.joinedAt = Date(timeIntervalSince1970: TimeInterval(info.joinedAt))
            }
        }

        // Detach: a view from a decoded signal message would otherwise keep
        // the entire response allocation alive for this participant's lifetime.
        self.info = info.owned()
        set(permissions: info.permission.toLKType())
    }

    func set(enabledPublishCodecs codecs: [Livekit_Codec]) {
        log("enabledPublishCodecs: \(codecs.map(\.mime).joined(separator: ", "))")
        _internalState.mutate {
            $0.enabledPublishVideoCodecs = codecs.map { VideoCodec.from(mimeType: $0.mime) }.compactMap(\.self)
        }
    }

    @discardableResult
    func set(permissions newValue: ParticipantPermissions) -> Bool {
        guard permissions != newValue else {
            // no change
            return false
        }

        _state.mutate { $0.permissions = newValue }

        return true
    }

    public func isCameraEnabled() -> Bool {
        !(getTrackPublication(source: .camera)?.isMuted ?? true)
    }

    public func isMicrophoneEnabled() -> Bool {
        !(getTrackPublication(source: .microphone)?.isMuted ?? true)
    }

    public func isScreenShareEnabled() -> Bool {
        !(getTrackPublication(source: .screenShareVideo)?.isMuted ?? true)
    }
}

// MARK: - Simplified API

extension Participant {
    func getTrackPublication(name: String) -> TrackPublication? {
        _state.trackPublications.values.first(where: { $0.name == name })
    }

    /// find the first publication matching `source` or any compatible.
    func getTrackPublication(source: Track.Source) -> TrackPublication? {
        // if source is unknown return nil
        guard source != .unknown else { return nil }
        // try to find a Publication with matching source
        if let result = _state.trackPublications.values.first(where: { $0.source == source }) {
            return result
        }
        // try to find a compatible Publication
        if let result = _state.trackPublications.values.filter({ $0.source == .unknown }).first(where: {
            (source == .microphone && $0.kind == .audio) ||
                (source == .camera && $0.kind == .video && $0.name != Track.screenShareVideoName) ||
                (source == .screenShareVideo && $0.kind == .video && $0.name == Track.screenShareVideoName) ||
                (source == .screenShareAudio && $0.kind == .audio && $0.name == Track.screenShareVideoName)
        }) {
            return result
        }

        return nil
    }
}

// MARK: - Private helpers

extension Participant {
    func requireRoom() throws -> Room {
        guard let room = _room else {
            log("Room is nil", .error)
            throw LiveKitError(reported: .invalidState, message: "Room is nil")
        }

        return room
    }

    func requireIdentity() throws -> Participant.Identity {
        guard let identity else {
            log("Identity is nil", .error)
            throw LiveKitError(reported: .invalidState, message: "Identity is nil")
        }

        return identity
    }
}
