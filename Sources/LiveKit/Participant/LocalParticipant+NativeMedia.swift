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

extension LocalParticipant {
    func replaceNativePublication(previous: String, publication: LiveKitFFI.TrackPublication, session: LiveKitFFI.Room) async {
        let sid = Track.Sid(from: previous)
        guard let room = _room, room.nativeRoom.copy() === session,
              let old = trackPublications[sid] as? LocalTrackPublication, let track = old.track,
              old.nativePublication?.isEnded() == true else { return }
        let replacement = LocalTrackPublication(info: publication.values(), participant: self, native: publication)
        let installed = room.nativeRoom.read { current in
            guard current === session else { return false }
            return _state.mutate { state in
                guard state.trackPublications[sid] === old, old.track === track,
                      state.trackPublications[replacement.sid].map({ $0 === old }) ?? true else { return false }
                old.set(track: nil)
                replacement.set(track: track)
                track.nativePublication.mutate { $0 = publication }
                track._state.mutate { $0.sid = replacement.sid }
                state.trackPublications.removeValue(forKey: sid)
                state.trackPublications[replacement.sid] = replacement
                return true
            }
        }
        guard installed else { return }
        delegates.notify { $0.participant?(self, didPublishTrack: replacement) }
        room.delegates.notify { $0.room?(room, participant: self, didPublishTrack: replacement) }
    }

    func publishNative(track: LocalTrack, options: TrackPublishOptions?) async throws -> LocalTrackPublication {
        let room = try requireRoom()
        let session = try room.requireNativeRoom(forMedia: true)
        if let owner = track._state.nativeRoom, owner !== session {
            throw LiveKitError(.invalidState, message: "Native source belongs to a different room session")
        }
        guard track.nativePublication.copy() == nil else { throw LiveKitError(.invalidState, message: "Track already published") }
        if let video = track as? LocalVideoTrack { return try await publishNativeVideo(video, options: options as? VideoPublishOptions) }
        guard let audio = track as? LocalAudioTrack else {
            throw LiveKitError(.invalidState, message: "Native video capture integration is pending")
        }
        let options = (options as? AudioPublishOptions) ?? room._state.roomOptions.defaultAudioPublishOptions
        guard audio.captureOptions == AudioCaptureOptions() else {
            throw LiveKitError(.invalidParameter, message: "Native audio processing option mapping is pending")
        }
        let ffiOptions = try options.ffiOptions()
        let source: LiveKitFFI.LocalAudioTrack
        if let existing = audio.nativeAudio.copy(), (try? existing.info()) != nil {
            source = existing
        } else {
            try await LiveKitSDK.ensureMicrophoneAccessForRecording()
            source = try await LiveKitFFI.LocalAudioTrack.microphone(name: options.name ?? audio.name, deviceId: nil)
            audio.nativeAudio.mutate { $0 = source }
        }
        do {
            let native = try await source.publish(room: session, options: ffiOptions)
            audio.nativePublication.mutate { $0 = native }
            try Task.checkCancellation()
            guard room.nativeRoom.copy() === session else { throw CancellationError() }
            let info = native.values()
            let publication = LocalTrackPublication(info: info, participant: self, native: native)
            audio._state.mutate {
                $0.nativeRoom = session
                $0.sid = Track.Sid(from: info.sid)
                $0.trackState = .started
                $0.publishState = .published
                $0.lastPublishOptions = options
            }
            return try await install(publication, track: audio, room: room, session: session)
        } catch {
            if let native = audio.nativePublication.copy() { try? await session.unpublish(publication: native) }
            try? await audio.detachNativeSource()
            throw LiveKitError.mappingNative(error)
        }
    }
}

extension LocalParticipant {
    private func install(_ publication: LocalTrackPublication, track: Track, room: Room, session: LiveKitFFI.Room) async throws -> LocalTrackPublication {
        publication.set(track: track)
        await track.set(reportStatistics: track._state.reportStatistics)
        try Task.checkCancellation()
        // Serialize the final insertion with disconnect detaching the session.
        try room.nativeRoom.read { current in
            guard current === session else { throw CancellationError() }
            add(publication: publication)
        }
        delegates.notify { $0.participant?(self, didPublishTrack: publication) }
        room.delegates.notify { $0.room?(room, participant: self, didPublishTrack: publication) }
        return publication
    }

    private func publishNativeVideo(_ track: LocalVideoTrack, options: VideoPublishOptions?) async throws -> LocalTrackPublication {
        let room = try requireRoom()
        let session = try room.requireNativeRoom(forMedia: true)
        let options = options ?? room._state.roomOptions.defaultVideoPublishOptions
        let ffiOptions = try options.ffiOptions(screenShare: track.source == .screenShareVideo)
        try await track.start()
        do {
            let dimensions = try await track.capturer.dimensionsCompleter.wait()
            let source: LiveKitFFI.LocalVideoTrack = if let existing = track.nativeVideo.copy(), (try? existing.info()) != nil {
                existing
            } else {
                try await LiveKitFFI.LocalVideoTrack(name: options.name ?? track.name, width: UInt32(dimensions.width), height: UInt32(dimensions.height), screencast: track.source == .screenShareVideo)
            }
            track.nativeVideo.mutate { $0 = source }
            do {
                let bridge = NativeVideoCapture(source: source)
                track.nativeCapture.mutate { $0 = bridge }
                track.add(videoRenderer: bridge)
                let native = try await source.publish(room: session, options: ffiOptions)
                track.nativePublication.mutate { $0 = native }
                try Task.checkCancellation()
                guard room.nativeRoom.copy() === session else { throw CancellationError() }
                let info = native.values()
                let publication = LocalTrackPublication(info: info, participant: self, native: native)
                track._state.mutate { $0.nativeRoom = session; $0.sid = Track.Sid(from: info.sid); $0.publishState = .published; $0.lastPublishOptions = options; $0.dimensions = dimensions }
                return try await install(publication, track: track, room: room, session: session)
            } catch {
                if let native = track.nativePublication.copy() { try? await session.unpublish(publication: native) }
                try? await track.detachNativeSource()
                throw LiveKitError.mappingNative(error)
            }
        } catch {
            try? await track.stop()
            throw LiveKitError.mappingNative(error)
        }
    }
}
