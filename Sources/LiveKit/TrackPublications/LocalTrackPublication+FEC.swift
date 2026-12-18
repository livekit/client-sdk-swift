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

public extension LocalTrackPublication {
    /// Changes the proactive FlexFEC protection this client adds to this published video track.
    ///
    /// The protection changes without renegotiation, on the primary and on any backup codec
    /// sender. It is also kept in the track's publish options, so a republish after a full
    /// reconnect uses it, see ``VideoPublishOptions/fecProtection``.
    ///
    /// ```swift
    /// let publication = try await room.localParticipant.publish(videoTrack: track,
    ///                                                           options: VideoPublishOptions(simulcast: false))
    /// try await publication.set(fecProtection: .minimum(.medium))
    /// ```
    ///
    /// - Note: Repairs are only sent when FlexFEC was negotiated, so this has no effect on a
    ///   simulcast track. With ``RoomOptions/flexFEC`` disabled the call is ignored and logs a warning.
    func set(fecProtection newValue: FECProtection) async throws {
        guard kind == .video else {
            throw LiveKitError(.invalidState, message: "FEC protection is only supported for video tracks")
        }

        let room = try await requireParticipant().requireRoom()
        let roomOptions = room._state.roomOptions
        guard roomOptions.flexFEC else {
            log("Ignoring fecProtection \(newValue) for track \(sid): FlexFEC is disabled in the room options", .warning)
            return
        }

        guard let track = track as? LocalVideoTrack else {
            throw LiveKitError(.invalidState, message: "Track is nil or not a LocalVideoTrack")
        }

        track._state.mutate { state in
            let options = (state.lastPublishOptions as? VideoPublishOptions) ?? roomOptions.defaultVideoPublishOptions
            state.lastPublishOptions = options.copyWith(fecProtection: newValue)
        }

        // The value lives in the track state, which doesn't notify observers of the publication
        notifyObjectWillChange()

        log("Setting fecProtection to \(newValue) for track \(sid)")
        await RTC.run { track.applyLatestFECProtection() }
    }

    /// The FlexFEC protection set for this video track, by ``VideoPublishOptions/fecProtection``
    /// or ``set(fecProtection:)``.
    ///
    /// ``FECProtection/disabled`` for audio tracks, and when ``RoomOptions/flexFEC`` is disabled.
    var fecProtection: FECProtection {
        guard let room = participant?._room, room._state.roomOptions.flexFEC,
              let options = (track as? LocalVideoTrack)?.publishOptions as? VideoPublishOptions
        else { return .disabled }
        return options.fecProtection
    }
}

extension LocalVideoTrack {
    /// Sets the stored FEC protection on every sender of this track.
    ///
    /// Reads the value when it runs on the RTC executor, not when the update was requested, so
    /// overlapping updates leave every sender on the last value stored.
    @RTC
    func applyLatestFECProtection() {
        let (fecProtection, senders) = _state.read { state in
            ((state.lastPublishOptions as? VideoPublishOptions)?.fecProtection,
             [state.rtpSender].compactMap(\.self) + state.rtpSenderForCodec.values)
        }
        guard let fecProtection else { return }
        for sender in senders {
            sender.raw.set(fecProtection: fecProtection)
        }
    }
}
