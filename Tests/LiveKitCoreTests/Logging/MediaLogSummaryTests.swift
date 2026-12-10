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
@testable import LiveKit
import Testing

struct MediaLogSummaryTests {
    private final class Output: Sendable {
        let time = StateSync<UInt64>(0)
        let records = StateSync<[(MediaLogSummary.Entry, String)]>([])
        let scheduled = StateSync<[@Sendable () -> Void]>([])

        func make() -> MediaLogSummary {
            MediaLogSummary(type: Self.self, interval: 5,
                            now: { [time] in time.copy() },
                            schedule: { [scheduled] _, close in scheduled.mutate { $0.append(close) } },
                            emit: { [records] entry, body in records.mutate { $0.append((entry, body)) } })
        }

        /// Runs the scheduled closes, in the order their episodes started.
        func fireScheduled() {
            let closes = scheduled.mutate { closes in
                defer { closes.removeAll() }
                return closes
            }
            for close in closes { close() }
        }

        func advance(seconds: UInt64) { time.mutate { $0 += seconds * 1_000_000_000 } }
        var repeats: [UInt64] { records.copy().map(\.0.repeats) }
    }

    @Test func formatsOnlyTheFirstOccurrence() {
        let output = Output()
        let summary = output.make()
        var formatted = 0
        func message() -> String { formatted += 1; return "first" }
        for _ in 0 ..< 120 {
            summary.record(.unsafeDimensions, message(), file: "Capture.swift", function: "capture", line: 42)
        }
        #expect(formatted == 1)
        output.advance(seconds: 2)
        summary.flush()
        summary.flush()
        let records = output.records.copy()
        #expect(records.map(\.1) == ["first", "media diagnostic repeated: event=video.unsafe_dimensions repeated_count=119 window_ms=2000"])
        #expect(records.last?.0.file.description == "Capture.swift")
        #expect(records.last?.0.line == 42)
    }

    @Test func summarizesWhenTheWindowEnds() {
        let output = Output()
        let summary = output.make()
        summary.record(.conversionFailed, "first")
        output.advance(seconds: 1)
        summary.record(.conversionFailed, "unused")
        output.advance(seconds: 4)
        summary.record(.conversionFailed, "unused")
        #expect(output.scheduled.copy().count == 1)
        output.fireScheduled()
        #expect(output.repeats == [0, 2])
        #expect(output.records.copy().last?.1.hasSuffix("repeated_count=2 window_ms=5000") == true)
        // The next occurrence opens a new episode, logged in full.
        summary.record(.conversionFailed, "again")
        output.fireScheduled()
        #expect(output.records.copy().map(\.1).last == "again")
        #expect(output.repeats == [0, 2, 0])
    }

    @Test func aStaleCloseLeavesTheNextEpisodeOpen() {
        let output = Output()
        let summary = output.make()
        summary.record(.processorDrop, "old")
        summary.flush()
        output.advance(seconds: 1)
        summary.record(.processorDrop, "new")
        summary.record(.processorDrop, "unused")
        let closes = output.scheduled.copy()
        closes[0]()
        #expect(output.repeats == [0, 0])
        closes[1]()
        #expect(output.repeats == [0, 0, 1])
    }

    /// A clock that does not move between a flush and the next first occurrence still tells the episodes apart.
    @Test func aStaleCloseLeavesTheNextEpisodeOpenOnAFrozenClock() {
        let output = Output()
        let summary = output.make()
        summary.record(.processorDrop, "old")
        summary.flush()
        summary.record(.processorDrop, "new")
        summary.record(.processorDrop, "unused")
        let closes = output.scheduled.copy()
        closes[0]()
        #expect(output.repeats == [0, 0])
        closes[1]()
        #expect(output.repeats == [0, 0, 1])
    }

    @Test func flushStartsAnEpisodeOverPerEvent() {
        let output = Output()
        let first = output.make()
        let second = output.make()
        for _ in 0 ..< 3 {
            first.record(.unsupportedFormat, "format")
            first.record(.processorDrop, "drop")
            second.record(.unsupportedFormat, "other")
        }
        first.flush()
        #expect(output.records.copy().count == 5)
        first.record(.unsupportedFormat, "new episode")
        first.flush()
        #expect(output.records.copy().last?.1 == "new episode")
        second.flush()
        #expect(output.repeats == [0, 0, 0, 2, 2, 0, 2])
    }

    @Test func detachSeparatesTheEndedEpisodeFromTheNextOne() {
        let output = Output()
        let summary = output.make()
        for _ in 0 ..< 3 { summary.record(.unsupportedFormat, "old") }
        let ended = summary.detach()
        #expect(output.records.copy().count == 1)
        for _ in 0 ..< 2 { summary.record(.unsupportedFormat, "new") }
        ended()
        summary.flush()
        #expect(output.records.copy().map(\.1).filter { !$0.contains("repeated") } == ["old", "new"])
        #expect(output.repeats == [0, 0, 2, 1])
    }

    @Test func toleratesAnEarlierTimeReadBeforeTheLock() {
        let output = Output()
        let summary = output.make()
        output.advance(seconds: 10)
        summary.record(.unsafeDimensions, "first")
        output.time.mutate { $0 = 1 }
        summary.record(.unsafeDimensions, "unused")
        summary.flush()
        #expect(output.repeats == [0, 1])
        #expect(output.records.copy().last?.1.hasSuffix("window_ms=0") == true)
    }

    @Test(arguments: MediaLogSummary.Event.allCases)
    func severity(_ event: MediaLogSummary.Event) {
        switch event {
        case .processingBusy, .processorDrop, .bufferNotReady, .engineUnavailable, .encoderFallback: #expect(event.level == .debug)
        case .conversionFailed, .recordConversionFailed, .renderFailed, .mixRenderFailed, .mixWriteFailed: #expect(event.level == .error)
        default: #expect(event.level == .warning)
        }
    }

    /// Flushes racing records lose and duplicate nothing: every occurrence is a first or a repeat.
    @Test func concurrentRecordsAndFlushesConserveCounts() async {
        let output = Output()
        let summary = output.make()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 8 {
                group.addTask {
                    for _ in 0 ..< 1000 {
                        summary.record(.conversionFailed, "failure")
                    }
                }
            }
            group.addTask {
                for _ in 0 ..< 100 {
                    summary.flush()
                }
            }
        }
        summary.flush()
        let records = output.records.copy()
        let firsts = records.count(where: { $0.1 == "failure" })
        #expect(UInt64(firsts) + output.repeats.reduce(0, +) == 8000)
    }

    @Test func releaseSummarizesPendingRepeats() {
        let output = Output()
        var summary: MediaLogSummary? = output.make()
        weak var weakSummary = summary
        summary?.record(.unsafeDimensions, "first")
        summary?.record(.unsafeDimensions, "second")
        summary = nil
        #expect(weakSummary == nil)
        #expect(output.repeats == [0, 1])
    }
}
