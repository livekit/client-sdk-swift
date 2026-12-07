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

/// The connection `WebSocket.prepare` opens ahead of a socket: the next socket to the same endpoint opens over it, a
/// dropped one costs a new connection within the same timeout, and nothing keeps it past its lifetime. Serialized:
/// the prepared connection is one per process.
@Suite(.serialized, .tags(.networking), TestLimits.e2e)
struct WebSocketPreparedTests {
    private static let headers = [(name: "Authorization", value: "Bearer test")]

    @Test func socketOpensOverThePreparedConnection() async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let url = try await server.url()
        let prepared = try await Self.prepared(url)

        let socket = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 5)
        defer { socket.close() }
        #expect(await socket.connection === prepared)
        #expect(server.acceptCount.copy() == 1)
        #expect(server.requests.copy().count == 1)
        #expect(preparedConnection.copy() == nil)
    }

    @Test func socketToAnotherEndpointLeavesThePreparedConnection() async throws {
        let preparedServer = try FakeWebSocketServer(.idle)
        let otherServer = try FakeWebSocketServer(.idle)
        defer { preparedServer.cancel(); otherServer.cancel() }
        let prepared = try await Self.prepared(preparedServer.url())

        let socket = try await LiveKit.WebSocket(url: otherServer.url(), headers: Self.headers, timeoutInterval: 5)
        defer { socket.close() }
        #expect(await socket.connection !== prepared)
        #expect(preparedConnection.copy()?.connection === prepared)
        Self.release()
    }

    /// `http` and `ws` to one host and port are different endpoints: the socket opens its own connection.
    @Test func socketWithAnotherSchemeLeavesThePreparedConnection() async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let url = try await server.url()
        let prepared = try await Self.prepared(url)
        var components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        components.scheme = "http"

        let socket = try await LiveKit.WebSocket(url: #require(components.url), headers: Self.headers, timeoutInterval: 5)
        defer { socket.close() }
        #expect(await socket.connection !== prepared)
        #expect(preparedConnection.copy()?.connection === prepared)
        #expect(server.acceptCount.copy() == 2)
        Self.release()
    }

    @Test func untakenConnectionIsCancelledAfterItsLifetime() async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let prepared = try await #require(LiveKit.WebSocket.prepare(url: server.url(), lifetime: 0.2))
        try await Self.cancelled(prepared)
        #expect(preparedConnection.copy() == nil)
    }

    /// Expiry holds when the socket takes the connection, whether or not the timer that cancels it has run.
    @Test func expiredConnectionIsNotTaken() async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let url = try await server.url()
        let prepared = try await Self.prepared(url)
        preparedConnection.mutate { $0?.expiry = 0 }

        let socket = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 5)
        defer { socket.close() }
        #expect(await socket.connection !== prepared)
        #expect(server.acceptCount.copy() == 2)
        try await Self.cancelled(prepared)
    }

    /// The server reads the upgrade request on the prepared connection and drops it unanswered: the socket sends the
    /// request again on a new connection.
    @Test(arguments: [false, true])
    func droppedPreparedConnectionFallsBackToANewOne(reset: Bool) async throws {
        let server = try FakeWebSocketServer(.dropFirstUpgrade(reset: reset))
        defer { server.cancel() }
        let url = try await server.url()
        let prepared = try await Self.prepared(url)

        let socket = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 5)
        defer { socket.close() }
        #expect(await socket.connection !== prepared)
        #expect(server.acceptCount.copy() == 2)
        #expect(server.requests.copy().count == 2)
    }

    /// An HTTP answer on the prepared connection is the server's answer: the request is not sent again.
    @Test(arguments: [401, 403])
    func rejectedUpgradeIsNotSentAgain(status: Int) async throws {
        let server = try FakeWebSocketServer(.reject(status: status))
        defer { server.cancel() }
        let url = try await server.url()
        _ = try await Self.prepared(url)

        let error = try await #require(throws: LiveKitError.self) {
            _ = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 5)
        }
        #expect((error.internalError as? WebSocketUpgradeFailure)?.statusCode == status)
        #expect(server.requests.copy().count == 1)
        #expect(server.acceptCount.copy() == 1)
    }

    /// The new connection gets what is left of the open's timeout, not a timeout of its own.
    @Test func fallbackSharesTheOpenTimeout() async throws {
        let server = try FakeWebSocketServer(.dropFirstUpgrade(after: 2, thenAnswers: false))
        defer { server.cancel() }
        let url = try await server.url()
        _ = try await Self.prepared(url)

        let start = Date()
        let error = try await #require(throws: LiveKitError.self) {
            _ = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 3)
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(error.type == .timedOut)
        #expect(server.requests.copy().count == 2)
        #expect(elapsed < 4.5, "took \(elapsed) s; separate timeouts take 5 s")
    }

    /// Prepares and takes that overlap cancel every connection they displace, taken unready or replaced, and only
    /// after its state handler is installed: none is left with a handler. A race, so ten rounds of it.
    ///
    /// Checked on what the slot does, which is done when the calls return, not on `NWConnection.state`.
    /// Network.framework applies starts and cancels on its own queue. With many of them on a loaded machine it
    /// falls seconds behind, and `state` reads `.setup` or `.preparing` for a connection already cancelled.
    @Test func overlappingPrepareAndTakeCancelWhatTheyDisplace() async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let url = try await server.url()
        for _ in 0 ..< 10 {
            await Self.overlapPrepareAndTake(url)
        }
        // Not part of the check: lets Network.framework close these before the next test opens its own.
        try? await poll(timeout: 30, for: "the server to see every connection closed") { server.connections.isEmpty }
    }

    /// `prepareConnection`, then `connect`, through a forwarder that only this test uses: the signal socket opens over
    /// the one connection the forwarder sees.
    @Test(.tags(.e2e)) func connectAfterPrepareConnection() async throws {
        let serverURL = TestEnvironment.liveKitServerUrl()
        try await TestEnvironment.waitForServer(serverURL)
        let server = try #require(URLComponents(string: serverURL))
        let host = try #require(server.host)
        let forwarder = try TCPForwarder(to: host, port: UInt16(server.port ?? (server.scheme == "wss" ? 443 : 80)))
        defer { forwarder.cancel() }
        let url = try await "\(server.scheme ?? "ws")://\(host):\(forwarder.port())"
        let token = try TestEnvironment.liveKitServerToken(for: "prepared-\(UUID().uuidString)", identity: "prepared")
        let room = Room()
        try await room.prepareConnection(url: url, token: token)
        let prepared = try #require(preparedConnection.copy()?.connection)
        try await Self.ready(prepared)

        try await room.connect(url: url, token: token)
        #expect(room.connectionState == .connected)
        #expect(preparedConnection.copy() == nil)
        #expect(prepared.state == .ready)
        #expect(forwarder.accepted.copy() == 1)

        await room.disconnect()
        try await Self.cancelled(prepared)
    }

    private static func overlapPrepareAndTake(_ url: URL) async {
        let prepared = StateSync<[NWConnection]>([])
        let taken = StateSync<[NWConnection]>([])
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 50 {
                group.addTask {
                    if let connection = LiveKit.WebSocket.prepare(url: url) { prepared.mutate { $0.append(connection) } }
                }
                group.addTask {
                    if let connection = LiveKit.WebSocket.takePrepared(for: url) { taken.mutate { $0.append(connection) } }
                }
            }
        }
        let kept = preparedConnection.copy()?.connection
        let used = taken.copy()
        let displaced = prepared.copy().filter { connection in connection !== kept && !used.contains { $0 === connection } }
        #expect(displaced.count + used.count + (kept == nil ? 0 : 1) == 50)
        #expect(displaced.allSatisfy { $0.stateUpdateHandler == nil })
        used.forEach(LiveKit.WebSocket.cancel)
        release()
    }

    private static func prepared(_ url: URL) async throws -> NWConnection {
        let connection = try #require(LiveKit.WebSocket.prepare(url: url))
        try await ready(connection)
        return connection
    }

    private static func ready(_ connection: NWConnection) async throws {
        try await poll(timeout: 5, for: "the prepared connection to be ready") { connection.state == .ready }
    }

    private static func cancelled(_ connection: NWConnection) async throws {
        try await poll(timeout: 5, for: "the connection to be cancelled") {
            if case .cancelled = connection.state { return true }
            return false
        }
    }

    private static func release() {
        let released = preparedConnection.mutate { prepared in
            defer { prepared = nil }
            return prepared?.connection
        }
        released.map(LiveKit.WebSocket.cancel)
    }
}

/// Forwards each TCP connection on a loopback port to `host` and `port`, byte for byte, and counts them.
private final class TCPForwarder: Sendable {
    let accepted = StateSync(0)
    private let listener: NWListener
    private let connections = StateSync<[NWConnection]>([])

    init(to host: String, port: UInt16) throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [accepted, connections] inbound in
            accepted.mutate { $0 += 1 }
            let outbound = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any, using: .tcp)
            connections.mutate { $0 += [inbound, outbound] }
            outbound.stateUpdateHandler = { state in
                guard case .ready = state else { return }
                Self.pipe(inbound, to: outbound)
                Self.pipe(outbound, to: inbound)
            }
            inbound.start(queue: .global())
            outbound.start(queue: .global())
        }
        listener.start(queue: .global())
    }

    func port() async throws -> UInt16 {
        try await poll(timeout: 5, for: "the forwarder to listen") { [listener] in (listener.port?.rawValue ?? 0) != 0 }
        return try #require(listener.port?.rawValue)
    }

    func cancel() {
        listener.newConnectionHandler = nil
        listener.cancel()
        connections.copy().forEach { $0.cancel() }
    }

    private static func pipe(_ source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, isComplete, error in
            if let data, !data.isEmpty { destination.send(content: data, completion: .contentProcessed { _ in }) }
            guard !isComplete, error == nil else {
                destination.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                return
            }
            pipe(source, to: destination)
        }
    }
}
