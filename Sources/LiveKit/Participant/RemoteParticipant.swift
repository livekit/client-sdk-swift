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
import Foundation

@objcMembers
public class RemoteParticipant: Participant, @unchecked Sendable {
    /// Data tracks published by this participant, keyed by track name.
    ///
    /// Names are the stable identifier: a track's SID rotates when the publisher republishes
    /// after a full reconnect (the track object itself survives).
    public var dataTracks: [String: RemoteDataTrack] {
        _localState.dataTracks.reduce(into: [:]) { $0[$1.name] = $1 }
    }

    init(info: LiveKitFFI.ParticipantInfo, publications: [NativeTrackPublication], room: Room, connectionState: ConnectionState) {
        super.init(room: room, sid: Participant.Sid(from: info.sid), identity: Participant.Identity(from: info.identity))
        set(info: info, publications: publications, connectionState: connectionState)
    }

    /// Adds the track, returning `false` if this exact track is already attached. Identity-based
    /// so it stays race-free while the track's SID is being reassigned by the manager.
    @discardableResult
    func addDataTrack(_ track: RemoteDataTrack) -> Bool {
        _localState.mutate {
            guard !$0.dataTracks.contains(where: { $0 === track }) else { return false }
            $0.dataTracks.append(track)
            return true
        }
    }

    @discardableResult
    func removeDataTrack(sid: DataTrack.Sid) -> RemoteDataTrack? {
        // `info` crosses the FFI boundary, so resolve the track before taking the state lock.
        guard let track = _localState.dataTracks.first(where: { $0.info.sid == sid }) else { return nil }
        return _localState.mutate {
            guard let index = $0.dataTracks.firstIndex(where: { $0 === track }) else { return nil }
            return $0.dataTracks.remove(at: index)
        }
    }

    /// Drops the data tracks without notifying, for when they outlive this participant object: a
    /// full reconnect recreates participants, but the data track subsystem keeps its tracks and
    /// re-attaches them, so they were never really unpublished.
    func detachDataTracks() {
        _localState.mutate { $0.dataTracks = [] }
    }

    override func set(info: LiveKitFFI.ParticipantInfo, publications: [NativeTrackPublication], connectionState: ConnectionState) {
        super.set(info: info, publications: publications, connectionState: connectionState)

        var validTrackPublications = [Track.Sid: RemoteTrackPublication]()
        var newTrackPublications = [Track.Sid: RemoteTrackPublication]()
        var replacedPublications = [RemoteTrackPublication]()

        for trackInfo in publications where trackInfo.participantIdentity == info.identity {
            let trackSid = Track.Sid(from: trackInfo.sid)
            var publication = _localState.trackPublications[trackSid] as? RemoteTrackPublication
            if let retired = publication, retired.nativeAssociation?.publication.observation().terminal == true,
               trackInfo.association?.publication.observation().terminal == false
            {
                replacedPublications.append(retired)
                publication = nil
            }
            if publication == nil {
                publication = RemoteTrackPublication(info: trackInfo, participant: self)
                newTrackPublications[trackSid] = publication
                add(publication: publication!)
            } else {
                publication!.updateFromInfo(info: trackInfo)
            }
            validTrackPublications[trackSid] = publication!
        }

        guard let room = _room else {
            log("_room is nil", .error)
            return
        }

        if case .connected = connectionState {
            for publication in newTrackPublications.values {
                delegates.notify(label: { "participant.didPublish \(publication)" }) {
                    $0.participant?(self, didPublishTrack: publication)
                }
                room.delegates.notify(label: { "room.didPublish \(publication)" }) {
                    $0.room?(room, participant: self, didPublishTrack: publication)
                }
            }
        }

        let unpublishRemoteTrackPublications = _localState.trackPublications.values
            .filter { validTrackPublications[$0.sid] == nil }
            .compactMap { $0 as? RemoteTrackPublication }

        for unpublishRemoteTrackPublication in unpublishRemoteTrackPublications + replacedPublications {
            Task.detached {
                do {
                    try await self.unpublish(publication: unpublishRemoteTrackPublication)
                } catch {
                    self.log("Failed to unpublish with error: \(error)")
                }
            }
        }
    }

    override public func unpublishAll(notify _notify: Bool = true) async {
        // Build a list of Publications
        let publications = _localState.trackPublications.values.compactMap { $0 as? RemoteTrackPublication }
        for publication in publications {
            do {
                try await unpublish(publication: publication, notify: _notify)
            } catch {
                log("Failed to unpublish track \(publication.sid) with error \(error)", .error)
            }
        }

        // Data tracks: on disconnect the participant is removed before the async manager callback
        // arrives, so it can't route the unpublish — clear them here, mirroring the media path.
        let dataTracks = _localState.mutate { state in
            let tracks = state.dataTracks
            state.dataTracks = []
            return tracks
        }
        guard _notify, let room = _room else { return }
        // `info` crosses the FFI boundary; read it outside the state lock above.
        for sid in dataTracks.map(\.info.sid) {
            delegates.notify(label: { "participant.didUnpublishDataTrack \(sid)" }) {
                $0.participant?(self, didUnpublishDataTrack: sid)
            }
            room.delegates.notify(label: { "room.didUnpublishDataTrack \(sid)" }) {
                $0.room?(room, participant: self, didUnpublishDataTrack: sid)
            }
        }
    }

    func unpublish(publication: RemoteTrackPublication, notify _notify: Bool = true) async throws {
        let room = try requireRoom()

        func _notifyUnpublish() async {
            guard _notify else { return }
            delegates.notify(label: { "participant.didUnpublish \(publication)" }) {
                $0.participant?(self, didUnpublishTrack: publication)
            }
            room.delegates.notify(label: { "room.didUnpublish \(publication)" }) {
                $0.room?(room, participant: self, didUnpublishTrack: publication)
            }
        }

        // Remove the publication
        _localState.mutate {
            if $0.trackPublications[publication.sid] === publication { $0.trackPublications.removeValue(forKey: publication.sid) }
        }

        // Continue if the publication has a track
        guard let track = publication.track else {
            return await _notifyUnpublish()
        }

        if publication.nativeAssociation?.publication.observation().terminal == true {
            try await track.stopCapture()
            track.cancelStatisticsTimer()
            track.set(trackState: .stopped)
        } else {
            try await track.stop()
        }

        if _notify {
            // Notify unsubscribe
            delegates.notify(label: { "participant.didUnsubscribe \(publication)" }) {
                $0.participant?(self, didUnsubscribeTrack: publication)
            }
            room.delegates.notify(label: { "room.didUnsubscribe \(publication)" }) {
                $0.room?(room, participant: self, didUnsubscribeTrack: publication)
            }
        }

        await _notifyUnpublish()
    }
}
