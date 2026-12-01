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

extension DataTracks {
    // MARK: - Remote Tracks

    /// Participant cleanup reports these publications before the encoded update reaches Rust.
    /// Retire the exact objects so they cannot reattach or report another unpublish.
    func retireRemoteTracks(_ tracks: [RemoteDataTrack]) {
        _remoteState.mutate { state in
            state.tracks.removeAll { cached in tracks.contains { $0 === cached.track } }
        }
    }

    func reconcileRemoteSessions(_ participants: [Livekit_ParticipantInfo]) {
        // Like the manager, use the last accepted announcement for each identity in a batch.
        let updates = participants.reduce(into: [Participant.Identity: RemoteSession]()) {
            $0[Participant.Identity(from: $1.identity)] = RemoteSession(
                sid: $1.sid,
                tracks: $1.dataTracks.reduce(into: [:]) { $0[$1.sid] = $1.name },
            )
        }
        let (replaced, retired) = _remoteState.mutate { state in
            let replaced = updates.keys.filter { identity in
                guard let previous = state.sessions[identity], let next = updates[identity] else { return false }
                return !previous.sid.isEmpty && !next.sid.isEmpty && previous.sid != next.sid
            }
            for (identity, var next) in updates {
                // A first publish callback can still be queued when the same session
                // republishes under another SID. Keep its old SID until that callback arrives.
                if let previous = state.sessions[identity], previous.sid == next.sid {
                    next.pendingTracks = previous.pendingTracks.merging(previous.tracks) { _, latest in latest }
                        .filter { _, name in
                            next.tracks.values.contains(name) && !state.tracks.contains {
                                $0.track.publisherIdentity == identity && $0.track.name == name
                            }
                        }
                }
                state.sessions[identity] = next
            }
            // Empty announcements retire publishers, including their parked tracks' metadata.
            state.sessions = state.sessions.filter { !$0.value.tracks.isEmpty }
            let retired = state.tracks.filter { replaced.contains($0.track.publisherIdentity) }
            state.tracks.removeAll { replaced.contains($0.track.publisherIdentity) }
            return (replaced, retired)
        }
        for cached in retired where cached.wasAttached {
            notifyUnpublished(cached)
        }
        guard !replaced.isEmpty else { return }
        // Handles are reused by new publisher sessions. Clear Rust's old descriptors first;
        // otherwise it silently reassigns their SIDs without a new publish callback.
        let reset = Livekit_SignalResponse.with {
            $0.update = .with { update in
                update.participants = replaced.map { identity in
                    .with { $0.identity = identity.stringValue }
                }
            }
        }
        if let encoded = try? reset.serializedData() {
            try? remote.handleSfuParticipantUpdate(res: encoded, localParticipantIdentity: "")
        }
    }

    func remoteTrackPublished(_ track: RemoteDataTrack) {
        guard let room else { return }
        let sid = track.info.sid.stringValue
        let accepted = _remoteState.mutate { state in
            // A callback may be queued before a newer session's announcement. Never park it
            // under that replacement, even if its participant has already been registered.
            guard let session = state.sessions[track.publisherIdentity],
                  session.tracks[sid] != nil || session.pendingTracks[sid] != nil else { return false }
            state.sessions[track.publisherIdentity]?.pendingTracks = session.pendingTracks.filter { $0.value != track.name }
            state.tracks.append(CachedRemoteTrack(track: track, sessionSid: session.sid))
            return true
        }
        guard accepted, let participant = room.remoteParticipants[track.publisherIdentity] else { return }
        attach(track, to: participant, in: room)
    }

    func remoteTrackUnpublished(sid: DataTrack.Sid) {
        // `info` crosses the FFI boundary, so resolve outside the state lock.
        let tracks = _remoteState.copy().tracks.filter { $0.track.info.sid == sid }.map(\.track)
        let unpublished = _remoteState.mutate { state in
            let removed = state.tracks.filter { cached in tracks.contains { $0 === cached.track } }
            state.tracks.removeAll { cached in tracks.contains { $0 === cached.track } }
            return removed
        }
        // A never-attached parked track has no public publication to unpublish. Previously
        // attached tracks still notify across a full reconnect's temporary detach.
        for cached in unpublished where cached.wasAttached {
            notifyUnpublished(cached)
        }
    }

    private func notifyUnpublished(_ cached: CachedRemoteTrack) {
        guard let room else { return }
        let current = room.remoteParticipants[cached.track.publisherIdentity]
        guard let participant = current?.sid?.stringValue == cached.sessionSid ? current : cached.participant else { return }
        let sid = cached.track.info.sid
        participant.removeDataTrack(sid: sid)
        participant.delegates.notify(label: { "participant.didUnpublishDataTrack" }) {
            $0.participant?(participant, didUnpublishDataTrack: sid)
        }
        room.delegates.notify(label: { "room.didUnpublishDataTrack" }) {
            $0.room?(room, participant: participant, didUnpublishDataTrack: sid)
        }
    }

    /// Reattaches tracks parked before registration or preserved across a full reconnect.
    func reattachRemoteTracks() {
        guard let room else { return }
        for cached in _remoteState.copy().tracks {
            guard let participant = room.remoteParticipants[cached.track.publisherIdentity] else { continue }
            attach(cached.track, to: participant, in: room)
        }
    }

    private func attach(_ track: RemoteDataTrack, to participant: RemoteParticipant, in room: Room) {
        let sid = track.info.sid.stringValue
        let attached = _remoteState.mutate { state in
            guard let index = state.tracks.firstIndex(where: { $0.track === track }),
                  let session = state.sessions[track.publisherIdentity],
                  session.sid == state.tracks[index].sessionSid,
                  session.sid == participant.sid?.stringValue,
                  // Same-session republishes can reassign an SID asynchronously in Rust.
                  session.tracks[sid] != nil || session.tracks.values.contains(track.name),
                  participant.addDataTrack(track) else { return false }
            state.tracks[index].wasAttached = true
            state.tracks[index].participant = participant
            return true
        }
        guard attached else { return }
        participant.delegates.notify(label: { "participant.didPublishDataTrack" }) {
            $0.participant?(participant, didPublishDataTrack: track)
        }
        room.delegates.notify(label: { "room.didPublishDataTrack" }) {
            $0.room?(room, participant: participant, didPublishDataTrack: track)
        }
    }
}
