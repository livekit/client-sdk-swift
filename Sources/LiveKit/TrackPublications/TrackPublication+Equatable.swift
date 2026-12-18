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

public extension TrackPublication {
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

// Only the fields compared by the v2 wrapper participate; native transport fields do not.
private extension TrackPublication {
    struct EqualityState: Hashable {
        let local: LocalState
        let name: String
        let mimeType: String
        let isSimulcasted: Bool
    }

    func equalityState() -> EqualityState {
        _localState.read { local in
            _state.read { EqualityState(local: local, name: $0.name, mimeType: $0.mimeType, isSimulcasted: $0.simulcasted) }
        }
    }
}
