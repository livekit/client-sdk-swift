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

// Objects are considered equal if both states are equal

public extension Participant {
    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(equalityState())
        return hasher.finalize()
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? Self else { return false }
        return equalityState() == other.equalityState()
    }
}

private extension Participant {
    struct EqualityState: Equatable, Hashable {
        var sid: Sid?
        var identity: Identity?
        var name: String?
        var audioLevel: Float = 0.0
        var isSpeaking: Bool = false
        var lastSpokeAt: Date?
        var metadata: String?
        var joinedAt: Date?
        var kind: Kind = .unknown
        var state: ParticipantState = .unknown
        var connectionQuality: ConnectionQuality = .unknown
        var permissions = ParticipantPermissions()
        var trackPublications = [Track.Sid: TrackPublication]()
        // Remote only. An array — the public accessor keys by name, derived from live track info
        // (SIDs rotate when the publisher republishes after a full reconnect).
        var dataTracks: [RemoteDataTrack] = []
        var attributes = [String: String]()
        var agentAttributes: AgentAttributes?
        // Mirrored out of `info` so they can be read off the signaling thread: the outgoing data
        // stream registry reads both per send, from the FFI's own threads.
        var clientProtocol: ClientProtocol = .v0
        var capabilities: [ClientCapability] = []
    }

    func equalityState() -> EqualityState {
        _localState.read { local in
            _state.read { info in
                EqualityState(sid: local.sid, identity: local.identity,
                              name: info?.name, audioLevel: info?.audioLevel ?? 0,
                              isSpeaking: info?.speaking ?? false, lastSpokeAt: local.lastSpokeAt,
                              metadata: info?.metadata,
                              joinedAt: local.joinedAt,
                              kind: info?.kind.lkType ?? .unknown, state: info?.state.lkType ?? .unknown,
                              connectionQuality: local.connectionQuality, permissions: local.permissions,
                              trackPublications: local.trackPublications, dataTracks: local.dataTracks,
                              attributes: info?.attributes ?? [:], agentAttributes: local.agentAttributes,
                              clientProtocol: ClientProtocol(rawValue: min(Int(info?.clientProtocol ?? 0), ClientProtocol.v2.rawValue)) ?? .v0,
                              capabilities: local.capabilities)
            }
        }
    }
}
