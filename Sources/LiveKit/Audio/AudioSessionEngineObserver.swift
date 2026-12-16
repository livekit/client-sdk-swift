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

/// Controls who configures and activates `AVAudioSession` on iOS, tvOS, and visionOS.
public enum AudioSessionManagementMode: Sendable, Equatable {
    /// The SDK configures the session category and mode and activates or deactivates it automatically.
    case automatic
    /// The SDK configures and restores the session category and mode (such as `.playAndRecord` after
    /// a media services reset), while an external call system (such as CallKit) owns session activation.
    case externalCallSystem
    /// The app owns both audio session configuration and activation. The SDK does not touch `AVAudioSession`.
    case manual
}

/// An ``AudioEngineObserver`` that configures the `AVAudioSession` based on the state of the audio engine.
public class AudioSessionEngineObserver: AudioEngineObserver, Loggable, @unchecked Sendable {
    /// Controls who configures and activates `AVAudioSession`.
    ///
    /// Changing this mode automatically aligns ``AudioManager/mediaServicesResetRecovery`` and
    /// ``AudioManager/interruptionRecovery`` unless either policy was set explicitly:
    /// `.automatic` selects `.automatic`, while `.externalCallSystem` and `.manual` select `.manual`.
    ///
    /// > Note: Set this before connecting to a room or activating a CallKit call.
    ///
    /// Default value: ``AudioSessionManagementMode/automatic``
    public var managementMode: AudioSessionManagementMode {
        get { _state.managementMode }
        set {
            let result = _state.mutate { state -> (oldMode: AudioSessionManagementMode, observer: (@Sendable (AudioSessionManagementMode) -> Void)?)? in
                guard state.managementMode != newValue else { return nil }
                let oldMode = state.managementMode
                state.managementMode = newValue
                return (oldMode, state.onManagementModeDidChange)
            }
            if let result {
                log("AudioSession managementMode changed: \(result.oldMode) -> \(newValue)", .info)
                result.observer?(newValue)
            }
        }
    }

    /// Controls automatic configuration of the `AVAudioSession` based on audio engine state.
    ///
    /// Bridges to ``managementMode``: `true` maps to ``AudioSessionManagementMode/automatic``
    /// and setting `false` switches to ``AudioSessionManagementMode/manual``.
    ///
    /// > Note: It is recommended to set this value before connecting to a room.
    ///
    /// Default value: `true`
    public var isAutomaticConfigurationEnabled: Bool {
        get { managementMode == .automatic }
        set { managementMode = newValue ? .automatic : .manual }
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

        var managementMode: AudioSessionManagementMode = .automatic
        var isAutomaticDeactivationEnabled: Bool = true
        var isSpeakerOutputPreferred: Bool = true
        var needsActivation: Bool = false
        var isInterrupted: Bool = false
        var shouldResumeAfterInterruption: Bool = true
        var preserveSessionOnNextEngineDisable: Bool = false
        var hasExplicitMediaServicesResetRecoveryPolicy: Bool = false
        var hasExplicitInterruptionRecoveryPolicy: Bool = false
        var onManagementModeDidChange: (@Sendable (AudioSessionManagementMode) -> Void)?

        // Whether the next capture is expected to use Apple's voice processing
        // path. Updated by AudioManager before recording starts, since the ADM
        // state is not yet committed when engineWillEnable fires.
        var isPlatformVoiceProcessingExpected: Bool = true

        var sessionRequirements: [UUID: SessionRequirement] = [:]

        // Sticky: true once recording engaged, cleared when the WebRTC engine
        // stops. Keeps `.playAndRecord` across mute toggles instead of churning
        // the category on every requirement change.
        var hasRecorded: Bool = false
    }

    let _state = StateSync(State())

    let sessionRequirementId = UUID()

    public var next: (any AudioEngineObserver)? {
        get { _state.next }
        set { _state.mutate { $0.next = newValue } }
    }

    public init() {
        _state.onDidMutate = { [weak self] new, old in
            guard let self,
                  new.isSpeakerOutputPreferred != old.isSpeakerOutputPreferred ||
                  new.isPlatformVoiceProcessingExpected != old.isPlatformVoiceProcessingExpected ||
                  (new.managementMode != old.managementMode && new.managementMode != .manual) else { return }
            do {
                try configureIfNeeded(oldState: old, newState: new)
            } catch {
                log("Failed to configure audio session after configuration preference change: \(error)", .error)
            }
        }
    }

    func setOnManagementModeDidChange(_ handler: @escaping @Sendable (AudioSessionManagementMode) -> Void) {
        _state.mutate { $0.onManagementModeDidChange = handler }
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

            let isEngineStop = ($0.sessionRequirements[sessionRequirementId] == nil)
            let isResetTeardown = isEngineStop && oldState.preserveSessionOnNextEngineDisable
            if $0.isRecordingEnabled {
                $0.hasRecorded = true
            } else if isEngineStop {
                $0.preserveSessionOnNextEngineDisable = false
                if !isResetTeardown {
                    // The WebRTC engine stopped, so the next one starts a fresh
                    // session. Keyed on the engine's own requirement rather than on
                    // all of them: an externally held playout requirement (a
                    // prepared `SoundPlayer` sound, say) outlives the call and
                    // must not pin the category to `.playAndRecord`.
                    $0.hasRecorded = false
                }
            }

            // Every requirement stayed or shrank, so this is a release. Rolling a
            // release back would leave a requirement that no owner can remove,
            // and keep the session from deactivating for good.
            let isRelease = $0.sessionRequirements.allSatisfy { id, requirement in
                oldState.sessionRequirements[id]?.isSuperset(of: requirement) == true
            }

            do {
                try configureIfNeeded(oldState: oldState, newState: $0)
                if $0.managementMode == .automatic,
                   AudioManager.shared._state.customConfigureFunc == nil,
                   $0.isRecordingEnabled || $0.isPlayoutEnabled
                {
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

    func configureIfNeeded(oldState: State, newState: State) throws {
        guard newState.managementMode != .manual else { return }

        // Deprecated: `customConfigureAudioSessionFunc` overrides the default configuration.
        // This path does not support error propagation since the legacy func returns Void.
        // Use `set(engineObservers:)` with a custom `AudioEngineObserver` instead.
        if let legacyConfigFunc = AudioManager.shared._state.customConfigureFunc {
            let oldLegacy = AudioManager.State(localTracksCount: oldState.isRecordingEnabled ? 1 : 0, remoteTracksCount: oldState.isPlayoutEnabled ? 1 : 0)
            let newLegacy = AudioManager.State(localTracksCount: newState.isRecordingEnabled ? 1 : 0, remoteTracksCount: newState.isPlayoutEnabled ? 1 : 0)
            legacyConfigFunc(newLegacy, oldLegacy)
            return
        }

        try configureAudioSession(oldState: oldState, newState: newState)
    }

    func applyAudioSessionCategory(_ config: AudioSessionConfiguration, ioBufferDuration: TimeInterval) throws {
        let session = AVAudioSession.sharedInstance()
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
        try session.setPreferredIOBufferDuration(ioBufferDuration)
    }

    func applyAudioSessionActive(_ active: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        if active {
            try session.setActive(true)
        } else {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    @Sendable private func configureAudioSession(oldState: State, newState: State) throws {
        log("configure isRecordingEnabled: \(newState.isRecordingEnabled), isPlayoutEnabled: \(newState.isPlayoutEnabled), mode: \(newState.managementMode), needsActivation: \(oldState.needsActivation), preserveOnReset: \(oldState.preserveSessionOnNextEngineDisable)")

        if !newState.isPlayoutEnabled, !newState.isRecordingEnabled, oldState.isPlayoutEnabled || oldState.isRecordingEnabled {
            if newState.managementMode == .automatic,
               newState.isAutomaticDeactivationEnabled,
               !oldState.preserveSessionOnNextEngineDisable
            {
                do {
                    log("AudioSession deactivating...")
                    try applyAudioSessionActive(false)
                } catch {
                    log("AudioSession failed to deactivate with error: \(error)", .error)
                    throw error
                }
            } else {
                log("AudioSession deactivation skipped (mode: \(newState.managementMode), autoDeactivate: \(newState.isAutomaticDeactivationEnabled), preserveOnReset: \(oldState.preserveSessionOnNextEngineDisable))")
            }
        } else if newState.isRecordingEnabled || newState.isPlayoutEnabled {
            let config = Self.selectConfiguration(state: newState)
            let ioBufferDuration = LKRTCAudioSessionConfiguration.webRTC().ioBufferDuration

            do {
                log("AudioSession configuring category to: \(config.category), mode: \(config.mode)")
                try applyAudioSessionCategory(config, ioBufferDuration: ioBufferDuration)
            } catch {
                log("AudioSession failed to configure with error: \(error)", .error)
                throw error
            }

            if Self.requiresActivation(oldState: oldState, newState: newState) {
                do {
                    log("AudioSession activating... (needsActivation: \(oldState.needsActivation || newState.needsActivation))")
                    try applyAudioSessionActive(true)
                } catch {
                    log("AudioSession failed to activate AudioSession with error: \(error)", .error)
                    throw error
                }
            }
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
