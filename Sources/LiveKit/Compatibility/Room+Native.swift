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
import Foundation

extension Room {
    @nonobjc func applyNativeRoomValues(_ info: NativeRoomInfo?, includingOrderedValues: Bool = false) {
        guard let info else { return }
        let changed = _nativeState.read { current in
            let old = current.room
            return (info.sid?.isEmpty == false && info.sid != old?.sid)
                || (!info.name.isEmpty && info.name != old?.name)
                || info.numParticipants != (old?.numParticipants ?? 0)
                || info.numPublishers != (old?.numPublishers ?? 0)
                || (info.maxParticipants != 0 && info.maxParticipants != old?.maxParticipants)
                || (info.creationTime != 0 && info.creationTime != old?.creationTime)
        }
        guard changed || (includingOrderedValues && (metadata != info.metadata || isRecording != info.activeRecording)) else { return }
        _state.mutate { local in
            if includingOrderedValues {
                local.metadata = info.metadata
                local.isRecording = info.activeRecording
            }
            _nativeState.mutate { current in
                let old = current
                var next = info
                if next.sid?.isEmpty != false { next.sid = current.room?.sid }
                if next.name.isEmpty { next.name = current.room?.name ?? "" }
                if next.maxParticipants == 0 { next.maxParticipants = current.room?.maxParticipants ?? 0 }
                if next.creationTime == 0 { next.creationTime = current.room?.creationTime ?? 0 }
                if !includingOrderedValues {
                    next.metadata = current.room?.metadata ?? ""
                    next.activeRecording = current.room?.activeRecording ?? false
                }
                current.room = next
                nativeValuesDidChange(current, from: old)
            }
        }
    }

    @nonobjc func applyNativeRoomEventValues(_ info: NativeRoomInfo) {
        _state.mutate {
            $0.metadata = info.metadata
            $0.isRecording = info.activeRecording
        }
    }

    @nonobjc func applyNativeSnapshot(_ snapshot: NativeRoomState, restoreDataTracks: Bool = false, restoreMedia: Bool = false) async {
        guard let native = nativeRoom.copy() else { return }
        let identities = Set(snapshot.remoteParticipants.map { Participant.Identity(from: $0.identity) })
        for identity in remoteParticipants.keys where !identities.contains(identity) {
            try? await _onParticipantDidDisconnect(identity: identity)
            guard nativeRoom.copy() === native else { return }
        }
        if let participant = snapshot.localParticipant {
            applyNativeParticipant(participant, to: localParticipant, publications: snapshot.publications)
        }
        for info in snapshot.remoteParticipants {
            let identity = Participant.Identity(from: info.identity)
            let existing = remoteParticipants[identity]
            let participant = existing ?? _state.mutate {
                $0.updateRemoteParticipant(info: info, publications: snapshot.publications, room: self)
            }
            if existing != nil {
                await participant.retirePublications(absentFrom: snapshot.publications, identity: info.identity)
                guard nativeRoom.copy() === native else { return }
            }
            applyNativeParticipant(info, to: participant, publications: snapshot.publications)
            if existing == nil, connectionState == .connected {
                delegates.notify { $0.room?(self, participantDidConnect: participant) }
            }
        }
        if restoreMedia { await applyNativeMedia(snapshot) }
        if restoreDataTracks { restoreNativeDataTracks(snapshot) }
        applyNativeConnection(snapshot.connection)
    }

    private func applyNativeConnection(_ connection: NativeConnectionState) {
        _state.mutate {
            switch connection {
            case .idle, .connecting: break
            case .connected: if $0.connectionState == .reconnecting { $0.connectionState = .connected }
            case .reconnecting: $0.connectionState = .reconnecting
            case .disconnected: break // Teardown is owned by the driver, before the terminal delegate.
            @unknown default:
                $0.disconnectError = LiveKitError(.invalidState, message: "Unknown native connection state")
            }
        }
    }

    private func restoreNativeDataTracks(_ snapshot: NativeRoomState) {
        // Data-track events update the live handles separately. Snapshot recovery is only needed
        // at join or cursor replacement; the native lookup never creates a second transport.
        if let session = nativeRoom.copy() {
            let sids = Set(snapshot.dataTracks.map(\.info.sid))
            for participant in remoteParticipants.values {
                for track in participant._localState.dataTracks where !sids.contains(track.info.sid.stringValue) {
                    nativeDataTrackUnpublished(sid: track.info.sid.stringValue, identity: track.publisherIdentity.stringValue)
                }
            }
            for publication in snapshot.dataTracks {
                if let track = session.remoteDataTrack(sid: publication.info.sid) {
                    nativeDataTrackPublished(track, identity: publication.publisherIdentity)
                }
            }
        }
    }

    private func applyNativeParticipant(_ info: LiveKitFFI.ParticipantInfo, to participant: Participant, publications: [NativeTrackPublication]) {
        participant.set(info: info, publications: publications, connectionState: connectionState)
        participant.setSpeaking(level: info.audioLevel, speaking: info.speaking, quality: info.connectionQuality)
    }

    func nativeDataTrackPublished(_ native: LiveKitFFI.RemoteDataTrack, identity: String) {
        guard let participant = remoteParticipants[Participant.Identity(from: identity)] else { return }
        let sid = native.info().sid
        guard !participant._localState.dataTracks.contains(where: { $0.info.sid.stringValue == sid }) else { return }
        let track = RemoteDataTrack(native)
        guard participant.addDataTrack(track) else { return }
        participant.delegates.notify { $0.participant?(participant, didPublishDataTrack: track) }
        delegates.notify { $0.room?(self, participant: participant, didPublishDataTrack: track) }
    }

    func nativeDataTrackUnpublished(sid: String, identity: String) {
        guard let participant = remoteParticipants[Participant.Identity(from: identity)] else { return }
        let sid = DataTrack.Sid(from: sid)
        guard participant.removeDataTrack(sid: sid) != nil else { return }
        participant.delegates.notify { $0.participant?(participant, didUnpublishDataTrack: sid) }
        delegates.notify { $0.room?(self, participant: participant, didUnpublishDataTrack: sid) }
    }
}

extension Room {
    func applyNativeMedia(_ snapshot: NativeRoomState) async {
        guard let session = nativeRoom.copy() else { return }
        for info in snapshot.publications {
            guard let handle = info.association else { continue }
            await applyNativeSubscription(handle, track: handle.publication.observation().track, session: session)
        }
    }

    func applyNativeSubscription(_ handle: FfiPublication, track expected: FfiTrack?, removing: FfiTrack? = nil, session: FfiRoom) async {
        guard nativeRoom.copy() === session,
              let participant = remoteParticipants[Participant.Identity(from: handle.participant.identity())],
              let publication = participant.trackPublications[Track.Sid(from: handle.publication.sid())] as? RemoteTrackPublication,
              publication.nativeAssociation?.publication.sameInstance(other: handle.publication) == true else { return }
        if let expected, handle.publication.observation().track?.sameInstance(other: expected) != true { return }
        if let old = publication.track {
            let attached = old.nativeSubscriptionTrack.copy()
            if let removing, attached?.sameInstance(other: removing) != true { return }
            if let expected, attached?.sameInstance(other: expected) == true { return }
            try? await old.stopCapture()
            old.set(trackState: .stopped)
            old.nativePublication.mutate { $0 = nil }
            publication.set(track: nil)
        }
        guard let expected else { return }
        do {
            let report = _state.roomOptions.reportRemoteTrackStatistics
            guard let track = try await attachNativeFrames(to: expected, publication: publication, handle: handle, session: session, report: report) else { return }
            track._state.mutate { $0.nativeRoom = session }
            track.nativePublication.mutate { $0 = handle }
            track.nativeSubscriptionTrack.mutate { $0 = expected }
            await track.set(reportStatistics: report)
            guard nativeRoom.copy() === session, participant.trackPublications[publication.sid] === publication,
                  publication.track == nil, handle.publication.observation().track?.sameInstance(other: expected) == true
            else {
                try? await track.stopCapture()
                return
            }
            publication.set(track: track)
            track.set(trackState: .started)
            participant.delegates.notify { $0.participant?(participant, didSubscribeTrack: publication) }
            delegates.notify { $0.room?(self, participant: participant, didSubscribeTrack: publication) }
        } catch {
            log("Native subscription \(publication.sid) could not attach: \(error)", .warning)
        }
    }

    private func attachNativeFrames(to expected: FfiTrack, publication: RemoteTrackPublication, handle: FfiPublication,
                                    session: FfiRoom, report: Bool) async throws -> Track?
    {
        switch expected.observation().values.kind {
        case .audio:
            let frames = try await session.audioFrames(publication: handle, channels: 1, capacity: 8)
            guard frames.matchesTrack(track: expected) else { frames.cancel(); return nil }
            let audio = RemoteAudioTrack(name: publication.name, source: publication.source, track: nil, reportStatistics: report)
            audio.receiveNativeAudio(frames)
            return audio
        case .video:
            let frames = try await session.videoFrames(publication: handle, capacity: 2)
            guard frames.matchesTrack(track: expected) else { frames.cancel(); return nil }
            let video = RemoteVideoTrack(name: publication.name, source: publication.source, track: nil, reportStatistics: report)
            video.receiveNativeVideo(frames)
            return video
        @unknown default: return nil
        }
    }
}
