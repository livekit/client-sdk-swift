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

public extension RemoteTrackPublication {
    /// Sets the proactive FlexFEC protection the server adds to this video track.
    ///
    /// Repairs let the receiver recover lost packets without waiting for a retransmission, at the
    /// cost of extra bandwidth. The protection changes without renegotiation, and also applies while
    /// adaptive stream manages the track.
    ///
    /// With ``RoomOptions/flexFEC`` enabled, the default, every subscribed video track requests
    /// ``FECProtection/adaptive`` until this changes it. The setting is kept across resubscriptions
    /// and full reconnects.
    ///
    /// - Note: Repairs are only sent when the server has downstream FlexFEC enabled, otherwise the
    ///   request has no effect. Receiving them does not require ``LiveKitSDK/setFlexFECEnabled(_:)``.
    ///   With ``RoomOptions/flexFEC`` disabled the call is ignored and logs a warning.
    func set(fecProtection newValue: FECProtection) async throws {
        guard kind == .video else {
            throw LiveKitError(.invalidState, message: "FEC protection is only supported for video tracks")
        }

        guard isFlexFECEnabled else {
            log("Ignoring fecProtection \(newValue) for track \(sid): FlexFEC is disabled in the room options", .warning)
            return
        }
        // No-op if already the desired value
        guard fecProtection != newValue else { return }

        guard isSubscribed else {
            throw LiveKitError(.invalidState, message: "Track must be subscribed")
        }

        // Attempt to set the new settings
        try await send(trackSettings: _state.trackSettings, fecProtection: .value(newValue))
    }

    /// The FlexFEC protection requested for this video track: set with ``set(fecProtection:)``,
    /// or ``FECProtection/adaptive`` once subscribed in a room with ``RoomOptions/flexFEC``.
    var fecProtection: FECProtection { _state.fecProtection ?? .disabled }
}

extension RemoteTrackPublication {
    /// Whether the room this publication belongs to negotiates FlexFEC, see ``RoomOptions/flexFEC``.
    var isFlexFECEnabled: Bool { participant?._room?._state.roomOptions.flexFEC ?? RoomOptions().flexFEC }

    /// The protection a video track of a room with FlexFEC requests until the app sets one: the
    /// protection requested before a full reconnect if any, else adaptive. `nil` keeps the
    /// current request, which the app set or this already chose.
    static func initialFECProtection(isVideo: Bool,
                                     isFlexFECEnabled: Bool,
                                     current: FECProtection?,
                                     restored: FECProtection?) -> FECProtection?
    {
        guard isVideo, isFlexFECEnabled, current == nil else { return nil }
        return restored ?? .adaptive
    }

    /// Requests the initial FlexFEC protection for a newly attached track, before its settings are
    /// sent, so the first update carries it.
    ///
    /// The server forgets subscription settings with the session, so a protection requested before
    /// a full reconnect is restored when the same track is published again.
    func applyInitialFECProtection() {
        guard kind == .video, let room = participant?._room else { return }
        let isFlexFECEnabled = room._state.roomOptions.flexFEC
        let restored = room._state.mutate { $0.fecProtectionsToRestore.removeValue(forKey: sid) }
        _state.mutate {
            guard let initial = Self.initialFECProtection(isVideo: true, isFlexFECEnabled: isFlexFECEnabled,
                                                          current: $0.fecProtection, restored: restored) else { return }
            $0.fecProtection = initial
        }
    }

    /// Whether a newly attached track needs its settings sent again. Without adaptive stream:
    /// settings the user chose, or FEC protection other than disabled.
    ///
    /// With adaptive stream nothing is replayed: the reset settings are disabled, and sending them
    /// would pause a subscription the server kept until the next timer tick. The timer's first
    /// update carries the FEC protection instead, since every update reads it at send time.
    static func shouldReplayTrackSettings(adaptiveStream: Bool,
                                          hasManualTrackSettings: Bool,
                                          fecProtection: FECProtection?) -> Bool
    {
        guard !adaptiveStream else { return false }
        return hasManualTrackSettings || fecProtection.map { $0 != .disabled } == true
    }

    /// Sends the current track settings and FEC protection again for a newly attached track.
    ///
    /// A resubscription can create a new server subscription, which starts from defaults.
    /// Sending the same values to a subscription that kept them changes nothing.
    func replayTrackSettings() async {
        do {
            try await send(trackSettings: _state.trackSettings)
        } catch {
            log("Failed to replay track settings, sid: \(sid), error: \(error)", .warning)
        }
    }
}

extension Room {
    /// The FlexFEC protection to request again after a full reconnect: what each remote video
    /// track requests now, on top of what earlier attempts of the same reconnect left to restore.
    func fecProtectionsToRestore() -> [Track.Sid: FECProtection] {
        let (participants, pending) = _state.read { (Array($0.remoteParticipants.values), $0.fecProtectionsToRestore) }
        return participants
            .flatMap(\.trackPublications.values)
            .reduce(into: pending) { result, publication in
                guard let publication = publication as? RemoteTrackPublication,
                      let protection = publication._state.fecProtection else { return }
                result[publication.sid] = protection
            }
    }
}
