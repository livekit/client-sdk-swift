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

/// Audio session events (interruptions and media services resets) through the engine observer chain,
/// and the bookkeeping of ``AudioSessionEngineObserver`` around them. `AVAudioSession` is never
/// touched: configuration is recorded instead of applied.
struct AudioSessionEventTests {
    private typealias Observer = AudioSessionEngineObserver

    /// Records each session configuration the observer asks for, and applies none.
    ///
    /// Overrides `configureIfNeeded` and not the `AVAudioSession` calls below it. That step returns early
    /// while `AudioManager.shared` has a custom configure function, which another suite sets, so an
    /// override below it would be skipped when the suites run in parallel.
    private final class RecordingObserver: AudioSessionEngineObserver, @unchecked Sendable {
        struct Failure: Error {}

        struct Configuration {
            let oldState: Observer.State
            let newState: Observer.State
            var activates: Bool { Observer.requiresActivation(oldState: oldState, newState: newState) }
        }

        let isFailing = StateSync(false)
        let configurations = StateSync<[Configuration]>([])

        override func configureIfNeeded(oldState: Observer.State, newState: Observer.State) throws -> Bool {
            // The same rule as the real step: nothing is configured while the app manages the session.
            guard newState.isAutomaticConfigurationEnabled else { return false }
            configurations.mutate { $0.append(Configuration(oldState: oldState, newState: newState)) }
            if isFailing.copy() { throw Failure() }
            return true
        }

        func takeConfigurations() -> [Configuration] {
            configurations.mutate {
                let configurations = $0
                $0 = []
                return configurations
            }
        }
    }

    private func startedObserver() -> (RecordingObserver, AVAudioEngine) {
        let observer = RecordingObserver()
        let engine = AVAudioEngine()
        _ = observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: true)
        _ = observer.takeConfigurations()
        return (observer, engine)
    }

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

    // MARK: - Activation decision

    @Test func activationFollowsRequirementsAndNeedsActivation() {
        var inactive = Observer.State()
        var active = Observer.State()
        active.sessionRequirements = [UUID(): .playbackOnly]

        #expect(Observer.requiresActivation(oldState: inactive, newState: active))
        #expect(!Observer.requiresActivation(oldState: active, newState: active))
        #expect(!Observer.requiresActivation(oldState: active, newState: inactive))

        active.needsActivation = true
        #expect(Observer.requiresActivation(oldState: active, newState: active))
        // Nothing to activate for when no requirement is held.
        inactive.needsActivation = true
        #expect(!Observer.requiresActivation(oldState: active, newState: inactive))
    }

    // MARK: - Interruptions

    @Test func engineRestartAfterInterruptionReactivatesTheSession() throws {
        let (observer, engine) = startedObserver()

        observer.audioSessionDidBeginInterruption(reason: .default)
        #expect(observer._state.isInterrupted)
        #expect(observer._state.needsActivation)

        // An engine start while still interrupted does not try to activate.
        #expect(observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        #expect(observer.takeConfigurations().isEmpty)

        observer.audioSessionDidEndInterruption(shouldResume: true)
        #expect(observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)

        let configuration = try #require(observer.takeConfigurations().first)
        #expect(configuration.activates)
        #expect(configuration.newState.isRecordingEnabled)
        #expect(!observer._state.needsActivation)

        // Done once: later starts do not reconfigure.
        _ = observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true)
        #expect(observer.takeConfigurations().isEmpty)
    }

    @Test func interruptionEndWithoutResumeHintDefersReactivation() {
        let (observer, engine) = startedObserver()

        observer.audioSessionDidBeginInterruption(reason: .default)
        observer.audioSessionDidEndInterruption(shouldResume: false)
        _ = observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true)

        #expect(observer.takeConfigurations().isEmpty)
        // The next configuration change still activates the session.
        #expect(observer._state.needsActivation)
    }

    /// `RTCAudioSession` reports an interruption end each time the app becomes active.
    @Test func interruptionEndWithoutBeginDoesNothing() {
        let (observer, engine) = startedObserver()

        observer.audioSessionDidEndInterruption(shouldResume: true)
        _ = observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true)

        #expect(observer.takeConfigurations().isEmpty)
        #expect(!observer._state.needsActivation)
    }

    @Test func failedReactivationDoesNotFailTheEngineStart() {
        let (observer, engine) = startedObserver()

        observer.audioSessionDidBeginInterruption(reason: .default)
        observer.audioSessionDidEndInterruption(shouldResume: true)
        observer.isFailing.mutate { $0 = true }

        #expect(observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        #expect(observer.takeConfigurations().count == 1)
        // Kept, so the next configuration activates again.
        #expect(observer._state.needsActivation)
    }

    @Test func automaticConfigurationDisabledLeavesTheSessionAlone() {
        let (observer, engine) = startedObserver()
        observer.isAutomaticConfigurationEnabled = false

        observer.audioSessionDidBeginInterruption(reason: .default)
        observer.audioSessionDidEndInterruption(shouldResume: true)
        _ = observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true)

        #expect(observer.takeConfigurations().isEmpty)
    }

    /// A requirement change after an interruption (the mic is enabled, say) activates the session even
    /// though a requirement was already held, and clears the flag.
    @Test func requirementChangeAfterInterruptionActivates() throws {
        let (observer, engine) = startedObserver()
        observer.audioSessionDidBeginInterruption(reason: .default)
        observer.audioSessionDidEndInterruption(shouldResume: false)

        _ = observer.engineDidDisable(engine, isPlayoutEnabled: true, isRecordingEnabled: false)

        let configuration = try #require(observer.takeConfigurations().first)
        #expect(configuration.activates)
        #expect(!observer._state.needsActivation)
    }

    // MARK: - Media services reset

    /// With automatic configuration disabled the observer only updates its bookkeeping, so this runs
    /// without the engine rebuild that would otherwise be scheduled.
    @Test func mediaServicesResetMarksTheSessionForActivationAndForwards() throws {
        let (observer, engine) = startedObserver()
        let collector = EventCollector()
        observer.next = collector
        observer.isAutomaticConfigurationEnabled = false

        observer.audioSessionMediaServicesWereReset()

        #expect(observer._state.needsActivation)
        #expect(collector.events.copy() == [.mediaServicesWereReset])
        #expect(observer.takeConfigurations().isEmpty)

        // Once the app turns automatic configuration back on, the next change activates.
        observer.isAutomaticConfigurationEnabled = true
        _ = observer.engineDidDisable(engine, isPlayoutEnabled: true, isRecordingEnabled: false)
        let configuration = try #require(observer.takeConfigurations().first)
        #expect(configuration.activates)
        #expect(!observer._state.needsActivation)
    }

    @Test func reactivationAfterResetAppliesTheConfiguration() throws {
        let (observer, _) = startedObserver()
        observer._state.mutate { $0.needsActivation = true }

        try observer.reactivateSessionIfNeeded()

        let configuration = try #require(observer.takeConfigurations().first)
        #expect(configuration.activates)
        #expect(!observer._state.needsActivation)

        // Nothing left to do.
        try observer.reactivateSessionIfNeeded()
        #expect(observer.takeConfigurations().isEmpty)
    }

    /// The engine rebuild releases the engine, which drops its requirement, then creates a new one.
    /// Holding the current requirement keeps every configuration in between on an active session.
    @Test func heldRequirementKeepsTheSessionActiveAcrossAnEngineRebuild() throws {
        let (observer, engine) = startedObserver()

        let hold = try #require(observer.acquireCurrentRequirement())
        _ = observer.takeConfigurations()

        _ = observer.engineDidDisable(engine, isPlayoutEnabled: false, isRecordingEnabled: false)
        _ = observer.engineWillEnable(AVAudioEngine(), isPlayoutEnabled: true, isRecordingEnabled: true)
        try hold.release()

        let configurations = observer.takeConfigurations()
        #expect(!configurations.isEmpty)
        for configuration in configurations {
            #expect(configuration.newState.isPlayoutEnabled)
            #expect(configuration.newState.isRecordingEnabled)
            #expect(!configuration.activates)
        }
        #expect(observer._state.isPlayoutEnabled)
        #expect(observer._state.isRecordingEnabled)
    }

    /// Without the hold, the same sequence deactivates the session in between.
    @Test func engineRebuildWithoutAHoldDeactivatesTheSession() throws {
        let (observer, engine) = startedObserver()

        _ = observer.engineDidDisable(engine, isPlayoutEnabled: false, isRecordingEnabled: false)

        let configuration = try #require(observer.takeConfigurations().first)
        #expect(!configuration.newState.isPlayoutEnabled)
        #expect(!configuration.newState.isRecordingEnabled)
    }

    @Test func nothingToHoldWhenTheSessionIsNotRequired() {
        let observer = RecordingObserver()
        #expect(observer.acquireCurrentRequirement() == nil)
        #expect(observer.takeConfigurations().isEmpty)
    }
}

#endif
