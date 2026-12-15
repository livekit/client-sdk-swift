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

#if os(iOS) || os(visionOS) || os(tvOS)

import AVFAudio

public extension AudioSessionEngineObserver {
    /// Records that the system interrupted and deactivated the session, so the next automatic
    /// engine start after the interruption ends reactivates it.
    func audioSessionDidBeginInterruption(reason: AVAudioSession.InterruptionReason) {
        _state.mutate {
            $0.isInterrupted = true
            $0.needsActivation = true
        }
        log("AudioSession recorded interruption began (reason: \(reason))", .debug)
        next?.audioSessionDidBeginInterruption(reason: reason)
    }

    /// Records the end of an interruption and its `shouldResume` hint before evaluation.
    func audioSessionDidEndInterruption(shouldResume: Bool) {
        _state.mutate {
            $0.isInterrupted = false
            $0.shouldResumeAfterInterruption = shouldResume
        }
        log("AudioSession recorded interruption ended (shouldResume: \(shouldResume))", .debug)
        next?.audioSessionDidEndInterruption(shouldResume: shouldResume)
    }

    /// Reapplies configuration and reactivates the session when the engine restarts after an
    /// interruption in `.automatic` mode.
    ///
    /// Only runs when `managementMode == .automatic`, an interruption began since the session
    /// was last activated, it has ended, and `shouldResume` was `true`. A failure is logged
    /// and does not fail the engine start.
    func engineWillStart(_ engine: AVAudioEngine, isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int {
        if !engine.isInManualRenderingMode {
            reactivateSessionAfterInterruptionIfNeeded()
        }
        return next?.engineWillStart(engine, isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled) ?? 0
    }
}

extension AudioSessionEngineObserver {
    func reactivateSessionAfterInterruptionIfNeeded() {
        let shouldReactivate = _state.read {
            $0.managementMode == .automatic &&
                $0.needsActivation &&
                !$0.isInterrupted &&
                $0.shouldResumeAfterInterruption
        }
        guard shouldReactivate else { return }

        do {
            log("Reactivating the audio session after an interruption", .info)
            try reactivateSessionIfNeeded()
        } catch {
            log("Failed to reactivate the audio session after an interruption, starting the engine anyway: \(error)", .warning)
        }
    }
}

#endif
