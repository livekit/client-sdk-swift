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
    /// - Note: The native room does not export this control yet. Any value other than
    ///   ``FECProtection/disabled`` throws ``LiveKitError``.
    func set(fecProtection newValue: FECProtection) async throws {
        guard kind == .video else {
            throw LiveKitError(.invalidState, message: "FEC protection is only supported for video tracks")
        }
        guard newValue != fecProtection else { return }
        throw LiveKitError(.invalidParameter, message: "Native FEC protection control is not exported")
    }

    /// The FlexFEC protection requested with ``set(fecProtection:)``, always ``FECProtection/disabled`` on the native room.
    var fecProtection: FECProtection { .disabled }
}
