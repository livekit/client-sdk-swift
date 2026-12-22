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
        var kind: Kind = .unknown
        var state: ParticipantState = .unknown
        var connectionQuality: ConnectionQuality = .unknown
        var permissions = ParticipantPermissions()
        var trackPublications = [Track.Sid: TrackPublication]()
        // Remote only. An array — the public accessor keys by name, derived from live track info
        // (SIDs rotate when the publisher republishes after a full reconnect).
        var dataTracks: [RemoteDataTrack] = []
        var attributes = [String: String]()
        // Agent properties are server-confirmed. Local commands update raw attributes immediately.
        var agentState: AgentState = .idle
        var publishOnBehalf: String?
        var clientProtocol: ClientProtocol = .v0
        var capabilities: [ClientCapability] = []

        mutating func confirmAgentAttributes() {
            agentState = attributes["lk.agent.state"].flatMap(AgentState.init(rawValue:)) ?? .idle
            publishOnBehalf = attributes["lk.publish_on_behalf"]
        }
    }

    let _state: StateSync<State>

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
                let speaking = newState.isSpeaking
                delegates.notify(label: { "participant.didUpdate isSpeaking: \(speaking)" }) {
                    $0.participant?(self, didUpdateIsSpeaking: speaking)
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

            if self is LocalParticipant, newState.sid != nil, newState.permissions != oldState.permissions {
                let permissions = newState.permissions
                delegates.notify { $0.participant?(self, didUpdatePermissions: permissions) }
                room.delegates.notify { $0.room?(room, participant: self, didUpdatePermissions: permissions) }
            }

            // state updated
            if newState.state != oldState.state {
                delegates.notify(label: { "participant.didUpdate state: \(newState.state)" }) {
                    $0.participant?(self, didUpdateState: newState.state)
                }
                room.delegates.notify(label: { "room.didUpdate state: \(newState.state)" }) {
                    $0.room?(room, participant: self, didUpdateState: newState.state)
                }

                if let identity = newState.identity?.stringValue, newState.state == .active {
                    Task {
                        await room.activeParticipantCompleters.resume(returning: (), for: identity)
                    }
                } else if let identity = newState.identity?.stringValue, oldState.state == .active {
                    Task {
                        await room.activeParticipantCompleters.resume(throwing: LiveKitError(.participantRemoved, message: "Participant removed \(identity)"), for: identity)
                    }
                }
            }
            if newState.connectionQuality != oldState.connectionQuality {
                delegates.notify { $0.participant?(self, didUpdateConnectionQuality: newState.connectionQuality) }
                room.delegates.notify { $0.room?(room, participant: self, didUpdateConnectionQuality: newState.connectionQuality) }
            }
            Task { @MainActor in
                self.objectWillChange.send()
                self._room?.objectWillChange.send()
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
    }

    /// Seed ordered values once. Subsequent aggregate updates can be ahead of queued events.
    func set(info: LiveKitFFI.ParticipantInfo, initial: Bool = true) {
        let joined = info.joinedAt == 0 ? nil : Date(timeIntervalSince1970: Double(info.joinedAt) / 1000)
        let capabilities = self is LocalParticipant ? [] : info.capabilities.compactMap(\.lkType)
        let version = ClientProtocol(rawValue: min(Int(info.clientProtocol), ClientProtocol.v2.rawValue)) ?? .v0
        if !initial, _state.read({ state in
            state.sid?.stringValue == info.sid && state.identity?.stringValue == info.identity
                && state.state == info.state.lkType && state.kind == info.kind.lkType
                && (joined == nil || state.joinedAt == joined) && state.capabilities == capabilities
                && state.clientProtocol == version
        }) { return }
        _state.mutate { state in
            if state.sid?.stringValue != info.sid { state.sid = Sid(from: info.sid) }
            if state.identity?.stringValue != info.identity { state.identity = Identity(from: info.identity) }
            if let joined { state.joinedAt = joined }
            state.state = info.state.lkType
            state.kind = info.kind.lkType
            state.capabilities = capabilities
            state.clientProtocol = version
            guard initial else { return }
            if state.name == nil {
                state.isSpeaking = info.speaking
                state.audioLevel = info.audioLevel
                if info.speaking { state.lastSpokeAt = Date() }
            }
            state.name = info.name
            state.metadata = info.metadata
            state.connectionQuality = info.connectionQuality.lkType
            state.attributes = info.attributes
            state.confirmAgentAttributes()
            state.permissions = info.permission?.lkType ?? ParticipantPermissions()
        }
    }

    func setSpeaking(level: Float, speaking: Bool) {
        guard _state.read({ $0.isSpeaking != speaking || $0.audioLevel != level }) else { return }
        _state.mutate {
            if speaking, !$0.isSpeaking { $0.lastSpokeAt = Date() }
            $0.audioLevel = level
            $0.isSpeaking = speaking
        }
    }

    func applyAttributes(_ changes: [String: String], confirmed: Bool = true) {
        guard !changes.isEmpty else { return }
        _state.mutate { state in
            for (key, value) in changes {
                state.attributes[key] = value.isEmpty ? nil : value
            }
            if confirmed { state.confirmAgentAttributes() }
        }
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
            throw LiveKitError(.invalidState, message: "Room is nil")
        }

        return room
    }

    func requireIdentity() throws -> Participant.Identity {
        guard let identity else {
            log("Identity is nil", .error)
            throw LiveKitError(.invalidState, message: "Identity is nil")
        }

        return identity
    }
}
