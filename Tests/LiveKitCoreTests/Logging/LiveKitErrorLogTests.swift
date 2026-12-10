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
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

#if os(macOS) // exit tests run only there
/// `LiveKitError`'s initializer logs each new error once, at debug level, to the app's logger only.
/// One process per case: the SDK keeps the first logger it logs with, and the opt-out lasts for the
/// rest of a process. Both cases connect to `livekit-server --dev`; telemetry goes to the file collector.
@Suite(.serialized, .tags(.e2e), TestLimits.e2e)
struct LiveKitErrorLogTests {
    @Test(.enabled(if: TelemetryTests.collectorAvailable, "no LK_TELEMETRY_ENDPOINT and no collector on 127.0.0.1:4319"))
    func withTelemetry() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            await ErrorLogProbe.report { try await ErrorLogProbe.run(telemetry: true) }
        }
        ErrorLogProbe.check(result)
    }

    @Test(.enabled(if: TelemetryTests.collectorAvailable, "no LK_TELEMETRY_ENDPOINT and no collector on 127.0.0.1:4319"))
    func withoutTelemetry() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            await ErrorLogProbe.report { try await ErrorLogProbe.run(telemetry: false) }
        }
        ErrorLogProbe.check(result)
    }
}

private enum ErrorLogProbe {
    struct Failure: Error, CustomStringConvertible { let description: String }

    struct Line { let type: String, level: LogLevel, text: String }

    final class Lines: Logger, @unchecked Sendable {
        let lines = StateSync<[Line]>([])

        // swiftlint:disable:next function_parameter_count
        func log(_ message: @autoclosure () -> CustomStringConvertible, _ level: LogLevel, source _: @autoclosure () -> String?,
                 file _: StaticString, type: Any.Type, function _: StaticString, line _: UInt, metaData _: ScopedMetadataContainer)
        {
            let line = Line(type: String(describing: type), level: level, text: message().description)
            if line.text.hasPrefix("Created Invalid parameter: A-") {
                _ = LiveKitError(.unknown, message: "nested logger construction")
            }
            lines.mutate { $0.append(line) }
        }

        func since(_ start: Int, _ type: String = "LiveKitError") -> [Line] {
            lines.copy().dropFirst(start).filter { $0.type == type }
        }
    }

    static let joinText = "Received JOIN without a connecting stage"

    static func report(_ body: () async throws -> String) async {
        do {
            let summary = try await body()
            FileHandle.standardError.write(Data("probe passed\n\(summary)\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("probe failed: \(error)\n".utf8))
        }
    }

    static func check(_ result: ExitTest.Result?) {
        let output = result.flatMap { String(bytes: $0.standardErrorContent, encoding: .utf8) } ?? ""
        let lines = output.split(separator: "\n").filter { $0.hasPrefix("probe") || $0.hasPrefix("summary") }
        print(lines.joined(separator: "\n"))
        #expect(output.contains("probe passed"), "\(lines.joined(separator: "\n"))")
    }

    static func expect(_ condition: Bool, _ what: @autoclosure () -> String) throws {
        guard condition else { throw Failure(description: what()) }
    }

    /// Errors built directly, the way SDK code and apps build them.
    static func constructions(_ logger: Lines, _ canary: String) async throws {
        func waitForLines(_ count: Int, after start: Int) async throws {
            try await poll(for: "initializer debug record") { logger.since(start).count >= count }
        }
        // Public construction: one debug line with the message.
        var mark = logger.lines.copy().count
        _ = LiveKitError(.invalidParameter, message: "A-\(canary)")
        try await waitForLines(1, after: mark)
        var mine = logger.since(mark)
        try expect(mine.count == 1 && mine[0].level == .debug && mine[0].text == "Created Invalid parameter: A-\(canary)", "public init: \(mine)")

        // Expected cancellation, in every form, logs nothing.
        mark = logger.lines.copy().count
        _ = LiveKitError(.cancelled, message: "B-\(canary)")
        _ = LiveKitError(.network, message: "B-\(canary)", internalError: CancellationError())
        _ = LiveKitError.from(error: CancellationError())
        try expect(logger.since(mark).isEmpty, "cancellation: \(logger.since(mark))")

        // An NSError converted to `.network` logs its detail for the app; bridging back adds nothing.
        mark = logger.lines.copy().count
        let urlError = URLError(.notConnectedToInternet, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://C-\(canary).invalid/"])
        let converted = try #require(LiveKitError.from(error: urlError))
        let bridged = converted as NSError
        try expect(LiveKitError.from(error: bridged) === converted && bridged === converted, "a bridged LiveKitError is not the same object")
        try await waitForLines(1, after: mark)
        mine = logger.since(mark)
        try expect(mine.count == 1 && mine[0].text.hasPrefix("Created Network error, caused by ") && mine[0].text.contains("C-\(canary)"), "conversion: \(mine)")

        // A wrapper names the error it wraps but does not repeat its detail.
        mark = logger.lines.copy().count
        let inner = LiveKitError(.network, message: "D-\(canary)")
        _ = LiveKitError(.serviceNotFound, internalError: inner)
        try await waitForLines(2, after: mark)
        mine = logger.since(mark)
        try expect(mine.map(\.text).sorted() == ["Created Network error: D-\(canary)", "Created Service not found, wrapping Network error"], "wrapping: \(mine)")

        // The internal initializer that records an HTTP status logs the same way.
        mark = logger.lines.copy().count
        _ = LiveKitError(.validation, message: "E-\(canary)", statusCode: 401)
        try await waitForLines(1, after: mark)
        mine = logger.since(mark)
        try expect(mine.map(\.text) == ["Created Validation error: E-\(canary)"], "status init: \(mine)")
    }

    static func run(telemetry: Bool) async throws -> String {
        let logger = Lines()
        LiveKitSDK.setLogger(logger)
        if telemetry {
            setenv("LK_TELEMETRY_ENDPOINT", TelemetryTests.fileCollector, 1)
            Telemetry.configure()
        } else {
            LiveKitSDK.disableTelemetry()
        }
        let start = UInt64(Date().timeIntervalSince1970 * 1e9)
        let offset = (try? FileManager.default.attributesOfItem(atPath: TelemetryTests.collectorOutput.path)[.size] as? NSNumber)?.uint64Value ?? 0
        let canary = "lkerr\(UUID().uuidString.prefix(8))"
        var summary: [String] = []

        try await constructions(logger, canary)
        summary.append("summary unit LiveKitError lines=\(logger.since(0).count)")
        let trace = try await session(logger, telemetry: telemetry, summary: &summary)
        try await failures(logger, canary, summary: &summary)

        // The collector: nothing from the initializer, the Room's JOIN error once, in the Room's scope.
        let otlp = try await TelemetryTests.flushedRecords(since: start) { otlp in
            !telemetry || otlp.logs.contains { $0.body == joinText && $0.traceId == trace }
        }
        let join = otlp.logs.filter { $0.body == joinText && (trace == nil || $0.traceId == trace) }
        try expect(!logger.since(0).contains { $0.text.contains("nested logger construction") }, "recursive initializer breadcrumb")
        let fromInit = otlp.logs.filter { $0.attributes["lk.log.logger"] == "LiveKitError" }
        try expect(fromInit.isEmpty, "the initializer exported: \(fromInit.map(\.body))")
        try expect(join.map(\.severity) == (telemetry ? [17] : []), "exported JOIN records: \(join.map { ($0.severity, $0.traceId) })")
        if telemetry {
            let scoped = otlp.logs.filter { $0.traceId == trace && $0.severity >= 13 }
            let errors = scoped.filter { $0.severity == 17 && $0.attributes["lk.log.source"] == "sdk" }
            try expect(errors.map(\.body) == [joinText], "unexpected SDK errors on successful connection/reconnect/disconnect: \(errors.map(\.body))")
            try expect(!logger.since(0).contains { $0.text.contains("B-\(canary)") }, "delayed cancellation breadcrumb")
            summary.append("summary exported room records=\(scoped.count) \(scoped.map { "\($0.severity) \($0.attributes["lk.log.logger"] ?? "?"): \($0.body ?? "")" })")
        }
        let handle = try FileHandle(forReadingFrom: TelemetryTests.collectorOutput)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        let raw = try String(bytes: handle.readToEnd() ?? Data(), encoding: .utf8) ?? ""
        try expect(!raw.contains(canary), "an error's text reached the export")
        summary.append("summary telemetry=\(telemetry) exported JOIN=\(join.count) exported LiveKitError=\(fromInit.count) canary-in-export=false")
        return summary.joined(separator: "\n")
    }

    /// A connected Room: an invalid JOIN, retries that succeed, and a clean disconnect.
    static func session(_ logger: Lines, telemetry: Bool, summary: inout [String]) async throws -> String? {
        var mark = 0
        var mine: [Line] = []
        var found: [String] = []
        var trace: String?
        try await TestEnvironment.withRoom(RoomTestingOptions()) { room in
            trace = room.telemetryScope?.traceId()
            try expect((trace != nil) == telemetry, "room scope present=\(trace != nil) with telemetry=\(telemetry)")

            // The Room reports the invalid JOIN once, with its own scope.
            mark = logger.lines.copy().count
            do {
                try await room.configureTransports(connectResponse: .join(Livekit_JoinResponse()), singlePeerConnection: false)
                throw Failure(description: "a JOIN for a connected Room was accepted")
            } catch let error as LiveKitError where error.type == .invalidState {}
            let roomLines = logger.since(mark, "Room").filter { $0.text == joinText }
            mine = logger.since(mark)
            try expect(roomLines.map(\.level) == [.error], "JOIN Room lines: \(roomLines)")
            try expect(!mine.contains { $0.text.contains(joinText) }, "duplicate JOIN: \(mine)")

            // Retries that succeed, and the errors they construct on the way.
            for scenario: SimulateScenario in [.quickReconnect, .fullReconnect] {
                mark = logger.lines.copy().count
                try await room.debug_simulate(scenario: scenario)
                for _ in 0 ..< 100 where room.connectionState != .connected {
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                try expect(room.connectionState == .connected, "\(scenario) did not reconnect")
                mine = logger.since(mark)
                try expect(mine.allSatisfy { $0.level == .debug }, "\(scenario): \(mine)")
                found.append("summary \(scenario) LiveKitError lines=\(mine.count) \(mine.map(\.text))")
            }
            mark = logger.lines.copy().count
        }
        mine = logger.since(mark)
        try expect(logger.since(0).contains { $0.level == .debug && $0.text.hasPrefix("Created Network error: Closed by the peer (1000)") }, "expected an orderly peer close during reconnect/disconnect")
        found.append("summary disconnect LiveKitError lines=\(mine.count) \(mine.map(\.text))")
        // A connect that succeeds builds no error for a transport coming up or a valid participant update.
        try expect(!logger.since(0).contains { $0.text.contains(joinText) }, "delayed duplicate JOIN")
        let onSuccess = logger.since(0).filter { $0.text.contains("state changed to .connect") || $0.text.contains("state changed to .new") || $0.text.contains("Invalid participant update") }
        try expect(onSuccess.isEmpty, "errors built on success: \(onSuccess.map(\.text))")
        summary += found
        return trace
    }

    /// A connect that fails, and one cancelled on purpose.
    static func failures(_ logger: Lines, _ canary: String, summary: inout [String]) async throws {
        var mine: [Line]
        var mark = logger.lines.copy().count
        do {
            try await Room().connect(url: "ws://127.0.0.1:1", token: "closed-port")
            throw Failure(description: "the connect to a closed port succeeded")
        } catch is LiveKitError {}
        let failedStart = mark
        try await poll(for: "failed connect diagnostic") { !logger.since(failedStart).isEmpty }
        mine = logger.since(mark)
        try expect(!mine.isEmpty && mine.allSatisfy { $0.level == .debug }, "failed connect: \(mine)")
        summary.append("summary failed-connect LiveKitError lines=\(mine.count) \(mine.map(\.text))")

        mark = logger.lines.copy().count
        let token = try TestEnvironment.liveKitServerToken(for: "lkerr-\(canary)", identity: "cancelled")
        let cancelled = Task { try await Room().connect(url: TestEnvironment.liveKitServerUrl(), token: token) }
        cancelled.cancel()
        let outcome = await cancelled.result
        try expect((try? outcome.get()) == nil, "the cancelled connect succeeded")
        mine = logger.since(mark)
        try expect(mine.allSatisfy { $0.level == .debug && !$0.text.hasPrefix("Created Cancelled") }, "cancelled connect: \(mine)")
        summary.append("summary cancelled-connect error=\(outcome) LiveKitError lines=\(mine.count) \(mine.map(\.text))")
    }
}
#endif
