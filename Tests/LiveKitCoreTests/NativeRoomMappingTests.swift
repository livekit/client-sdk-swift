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

import Foundation
@testable import LiveKit
import LiveKitFFI
import Testing

struct NativeRoomMappingTests {
    @Test
    func snapshotPreservesMillisecondsAndPublicationOwnership() throws {
        let nativeRoom = LiveKitFFI.RoomInfo(sid: nil, name: "room", metadata: "metadata", state: .connected,
                                             lossyDcOptions: .init(bufferedAmountLowThreshold: 0), reliableDcOptions: .init(bufferedAmountLowThreshold: 0),
                                             emptyTimeout: 300, departureTimeout: 20, maxParticipants: 8, creationTime: 1_700_000_000_123,
                                             numPublishers: 1, numParticipants: 2, activeRecording: true)
        let state = Room()
        state.applyNativeRoomValues(nativeRoom, includingOrderedValues: true)
        #expect(state.sid == nil)
        #expect(state.creationTime == Date(timeIntervalSince1970: 1_700_000_000.123))
        #expect(state.isRecording)
        #expect(state.maxParticipants == 8)

        let participant = LiveKitFFI.ParticipantInfo(isEncrypted: false, sid: "PA_alice", identity: "alice", name: "Alice",
                                                     state: .active, metadata: "", attributes: [:], speaking: false, audioLevel: 0,
                                                     connectionQuality: .excellent, kind: .bridge, kindDetails: [.bridgeRtsp],
                                                     disconnectReason: .unknownReason, joinedAt: 1_700_000_000_456, permission: nil, clientProtocol: 2, capabilities: [.packetTrailer])
        let own = LiveKitFFI.PublicationValues(sid: "TR_alice", name: "screen",
                                               kind: .video, source: .screenshare, isMuted: false,
                                               simulcasted: true, width: 1920, height: 1080,
                                               mimeType: "video/VP8", encryptionType: .gcm)
        let room = Room()
        let remote = RemoteParticipant(info: participant, room: room)
        remote.add(publication: RemoteTrackPublication(info: own, participant: remote))
        #expect(remote.joinedAt == Date(timeIntervalSince1970: 1_700_000_000.456))
        #expect(remote.kind == .unknown) // Public Participant.Kind has no bridge case.
        #expect(remote.clientProtocol == .v2)
        #expect(remote.capabilities == [.packetTrailer])
        #expect(remote.permissions == ParticipantPermissions())
        #expect(remote.trackPublications.keys.map(\.stringValue) == ["TR_alice"])
        let track = try #require(remote.trackPublications.values.first)
        #expect(track.source == .screenShareVideo)
        #expect(track.encryptionType == .gcm)
        #expect(track.isSimulcasted)
        #expect(track.dimensions == Dimensions(width: 1920, height: 1080))
        remote._state.mutate { $0.lastSpokeAt = Date(timeIntervalSince1970: 10) }
        let historical = (joinedAt: remote.joinedAt, lastSpokeAt: remote.lastSpokeAt, metadata: remote.metadata)
        var updated = participant
        updated.metadata = "updated"
        updated.attributes = ["custom": "value"]
        updated.joinedAt = 0
        remote.set(info: updated)
        #expect(remote.metadata == "updated" && remote.attributes == updated.attributes)
        #expect(remote.joinedAt == historical.joinedAt && remote.lastSpokeAt == historical.lastSpokeAt)
        #expect(remote.trackPublications[track.sid] === track && historical.metadata == "")
        room.localParticipant.set(info: updated)
        #expect(room.localParticipant.capabilities.isEmpty)
    }

    @Test
    func ownedStatePreservesDefaultsEqualityAndReset() async {
        let room = Room()
        let participant = Participant(room: room, sid: .init(from: "initial"), identity: .init(from: "initial"))
        #expect(participant.sid?.stringValue == "initial")
        #expect(participant.name == nil && participant.metadata == nil && participant.joinedAt == nil)
        #expect(participant.kind == .unknown && participant.state == .unknown && participant.connectionQuality == .unknown)
        let info = LiveKitFFI.ParticipantInfo(isEncrypted: false, sid: "PA_a", identity: "a", name: "A", state: .active,
                                              metadata: "", attributes: [:], speaking: false, audioLevel: 0, connectionQuality: .excellent,
                                              kind: .standard, kindDetails: [], disconnectReason: .unknownReason, joinedAt: 1000,
                                              permission: nil, clientProtocol: 99, capabilities: [.packetTrailer])
        let left = RemoteParticipant(info: info, room: room)
        var other = info
        other.isEncrypted = true
        other.clientProtocol = 100
        let right = RemoteParticipant(info: other, room: room)
        #expect(left == right && left.hash == right.hash)
        left.setSpeaking(level: 0.5, speaking: true)
        let spoke = left.lastSpokeAt
        left.setSpeaking(level: 0.6, speaking: true)
        #expect(left.lastSpokeAt == spoke && spoke != nil && left != right)
        other.joinedAt = 0
        left.set(info: other)
        #expect(left.joinedAt == Date(timeIntervalSince1970: 1) && left.isSpeaking)
        await left.cleanUp(notify: false)
        #expect(left.sid == nil && left.identity == nil && left.metadata == nil && left.lastSpokeAt == nil)
    }

    @Test(arguments: [false, true])
    func agentAttributesRefreshAfterLocalCommand(staleEcho: Bool) {
        let room = Room()
        let participant = room.localParticipant
        var info = participantInfo()
        info.attributes = ["lk.agent.state": "listening"]
        participant.set(info: info)
        #expect(participant.agentState == .listening)
        let changed = ["lk.agent.state": "thinking"]
        // Model the successful command's immediate write without depending on server echo timing.
        participant.applyAttributes(changed, confirmed: false)
        #expect(participant.attributes == changed && participant.agentState == .listening)
        if staleEcho {
            participant.applyAttributes(info.attributes)
            #expect(participant.agentState == .listening)
        }
        participant.applyAttributes(changed)
        #expect(participant.agentState == .thinking)
        // Unrelated keys, including unrecognized capabilities, cannot hide valid agent fields.
        participant.applyAttributes(["color": "blue", "lk.agent.inputs": "future-format", "lk.publish_on_behalf": "alpha"])
        #expect(participant._state.publishOnBehalf == "alpha")
        participant.applyAttributes(["lk.agent.inputs": "", "lk.publish_on_behalf": ""])
        #expect(participant._state.publishOnBehalf == nil)
        #expect(participant.agentState == .thinking)
        participant.applyAttributes(["lk.agent.state": ""])
        #expect(participant.attributes == ["color": "blue"])
        #expect(participant.agentState == .idle)
    }

    @Test
    func publicationReplacementPreservesLocalAttachmentAndSettings() {
        let room = Room()
        var info = LiveKitFFI.PublicationValues(sid: "TR_a", name: "before", kind: .video,
                                                source: .camera, isMuted: false, simulcasted: true, width: 640, height: 480,
                                                mimeType: "video/VP8", encryptionType: .none)
        let publication = TrackPublication(info: info, participant: room.localParticipant)
        let track = Track(name: "track", kind: .video, source: .camera, track: nil, reportStatistics: false)
        publication.set(track: track)
        let settings = TrackSettings(enabled: true, videoQuality: .high, preferredFPS: 24)
        publication._state.mutate {
            $0.trackSettings = settings
            $0.isMetadataMuted = true
            $0.isSubscribePreferred = false
        }
        info.name = "after"
        info.width = 1280
        info.desired = true
        publication.updateFromInfo(info: info)
        #expect(publication.name == "after" && publication.dimensions?.width == 1280)
        #expect(publication.track === track)
        #expect(publication._state.trackSettings == settings)
        #expect(publication._state.isMetadataMuted && publication._state.isSubscribePreferred == false)
    }

    private func participantInfo() -> LiveKitFFI.ParticipantInfo {
        .init(isEncrypted: false, sid: "PA_a", identity: "a", name: "A", state: .active,
              metadata: "", attributes: [:], speaking: false, audioLevel: 0, connectionQuality: .excellent,
              kind: .agent, kindDetails: [], disconnectReason: .unknownReason, joinedAt: 1000,
              permission: nil, clientProtocol: 2, capabilities: [])
    }

    @Test(arguments: [(LiveKitFFI.DisconnectReason.clientInitiated, LiveKitErrorType.cancelled), (.duplicateIdentity, .duplicateIdentity),
                      (.serverShutdown, .serverShutdown), (.participantRemoved, .participantRemoved), (.roomDeleted, .roomDeleted),
                      (.stateMismatch, .stateMismatch), (.joinFailure, .joinFailure), (.migration, .unknown)])
    func disconnectReasonMapsToErrorType(_ reason: LiveKitFFI.DisconnectReason, _ expected: LiveKitErrorType) {
        #expect(reason.lkErrorType == expected)
    }
}

// Fixture construction is deliberately outside the production adapter.
extension LiveKitFFI.PublicationValues {
    init(sid: String, name: String, kind: LiveKitFFI.TrackKind,
         source: LiveKitFFI.TrackSource, isMuted: Bool, simulcasted: Bool, width: UInt32, height: UInt32,
         mimeType: String, encryptionType: LiveKitFFI.EncryptionType)
    {
        self.init(sid: sid, name: name, kind: kind, source: source, simulcasted: simulcasted,
                  width: width, height: height, mimeType: mimeType, muted: isMuted,
                  encryptionType: encryptionType, audioFeatures: [], frameMetadataFeatures: [],
                  desired: nil, allowed: nil, publishOptions: nil)
    }
}
