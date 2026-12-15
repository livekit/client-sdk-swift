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

import Foundation

internal import LiveKitWebRTC

/// Recovery policy when iOS resets media services (`AVAudioSession.mediaServicesWereResetNotification`).
public enum MediaServicesResetRecoveryPolicy: Sendable, Equatable {
    /// Tear down the dead engine and attempt a single-shot rebuild automatically if audio demand exists.
    case automatic
    /// Tear down the dead engine and hold rebuilding until ``AudioManager/recoverAudioEngine()`` succeeds
    /// or all audio demand clears.
    case manual
}

/// Recovery policy when an iOS audio session interruption ends.
public enum InterruptionRecoveryPolicy: Sendable, Equatable {
    /// Always attempt to resume automatically when the interruption ends.
    case automatic
    /// Resume automatically when `shouldResume` is `true`, otherwise hold rebuilding until
    /// ``AudioManager/recoverAudioEngine()`` succeeds or all demand clears.
    case automaticWhenShouldResume
    /// Always hold rebuilding on interruption end until ``AudioManager/recoverAudioEngine()`` succeeds
    /// or all demand clears.
    case manual
}

public extension AudioManager {
    /// Controls how the audio engine recovers after iOS resets media services.
    ///
    /// Defaults to ``MediaServicesResetRecoveryPolicy/automatic`` when ``AudioSessionEngineObserver/managementMode``
    /// is `.automatic`, or ``MediaServicesResetRecoveryPolicy/manual`` for `.externalCallSystem` and `.manual`.
    /// Setting this property overrides automatic alignment across future management mode changes.
    var mediaServicesResetRecovery: MediaServicesResetRecoveryPolicy {
        get { RTC.audioDeviceModule.mediaServicesResetRecoveryPolicy.toLKType() }
        set {
            audioSession._state.mutate { $0.hasExplicitMediaServicesResetRecoveryPolicy = true }
            log("Set mediaServicesResetRecovery to \(newValue) (explicit)", .info)
            RTC.audioDeviceModule.mediaServicesResetRecoveryPolicy = newValue.toRTCType()
        }
    }

    /// Controls how the audio engine recovers when an iOS audio session interruption ends.
    ///
    /// Defaults to ``InterruptionRecoveryPolicy/automatic`` when ``AudioSessionEngineObserver/managementMode``
    /// is `.automatic`, or ``InterruptionRecoveryPolicy/manual`` for `.externalCallSystem` and `.manual`.
    /// Setting this property overrides automatic alignment across future management mode changes.
    var interruptionRecovery: InterruptionRecoveryPolicy {
        get { RTC.audioDeviceModule.interruptionRecoveryPolicy.toLKType() }
        set {
            audioSession._state.mutate { $0.hasExplicitInterruptionRecoveryPolicy = true }
            log("Set interruptionRecovery to \(newValue) (explicit)", .info)
            RTC.audioDeviceModule.interruptionRecoveryPolicy = newValue.toRTCType()
        }
    }

    /// Rebuilds the audio engine after a media-services reset or held interruption under a manual
    /// or `shouldResume`-gated policy.
    ///
    /// Safe to call off any queue (including directly from CallKit `provider(_:didActivate:)`): the
    /// native call dispatches off the current thread onto WebRTC's worker thread and is idempotent
    /// when no recovery is pending. Throws ``LiveKitError`` if rebuilding the engine fails.
    func recoverAudioEngine() async throws {
        log("Recovering audio engine...", .info)
        let code = await RTC.run { RTC.audioDeviceModule.recoverAudioEngine() }
        if code == 0 {
            log("Audio engine recovery succeeded (isEngineRunning: \(isEngineRunning))", .info)
        } else {
            log("Audio engine recovery failed with code: \(code)", .warning)
        }
        try checkAdmResult(code: code)
    }
}

extension AudioManager {
    func configureRecoveryPolicyObserver() {
        let session = audioSession
        audioSession.setOnManagementModeDidChange { mode in
            Self.syncDefaultRecoveryPolicies(for: mode, session: session)
        }
        Self.syncDefaultRecoveryPolicies(for: audioSession.managementMode, session: session)
    }

    func syncDefaultRecoveryPolicies(for mode: AudioSessionManagementMode) {
        Self.syncDefaultRecoveryPolicies(for: mode, session: audioSession)
    }

    static func syncDefaultRecoveryPolicies(for mode: AudioSessionManagementMode,
                                            session: AudioSessionEngineObserver)
    {
        let defaultResetPolicy: MediaServicesResetRecoveryPolicy = mode == .automatic ? .automatic : .manual
        let defaultInterruptionPolicy: InterruptionRecoveryPolicy = mode == .automatic ? .automatic : .manual

        let flags = session._state.mutate {
            (
                updateReset: !$0.hasExplicitMediaServicesResetRecoveryPolicy,
                updateInterruption: !$0.hasExplicitInterruptionRecoveryPolicy,
            )
        }
        Self.log("Aligned recovery policies for managementMode \(mode): reset=\(defaultResetPolicy) (updated=\(flags.updateReset)), interruption=\(defaultInterruptionPolicy) (updated=\(flags.updateInterruption))", .debug)
        if flags.updateReset {
            RTC.audioDeviceModule.mediaServicesResetRecoveryPolicy = defaultResetPolicy.toRTCType()
        }
        if flags.updateInterruption {
            RTC.audioDeviceModule.interruptionRecoveryPolicy = defaultInterruptionPolicy.toRTCType()
        }
    }
}

// MARK: - Internal

extension LKRTCAudioMediaServicesResetRecoveryPolicy {
    func toLKType() -> MediaServicesResetRecoveryPolicy {
        switch self {
        case .automatic: .automatic
        case .manual: .manual
        @unknown default: .automatic
        }
    }
}

extension MediaServicesResetRecoveryPolicy {
    func toRTCType() -> LKRTCAudioMediaServicesResetRecoveryPolicy {
        switch self {
        case .automatic: .automatic
        case .manual: .manual
        }
    }
}

extension LKRTCAudioInterruptionRecoveryPolicy {
    func toLKType() -> InterruptionRecoveryPolicy {
        switch self {
        case .automatic: .automatic
        case .automaticWhenShouldResume: .automaticWhenShouldResume
        case .manual: .manual
        @unknown default: .automatic
        }
    }
}

extension InterruptionRecoveryPolicy {
    func toRTCType() -> LKRTCAudioInterruptionRecoveryPolicy {
        switch self {
        case .automatic: .automatic
        case .automaticWhenShouldResume: .automaticWhenShouldResume
        case .manual: .manual
        }
    }
}

#else

extension AudioManager {
    func configureRecoveryPolicyObserver() {}
}

#endif
