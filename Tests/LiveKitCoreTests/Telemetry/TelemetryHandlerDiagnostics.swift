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

extension TelemetryTests {
    /// Exercise the SDK catch sites with errors whose description carries the canary.
    func exerciseHandlerDiagnostics(canary: String) async throws {
        struct HandlerError: Error, CustomStringConvertible {
            let path: String
            let canary: String

            var description: String { "\(path) diagnostic \(canary)" }
        }

        let thrown = StateSync<[String: Int]>([:])
        @Sendable func fail(_ path: String) -> HandlerError {
            thrown.mutate { $0[path, default: 0] += 1 }
            return HandlerError(path: path, canary: canary)
        }
        try await TestEnvironment.withRooms([RoomTestingOptions(canPublishData: true), RoomTestingOptions(canPublishData: true)]) { rooms in
            let sender = rooms[0].localParticipant, receiver = rooms[1]
            let destination = try #require(receiver.localParticipant.identity)
            let method = "method-\(canary)"
            try await receiver.registerRpcMethod(method) { _ in
                throw fail("rpc")
            }
            let error = await #expect(throws: RpcError.self) {
                try await sender.performRpc(destinationIdentity: destination, method: method, payload: "test")
            }
            #expect(error?.code == RpcError.BuiltInError.applicationError.code)
            for ordered in [false, true] {
                let topic = "\(ordered ? "ordered" : "text")-\(canary)"
                try receiver.dataStreams.registerTextStreamHandler(for: topic, ordered: ordered) { _, _ in
                    throw fail(ordered ? "ordered" : "text")
                }
                try await sender.sendText("test", for: topic)
            }
            let topic = "bytes-\(canary)"
            try await receiver.registerByteStreamHandler(for: topic) { _, _ in
                throw fail("bytes")
            }
            try await sender.sendBytes(Data([1]), for: topic)
            try await poll(timeout: 10, for: "all four handlers threw") { thrown.copy().count == 4 }
            #expect(thrown.copy() == ["rpc": 1, "ordered": 1, "text": 1, "bytes": 1])
        }

        // A queued request with no WebSocket takes the production send-failure path on resume.
        let signal = SignalClient()
        await signal._state.mutate { $0.connectionState = .reconnecting }
        try await signal.sendUpdateParticipant(metadata: canary)
        await signal.resumeQueues()
    }

    func expectHandlerDiagnostics(_ logs: [OTLPFile.Log], canary: String) throws {
        // The export keeps the error's type and drops its description.
        for (body, severity, logger, file) in [
            ("RPC handler threw a non-RpcError; returning APPLICATION_ERROR: error_type=HandlerError", 13, "RpcServerManager", "RpcServerManager.swift"),
            ("stream handler threw: stream=ordered_text error_type=HandlerError", 13, "DataStreams", "DataStreams.swift"),
            ("stream handler threw: stream=text error_type=HandlerError", 17, "DataStreams", "DataStreams.swift"),
            ("stream handler threw: stream=byte error_type=HandlerError", 17, "DataStreams", "DataStreams.swift"),
            ("failed to send queued signal request: request=updateMetadata: error_type=LiveKitError.", 17, "SignalClient", "SignalClient.swift"),
        ] {
            let records = logs.filter { $0.body?.hasPrefix(body) == true }
            #expect(records.count == 1, "\(body): \(records)")
            for record in records {
                #expect(record.severity == severity && record.attributes["lk.log.source"] == "sdk")
                #expect(record.attributes["lk.log.logger"] == logger)
                #expect(record.attributes["code.file.path"]?.hasSuffix(file) == true)
                #expect(record.attributes["code.function.name"]?.isEmpty == false)
                #expect(Int(record.attributes["code.line.number"] ?? "") ?? 0 > 0)
            }
        }
        // Check the whole wire payload, including resources, attributes, events and spans.
        let exports = try String(contentsOf: Self.collectorOutput, encoding: .utf8)
        let leaked = exports.contains(canary)
        #expect(!leaked, "handler error text must stay out of the export")
    }
}
