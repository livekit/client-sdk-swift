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

import AVFoundation

internal import LiveKitWebRTC

/// An ``AudioEngineObserver`` that configures the `AVAudioSession` based on the state of the audio engine.
public class AudioSessionEngineObserver: AudioEngineObserver, Loggable, @unchecked Sendable {
    /// Controls automatic configuration of the `AVAudioSession` based on audio engine state.
    ///
    /// - When `true`: The `AVAudioSession` is automatically configured based on the audio engine state
    /// - When `false`: Manual configuration of the `AVAudioSession` is required
    ///
    /// > Note: It is recommended to set this value before connecting to a room.
    ///
    /// Default value: `true`
    public var isAutomaticConfigurationEnabled: Bool {
        get { _state.isAutomaticConfigurationEnabled }
        set { _state.mutate { $0.isAutomaticConfigurationEnabled = newValue } }
    }

    /// Controls whether the audio session is deactivated when the audio engine stops.
    ///
    /// - When `true`: The `AVAudioSession` is deactivated when both playout and recording are disabled
    /// - When `false`: The `AVAudioSession` remains active when the audio engine stops
    ///
    /// > Note: This value is only used when `isAutomaticConfigurationEnabled` is `true`.
    ///
    /// > Tip: Set to `false` if your app has other audio features that could be disrupted
    /// > by deactivating the audio session.
    ///
    /// Default value: `true`
    public var isAutomaticDeactivationEnabled: Bool {
        get { _state.isAutomaticDeactivationEnabled }
        set { _state.mutate { $0.isAutomaticDeactivationEnabled = newValue } }
    }

    /// Controls the speaker output preference for audio routing.
    ///
    /// - When `true`: The speaker output is preferred over the receiver output
    /// - When `false`: The receiver output is preferred over the speaker output
    ///
    /// > Note: This value is only used when `isAutomaticConfigurationEnabled` is `true`.
    ///
    /// Default value: `true`
    public var isSpeakerOutputPreferred: Bool {
        get { _state.isSpeakerOutputPreferred }
        set { _state.mutate { $0.isSpeakerOutputPreferred = newValue } }
    }

    struct State {
        var next: (any AudioEngineObserver)?

        var isAutomaticConfigurationEnabled: Bool = true
        var isAutomaticDeactivationEnabled: Bool = true
        var isSpeakerOutputPreferred: Bool = true

        // Whether the next capture is expected to use Apple's voice processing
        // path. Updated by AudioManager before recording starts, since the ADM
        // state is not yet committed when engineWillEnable fires.
        var isPlatformVoiceProcessingExpected: Bool = true

        var sessionRequirements: [UUID: SessionRequirement] = [:]

        // Sticky: true once recording engaged, cleared when the WebRTC engine
        // stops. Keeps `.playAndRecord` across mute toggles instead of churning
        // the category on every requirement change.
        var hasRecorded: Bool = false

        // The system deactivated the session or dropped its configuration
        // behind the observer's back (a media services reset or an
        // interruption), so the next configuration must apply the category and
        // activate the session even though a requirement is already held.
        var needsActivation: Bool = false

        // Between an interruption's begin and end. The session cannot be
        // activated meanwhile.
        var isInterrupted: Bool = false
        // The system's resume hint from the last interruption end.
        var shouldResumeAfterInterruption: Bool = true
    }

    let _state = StateSync(State())

    private let sessionRequirementId = UUID()

    public var next: (any AudioEngineObserver)? {
        get { _state.next }
        set { _state.mutate { $0.next = newValue } }
    }

    public init() {
        _state.onDidMutate = { [weak self] new, old in
            guard let self,
                  new.isSpeakerOutputPreferred != old.isSpeakerOutputPreferred ||
                  new.isPlatformVoiceProcessingExpected != old.isPlatformVoiceProcessingExpected else { return }
            do {
                try configureIfNeeded(oldState: old, newState: new)
            } catch {
                log("Failed to configure audio session after configuration preference change: \(error)", .error)
            }
        }
    }

    /// Updates the expected voice processing implementation for the next capture.
    /// Called by ``AudioManager`` before recording starts or is prepared.
    func setPlatformVoiceProcessingExpected(_ expected: Bool) {
        _state.mutate { $0.isPlatformVoiceProcessingExpected = expected }
    }

    /// Acquires an audio session requirement handle for external ownership.
    ///
    /// Use this to keep the audio session active from external components
    /// (e.g., ``SoundPlayer``) that need playout or recording independently
    /// of the WebRTC engine lifecycle.
    ///
    /// - Throws: ``LiveKitError`` if the audio session fails to configure or activate.
    ///   The requirement is not registered in that case.
    public func acquire(requirement: SessionRequirement) throws -> SessionRequirementHandle {
        let id = UUID()
        try set(requirement: requirement, for: id)
        return SessionRequirementHandle(releaseImpl: { [weak self] in
            guard let self else { return }
            try removeRequirement(for: id)
        })
    }

    private func set(requirement: SessionRequirement, for id: UUID) throws {
        try updateRequirements {
            if requirement == .none {
                $0.removeValue(forKey: id)
            } else {
                $0[id] = requirement
            }
        }
    }

    fileprivate func removeRequirement(for id: UUID) throws {
        try updateRequirements {
            $0.removeValue(forKey: id)
        }
    }

    private func updateRequirements(_ block: (inout [UUID: SessionRequirement]) -> Void) throws {
        // The failure is returned from the mutation and thrown after it. A throw from inside
        // would skip `onDidMutate`, although a release stays committed.
        let failure: (any Error)? = _state.mutate {
            let oldState = $0
            block(&$0.sessionRequirements)
            guard $0.sessionRequirements != oldState.sessionRequirements else { return nil }

            if $0.isRecordingEnabled {
                $0.hasRecorded = true
            } else if $0.sessionRequirements[sessionRequirementId] == nil {
                // The WebRTC engine stopped, so the next one starts a fresh
                // session. Keyed on the engine's own requirement rather than on
                // all of them: an externally held playout requirement (a
                // prepared `SoundPlayer` sound, say) outlives the call and
                // must not pin the category to `.playAndRecord`.
                $0.hasRecorded = false
            }

            // Every requirement stayed or shrank, so this is a release. Rolling a
            // release back would leave a requirement that no owner can remove,
            // and keep the session from deactivating for good.
            let isRelease = $0.sessionRequirements.allSatisfy { id, requirement in
                oldState.sessionRequirements[id]?.isSuperset(of: requirement) == true
            }

            do {
                if try configureIfNeeded(oldState: oldState, newState: $0) {
                    $0.needsActivation = false
                }
                return nil
            } catch {
                if !isRelease {
                    $0 = oldState
                }
                return error
            }
        }

        if let failure {
            throw LiveKitError(.audioSession, message: "Failed to configure audio session", internalError: failure)
        }
    }

    // MARK: - Audio Session Configuration

    /// Re-applies the configuration and activates the session if it was deactivated behind the
    /// observer's back (``State/needsActivation``) while a requirement is held.
    ///
    /// Calls `AVAudioSession` synchronously. Like the rest of the configuration it may run in an engine
    /// lifecycle hook, but never from an audio session event callback, which must return quickly.
    func reactivateSessionIfNeeded() throws {
        try _state.mutate {
            guard $0.isAutomaticConfigurationEnabled, $0.needsActivation,
                  $0.isPlayoutEnabled || $0.isRecordingEnabled else { return }
            try configureIfNeeded(oldState: $0, newState: $0)
            $0.needsActivation = false
        }
    }

    /// Returns whether the SDK configured the session itself, so `needsActivation` was honored.
    @discardableResult
    func configureIfNeeded(oldState: State, newState: State) throws -> Bool {
        guard newState.isAutomaticConfigurationEnabled else { return false }

        // Deprecated: `customConfigureAudioSessionFunc` overrides the default configuration.
        // This path does not support error propagation since the legacy func returns Void.
        // Use `set(engineObservers:)` with a custom `AudioEngineObserver` instead.
        if let legacyConfigFunc = AudioManager.shared._state.customConfigureFunc {
            let oldLegacy = AudioManager.State(localTracksCount: oldState.isRecordingEnabled ? 1 : 0, remoteTracksCount: oldState.isPlayoutEnabled ? 1 : 0)
            let newLegacy = AudioManager.State(localTracksCount: newState.isRecordingEnabled ? 1 : 0, remoteTracksCount: newState.isPlayoutEnabled ? 1 : 0)
            legacyConfigFunc(newLegacy, oldLegacy)
            return false
        }

        try configureAudioSession(oldState: oldState, newState: newState)
        return true
    }

    @Sendable private func configureAudioSession(oldState: State, newState: State) throws {
        let session = AVAudioSession.sharedInstance()

        log("configure isRecordingEnabled: \(newState.isRecordingEnabled), isPlayoutEnabled: \(newState.isPlayoutEnabled)")

        if !newState.isPlayoutEnabled, !newState.isRecordingEnabled, oldState.isPlayoutEnabled || oldState.isRecordingEnabled {
            if newState.isAutomaticDeactivationEnabled {
                do {
                    log("AudioSession deactivating...")
                    try session.setActive(false, options: .notifyOthersOnDeactivation)
                } catch {
                    log("AudioSession failed to deactivate with error: \(error)", .error)
                    throw error
                }
            } else {
                log("AudioSession deactivation skipped...")
            }
        } else if newState.isRecordingEnabled || newState.isPlayoutEnabled {
            let config = Self.selectConfiguration(state: newState)

            do {
                log("AudioSession configuring category to: \(config.category), mode: \(config.mode)")
                try session.setCategory(config.category, mode: config.mode, options: config.categoryOptions)
                // Request WebRTC's preferred IO buffer duration (0.02s / 20ms, defined as
                // RTCAudioSessionHighPerformanceIOBufferDuration in RTCAudioSessionConfiguration.m).
                // WebRTC also sets this internally via RTCAudioSession+Configuration.mm when
                // configuring the audio session, but we set it here as well since we manage the
                // session category ourselves. This is only a hint, iOS may ignore it and negotiate
                // a larger buffer on some devices, causing kAudioUnitErr_TooManyFramesToProcess (-10874).
                // As a fallback, MixerEngineObserver sets maximumFramesToRender on its nodes to
                // handle larger-than-expected buffer sizes.
                // See: https://developer.apple.com/documentation/avfaudio/avaudiosession/setpreferrediobufferduration(_:)
                // See: https://developer.apple.com/library/archive/qa/qa1631/_index.html
                try session.setPreferredIOBufferDuration(LKRTCAudioSessionConfiguration.webRTC().ioBufferDuration)
            } catch {
                log("AudioSession failed to configure with error: \(error)", .error)
                throw error
            }

            if Self.requiresActivation(oldState: oldState, newState: newState) {
                do {
                    log("AudioSession activating...")
                    try session.setActive(true)
                } catch {
                    log("AudioSession failed to activate AudioSession with error: \(error)", .error)
                    throw error
                }
            }
        }
    }

    /// Whether configuring `newState` must activate the session: it was inactive, or it was deactivated
    /// behind the observer's back (``State/needsActivation``).
    static func requiresActivation(oldState: State, newState: State) -> Bool {
        guard newState.isPlayoutEnabled || newState.isRecordingEnabled else { return false }
        return newState.needsActivation || (!oldState.isPlayoutEnabled && !oldState.isRecordingEnabled)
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

    // MARK: - AudioEngineObserver

    public func engineWillEnable(_ engine: AVAudioEngine, isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int {
        // No device access in manual rendering mode, skip session requirement.
        if engine.isInManualRenderingMode {
            return _state.next?.engineWillEnable(engine, isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled) ?? 0
        }

        let requirement = SessionRequirement(isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled)
        do {
            try set(requirement: requirement, for: sessionRequirementId)
        } catch {
            return kAudioEngineErrorFailedToConfigureAudioSession
        }
        return _state.next?.engineWillEnable(engine, isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled) ?? 0
    }

    public func engineDidDisable(_ engine: AVAudioEngine, isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int {
        let nextResult = _state.next?.engineDidDisable(engine, isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled) ?? 0

        if engine.isInManualRenderingMode {
            return nextResult
        }

        let requirement = SessionRequirement(isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled)
        do {
            try set(requirement: requirement, for: sessionRequirementId)
        } catch {
            return kAudioEngineErrorFailedToConfigureAudioSession
        }
        return nextResult
    }
}

extension AudioSessionEngineObserver.State {
    var isPlayoutEnabled: Bool { sessionRequirements.values.contains(where: \.isPlayoutEnabled) }
    var isRecordingEnabled: Bool { sessionRequirements.values.contains(where: \.isRecordingEnabled) }
}

#endif
