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
import Network
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

@Suite(.tags(.networking), TestLimits.unit)
struct FakeWebSocketServerCleanupTests {
    @Test func completedConnectionsAreRetired() async throws {
        let server = try FakeWebSocketServer(.reject(status: 401))
        defer { server.cancel() }
        await #expect(throws: (any Error).self) {
            _ = try await LiveKit.WebSocket(url: server.url(), headers: [], timeoutInterval: 5)
        }
        try await server.served.wait()
        #expect(server.connections.isEmpty)
    }

    @Test func concurrentCleanupCancelsLiveConnectionAndReleasesIt() async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let events = SocketEvents()
        let socket = try await LiveKit.WebSocket(url: server.url(), headers: [], timeoutInterval: 5, onEvent: events.record)
        defer { socket.close() }
        try #require(server.connections.count == 1)
        let isReleased: @Sendable () -> Bool = { [weak connection = server.connections.first] in connection == nil }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 20 {
                group.addTask { server.cancel() }
                group.addTask {
                    if let connection = server.connections.first { server.cancel(connection) }
                }
            }
        }
        _ = try await events.teardown.wait()
        #expect(server.connections.isEmpty)
        #expect(events.teardowns.copy() == 1)
        try await poll(for: "server connection released after cleanup", until: isReleased)
    }
}
