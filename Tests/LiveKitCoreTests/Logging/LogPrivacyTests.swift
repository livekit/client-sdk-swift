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
import LiveKitFFI
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

#if os(macOS) // exit tests run only there
/// Text a remote peer controls stays out of the app's logger and the exported records. An app
/// handler's own error reaches the app's logger, never the export. One process of its own: the
/// SDK keeps the first logger it logs with, so only a fresh process can install the capturing one.
@Suite(.serialized, .tags(.e2e), TestLimits.e2e)
struct LogPrivacyTests {
    @Test(.enabled(if: TelemetryTests.collectorAvailable, "no LK_TELEMETRY_ENDPOINT and no collector on 127.0.0.1:4319"))
    func sentinelsReachNeitherTheLoggerNorTheExport() async {
        // The child reports through its standard error, which a failed exit condition would discard.
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            do {
                try await LogPrivacyProbe.run()
                FileHandle.standardError.write(Data("probe passed\n".utf8))
            } catch {
                FileHandle.standardError.write(Data("probe failed: \(error)\n".utf8))
            }
        }
        let output = result.flatMap { String(bytes: $0.standardErrorContent, encoding: .utf8) } ?? ""
        #expect(output.contains("probe passed"), "\(output.split(separator: "\n").filter { $0.contains("probe") || $0.contains(":") }.suffix(40).joined(separator: "\n"))")
    }
}

private final class CapturingLogger: Logger {
    struct Line {
        let level: LogLevel
        let message: String
        let type: String
    }

    let lines = StateSync<[Line]>([])

    // swiftlint:disable:next function_parameter_count
    func log(_ message: @autoclosure () -> CustomStringConvertible, _ level: LogLevel, source _: @autoclosure () -> String?,
             file _: StaticString, type: Any.Type, function _: StaticString, line _: UInt, metaData _: ScopedMetadataContainer)
    {
        let line = Line(level: level, message: message().description, type: String(describing: type))
        lines.mutate { $0.append(line) }
    }

    func contains(_ text: String) -> Bool {
        lines.copy().contains { $0.message.contains(text) }
    }

    /// Waits up to 15 s for a line containing `text`: the paths under test log from their own tasks.
    func waitFor(_ text: String) async throws {
        for _ in 0 ..< 150 where !contains(text) {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard contains(text) else {
            let recent = lines.copy().suffix(40).map { "\($0.level) \($0.type): \($0.message)" }.joined(separator: "\n")
            throw ProbeError(description: "never logged: \(text)\n\(recent)")
        }
    }
}

private struct ProbeError: Error, CustomStringConvertible {
    let description: String
}

private enum LogPrivacyProbe {
    static func run() async throws {
        let logger = CapturingLogger()
        LiveKitSDK.setLogger(logger)
        setenv("LK_TELEMETRY_ENDPOINT", TelemetryTests.fileCollector, 1)
        Telemetry.configure()
        let start = UInt64(Date().timeIntervalSince1970 * 1e9)
        let sentinel = "lksentinel\(UUID().uuidString.prefix(8))"
        let control = "lkcontrol\(UUID().uuidString.prefix(8))"
        let appText = "lkapperror\(UUID().uuidString.prefix(8))"

        try await driveRoomPaths(logger: logger, sentinel: sentinel, appText: appText)
        try? await Room().prepareConnection(url: "ws://127.0.0.1:9/\(sentinel)?token=\(sentinel)")
        try await logger.waitFor("Prepared connection")
        Room().log("privacy control \(control)", .warning)

        var failures = loggerFailures(logger, sentinel: sentinel, control: control, appText: appText)
        failures += try await exportFailures(since: start, sentinels: [sentinel, appText], control: control)
        failures += try await optOutFailures(logger, since: start)
        guard failures.isEmpty else {
            throw ProbeError(description: failures.joined(separator: "\n"))
        }
    }

    /// Every path under test, each with sentinel text where an app or a remote peer puts its own.
    private static func driveRoomPaths(logger: CapturingLogger, sentinel: String, appText: String) async throws {
        try await TestEnvironment.withRooms([RoomTestingOptions(canSubscribe: true), RoomTestingOptions(canPublishData: true)]) { rooms in
            let (receiver, sender) = (rooms[0], rooms[1])
            // App handlers whose errors carry the app's own text.
            try await receiver.registerByteStreamHandler(for: "privacy.bytes") { _, _ in throw ProbeError(description: appText) }
            try await receiver.registerTextStreamHandler(for: "privacy.text") { _, _ in throw ProbeError(description: appText) }
            let orderedTopic = "ordered-\(appText)"
            try receiver.dataStreams.registerTextStreamHandler(for: orderedTopic, ordered: true) { _, _ in
                throw ProbeError(description: "ordered handler failure")
            }
            let transcriptions = TranscriptionStreamReceiver(room: receiver)
            // Both kept until the end: the handler holds the receiver weakly, and dropping the stream unregisters it.
            let messages = try await transcriptions.messages()
            defer { withExtendedLifetime((transcriptions, messages)) {} }

            _ = try await sender.localParticipant.sendBytes(Data([1]), for: "privacy.bytes")
            _ = try await sender.localParticipant.sendText("x", for: "privacy.text")
            _ = try await sender.localParticipant.sendText("x", for: orderedTopic)
            try await logger.waitFor("stream=ordered_text topic=\(orderedTopic): ordered handler failure")
            _ = try await sender.localParticipant.sendText("x", options: StreamTextOptions(topic: "lk.transcription", attributes: [sentinel: sentinel, "lk.transcription_final": sentinel]))
            // A remote request with an id it chose and the other attributes missing, from an identity.
            await receiver.rpcServer.handleIncomingRequestStream(
                reader: StubTextStreamReader(topic: "lk.rpc_request", attributes: [RpcStreamAttribute.requestId: sentinel], result: .success("")),
                callerIdentity: Participant.Identity(from: sentinel),
            )
            // A disconnect for a participant already gone, on both paths.
            await receiver.signalClient(receiver.signalClient, didUpdateParticipants: [Livekit_ParticipantInfo.with {
                $0.identity = sentinel
                $0.state = .disconnected
            }])
            await receiver._onParticipantDidDisconnect(identity: Participant.Identity(from: sentinel))

            try await logger.waitFor(appText)
            for _ in 0 ..< 150 where logger.lines.copy().count(where: { $0.message.contains(appText) }) < 2 {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            // The transcription receiver processed the stream with sentinel keys. Its parse-failure
            // line cannot fire here: a map of strings always decodes into its attributes.
            let transcribed = await withTaskGroup(of: Bool.self) { group in
                group.addTask { for await _ in messages { return true }; return false }
                group.addTask { try? await Task.sleep(nanoseconds: 15_000_000_000); return false }
                defer { group.cancelAll() }
                return await group.next() ?? false
            }
            guard transcribed else { throw ProbeError(description: "the transcription never arrived") }
            try await logger.waitFor("missing required attributes")
            try await logger.waitFor("skipping participant disconnect")
        }
    }

    private static func loggerFailures(_ logger: CapturingLogger, sentinel: String, control: String, appText: String) -> [String] {
        var failures: [String] = []
        // The app's own handler errors, each in full and at error, as before telemetry.
        let lines = logger.lines.copy()
        let ordered = lines.filter { $0.message.contains("stream=ordered_text topic=ordered-\(appText)") }
        if ordered.count != 1 || ordered.first?.level != .warning { failures.append("ordered handler lost its warning or topic") }
        let handlerErrors = lines.filter { $0.message.contains(appText) && !$0.message.contains("stream=ordered_text") }
        if handlerErrors.count < 2 || !handlerErrors.allSatisfy({ $0.level == .error && $0.message.hasPrefix("stream handler threw") }) {
            failures.append("expected the byte and the text handler error at error: \(handlerErrors.map { "\($0.level) \($0.message)" })")
        }
        failures += logger.lines.copy().filter { $0.message.contains(sentinel) }.map { "logger \($0.level) \($0.type): \($0.message)" }
        if !logger.contains(control) { failures.append("logger missed the control warning") }
        return failures
    }

    private static func exportFailures(since start: UInt64, sentinels: [String], control: String) async throws -> [String] {
        let exported = try await exportedRecords(since: start, containing: control)
        var failures = exported.filter { record in
            sentinels.contains { sentinel in record.body?.contains(sentinel) == true || record.attributes.values.contains { $0.contains(sentinel) } }
        }.map { "export: \($0.body ?? "") \($0.attributes)" }
        let controls = exported.filter { $0.body?.contains(control) == true }
        if controls.count != 1 { failures.append("export has \(controls.count) control records") }
        // The participant disconnect is an error again, exported without the identity.
        if !exported.contains(where: { $0.body?.contains("skipping participant disconnect") == true && $0.severity == 17 }) {
            failures.append("the participant disconnect error was not exported")
        }
        // Each exported record keeps its source location: the control's, and a production warning's.
        let source = ["lk.log.source": "sdk", "lk.log.logger": "Room", "code.function.name": "run()", "code.file.path": "LiveKitCoreTests/LogPrivacyTests.swift"]
        if let control = controls.first, !source.allSatisfy({ control.attributes[$0.key] == $0.value }) {
            failures.append("control record source: \(control.attributes)")
        }
        let handlerSource = ["lk.log.source": "sdk", "lk.log.logger": "DataStreams", "code.file.path": "LiveKit/DataStreams.swift"]
        if !exported.contains(where: { record in
            record.body?.contains("error_type=ProbeError") == true && handlerSource.allSatisfy { record.attributes[$0.key] == $0.value }
        }) {
            failures.append("no exported handler warning with its source")
        }
        return failures
    }

    /// After the opt-out the app's logger still gets warnings, the export does not.
    private static func optOutFailures(_ logger: CapturingLogger, since start: UInt64) async throws -> [String] {
        LiveKitSDK.disableTelemetry()
        let optedOut = "lkoptout\(UUID().uuidString.prefix(8))"
        Room().log("privacy opt-out \(optedOut)", .warning)
        var failures: [String] = []
        if !logger.contains(optedOut) { failures.append("logger missed the warning after the opt-out") }
        await telemetryFlush()
        try await Task.sleep(nanoseconds: 2_000_000_000)
        if try OTLPFile(url: TelemetryTests.collectorOutput, since: start).logs.contains(where: { $0.body?.contains(optedOut) == true }) {
            failures.append("a warning after the opt-out was exported")
        }
        return failures
    }

    /// What the collector wrote since `start`, once a record containing `marker` arrived (up to 15 s).
    private static func exportedRecords(since start: UInt64, containing marker: String) async throws -> [OTLPFile.Log] {
        await telemetryFlush()
        for _ in 0 ..< 30 {
            let logs = try OTLPFile(url: TelemetryTests.collectorOutput, since: start).logs
            if logs.contains(where: { $0.body?.contains(marker) == true }) { return logs }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        return try OTLPFile(url: TelemetryTests.collectorOutput, since: start).logs
    }
}
#endif
