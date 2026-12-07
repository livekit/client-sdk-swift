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

/// The connection `WebSocket.prepare` opens ahead of a socket: the next socket to the same endpoint opens over it, and
/// nothing keeps it past its lifetime. Serialized: the prepared connection is one per process.
@Suite(.serialized, .tags(.networking), TestLimits.e2e)
struct WebSocketPreparedTests {
    private static let headers = [(name: "Authorization", value: "Bearer test")]

    @Test func socketOpensOverThePreparedConnection() async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let url = try await server.url()
        let prepared = try #require(LiveKit.WebSocket.prepare(url: url))
        try await Self.ready(prepared)

        let socket = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 5)
        defer { socket.close() }
        #expect(await socket.connection === prepared)
        #expect(server.acceptCount.copy() == 1)
        #expect(preparedConnection.copy() == nil)
    }

    @Test func socketToAnotherEndpointLeavesThePreparedConnection() async throws {
        let preparedServer = try FakeWebSocketServer(.idle)
        let otherServer = try FakeWebSocketServer(.idle)
        defer { preparedServer.cancel(); otherServer.cancel() }
        let prepared = try await #require(LiveKit.WebSocket.prepare(url: preparedServer.url()))
        try await Self.ready(prepared)

        let socket = try await LiveKit.WebSocket(url: otherServer.url(), headers: Self.headers, timeoutInterval: 5)
        defer { socket.close() }
        #expect(await socket.connection !== prepared)
        #expect(preparedConnection.copy()?.connection === prepared)
        #expect(try await LiveKit.WebSocket.takePrepared(for: preparedServer.url()) === prepared)
        LiveKit.WebSocket.cancel(prepared)
    }

    @Test func untakenConnectionIsCancelledAfterItsLifetime() async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let prepared = try await #require(LiveKit.WebSocket.prepare(url: server.url(), lifetime: 0.2))
        try await poll(timeout: 5, for: "the prepared connection to be cancelled") {
            if case .cancelled = prepared.state { return true }
            return false
        }
        #expect(preparedConnection.copy() == nil)
    }

    /// A server that dropped the prepared connection costs a new connection, not the open.
    @Test func droppedPreparedConnectionFallsBackToANewOne() async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let url = try await server.url()
        let prepared = try #require(LiveKit.WebSocket.prepare(url: url))
        try await Self.ready(prepared)
        try await server.accepted.wait()
        server.connections.forEach { server.cancel($0) }

        let socket = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 5)
        defer { socket.close() }
        #expect(await socket.connection !== prepared)
        #expect(server.acceptCount.copy() == 2)
    }

    /// `prepareConnection`, then `connect`: the signal socket opens over the prepared connection.
    @Test(.tags(.e2e)) func connectAfterPrepareConnection() async throws {
        let url = TestEnvironment.liveKitServerUrl()
        try await TestEnvironment.waitForServer(url)
        let token = try TestEnvironment.liveKitServerToken(for: "prepared-\(UUID().uuidString)", identity: "prepared")
        let room = Room()
        try await room.prepareConnection(url: url, token: token)
        let prepared = try #require(preparedConnection.copy()?.connection)
        try await Self.ready(prepared)

        try await room.connect(url: url, token: token)
        #expect(room.connectionState == .connected)
        #expect(preparedConnection.copy() == nil)
        #expect(prepared.state == .ready)

        await room.disconnect()
        try await poll(timeout: 5, for: "the signal connection to be cancelled") {
            if case .cancelled = prepared.state { return true }
            return false
        }
    }

    private static func ready(_ connection: NWConnection) async throws {
        try await poll(timeout: 5, for: "the prepared connection to be ready") { connection.state == .ready }
    }
}
