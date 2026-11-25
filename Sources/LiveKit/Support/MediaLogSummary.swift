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

// ponytail: no timer, so a burst that ends mid-window is summarized at the owner's stop or release;
// add a scheduled flush if a bounded summary delay is ever needed.

/// Counts repeated media diagnostics. Healthy frames never enter this helper.
///
/// The first occurrence of an event is logged at once. Repeats are only counted, and summarized by
/// the next occurrence after `interval`, by ``flush()`` (the owner's stop), or at deinit.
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
        case converterUnavailable = "audio.converter_unavailable"
        case engineMissing = "audio.engine_missing"
        case recordConversionFailed = "audio.record_conversion_failed"
        case engineUnavailable = "audio.engine_unavailable"

        var level: LogLevel {
            switch self {
            case .processingBusy, .processorDrop, .bufferNotReady, .engineUnavailable: .debug
            case .conversionFailed, .recordConversionFailed: .error
            default: .warning
            }
        }
    }

    struct Entry: Sendable {
        let event: Event
        let file: StaticString
        let function: StaticString
        let line: UInt
        let started: UInt64
        var repeats: UInt64 = 0

        func summary(now: UInt64) -> String {
            "media diagnostic repeated: event=\(event.rawValue) repeated_count=\(repeats) window_ms=\(now > started ? (now - started) / 1_000_000 : 0)"
        }
    }

    typealias Emit = @Sendable (Entry, String) -> Void

    private let entries = StateSync<[Event: Entry]>([:])
    private let interval: UInt64
    private let now: @Sendable () -> UInt64
    private let emit: Emit

    /// Five seconds bounds diagnostic volume without storing frame data or interpolated messages.
    init(type: Any.Type,
         interval: TimeInterval = 5,
         now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         emit: Emit? = nil)
    {
        self.interval = UInt64(interval * 1_000_000_000)
        self.now = now
        self.emit = emit ?? { entry, body in
            LKLog.log(body, entry.event.level, type: type, file: entry.file, function: entry.function, line: entry.line)
        }
    }

    deinit { flush() }

    /// Formats the first occurrence only; repeats take the lock and count, nothing else.
    func record(_ event: Event, _ message: @autoclosure () -> String,
                file: StaticString = #fileID, function: StaticString = #function, line: UInt = #line)
    {
        let time = now()
        let (first, ended): (Entry?, Entry?) = entries.mutateWithoutObservation { entries in
            guard var entry = entries[event] else {
                let entry = Entry(event: event, file: file, function: function, line: line, started: time)
                entries[event] = entry
                return (entry, nil)
            }
            entry.repeats += 1
            // Another thread may have read an earlier time before taking the lock: never subtract below zero.
            guard time > entry.started, time - entry.started >= interval else {
                entries[event] = entry
                return (nil, nil)
            }
            entries[event] = Entry(event: event, file: entry.file, function: entry.function, line: entry.line, started: time)
            return (nil, entry)
        }
        if let first { emit(first, message()) }
        if let ended { emit(ended, ended.summary(now: time)) }
    }

    /// Summarizes and forgets every event, so the next occurrence logs in full again.
    func flush() {
        let drained = entries.mutateWithoutObservation { entries in
            defer { entries.removeAll() }
            return entries.values.filter { $0.repeats > 0 }
        }
        guard !drained.isEmpty else { return }
        let time = now()
        for entry in drained {
            emit(entry, entry.summary(now: time))
        }
    }
}
