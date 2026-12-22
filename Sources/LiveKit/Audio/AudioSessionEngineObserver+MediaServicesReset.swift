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

internal import LiveKitWebRTC

private struct MediaServicesResetSnapshot: Sendable {
    let mode: AudioSessionManagementMode
    let preserve: Bool
    let shouldRestoreCategory: Bool
    let config: AudioSessionConfiguration
}

public extension AudioSessionEngineObserver {
    func audioSessionMediaServicesWereReset() {
        let snapshot = _state.mutate { state -> MediaServicesResetSnapshot in
            state.needsActivation = true
            let preserve = (state.sessionRequirements[sessionRequirementId] != nil)
            state.preserveSessionOnNextEngineDisable = preserve
            let shouldRestore = state.managementMode == .externalCallSystem &&
                (state.isPlayoutEnabled || state.isRecordingEnabled || state.hasRecorded)
            let config = Self.selectConfiguration(state: state)
            return MediaServicesResetSnapshot(mode: state.managementMode,
                                              preserve: preserve,
                                              shouldRestoreCategory: shouldRestore,
                                              config: config)
        }

        log("AudioSession media services reset (mode: \(snapshot.mode), preserveOnNextDisable: \(snapshot.preserve), restoreCategory: \(snapshot.shouldRestoreCategory))", .info)

        if snapshot.shouldRestoreCategory {
            let ioBufferDuration = LKRTCAudioSessionConfiguration.webRTC().ioBufferDuration
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                do {
                    log("AudioSession restoring category after media services reset: \(snapshot.config.category), mode: \(snapshot.config.mode)", .info)
                    try applyAudioSessionCategory(snapshot.config, ioBufferDuration: ioBufferDuration)
                } catch {
                    log("AudioSession failed to restore category after media services reset: \(error)", .error)
                }
            }
        }

        _state.next?.audioSessionMediaServicesWereReset()
    }
}

extension AudioSessionEngineObserver {
    /// Reapplies configuration and activates the session if it was deactivated behind the
    /// observer's back (``State/needsActivation``) while a requirement is held.
    ///
    /// Calls `AVAudioSession` synchronously. Never invoke from an audio session event callback.
    func reactivateSessionIfNeeded() throws {
        let failure: (any Error)? = _state.mutate {
            guard $0.managementMode == .automatic, $0.needsActivation,
                  $0.isPlayoutEnabled || $0.isRecordingEnabled else { return nil }
            do {
                try configureIfNeeded(oldState: $0, newState: $0)
                if AudioManager.shared._state.customConfigureFunc == nil {
                    $0.needsActivation = false
                }
                return nil
            } catch {
                return error
            }
        }
        if let failure {
            throw LiveKitError(.audioSession, message: "Failed to reactivate audio session", internalError: failure)
        }
    }

    /// Whether configuring `newState` must activate the session: it is newly active, deactivated
    /// behind the observer's back (`needsActivation`), or transitioning from non-automatic mode.
    static func requiresActivation(oldState: State, newState: State) -> Bool {
        guard newState.managementMode == .automatic,
              newState.isPlayoutEnabled || newState.isRecordingEnabled else { return false }
        return oldState.needsActivation ||
            newState.needsActivation ||
            (!oldState.isPlayoutEnabled && !oldState.isRecordingEnabled) ||
            oldState.managementMode != .automatic
    }

    /// Picks the audio session configuration for the given state.
    ///
    /// `.playAndRecord` is selected while recording is active and stays selected
    /// until the audio engine stops (`hasRecorded`), so muting the microphone no
    /// longer flips the category back to `.playback` — a mid-session category
    /// change tears down Apple's Voice Processing I/O and leaves echo
    /// cancellation off until the session ends.
    ///
    /// The chat modes engage iOS's call-tuned speaker gain and are only kept when
    /// Apple voice processing provides its compensating loudness stage. With
    /// software processing the media-tuned presets keep remote audio at media
    /// playback loudness.
    static func selectConfiguration(state: State) -> AudioSessionConfiguration {
        guard state.isRecordingEnabled || state.hasRecorded else { return .playback }
        return if state.isPlatformVoiceProcessingExpected {
            state.isSpeakerOutputPreferred ? .playAndRecordSpeaker : .playAndRecordReceiver
        } else {
            state.isSpeakerOutputPreferred ? .playAndRecordSpeakerMedia : .playAndRecordReceiverMedia
        }
    }
}

#endif
