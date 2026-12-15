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

struct AudioSessionCategorySelectionTests {
    private typealias Observer = AudioSessionEngineObserver

    private func state(_ requirement: SessionRequirement,
                       hasRecorded: Bool = false,
                       speaker: Bool = true,
                       platformVoiceProcessing: Bool = true) -> Observer.State
    {
        var state = Observer.State()
        state.isSpeakerOutputPreferred = speaker
        state.isPlatformVoiceProcessingExpected = platformVoiceProcessing
        state.hasRecorded = hasRecorded
        if requirement != .none {
            state.sessionRequirements = [UUID(): requirement]
        }
        return state
    }

    @Test func playoutOnlyUsesPlayback() {
        #expect(Observer.selectConfiguration(state: state(.playbackOnly)) == .playback)
    }

    @Test func recordingUsesPlayAndRecord() {
        #expect(Observer.selectConfiguration(state: state(.playbackAndRecording)) == .playAndRecordSpeaker)
        #expect(Observer.selectConfiguration(state: state(.playbackAndRecording, speaker: false)) == .playAndRecordReceiver)
    }

    /// Muting the mic drops the recording requirement; the category must not
    /// fall back to `.playback`, which would tear down Voice Processing I/O.
    @Test func mutingAfterRecordingKeepsPlayAndRecord() {
        #expect(Observer.selectConfiguration(state: state(.playbackOnly, hasRecorded: true)) == .playAndRecordSpeaker)
    }

    /// Software voice processing has no compensating loudness stage, so the
    /// media-tuned presets are used instead of the chat modes.
    @Test func softwareVoiceProcessingUsesMediaPresets() {
        #expect(Observer.selectConfiguration(state: state(.playbackAndRecording, platformVoiceProcessing: false)) == .playAndRecordSpeakerMedia)
        #expect(Observer.selectConfiguration(state: state(.playbackAndRecording, speaker: false, platformVoiceProcessing: false)) == .playAndRecordReceiverMedia)
    }

    // MARK: - Sticky bit lifecycle

    /// Drives the observer without touching `AVAudioSession`, so only the
    /// bookkeeping in `updateRequirements` is exercised.
    private func makeObserver() -> (Observer, AVAudioEngine) {
        let observer = Observer()
        observer.isAutomaticConfigurationEnabled = false
        return (observer, AVAudioEngine())
    }

    @Test func stickyBitSurvivesMuting() {
        let (observer, engine) = makeObserver()
        _ = observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: true)
        #expect(observer._state.hasRecorded)

        // Mute: the engine keeps playing out but stops recording.
        _ = observer.engineDidDisable(engine, isPlayoutEnabled: true, isRecordingEnabled: false)
        #expect(observer._state.hasRecorded)
    }

    @Test func stickyBitClearsWhenTheEngineStops() {
        let (observer, engine) = makeObserver()
        _ = observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: true)
        _ = observer.engineDidDisable(engine, isPlayoutEnabled: false, isRecordingEnabled: false)
        #expect(!observer._state.hasRecorded)
    }

    /// An externally held playout requirement (a prepared `SoundPlayer` sound)
    /// outlives the call and must not pin the category to `.playAndRecord`.
    @Test func externalPlayoutRequirementDoesNotPinTheStickyBit() throws {
        let (observer, engine) = makeObserver()
        let handle = try observer.acquire(requirement: .playbackOnly)
        defer { try? handle.release() }

        _ = observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: true)
        #expect(observer._state.hasRecorded)

        _ = observer.engineDidDisable(engine, isPlayoutEnabled: false, isRecordingEnabled: false)
        #expect(!observer._state.hasRecorded)
        #expect(Observer.selectConfiguration(state: observer._state.copy()) == .playback)
    }

    /// An external `.recording` requirement (e.g. recording-always-prepared
    /// mode) also engages the sticky bit; releasing it mid-call keeps
    /// `.playAndRecord` until the engine stops.
    @Test func externalRecordingRequirementSticksUntilTheEngineStops() throws {
        let (observer, engine) = makeObserver()
        _ = observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: false)
        #expect(!observer._state.hasRecorded)

        let handle = try observer.acquire(requirement: .playbackAndRecording)
        #expect(observer._state.hasRecorded)

        try handle.release()
        #expect(observer._state.hasRecorded)
        #expect(Observer.selectConfiguration(state: observer._state.copy()) == .playAndRecordSpeaker)

        _ = observer.engineDidDisable(engine, isPlayoutEnabled: false, isRecordingEnabled: false)
        #expect(!observer._state.hasRecorded)
    }

    // MARK: - Configuration failures

    /// Replaces the session configuration so a test can make it fail on demand.
    ///
    /// Overrides `configureIfNeeded` instead of touching `AVAudioSession` in unit tests.
    private final class FailingObserver: AudioSessionEngineObserver, @unchecked Sendable {
        struct Failure: Error {}

        let isFailing = StateSync(false)
        let lastOldState = StateSync<Observer.State?>(nil)

        override func configureIfNeeded(oldState: Observer.State, newState _: Observer.State) throws {
            lastOldState.mutate { $0 = oldState }
            if isFailing.copy() { throw Failure() }
        }
    }

    @Test func failedReleaseStillRemovesTheRequirement() throws {
        let observer = FailingObserver()
        let handle = try observer.acquire(requirement: .playbackOnly)

        observer.isFailing.mutate { $0 = true }
        #expect(throws: LiveKitError.self) { try handle.release() }
        #expect(observer._state.sessionRequirements.isEmpty)
        #expect(throws: Never.self) { try handle.release() }

        // The next acquire starts from an inactive session, so it activates again.
        observer.isFailing.mutate { $0 = false }
        let next = try observer.acquire(requirement: .playbackOnly)
        defer { try? next.release() }
        let oldState = try #require(observer.lastOldState.copy())
        #expect(!oldState.isPlayoutEnabled)
        #expect(!oldState.isRecordingEnabled)
    }

    /// The thrown error carries the session's own error, so a caller can tell a busy session, which
    /// still went inactive, from a real failure.
    @Test func failureCarriesTheUnderlyingError() throws {
        let observer = FailingObserver()
        let handle = try observer.acquire(requirement: .playbackOnly)

        observer.isFailing.mutate { $0 = true }
        let releaseError = try #require(throws: LiveKitError.self) { try handle.release() }
        #expect(releaseError.internalError is FailingObserver.Failure)

        let acquireError = try #require(throws: LiveKitError.self) { try observer.acquire(requirement: .playbackOnly) }
        #expect(acquireError.internalError is FailingObserver.Failure)
    }

    /// A release that stays committed is a state change, so state observers must see it even though
    /// the call throws.
    @Test func failedReleaseNotifiesStateObservers() throws {
        let observer = FailingObserver()
        let handle = try observer.acquire(requirement: .playbackOnly)

        let changes = StateSync<[(new: Observer.State, old: Observer.State)]>([])
        observer._state.onDidMutate = { new, old in
            changes.mutate { $0.append((new: new, old: old)) }
        }

        observer.isFailing.mutate { $0 = true }
        #expect(throws: LiveKitError.self) { try handle.release() }

        let change = try #require(changes.copy().last)
        #expect(change.old.isPlayoutEnabled)
        #expect(change.new.sessionRequirements.isEmpty)
    }

    @Test func failedAcquireIsNotRegistered() {
        let observer = FailingObserver()
        observer.isFailing.mutate { $0 = true }
        #expect(throws: LiveKitError.self) { try observer.acquire(requirement: .playbackOnly) }
        #expect(observer._state.sessionRequirements.isEmpty)
    }

    @Test func failedEngineEnableRollsBack() {
        let observer = FailingObserver()
        observer.isFailing.mutate { $0 = true }
        let result = observer.engineWillEnable(AVAudioEngine(), isPlayoutEnabled: true, isRecordingEnabled: true)
        #expect(result == kAudioEngineErrorFailedToConfigureAudioSession)
        #expect(observer._state.sessionRequirements.isEmpty)
        #expect(!observer._state.hasRecorded)
    }

    @Test func failedEngineDisableStillRemovesTheRequirement() throws {
        let observer = FailingObserver()
        let engine = AVAudioEngine()
        #expect(observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)

        observer.isFailing.mutate { $0 = true }
        let result = observer.engineDidDisable(engine, isPlayoutEnabled: false, isRecordingEnabled: false)
        #expect(result == kAudioEngineErrorFailedToConfigureAudioSession)
        #expect(observer._state.sessionRequirements.isEmpty)
        #expect(!observer._state.hasRecorded)

        // The audio device module only logs a failed teardown hook, so the engine is stopped. The next
        // engine start must start from an inactive session and activate it again.
        observer.isFailing.mutate { $0 = false }
        let restart = observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: false)
        #expect(restart == 0)
        let oldState = try #require(observer.lastOldState.copy())
        #expect(!oldState.isPlayoutEnabled)
        #expect(!oldState.isRecordingEnabled)
        #expect(observer._state.isPlayoutEnabled)
    }

    /// A partial teardown (the mic stops, playout continues) that fails to reconfigure the session is
    /// also committed: the engine no longer records, so the observer must not keep the recording requirement.
    @Test func failedPartialEngineDisableStillShrinksTheRequirement() {
        let observer = FailingObserver()
        let engine = AVAudioEngine()
        #expect(observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)

        observer.isFailing.mutate { $0 = true }
        let result = observer.engineDidDisable(engine, isPlayoutEnabled: true, isRecordingEnabled: false)
        #expect(result == kAudioEngineErrorFailedToConfigureAudioSession)
        #expect(observer._state.isPlayoutEnabled)
        #expect(!observer._state.isRecordingEnabled)
    }

    // MARK: - Legacy configuration hook

    @Test func legacyConfigureHookMapsEngineTransitions() {
        struct Transition: Equatable {
            let oldLocal: Int
            let oldRemote: Int
            let newLocal: Int
            let newRemote: Int
            let newTrackState: AudioManager.TrackState
        }

        let observer = Observer()
        let engine = AVAudioEngine()
        let transitions = StateSync<[Transition]>([])

        observer._legacyState.mutate {
            $0.customConfigureFunc = { newState, oldState in
                transitions.mutate {
                    $0.append(Transition(
                        oldLocal: oldState.localTracksCount,
                        oldRemote: oldState.remoteTracksCount,
                        newLocal: newState.localTracksCount,
                        newRemote: newState.remoteTracksCount,
                        newTrackState: newState.trackState,
                    ))
                }
            }
        }

        #expect(observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: false) == 0)
        #expect(observer.engineWillEnable(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        #expect(observer.engineDidDisable(engine, isPlayoutEnabled: true, isRecordingEnabled: false) == 0)
        #expect(observer.engineDidDisable(engine, isPlayoutEnabled: false, isRecordingEnabled: false) == 0)

        #expect(transitions.copy() == [
            Transition(oldLocal: 0, oldRemote: 0, newLocal: 0, newRemote: 1, newTrackState: .remoteOnly),
            Transition(oldLocal: 0, oldRemote: 1, newLocal: 1, newRemote: 1, newTrackState: .localAndRemote),
            Transition(oldLocal: 1, oldRemote: 1, newLocal: 0, newRemote: 1, newTrackState: .remoteOnly),
            Transition(oldLocal: 0, oldRemote: 1, newLocal: 0, newRemote: 0, newTrackState: .none),
        ])
    }
}

#endif
