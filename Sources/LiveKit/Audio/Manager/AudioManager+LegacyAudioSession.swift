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

// MARK: - Public Deprecated

public extension AudioManager {
    #if os(iOS) || os(visionOS) || os(tvOS)

    @available(*, deprecated)
    typealias ConfigureAudioSessionFunc = @Sendable (_ newState: State,
                                                     _ oldState: State) -> Void

    /// Use this to provide a custom function to configure the audio session, overriding the default behavior
    /// provided by the SDK's ``AudioSessionEngineObserver``.
    ///
    /// - Important: This method should return immediately and must not block.
    /// - Note: Once set, the following properties will no longer be effective:
    ///   - ``sessionConfiguration``
    ///   - ``isSpeakerOutputPreferred``
    ///
    /// If you want to revert to default behavior, set this to `nil`.
    @available(*, deprecated, message: "Use `set(engineObservers:)` instead. See `AudioSessionEngineObserver` for example.")
    var customConfigureAudioSessionFunc: ConfigureAudioSessionFunc? {
        get { audioSession._legacyState.customConfigureFunc }
        set { audioSession._legacyState.mutate { $0.customConfigureFunc = newValue } }
    }

    /// Previously specified a fixed configuration for the audio session.
    ///
    /// This property is no longer used by the SDK and has no effect.
    /// To manage `AVAudioSession` manually, set
    /// `AudioManager.shared.audioSession.isAutomaticConfigurationEnabled = false`,
    /// or provide a custom ``AudioEngineObserver`` via ``set(engineObservers:)``.
    @available(*, deprecated, message: "No longer used. Set `AudioManager.shared.audioSession.isAutomaticConfigurationEnabled = false` or use `set(engineObservers:)` instead.")
    var sessionConfiguration: AudioSessionConfiguration? {
        get { audioSession._legacyState.sessionConfiguration }
        set { audioSession._legacyState.mutate { $0.sessionConfiguration = newValue } }
    }

    @available(*, deprecated)
    enum TrackState {
        case none
        case localOnly
        case remoteOnly
        case localAndRemote
    }
    #endif

    @available(*, deprecated, message: "Only used by the deprecated `customConfigureAudioSessionFunc`. Use `AudioEngineObserver` instead.")
    struct State: Sendable {
        #if os(iOS) || os(visionOS) || os(tvOS)
        public var localTracksCount: Int = 0
        public var remoteTracksCount: Int = 0
        public var customConfigureFunc: ConfigureAudioSessionFunc?
        public var sessionConfiguration: AudioSessionConfiguration?

        public var trackState: TrackState {
            switch (localTracksCount > 0, remoteTracksCount > 0) {
            case (true, false): .localOnly
            case (false, true): .remoteOnly
            case (true, true): .localAndRemote
            default: .none
            }
        }
        #endif
    }
}

#if os(iOS) || os(visionOS) || os(tvOS)

extension AudioSessionEngineObserver {
    struct LegacyState: Sendable {
        var customConfigureFunc: AudioManager.ConfigureAudioSessionFunc?
        var sessionConfiguration: AudioSessionConfiguration?
    }

    func invokeLegacyConfigureIfNeeded(oldState: State, newState: State) -> Bool {
        // Deprecated: `customConfigureAudioSessionFunc` overrides the default configuration.
        // This path does not support error propagation since the legacy func returns Void.
        // Use `set(engineObservers:)` with a custom `AudioEngineObserver` instead.
        guard let legacyConfigFunc = _legacyState.customConfigureFunc else { return false }

        let oldLegacy = AudioManager.State(localTracksCount: oldState.isRecordingEnabled ? 1 : 0,
                                           remoteTracksCount: oldState.isPlayoutEnabled ? 1 : 0)
        let newLegacy = AudioManager.State(localTracksCount: newState.isRecordingEnabled ? 1 : 0,
                                           remoteTracksCount: newState.isPlayoutEnabled ? 1 : 0)
        legacyConfigFunc(newLegacy, oldLegacy)
        return true
    }
}

#endif
