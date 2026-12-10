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
    /// Exercise the SDK catch sites with a description that the app's logger must consume once.
    func exerciseHandlerDiagnostics(canary: String) async throws {
        struct HandlerError: Error, CustomStringConvertible {
            let path: String
            let canary: String
            let descriptions: StateSync<[String: Int]>

            var description: String {
                descriptions.mutate { $0[path, default: 0] += 1 }
                return "\(path) diagnostic \(canary)"
            }
        }

        let descriptions = StateSync<[String: Int]>([:])
        try await TestEnvironment.withRooms([RoomTestingOptions(canPublishData: true), RoomTestingOptions(canPublishData: true)]) { rooms in
            let sender = rooms[0].localParticipant, receiver = rooms[1]
            let destination = try #require(receiver.localParticipant.identity)
            let method = "method-\(canary)"
            try await receiver.registerRpcMethod(method) { _ in
                throw HandlerError(path: "rpc", canary: canary, descriptions: descriptions)
            }
            let error = await #expect(throws: RpcError.self) {
                try await sender.performRpc(destinationIdentity: destination, method: method, payload: "test")
            }
            #expect(error?.code == RpcError.BuiltInError.applicationError.code)
            for ordered in [false, true] {
                let topic = "\(ordered ? "ordered" : "text")-\(canary)"
                try receiver.dataStreams.registerTextStreamHandler(for: topic, ordered: ordered) { _, _ in
                    throw HandlerError(path: ordered ? "ordered" : "text", canary: canary, descriptions: descriptions)
                }
                try await sender.sendText("test", for: topic)
            }
            let topic = "bytes-\(canary)"
            try await receiver.registerByteStreamHandler(for: topic) { _, _ in
                throw HandlerError(path: "bytes", canary: canary, descriptions: descriptions)
            }
            try await sender.sendBytes(Data([1]), for: topic)
            try await poll(timeout: 10, for: "all four handler errors were described") { descriptions.copy().count == 4 }
            #expect(descriptions.copy() == ["rpc": 1, "ordered": 1, "text": 1, "bytes": 1])
        }

        // A queued request with no WebSocket takes the production send-failure path on resume.
        let signal = SignalClient()
        await signal._state.mutate { $0.connectionState = .reconnecting }
        try await signal.sendUpdateParticipant(metadata: canary)
        await signal.resumeQueues()
    }

    func expectHandlerDiagnostics(_ logs: [OTLPFile.Log], canary: String) throws {
        for (body, severity, logger, file) in [
            ("RPC handler returned an unexpected error", 13, "RpcServerManager", "RpcServerManager.swift"),
            ("Ordered text stream handler failed", 13, "DataStreams", "DataStreams.swift"),
            ("Text stream handler failed", 17, "DiscardingTask", "DataStreams.swift"),
            ("Byte stream handler failed", 17, "DiscardingTask", "DataStreams.swift"),
            ("Failed to send queued signaling request", 13, "SignalClient", "SignalClient.swift"),
        ] {
            let records = logs.filter { $0.body == body }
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
        #expect(!leaked, "handler diagnostics must stay with the app logger")
    }
}
