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
import Foundation
@testable import LiveKit
import Testing

/// Audio session events (interruptions and media services resets) through the engine observer chain.
/// `AVAudioSession` is never touched.
struct AudioSessionEventTests {
    /// Implements none of the audio session hooks, so the protocol's default implementations apply.
    private final class PassThroughObserver: AudioEngineObserver, @unchecked Sendable {
        var next: (any AudioEngineObserver)?
    }

    /// Collects the events forwarded down the chain.
    private final class EventCollector: AudioEngineObserver, @unchecked Sendable {
        var next: (any AudioEngineObserver)?
        let events = StateSync<[AudioSessionEvent]>([])

        func audioSessionDidBeginInterruption(reason: AVAudioSession.InterruptionReason) {
            events.mutate { $0.append(.interruptionBegan(reason: reason)) }
        }

        func audioSessionDidEndInterruption(shouldResume: Bool) {
            events.mutate { $0.append(.interruptionEnded(shouldResume: shouldResume)) }
        }

        func audioSessionMediaServicesWereReset() {
            events.mutate { $0.append(.mediaServicesWereReset) }
        }
    }

    // MARK: - Forwarding

    /// An observer that does not implement the hooks still passes the events to the next observer.
    @Test func defaultImplementationsForwardToTheNextObserver() {
        let observer = PassThroughObserver()
        let collector = EventCollector()
        observer.next = collector

        observer.audioSessionDidBeginInterruption(reason: .builtInMicMuted)
        observer.audioSessionDidEndInterruption(shouldResume: false)
        observer.audioSessionMediaServicesWereReset()

        #expect(collector.events.copy() == [
            .interruptionBegan(reason: .builtInMicMuted),
            .interruptionEnded(shouldResume: false),
            .mediaServicesWereReset,
        ])
    }

    /// The SDK's session observer forwards interruption events to the observers after it.
    @Test func sessionObserverForwardsInterruptionEvents() {
        let observer = AudioSessionEngineObserver()
        let collector = EventCollector()
        observer.next = collector

        observer.audioSessionDidBeginInterruption(reason: .default)
        observer.audioSessionDidEndInterruption(shouldResume: true)

        #expect(collector.events.copy() == [.interruptionBegan(reason: .default), .interruptionEnded(shouldResume: true)])
    }

    // MARK: - Management mode and reset recovery

    /// Records category and activation operations without calling `AVAudioSession.sharedInstance()`.
    private final class RecordingSessionObserver: AudioSessionEngineObserver, @unchecked Sendable {
        enum Call: Equatable, Sendable {
            case category(AVAudioSession.Category, AVAudioSession.Mode)
            case active(Bool)
        }

        private struct Failure: Error {}

        let calls = StateSync<[Call]>([])
        let shouldFail = StateSync<Bool>(false)

        override func applyAudioSessionCategory(_ config: AudioSessionConfiguration, ioBufferDuration _: TimeInterval) throws {
            calls.mutate { $0.append(.category(config.category, config.mode)) }
            if shouldFail.copy() { throw Failure() }
        }

        override func applyAudioSessionActive(_ active: Bool) throws {
            calls.mutate { $0.append(.active(active)) }
            if shouldFail.copy() { throw Failure() }
        }
    }

    private func startedObserver() -> (observer: RecordingSessionObserver, engine: AVAudioEngine) {
        let observer = RecordingSessionObserver()
        let engine = AVAudioEngine()
        _ = observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: true)
        observer.calls.mutate { $0.removeAll() }
        return (observer, engine)
    }

    @Test func managementModeBridgesWithAutomaticConfigurationEnabled() {
        let observer = RecordingSessionObserver()
        #expect(observer.managementMode == .automatic)
        #expect(observer.isAutomaticConfigurationEnabled)

        observer.isAutomaticConfigurationEnabled = false
        #expect(observer.managementMode == .manual)
        #expect(!observer.isAutomaticConfigurationEnabled)

        observer.managementMode = .externalCallSystem
        #expect(!observer.isAutomaticConfigurationEnabled)

        observer.isAutomaticConfigurationEnabled = true
        #expect(observer.managementMode == .automatic)
    }

    @Test func automaticResetSkipsDeactivationAndForcesReactivationAcrossExternalRequirement() throws {
        let observer = RecordingSessionObserver()
        let external = try observer.acquire(requirement: .playbackOnly)
        defer { try? external.release() }

        let engine = AVAudioEngine()
        #expect(observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        observer.calls.mutate { $0.removeAll() }

        observer.audioSessionMediaServicesWereReset()
        #expect(observer._state.needsActivation)

        // Reset teardown must keep hasRecorded and skip setActive(false).
        #expect(observer.engineDidDisable(engine, isPlayoutEnabled: false, isRecordingEnabled: false) == 0)
        #expect(observer._state.hasRecorded)
        #expect(!observer.calls.copy().contains(.active(false)))

        // Rebuild under external requirement must still call setActive(true) and clear needsActivation.
        #expect(observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        #expect(observer.calls.copy().contains(.active(true)))
        #expect(!observer._state.needsActivation)
    }

    @Test func externalCallSystemConfiguresAndRestoresCategoryWithoutActivation() async throws {
        let observer = RecordingSessionObserver()
        observer.managementMode = .externalCallSystem

        let engine = AVAudioEngine()
        #expect(observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        #expect(!observer.calls.copy().contains { if case .active = $0 { return true }; return false })
        #expect(observer.calls.copy().contains { if case .category(.playAndRecord, _) = $0 { return true }; return false })

        observer.calls.mutate { $0.removeAll() }
        observer.audioSessionMediaServicesWereReset()
        // Wait briefly for the async reset category restore off the worker thread.
        try await Task.sleep(for: .milliseconds(100))

        let calls = observer.calls.copy()
        #expect(calls.contains { if case .category(.playAndRecord, _) = $0 { return true }; return false })
        #expect(!calls.contains { if case .active = $0 { return true }; return false })

        #expect(observer.engineDidDisable(engine, isPlayoutEnabled: false, isRecordingEnabled: false) == 0)
        #expect(observer._state.hasRecorded)
        #expect(!observer.calls.copy().contains(.active(false)))
    }

    @Test func manualModeSkipsAllSessionCalls() {
        let observer = RecordingSessionObserver()
        observer.managementMode = .manual

        let engine = AVAudioEngine()
        #expect(observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        observer.audioSessionMediaServicesWereReset()
        #expect(observer.engineDidDisable(engine, isPlayoutEnabled: false, isRecordingEnabled: false) == 0)
        #expect(observer.calls.copy().isEmpty)
    }

    @Test func recoveryPolicyAlignmentAndExplicitOverrides() {
        let manager = AudioManager.shared
        let previousMode = manager.audioSession.managementMode
        let previousResetExplicit = manager.audioSession._state.hasExplicitMediaServicesResetRecoveryPolicy
        let previousInterruptionExplicit = manager.audioSession._state.hasExplicitInterruptionRecoveryPolicy
        defer {
            manager.audioSession._state.mutate {
                $0.hasExplicitMediaServicesResetRecoveryPolicy = previousResetExplicit
                $0.hasExplicitInterruptionRecoveryPolicy = previousInterruptionExplicit
            }
            manager.audioSession.managementMode = previousMode
            manager.syncDefaultRecoveryPolicies(for: previousMode)
        }

        manager.audioSession._state.mutate {
            $0.hasExplicitMediaServicesResetRecoveryPolicy = false
            $0.hasExplicitInterruptionRecoveryPolicy = false
        }
        manager.audioSession.managementMode = .externalCallSystem
        #expect(manager.mediaServicesResetRecovery == .manual)
        #expect(manager.interruptionRecovery == .manual)

        manager.audioSession.managementMode = .automatic
        #expect(manager.mediaServicesResetRecovery == .automatic)
        #expect(manager.interruptionRecovery == .automatic)

        // Explicit overrides survive management mode transitions.
        manager.mediaServicesResetRecovery = .manual
        manager.interruptionRecovery = .automaticWhenShouldResume
        manager.audioSession.managementMode = .externalCallSystem
        manager.audioSession.managementMode = .automatic
        #expect(manager.mediaServicesResetRecovery == .manual)
        #expect(manager.interruptionRecovery == .automaticWhenShouldResume)
    }

    @Test func requiresActivationCoversModeTransitionsAndResetFlags() {
        let inactive = AudioSessionEngineObserver.State()
        var active = AudioSessionEngineObserver.State()
        active.sessionRequirements[UUID()] = .playbackOnly

        #expect(AudioSessionEngineObserver.requiresActivation(oldState: inactive, newState: active))
        #expect(!AudioSessionEngineObserver.requiresActivation(oldState: active, newState: active))
        #expect(!AudioSessionEngineObserver.requiresActivation(oldState: active, newState: inactive))

        var flagged = active
        flagged.needsActivation = true
        #expect(AudioSessionEngineObserver.requiresActivation(oldState: flagged, newState: active))
        #expect(AudioSessionEngineObserver.requiresActivation(oldState: active, newState: flagged))

        var callKit = active
        callKit.managementMode = .externalCallSystem
        #expect(!AudioSessionEngineObserver.requiresActivation(oldState: callKit, newState: callKit))
        #expect(AudioSessionEngineObserver.requiresActivation(oldState: callKit, newState: active))
    }

    @Test func reactivateSessionIfNeededActivatesAndClearsFlag() throws {
        let observer = RecordingSessionObserver()
        let engine = AVAudioEngine()
        #expect(observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: false) == 0)
        observer.calls.mutate { $0.removeAll() }

        observer._state.mutate { $0.needsActivation = true }
        try observer.reactivateSessionIfNeeded()

        #expect(observer.calls.copy().contains(.active(true)))
        #expect(!observer._state.needsActivation)

        // Idempotent when already cleared.
        observer.calls.mutate { $0.removeAll() }
        try observer.reactivateSessionIfNeeded()
        #expect(observer.calls.copy().isEmpty)
    }

    // MARK: - Interruption session reactivation

    @Test func engineRestartAfterInterruptionReactivatesTheSession() {
        let (observer, engine) = startedObserver()

        observer.audioSessionDidBeginInterruption(reason: .default)
        #expect(observer._state.isInterrupted)
        #expect(observer._state.needsActivation)

        // Engine start while interrupted does not reactivate.
        #expect(observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        #expect(observer.calls.copy().isEmpty)

        observer.audioSessionDidEndInterruption(shouldResume: true)
        #expect(observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)

        let calls = observer.calls.copy()
        #expect(calls.contains { if case .category(.playAndRecord, _) = $0 { return true }; return false })
        #expect(calls.contains(.active(true)))
        #expect(!observer._state.needsActivation)

        // Done once: later starts do not reconfigure.
        observer.calls.mutate { $0.removeAll() }
        _ = observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true)
        #expect(observer.calls.copy().isEmpty)
    }

    @Test func interruptionEndWithoutResumeHintDefersReactivation() {
        let (observer, engine) = startedObserver()

        observer.audioSessionDidBeginInterruption(reason: .default)
        observer.audioSessionDidEndInterruption(shouldResume: false)
        _ = observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true)

        #expect(observer.calls.copy().isEmpty)
        #expect(observer._state.needsActivation)
    }

    @Test func interruptionEndWithoutBeginDoesNothing() {
        let (observer, engine) = startedObserver()

        observer.audioSessionDidEndInterruption(shouldResume: true)
        _ = observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true)

        #expect(observer.calls.copy().isEmpty)
        #expect(!observer._state.needsActivation)
    }

    @Test func failedReactivationDoesNotFailTheEngineStart() {
        let (observer, engine) = startedObserver()

        observer.audioSessionDidBeginInterruption(reason: .default)
        observer.audioSessionDidEndInterruption(shouldResume: true)
        observer.shouldFail.mutate { $0 = true }

        #expect(observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        #expect(!observer.calls.copy().isEmpty)
        #expect(observer._state.needsActivation)
    }

    @Test func nonAutomaticModesSkipInterruptionReactivationOnStart() {
        for mode in [AudioSessionManagementMode.externalCallSystem, .manual] {
            let (observer, engine) = startedObserver()
            observer.managementMode = mode
            observer.calls.mutate { $0.removeAll() }

            observer.audioSessionDidBeginInterruption(reason: .default)
            observer.audioSessionDidEndInterruption(shouldResume: true)
            #expect(observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
            #expect(observer.calls.copy().isEmpty)
        }
    }

    @Test func requirementChangeAfterInterruptionActivates() {
        let (observer, engine) = startedObserver()
        observer.audioSessionDidBeginInterruption(reason: .default)
        observer.audioSessionDidEndInterruption(shouldResume: false)

        _ = observer.engineDidDisable(engine, isPlayoutEnabled: true, isRecordingEnabled: false)

        let calls = observer.calls.copy()
        #expect(calls.contains(.active(true)))
        #expect(!observer._state.needsActivation)
    }
}

#endif
