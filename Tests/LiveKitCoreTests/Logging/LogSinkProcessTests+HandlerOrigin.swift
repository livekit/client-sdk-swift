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

extension LogSinkProcessTests {
    private final class Reader: LiveKitFFI.ByteStreamReader, @unchecked Sendable {
        let topic: String
        init(topic: String) {
            self.topic = topic
            super.init(noHandle: .init())
        }

        override func close() {}
        override func info() -> LiveKitFFI.ByteStreamInfo {
            .init(id: "held", topic: topic, timestampMs: 1, totalLength: 0, attributes: [:],
                  mimeType: "application/octet-stream", name: "", encryptionType: .none)
        }
    }

    /// A handler can finish after its registry dies or after the same Room joins another session.
    @Test func aHeldHandlerNeverUsesTheNextSession() async throws {
        struct HandlerFailure: Error, CustomStringConvertible { let description: String }
        try await TestEnvironment.withRoom { room in
            let window = Window()
            let trace = try #require(room.telemetryScope?.traceId())
            let canary = "held-handler-\(UUID().uuidString)"
            let gates = (0 ..< 2).map { _ in AsyncStream<Void>.makeStream() }
            var owner: DataStreams? = DataStreams()
            owner?.attach(room: room)
            weak var released = owner
            for (index, gate) in gates.enumerated() {
                let streams = try #require(index == 0 ? owner : room.dataStreams)
                let started = AsyncStream<Void>.makeStream()
                try streams.registerByteStreamHandler(for: "held") { _, _ in
                    started.continuation.finish()
                    for await _ in gate.stream {}
                    throw HandlerFailure(description: canary)
                }
                streams.handleByteStreamOpened(Reader(topic: "held"), identity: "sender")
                for await _ in started.stream {}
            }
            owner = nil
            #expect(released == nil)
            try room.dataStreams.registerByteStreamHandler(for: "current") { _, _ in
                throw HandlerFailure(description: canary)
            }
            // The held gates still have no errors. An ordinary failure belongs to this Room.
            room.dataStreams.handleByteStreamOpened(Reader(topic: "current"), identity: "sender")
            let prefix = "stream handler threw: stream=byte error_type=HandlerFailure"
            let currentLogs = try await window.exported([prefix]).filter { $0.body == prefix }
            #expect(currentLogs.map(\.traceId) == [trace])
            let stale = Window()
            let sid = room.sid
            room._state.mutate { $0.sid = Room.Sid(from: "RM_reused") }
            defer { room._state.mutate { $0.sid = sid } }
            for gate in gates { gate.continuation.finish() }

            let app = try await stale.app("stream handler threw: stream=byte", count: 2)
            #expect(app.count == 2 && app.allSatisfy { $0.level == .error && $0.message.contains(canary) })
            let logs = try await stale.exported([prefix], count: 2).filter { $0.body == prefix }
            #expect(logs.count == 2 && logs.allSatisfy { $0.severity == 17 && $0.traceId != trace && $0.attributes["lk.room_id"] == nil })
            #expect(try !window.raw().contains(canary))
        }
    }
}
