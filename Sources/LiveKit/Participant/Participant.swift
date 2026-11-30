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

    public var sid: Sid? { _localState.sid }

    public var identity: Identity? { _localState.identity }

    public var name: String? { _state.read { $0?.name } }

    public var audioLevel: Float { _state.read { $0?.audioLevel ?? 0 } }

    public var isSpeaking: Bool { _state.read { $0?.speaking ?? false } }

    public var lastSpokeAt: Date? { _localState.lastSpokeAt }

    public var metadata: String? { _state.read { $0?.metadata } }

    public var attributes: [String: String] { _state.read { $0?.attributes ?? [:] } }

    public var state: ParticipantState { _state.read { $0?.state.lkType ?? .unknown } }

    public var connectionQuality: ConnectionQuality { _localState.connectionQuality }

    public var permissions: ParticipantPermissions { _localState.permissions }

    public var joinedAt: Date? { _localState.joinedAt }

    /// The kind of participant (i.e. a standard client participant, AI agent, etc.)
    public var kind: Kind { _state.read { $0?.kind.lkType ?? .unknown } }

    /// The client-to-client protocol version advertised by this participant.
    ///
    /// ``ClientProtocol/v0`` means the participant only supports RPC v1. ``ClientProtocol/v1``
    /// means it supports RPC v2 (data-stream-based payloads). An absent value reads as
    /// ``ClientProtocol/v0``, and a version newer than this SDK knows reads as the newest one it
    /// knows.
    public var clientProtocol: ClientProtocol { _state.read { ClientProtocol(rawValue: min(Int($0?.clientProtocol ?? 0), ClientProtocol.v2.rawValue)) ?? .v0 } }

    /// The optional feature capabilities advertised by this participant.
    ///
    /// Mirrored by the server from the participant's `ClientInfo`. The protocol's
    /// `CAP_UNUSED` placeholder and any value this SDK does not recognize are omitted,
    /// so an empty array means the participant advertised no usable capabilities.
    /// Objective-C callers can use ``capabilityNumbers``.
    public var capabilities: [ClientCapability] { _localState.capabilities }

    /// Objective-C accessor for ``capabilities``: each capability as its ``ClientCapability`` raw
    /// value.
    @objc(capabilities) public var capabilityNumbers: [NSNumber] {
        capabilities.map { NSNumber(value: $0.rawValue) }
    }

    public var trackPublications: [Track.Sid: TrackPublication] { _localState.trackPublications }

    public var audioTracks: [TrackPublication] {
        _localState.trackPublications.values.filter { $0.kind == .audio }
    }

    public var videoTracks: [TrackPublication] {
        _localState.trackPublications.values.filter { $0.kind == .video }
    }

    // Reference to the Room this Participant belongs to
    weak var _room: Room?

    // MARK: - Internal

    typealias State = LiveKitFFI.ParticipantInfo

    struct LocalState: Hashable {
        var sid: Sid?
        var identity: Identity?
        var lastSpokeAt: Date?
        var joinedAt: Date?
        var connectionQuality: ConnectionQuality = .unknown
        var trackPublications = [Track.Sid: TrackPublication]()
        var dataTracks: [RemoteDataTrack] = []
        var agentAttributes: AgentAttributes?
        var agentAttributesNeedUpdate = false
        var permissions = ParticipantPermissions()
        var capabilities: [ClientCapability] = []
    }

    let _state = StateSync<State?>(nil)
    let _localState: StateSync<LocalState>

    let _publishSerialRunner = SerialRunnerActor<LocalTrackPublication?>()

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    init(room: Room, sid: Sid? = nil, identity: Identity? = nil) {
        _room = room

        // initial state
        _localState = StateSync(LocalState(sid: sid, identity: identity))

        super.init()

        // trigger events when state mutates
        _state.onDidMutate = { [weak self] newState, oldState in
            guard let self, let room = _room else { return }

            if (newState?.speaking ?? false) != (oldState?.speaking ?? false) {
                delegates.notify(label: { "participant.didUpdate isSpeaking: \(self.isSpeaking)" }) {
                    $0.participant?(self, didUpdateIsSpeaking: self.isSpeaking)
                }
            }

            // metadata updated
            if let newMetadata = newState?.metadata, newMetadata != oldState?.metadata,
               // don't notify if empty string (first time only)
               oldState?.metadata == nil ? !newMetadata.isEmpty : true
            {
                delegates.notify(label: { "participant.didUpdate metadata: \(newMetadata)" }) {
                    $0.participant?(self, didUpdateMetadata: newMetadata)
                }
                room.delegates.notify(label: { "room.didUpdate metadata: \(newMetadata)" }) {
                    $0.room?(room, participant: self, didUpdateMetadata: newMetadata)
                }
            }

            // name updated
            if let newName = newState?.name, newName != oldState?.name {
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
            if (newState?.attributes ?? [:]) != (oldState?.attributes ?? [:]) {
                // Compute diff of attributes
                let attributesDiff = computeAttributesDiff(oldValues: (oldState?.attributes ?? [:]), newValues: (newState?.attributes ?? [:]))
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
            if (newState?.state.lkType ?? .unknown) != (oldState?.state.lkType ?? .unknown) {
                delegates.notify(label: { "participant.didUpdate state: \((newState?.state.lkType ?? .unknown))" }) {
                    $0.participant?(self, didUpdateState: (newState?.state.lkType ?? .unknown))
                }
                room.delegates.notify(label: { "room.didUpdate state: \((newState?.state.lkType ?? .unknown))" }) {
                    $0.room?(room, participant: self, didUpdateState: (newState?.state.lkType ?? .unknown))
                }

                guard let identity = newState?.identity else { return }
                if (oldState?.state.lkType ?? .unknown) != .active, (newState?.state.lkType ?? .unknown) == .active {
                    Task {
                        await room.activeParticipantCompleters.resume(returning: (), for: identity)
                    }
                } else if (oldState?.state.lkType ?? .unknown) == .active, (newState?.state.lkType ?? .unknown) != .active {
                    Task {
                        await room.activeParticipantCompleters.resume(throwing: LiveKitError(.participantRemoved, message: "Participant removed \(identity)"), for: identity)
                    }
                }
            }
        }
        _localState.onDidMutate = { [weak self] newState, oldState in
            guard let self else { return }
            if newState.connectionQuality != oldState.connectionQuality {
                delegates.notify { $0.participant?(self, didUpdateConnectionQuality: newState.connectionQuality) }
                if let room = _room {
                    room.delegates.notify { $0.room?(room, participant: self, didUpdateConnectionQuality: newState.connectionQuality) }
                }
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
        _localState.mutate {
            $0 = LocalState()
            _state.mutate { $0 = nil }
        }
    }

    func unpublishAll(notify _: Bool = true) async {
        fatalError("Unimplemented")
    }

    func add(publication: TrackPublication) {
        _localState.mutate { $0.trackPublications[publication.sid] = publication }
        publication.track?._state.mutate { $0.sid = publication.sid }
    }

    func set(info: LiveKitFFI.ParticipantInfo, publications _: [NativeTrackPublication], connectionState _: ConnectionState) {
        // The local lock is always outermost: equality observes the same composite cut.
        _localState.mutate { local in
            _state.mutate { current in
                var next = info
                if next.joinedAt == 0 { next.joinedAt = current?.joinedAt ?? 0 }
                if next.joinedAt != 0, next.joinedAt != current?.joinedAt {
                    local.joinedAt = Date(timeIntervalSince1970: Double(next.joinedAt) / 1000)
                }
                if self is LocalParticipant { next.capabilities = [] }
                if current?.capabilities != next.capabilities {
                    local.capabilities = next.capabilities.compactMap(\.lkType)
                }
                if local.agentAttributesNeedUpdate || current?.attributes != next.attributes {
                    local.agentAttributes = next.attributes.mapped(to: AgentAttributes.self)
                    local.agentAttributesNeedUpdate = false
                }
                if local.sid?.stringValue != next.sid { local.sid = Sid(from: next.sid) }
                if local.identity?.stringValue != next.identity { local.identity = Identity(from: next.identity) }
                // Speaking and quality retain the event writer's timing, applied below by Room.
                next.speaking = current?.speaking ?? false
                next.audioLevel = current?.audioLevel ?? 0
                current = next
            }
        }
        set(permissions: info.permission?.lkType ?? ParticipantPermissions())
    }

    func setSpeaking(level: Float, speaking: Bool, quality: NativeConnectionQuality? = nil) {
        _localState.mutate { local in
            if let quality { local.connectionQuality = quality.lkType }
            _state.mutate { current in
                if speaking, current?.speaking != true { local.lastSpokeAt = Date() }
                current?.audioLevel = level
                current?.speaking = speaking
                if let quality { current?.connectionQuality = quality }
            }
        }
    }

    @discardableResult
    func set(permissions newValue: ParticipantPermissions) -> Bool {
        guard permissions != newValue else {
            // no change
            return false
        }

        _localState.mutate { $0.permissions = newValue }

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
        _localState.trackPublications.values.first(where: { $0.name == name })
    }

    /// find the first publication matching `source` or any compatible.
    func getTrackPublication(source: Track.Source) -> TrackPublication? {
        // if source is unknown return nil
        guard source != .unknown else { return nil }
        // try to find a Publication with matching source
        if let result = _localState.trackPublications.values.first(where: { $0.source == source }) {
            return result
        }
        // try to find a compatible Publication
        if let result = _localState.trackPublications.values.filter({ $0.source == .unknown }).first(where: {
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
