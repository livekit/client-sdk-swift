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

// Value projections belong to the removable v2 compatibility layer.
struct NativeTrackPublication: Equatable, Sendable {
    var association: FfiPublication?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.values == rhs.values && lhs.participantIdentity == rhs.participantIdentity
    }

    var values: LiveKitFFI.PublicationValues
    var participantIdentity: String

    var sid: String { values.sid }

    var name: String { values.name }
    var kind: NativeTrackKind { values.kind }
    var source: NativeTrackSource { values.source }
    var isMuted: Bool { values.muted }
    var simulcasted: Bool { values.simulcasted }
    var width: UInt32 { values.width }
    var height: UInt32 { values.height }
    var mimeType: String { values.mimeType }
    var encryptionType: NativeEncryptionType { values.encryptionType }
}

extension NativeTrackPublication {
    init(_ entry: FfiPublication) {
        let ffi = entry.publication
        let values = ffi.values()
        association = entry
        self.values = values
        participantIdentity = entry.participant.identity()
        // The track has its own values. This v2 adapter reads the two objects one after the other.
        if !ffi.isRemote(), let track = ffi.currentTrack() {
            self.values.muted = track.values().muted
        }
    }
}

struct NativeRoomState: Equatable, Sendable {
    var connection: NativeConnectionState
    var room: NativeRoomInfo?
    var localParticipant: LiveKitFFI.ParticipantInfo?
    var remoteParticipants: [LiveKitFFI.ParticipantInfo]
    var publications: [NativeTrackPublication]
}

extension NativeRoomState {
    init(_ ffi: FfiRoomState) {
        connection = .connected
        room = ffi.room
        localParticipant = ffi.localParticipant.info()
        remoteParticipants = ffi.remoteParticipants.map { $0.info() }
        publications = ffi.publications.map(NativeTrackPublication.init)
    }
}

extension NativeRoomState {
    mutating func updatePublication(_ entry: FfiPublication, replacing previous: String? = nil) {
        let publication = NativeTrackPublication(entry)
        publications.removeAll { $0.sid == publication.sid || $0.sid == previous }
        publications.append(publication)
    }

    mutating func updateParticipant(_ participant: LiveKitFFI.ParticipantInfo, isLocal: Bool, allowInsert: Bool = false) {
        if isLocal { localParticipant = participant } else {
            guard allowInsert || remoteParticipants.contains(where: { $0.identity == participant.identity }) else { return }
            remoteParticipants.removeAll { $0.identity == participant.identity }
            remoteParticipants.append(participant)
        }
    }
}

extension NativeRoomState {
    mutating func applyParticipantEvent(_ event: NativeRoomEvent) {
        switch event {
        case let .participantConnected(participant):
            updateParticipant(participant.info(), isLocal: participant.isLocal(), allowInsert: true)
        case let .participantActive(participant), let .participantAttributesChanged(participant, _):
            updateParticipant(participant.info(), isLocal: participant.isLocal())
        case let .participantsUpdated(participants):
            for participant in participants {
                updateParticipant(participant.info(), isLocal: participant.isLocal())
            }
        case let .participantMetadataChanged(participant, _, metadata):
            var value = participant.info()
            value.metadata = metadata
            updateParticipant(value, isLocal: participant.isLocal())
        case let .participantNameChanged(participant, _, name):
            var value = participant.info()
            value.name = name
            updateParticipant(value, isLocal: participant.isLocal())
        case let .participantPermissionChanged(participant, permission):
            var value = participant.info()
            value.permission = permission
            updateParticipant(value, isLocal: participant.isLocal())
        case let .participantEncryptionStatusChanged(participant, isEncrypted):
            var value = participant.info()
            value.isEncrypted = isEncrypted
            updateParticipant(value, isLocal: participant.isLocal())
        case let .connectionQualityChanged(participant, quality):
            var value = participant.info()
            value.connectionQuality = quality
            updateParticipant(value, isLocal: participant.isLocal())
        default: break
        }
    }
}
