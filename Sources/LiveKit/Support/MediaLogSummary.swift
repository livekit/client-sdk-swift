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

// ponytail: no per-session tag, so a callback already in flight when the owner stops counts into the
// next session (never lost or counted twice); tag each frame with an epoch if exact attribution matters.

/// Counts repeated media diagnostics. Healthy frames never enter this helper.
///
/// The first occurrence of an event is logged at once and schedules one close of its episode after
/// `interval`; nothing is scheduled per repeat. Repeats are only counted, and summarized by that close,
/// by ``flush()`` (the owner's stop), or at deinit.
final class MediaLogSummary: Sendable {
    enum Event: String, CaseIterable, Sendable {
        case processingBusy = "video.processing_busy"
        case processorDrop = "video.processor_drop"
        case bufferNotReady = "video.buffer_not_ready"
        case invalidSample = "video.invalid_sample"
        case unsupportedFormat = "video.unsupported_format"
        case unsafeDimensions = "video.unsafe_dimensions"
        case missingPixelBuffer = "video.missing_pixel_buffer"
        case conversionFailed = "video.conversion_failed"
        case renderUnsafeDimensions = "video.render_unsafe_dimensions"
        case renderFailed = "video.render_failed"
        case encoderFallback = "video.encoder_fallback"
        case converterUnavailable = "audio.converter_unavailable"
        case engineMissing = "audio.engine_missing"
        case recordConversionFailed = "audio.record_conversion_failed"
        case inputDisconnected = "audio.input_disconnected"
        case engineStopped = "audio.engine_stopped"
        case mixRenderFailed = "audio.mix_render_failed"
        case mixWriteFailed = "audio.mix_write_failed"
        case packetDecryptionFailed = "data.packet_decryption_failed"
        case malformedIceCandidate = "signal.malformed_ice_candidate"

        var level: LogLevel {
            switch self {
            // Each event keeps the level its diagnostic had before it was summarized.
            case .packetDecryptionFailed, .conversionFailed, .recordConversionFailed, .renderFailed, .encoderFallback, .mixRenderFailed, .mixWriteFailed: .error
            default: .warning
            }
        }
    }

    struct Entry: Sendable {
        let event: Event
        let file: StaticString
        let function: StaticString
        let line: UInt
        /// Distinct per episode, unlike `started`, which a coarse or frozen clock can repeat.
        let episode: UInt64
        let started: UInt64
        var repeats: UInt64 = 0
        /// Replaces the first occurrence's message in telemetry; summaries are fixed text.
        var exported: String?

        func summary(now: UInt64) -> String {
            "media diagnostic repeated: event=\(event.rawValue) repeated_count=\(repeats) window_ms=\(now > started ? (now - started) / 1_000_000 : 0)"
        }
    }

    typealias Emit = @Sendable (Entry, String) -> Void
    typealias Schedule = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void

    private struct State {
        var entries: [Event: Entry] = [:]
        var episodes: UInt64 = 0
    }

    private let state = StateSync(State())
    private let interval: TimeInterval
    private let now: @Sendable () -> UInt64
    private let schedule: Schedule
    private let emit: Emit

    /// Five seconds bounds diagnostic volume without storing frame data or interpolated messages.
    init(type: Any.Type,
         interval: TimeInterval = 5,
         now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         schedule: @escaping Schedule = { DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + $0, execute: $1) },
         emit: Emit? = nil)
    {
        self.interval = interval
        self.now = now
        self.schedule = schedule
        self.emit = emit ?? { entry, body in
            LKLog.log(body, entry.event.level, exported: entry.exported, type: type, file: entry.file, function: entry.function, line: entry.line)
        }
    }

    deinit { flush() }

    /// Formats the first occurrence only; repeats take the lock and count, nothing else.
    /// - Parameter exported: Replaces `message` in telemetry, for a message that carries system text.
    func record(_ event: Event, _ message: @autoclosure () -> String,
                exported: @autoclosure () -> String? = nil,
                file: StaticString = #fileID, function: StaticString = #function, line: UInt = #line)
    {
        let time = now()
        let first: Entry? = state.mutateWithoutObservation { state in
            guard state.entries[event] == nil else {
                state.entries[event]?.repeats += 1
                return nil
            }
            state.episodes += 1
            let entry = Entry(event: event, file: file, function: function, line: line, episode: state.episodes, started: time)
            state.entries[event] = entry
            return entry
        }
        guard let first else { return }
        var reported = first
        reported.exported = exported()
        emit(reported, message())
        schedule(interval) { [weak self] in self?.close(event, episode: first.episode) }
    }

    /// Ends `episode`, unless a flush already ended it.
    private func close(_ event: Event, episode: UInt64) {
        let ended: Entry? = state.mutateWithoutObservation { state in
            guard let entry = state.entries[event], entry.episode == episode else { return nil }
            state.entries[event] = nil
            return entry.repeats > 0 ? entry : nil
        }
        if let ended { emit(ended, ended.summary(now: now())) }
    }

    /// Summarizes and forgets every event, so the next occurrence logs in full again.
    func flush() { detach()() }

    /// Ends the episode now and returns its summaries to emit later. An owner calls this under its
    /// own lock, at the transition that ends a lifetime, and invokes the result after unlocking:
    /// a lifetime started in between counts into fresh entries.
    func detach() -> @Sendable () -> Void {
        let drained = state.mutateWithoutObservation { state in
            defer { state.entries.removeAll() }
            return state.entries.values.filter { $0.repeats > 0 }
        }
        guard !drained.isEmpty else { return {} }
        return { [now, emit] in
            let time = now()
            for entry in drained {
                emit(entry, entry.summary(now: time))
            }
        }
    }
}
