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
    @nonobjc func beginNativeConnect(url parsed: URL, token: String, connect: ConnectOptions, options: RoomOptions) {
        nativeE2EE.mutate {
            $0 = options.encryptionOptions.map(E2EEManager.init(options:))
                ?? options.e2eeOptions.map(E2EEManager.init(e2eeOptions:))
        }
        _state.mutate {
            $0.connectOptions = connect
            $0.roomOptions = options
            $0.providedUrl = parsed
            $0.token = token
            $0.connectionState = .connecting
        }
    }

    @nonobjc func applyNativeRoomValues(_ info: LiveKitFFI.RoomInfo?, includingOrderedValues: Bool = false) {
        guard let info else { return }
        let created = info.creationTime == 0 ? nil : Date(timeIntervalSince1970: Double(info.creationTime) / 1000)
        guard _state.read({ state in
            (info.sid?.isEmpty == false && info.sid != state.sid?.stringValue)
                || (!info.name.isEmpty && info.name != state.name)
                || Int(info.numParticipants) != state.participantCount
                || Int(info.numPublishers) != state.publishersCount
                || (info.maxParticipants != 0 && Int(info.maxParticipants) != state.maxParticipants)
                || (created != nil && created != state.creationTime)
                || (includingOrderedValues && (state.metadata != info.metadata || state.isRecording != info.activeRecording))
        }) else { return }
        _state.mutate {
            if let sid = info.sid, !sid.isEmpty, $0.sid?.stringValue != sid { $0.sid = Sid(from: sid) }
            if !info.name.isEmpty { $0.name = info.name }
            if let created { $0.creationTime = created }
            if info.maxParticipants != 0 { $0.maxParticipants = Int(info.maxParticipants) }
            $0.participantCount = Int(info.numParticipants)
            $0.publishersCount = Int(info.numPublishers)
            if includingOrderedValues {
                $0.metadata = info.metadata
                $0.isRecording = info.activeRecording
            }
        }
    }

    /// The connection owns the initial roster. Only ordered events change membership after this.
    @nonobjc func applyNativeJoin(_ connection: RoomConnection) {
        localParticipant.set(info: connection.room.local().info())
        var remotes: [Participant.Identity: RemoteParticipant] = [:]
        for remote in connection.remoteParticipants {
            let info = remote.participant.info()
            let participant = RemoteParticipant(info: info, room: self)
            for handle in remote.publications {
                participant.add(publication: RemoteTrackPublication(info: handle.values(), participant: participant, native: handle))
            }
            remotes[Participant.Identity(from: info.identity)] = participant
        }
        let joined: [Participant] = [localParticipant] + Array(remotes.values)
        let speakers = joined.filter(\.isSpeaking).sorted { $0.audioLevel < $1.audioLevel }
        _state.mutate {
            $0.remoteParticipants = remotes
            $0.activeSpeakers = speakers
        }
    }

    private func participant(_ handle: LiveKitFFI.Participant) -> Participant? {
        handle.isLocal() ? localParticipant : remoteParticipants[Participant.Identity(from: handle.identity())]
    }

    func publication(_ handle: LiveKitFFI.TrackPublication, of owner: LiveKitFFI.Participant) -> TrackPublication? {
        guard let result = participant(owner)?.trackPublications[Track.Sid(from: handle.sid())],
              result.nativePublication?.sameInstance(other: handle) == true else { return nil }
        return result
    }

    private func applyNativeConnection(_ state: LiveKitFFI.ConnectionState) {
        switch state {
        case .connected:
            if connectionState == .reconnecting { _state.set(\.connectionState, to: .connected) }
        case .reconnecting:
            _state.set(\.connectionState, to: .reconnecting)
        case .disconnected: break // Teardown runs before the terminal delegate.
        @unknown default:
            _state.mutate { $0.disconnectError = LiveKitError(.invalidState, message: "Unknown native connection state") }
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    @nonobjc func applyNativeRoomEvent(_ event: RoomEvent) -> Bool {
        switch event {
        case let .connectionStateChanged(state):
            applyNativeConnection(state)
        case let .roomMetadataChanged(metadata, _):
            _state.set(\.metadata, to: metadata)
        case let .roomUpdated(info):
            _state.set(\.isRecording, to: info.activeRecording)
        case let .roomMoved(info):
            if metadata != info.metadata || isRecording != info.activeRecording {
                _state.mutate {
                    $0.metadata = info.metadata
                    $0.isRecording = info.activeRecording
                }
            }
        case let .tokenRefreshed(token):
            _state.set(\.token, to: token)
        case let .trackStreamStateChanged(owner, handle, state):
            let next: StreamState = state == .active ? .active : .paused
            publication(handle, of: owner)?._state.set(\.streamState, to: next)
        case let .trackMuted(owner, handle):
            publication(handle, of: owner)?.applyMuted(true)
        case let .trackUnmuted(owner, handle):
            publication(handle, of: owner)?.applyMuted(false)
        case let .activeSpeakersChanged(speakers):
            didUpdateSpeakers(speakers.compactMap { handle in
                participant(handle).map { ($0, handle.audioLevel()) }
            })
        default: return applyParticipantEvent(event)
        }
        return true
    }

    // swiftlint:disable:next cyclomatic_complexity
    private func applyParticipantEvent(_ event: RoomEvent) -> Bool {
        switch event {
        case let .participantConnected(handle):
            let info = handle.info()
            let identity = Participant.Identity(from: info.identity)
            guard !handle.isLocal(), remoteParticipants[identity] == nil else { return true }
            let remote = RemoteParticipant(info: info, room: self)
            _state.mutate { $0.remoteParticipants[identity] = remote }
            if connectionState == .connected { delegates.notify { $0.room?(self, participantDidConnect: remote) } }
        case let .participantActive(handle):
            participant(handle)?._state.set(\.state, to: .active)
        case let .participantsUpdated(handles):
            for handle in handles {
                guard let target = participant(handle) else { continue }
                let info = handle.info()
                guard target === localParticipant || target.sid?.stringValue == info.sid else { continue }
                target.set(info: info, initial: false)
            }
        case let .participantMetadataChanged(handle, _, metadata):
            participant(handle)?._state.set(\.metadata, to: metadata)
        case let .participantNameChanged(handle, _, name):
            participant(handle)?._state.set(\.name, to: name)
        case let .participantAttributesChanged(handle, changes):
            participant(handle)?.applyAttributes(changes)
        case let .participantPermissionChanged(handle, permission):
            let next = permission?.lkType ?? ParticipantPermissions()
            participant(handle)?._state.set(\.permissions, to: next)
        case let .connectionQualityChanged(handle, quality):
            participant(handle)?._state.set(\.connectionQuality, to: quality.lkType)
        default: return false
        }
        return true
    }

    func nativeDataTrackPublished(_ native: LiveKitFFI.RemoteDataTrack, identity: String) {
        guard let participant = remoteParticipants[Participant.Identity(from: identity)] else { return }
        let sid = native.info().sid
        guard !participant._state.dataTracks.contains(where: { $0.info.sid.stringValue == sid }) else { return }
        let track = RemoteDataTrack(native)
        guard participant.addDataTrack(track) else { return }
        participant.delegates.notify { $0.participant?(participant, didPublishDataTrack: track) }
        delegates.notify { $0.room?(self, participant: participant, didPublishDataTrack: track) }
    }

    func nativeDataTrackUnpublished(sid: String, identity: String) {
        guard let participant = remoteParticipants[Participant.Identity(from: identity)] else { return }
        let sid = DataTrack.Sid(from: sid)
        // An ordered unpublish can arrive while a reconnect has detached the v2 track.
        participant.removeDataTrack(sid: sid)
        participant.delegates.notify { $0.participant?(participant, didUnpublishDataTrack: sid) }
        delegates.notify { $0.room?(self, participant: participant, didUnpublishDataTrack: sid) }
    }
}

extension Room {
    func applyNativeMedia(_ connection: RoomConnection) async {
        for remote in connection.remoteParticipants {
            for handle in remote.publications {
                guard let track = handle.currentTrack() else { continue }
                await applyNativeSubscription(handle, identity: remote.participant.identity(), track: track, session: connection.room)
            }
        }
    }

    func applyNativeSubscription(_ handle: LiveKitFFI.TrackPublication, identity: String, track expected: LiveKitFFI.Track?, removing: LiveKitFFI.Track? = nil, session: LiveKitFFI.Room) async {
        guard nativeRoom.copy() === session,
              let participant = remoteParticipants[Participant.Identity(from: identity)],
              let publication = participant.trackPublications[Track.Sid(from: handle.sid())] as? RemoteTrackPublication,
              publication.nativePublication?.sameInstance(other: handle) == true else { return }
        if let expected, handle.currentTrack()?.sameInstance(other: expected) != true { return }
        if let old = publication.track {
            let attached = old.nativeSubscriptionTrack.copy()
            if let removing, attached?.sameInstance(other: removing) != true { return }
            if let expected, attached?.sameInstance(other: expected) == true { return }
            try? await old.stopCapture()
            guard nativeRoom.copy() === session, publication.track === old else { return }
            old.set(trackState: .stopped)
            old.nativePublication.mutate { $0 = nil }
            publication.set(track: nil)
        }
        guard let expected else { return }
        publication.updateFromInfo(info: handle.values())
        do {
            let report = _state.roomOptions.reportRemoteTrackStatistics
            guard let track = try await attachNativeFrames(to: expected, publication: publication, handle: handle, report: report) else { return }
            track._state.mutate { $0.nativeRoom = session }
            track.nativePublication.mutate { $0 = handle }
            track.nativeSubscriptionTrack.mutate { $0 = expected }
            await track.set(reportStatistics: report)
            guard nativeRoom.copy() === session, participant.trackPublications[publication.sid] === publication,
                  publication.track == nil, handle.currentTrack()?.sameInstance(other: expected) == true
            else {
                try? await track.stopCapture()
                return
            }
            publication.set(track: track)
            let state = expected.values().streamState
            publication._state.set(\.streamState, to: state == .active ? .active : .paused)
            track.set(trackState: .started)
            participant.delegates.notify { $0.participant?(participant, didSubscribeTrack: publication) }
            delegates.notify { $0.room?(self, participant: participant, didSubscribeTrack: publication) }
        } catch {
            log("Native subscription \(publication.sid) could not attach: \(error)", .warning)
        }
    }

    private func attachNativeFrames(to expected: LiveKitFFI.Track, publication: RemoteTrackPublication, handle: LiveKitFFI.TrackPublication,
                                    report: Bool) async throws -> Track?
    {
        switch expected.values().kind {
        case .audio:
            let frames = try await handle.audioFrames(channels: 1, capacity: 8)
            guard frames.matchesTrack(track: expected) else { frames.cancel(); return nil }
            let audio = RemoteAudioTrack(name: publication.name, source: publication.source, track: nil, reportStatistics: report)
            audio.receiveNativeAudio(frames)
            return audio
        case .video:
            let frames = try await handle.videoFrames(capacity: 2)
            guard frames.matchesTrack(track: expected) else { frames.cancel(); return nil }
            let video = RemoteVideoTrack(name: publication.name, source: publication.source, track: nil, reportStatistics: report)
            video.receiveNativeVideo(frames)
            return video
        @unknown default: return nil
        }
    }
}
