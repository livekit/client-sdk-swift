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

import AVFAudio
import Foundation

/// A class that captures audio from a local track and streams it as a data stream
/// in a selected format that can be sent to other participants via ``ByteStreamWriter``.
@objcMembers
public final class LocalAudioTrackRecorder: NSObject, Sendable, AudioRenderer {
    public typealias Stream = AsyncStream<Data>

    /// The local audio track to capture audio from.
    public let track: LocalAudioTrack

    /// The format of the audio data to stream.
    public let format: AVAudioCommonFormat

    /// The sample rate of the audio data to stream.
    public let sampleRate: Int

    /// The number of channels of the audio data to stream.
    public let channels: Int = 1

    /// The maximum size of the audio data to buffer.
    public let maxSize: Int

    var isRecording: Bool {
        state.continuation != nil
    }

    private let mediaLogs: MediaLogSummary
    /// Serializes renderer registration, so the last one to run matches the last transition.
    private let registration = NSLock()
    private let state = StateSync<State>(State())
    private struct State {
        var continuation: Stream.Continuation?
        /// The current recording: a late end of an earlier one leaves its successor alone.
        var recording: UInt64 = 0
    }

    /// Initialize the audio recorder with a local audio track.
    /// - Parameters:
    ///   - track: The local audio track to capture audio from.
    ///   - format: The format of the audio data to stream.
    ///   - sampleRate: The sample rate of the audio data to stream.
    ///   - maxSize: The maximum size of the audio data to buffer.
    /// - Note: The default maximum size is 0, which means that the audio data will be buffered indefinitely.
    public init(track: LocalAudioTrack, format: AVAudioCommonFormat, sampleRate: Int, maxSize: Int = 0) {
        self.track = track
        self.format = format
        self.sampleRate = sampleRate
        self.maxSize = maxSize
        mediaLogs = MediaLogSummary(type: LocalAudioTrackRecorder.self)
    }

    init(track: LocalAudioTrack, format: AVAudioCommonFormat, sampleRate: Int, mediaLogs: MediaLogSummary) {
        self.track = track
        self.format = format
        self.sampleRate = sampleRate
        maxSize = 0
        self.mediaLogs = mediaLogs
    }

    /// Starts capturing audio from the local track and returns a stream of audio data.
    /// - Returns: A stream of audio data.
    /// - Throws: An error if the audio track cannot be started.
    public func start() async throws -> Stream {
        stop()

        try await track.startCapture()

        let buffer: Stream.Continuation.BufferingPolicy = maxSize > 0 ? .bufferingNewest(maxSize) : .unbounded
        let (stream, continuation) = Stream.makeStream(bufferingPolicy: buffer)
        // Added before the recording is visible, as before: a stop meanwhile finds nothing to end.
        // Under the lock, so an earlier recording's late remove cannot follow this add.
        let previous = registration.withLock {
            track.add(audioRenderer: self)
            return state.mutate { state in
                state.recording += 1
                state.continuation = continuation
                // Also when the consumer ends the stream, not only stop().
                continuation.onTermination = { [recording = state.recording] _ in self.ended(recording) }
                // An earlier recording's repeats, should its end still be on the way.
                return mediaLogs.detach()
            }
        }
        previous()

        return stream
    }

    /// The end of `recording`, from its stream's termination.
    func ended(_ recording: UInt64) {
        let summaries: (@Sendable () -> Void)? = state.mutate { state in
            guard state.recording == recording else { return nil }
            state.continuation = nil
            return mediaLogs.detach()
        }
        guard let summaries else { return }
        updateRegistration()
        summaries()
    }

    /// Registers the renderer while recording, else removes it. It reads the state under the lock:
    /// a start and a stop that overlap both end on the registration of whichever ran last.
    private func updateRegistration() {
        registration.lock()
        defer { registration.unlock() }
        if isRecording {
            track.add(audioRenderer: self)
        } else {
            track.remove(audioRenderer: self)
        }
    }

    /// Stops capturing audio from the local track.
    public func stop() {
        state.continuation?.finish()
    }

    func duration(_ dataSize: Int) -> TimeInterval {
        let totalSamples = dataSize / format.bytesPerSample
        let samplesPerChannel = totalSamples / channels
        return Double(samplesPerChannel) / Double(sampleRate)
    }
}

// MARK: - AudioRenderer

public extension LocalAudioTrackRecorder {
    func render(pcmBuffer: AVAudioPCMBuffer) {
        // Stopped: a late buffer neither converts nor counts toward a finished recording.
        guard let continuation = state.continuation else { return }
        // The helpers' reason goes into the counted record, not to stdout once per buffer.
        var failure: (message: String, error: NSError?)?
        if let data = pcmBuffer
            .resample(toSampleRate: Double(sampleRate), failure: { failure = failure ?? ($0, $1) })?
            .convert(toCommonFormat: format, failure: { failure = failure ?? ($0, $1) })?
            .toData()
        {
            continuation.yield(data)
        } else {
            let prefix = "dropping recorded audio buffer: reason=pcm_conversion_failed detail="
            // The converter's text is the system's: the app's logger gets it, telemetry its code.
            mediaLogs.record(.recordConversionFailed, prefix + (failure?.message ?? "no_data"),
                             exported: failure?.error.map { prefix + "converter_error \($0.logCategory)" })
        }
    }
}

// MARK: - Objective-C compatibility

@available(*, deprecated, message: "Use for/await instead.")
public extension LocalAudioTrackRecorder {
    /// Starts capturing audio from the local track and calls the provided closure with the audio data.
    /// - Parameters:
    ///   - maxSize: The maximum size of the audio data to buffer.
    ///   - onData: A closure that is called with the audio data.
    ///   - onCompletion: A closure that is called when the audio recording is completed.
    @objc
    func start(maxSize _: Int = 0, onData: @Sendable @escaping (Data) -> Void, onCompletion: @Sendable @escaping (Error?) -> Void) {
        Task {
            do {
                let stream = try await start()
                for try await data in stream {
                    onData(data)
                }
                onCompletion(nil)
            } catch {
                onCompletion(error)
            }
        }
    }
}
