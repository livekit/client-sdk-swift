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

public extension Room {
    /// Starts a pre-connect audio sequence that will automatically be cleaned up
    /// when the operation fails.
    ///
    /// The operation starts at once and runs while the microphone starts, so a connection made in it
    /// does not wait for microphone permission or the audio engine. Recording begins as soon as capture
    /// is ready, which can be after the room joins. ``connect(url:token:connectOptions:roomOptions:)``
    /// called in the operation publishes the recorded track once both the connection and capture are
    /// ready, and the buffered audio is sent to the first active agent.
    ///
    /// - Parameters:
    ///   - timeout: The timeout for the remote participant to subscribe to the audio track.
    /// The room connection needs to be established and the remote participant needs to subscribe to the audio track
    /// before the timeout is reached. Otherwise, the audio stream will be flushed without sending.
    ///   - operation: The operation to perform while audio is being captured.
    ///   - onError: The error handler to call when an error occurs while sending the audio buffer.
    /// - Returns: The result of the operation, once recording has started.
    /// - Throws: The operation's error, or the capture error when recording cannot start. If capture fails
    ///   while the operation connects, the connection fails and the room disconnects. If the operation fails,
    ///   recording stops and the buffered audio is discarded.
    ///
    /// - Example:
    /// ```swift
    /// try await room.withPreConnectAudio {
    ///   // Audio is being captured automatically
    ///   // Perform any other (async) setup here
    ///   guard let connectionDetails = try await tokenService.fetchConnectionDetails(roomName: roomName, participantName: participantName) else {
    ///     return
    ///   }
    ///   try await room.connect(url: connectionDetails.serverUrl, token: connectionDetails.participantToken)
    /// } onError: { error in
    ///   print("Error sending audio buffer: \(error)")
    /// }
    /// ```
    ///
    /// - See: ``PreConnectAudioBuffer``
    /// - Important: Requires microphone permission. It is requested automatically while the app is active, so call this once the app has become active and the system prompt can appear. At app launch the scene may not be active yet, so when calling this early, request permission first with ``LiveKitSDK/ensureDeviceAccess(for:)``. Otherwise it throws ``LiveKitError`` of type ``LiveKitErrorType/deviceAccessDenied``.
    ///
    func withPreConnectAudio<T>(timeout: TimeInterval = PreConnectAudioBuffer.Constants.timeout,
                                _ operation: @Sendable @escaping () async throws -> T,
                                onError: PreConnectAudioBuffer.OnError? = nil) async throws -> T
    {
        try await withPreConnectAudio(timeout: timeout, recorder: nil, onRecording: {}, operation, onError: onError)
    }

    @available(*, deprecated, message: "Use withPreConnectAudio instead")
    func startCapturingBeforeConnecting(timeout: TimeInterval = PreConnectAudioBuffer.Constants.timeout) async throws {
        try await preConnectBuffer.startRecording(timeout: timeout)
    }
}

extension Room {
    func withPreConnectAudio<T>(timeout: TimeInterval,
                                recorder: LocalAudioTrackRecorder?,
                                onRecording: @escaping @Sendable () async -> Void,
                                _ operation: @Sendable @escaping () async throws -> T,
                                onError: PreConnectAudioBuffer.OnError?) async throws -> T
    {
        preConnectBuffer.setErrorHandler(onError)
        let recording = preConnectBuffer.beginRecording(timeout: timeout, recorder: recorder, onRecording: onRecording)

        do {
            let result = try await operation()
            _ = try await recording.value
            return result
        } catch {
            await preConnectBuffer.abandonRecording(recording)
            throw error
        }
    }
}
