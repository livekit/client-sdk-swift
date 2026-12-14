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

struct BoundedLogQueueTests {
    /// A stalled logger holds at most `limit` waiting records plus the one running. Dropped work never
    /// runs. The next record that starts reports the drop count, and the queue accepts work again
    /// once it drains.
    @Test func aStalledLoggerHoldsOnlyTheLimit() throws {
        let queue = BoundedLogQueue(label: "test.bounded-log", limit: 4)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let ran = StateSync<[Int]>([])
        let lastAccepted = DispatchSemaphore(value: 0)

        queue.submit { skipped in
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
            ran.mutate { $0.append(skipped) }
        }
        try #require(entered.wait(timeout: .now() + 10) == .success)
        // The first item runs and holds the queue, so offers 0 to 3 wait and 4 to 9 drop.
        for index in 0 ..< 10 {
            queue.submit { skipped in
                ran.mutate { $0.append(skipped) }
                if index == 3 { lastAccepted.signal() }
            }
        }
        release.signal()
        try #require(lastAccepted.wait(timeout: .now() + 10) == .success)

        // Serial: once a fence runs, every accepted item ran. A dropped one never does.
        let fence = DispatchSemaphore(value: 0)
        queue.submit { skipped in
            ran.mutate { $0.append(skipped) }
            fence.signal()
        }
        try #require(fence.wait(timeout: .now() + 10) == .success)
        // The held item, then the 4 that waited (the first reports the 6 dropped), then the fence.
        #expect(ran.copy() == [0, 6, 0, 0, 0, 0])
    }

    /// Work that submits again does not deadlock: no lock is held while work runs.
    @Test func workCanSubmitAgain() throws {
        let queue = BoundedLogQueue(label: "test.bounded-log.reentrant", limit: 1)
        let done = DispatchSemaphore(value: 0)
        queue.submit { _ in
            queue.submit { _ in done.signal() }
        }
        try #require(done.wait(timeout: .now() + 10) == .success)
    }
}

#if os(macOS) // exit tests run only there
/// An app logger that holds on "hold" and signals at the records the test waits for.
private final class HeldLogger: Logger, @unchecked Sendable {
    let lines = StateSync<[String]>([])
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let drained = DispatchSemaphore(value: 0)
    let recursed = DispatchSemaphore(value: 0)
    let fenced = DispatchSemaphore(value: 0)

    // swiftlint:disable:next function_parameter_count
    func log(_ message: @autoclosure () -> CustomStringConvertible, _ level: LogLevel, source _: @autoclosure () -> String?,
             file _: StaticString, type _: Any.Type, function _: StaticString, line _: UInt, metaData _: ScopedMetadataContainer)
    {
        let text = message().description
        guard text.hasPrefix("Created") || text.hasPrefix("Skipped") else { return }
        lines.mutate { $0.append("\(level) \(text)") }
        if text.hasSuffix("hold") {
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
        }
        // The last of the 64 burst records that fit while "hold" ran.
        if text.hasSuffix("burst 63") { drained.signal() }
        // A logger that builds an error while logging: the guard must keep it out.
        if text.hasSuffix("recurse") {
            _ = LiveKitError(.unknown, message: "nested")
            recursed.signal()
        }
        if text.hasSuffix("fence") { fenced.signal() }
    }
}

extension BoundedLogQueueTests {
    /// Error creation records under saturation, and a logger that builds an error while it logs.
    /// A process of its own: the SDK keeps the first logger it uses.
    @Test func errorCreationRecordsUnderSaturationAndRecursion() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            let logger = HeldLogger()
            LiveKitSDK.setLogger(logger)
            LiveKitSDK.disableTelemetry()

            // Semaphore waits need a synchronous context: the exit test body is async.
            let (held, fenced) = { () -> (Bool, Bool) in
                _ = LiveKitError(.unknown, message: "hold")
                let held = logger.entered.wait(timeout: .now() + 10) == .success
                for index in 0 ..< 200 {
                    _ = LiveKitError(.unknown, message: "burst \(index)")
                }
                logger.release.signal()
                _ = logger.drained.wait(timeout: .now() + 10)
                _ = LiveKitError(.unknown, message: "recurse")
                _ = logger.recursed.wait(timeout: .now() + 10)
                // Serial queue: a nested record, if any, was submitted before this one and logs first.
                _ = LiveKitError(.unknown, message: "fence")
                return (held, logger.fenced.wait(timeout: .now() + 10) == .success)
            }()
            let lines = logger.lines.copy()
            let burst = lines.count { $0.contains(": burst ") }
            let skipped = lines.compactMap { line -> Int? in
                guard let range = line.range(of: "Skipped ") else { return nil }
                return Int(line[range.upperBound...].prefix { $0.isNumber })
            }
            let report = "held=\(held) fenced=\(fenced) burst=\(burst) skipped=\(skipped) nested=\(lines.count { $0.contains("nested") }) "
                + "recurse=\(lines.count { $0.hasSuffix("recurse") }) levels=\(Set(lines.map { $0.split(separator: " ")[0] }).sorted())"
            FileHandle.standardError.write(Data("probe \(report)\n".utf8))
        }
        let output = result.flatMap { String(bytes: $0.standardErrorContent, encoding: .utf8) } ?? ""
        // 64 burst records waited while "hold" ran; the other 136 dropped and were reported once.
        #expect(output.contains("probe held=true fenced=true burst=64 skipped=[136] nested=0 recurse=1 levels=[\"Debug\"]"),
                "\(output.split(separator: "\n").filter { $0.hasPrefix("probe") })")
    }
}
#endif
