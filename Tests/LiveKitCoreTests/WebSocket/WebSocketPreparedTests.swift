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
/// failure after the upgrade request is sent reaches the caller as on a fresh connection, and nothing keeps it past its
/// lifetime. Serialized: the prepared connection is one per process.
@Suite(.serialized, .tags(.networking), TestLimits.e2e)
struct WebSocketPreparedTests {
    private static let headers = [(name: "Authorization", value: "Bearer test")]
    /// No other suite registers ``TLSOptions`` for ::1: a registration for a host discards the connection prepared to
    /// it, and suites run in parallel.
    private static let host = "[::1]"

    @Test func socketOpensOverThePreparedConnection() async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let url = try await server.url(host: Self.host)
        defer { Self.discard(url) }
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
        let url = try await preparedServer.url(host: Self.host)
        defer { Self.discard(url) }
        let prepared = try await Self.prepared(url)

        let socket = try await LiveKit.WebSocket(url: otherServer.url(host: Self.host), headers: Self.headers, timeoutInterval: 5)
        defer { socket.close() }
        #expect(await socket.connection !== prepared)
        #expect(preparedConnection.copy()?.connection === prepared)
    }

    /// `http` and `ws` to one host and port are different endpoints: the socket opens its own connection.
    @Test func socketWithAnotherSchemeLeavesThePreparedConnection() async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let url = try await server.url(host: Self.host)
        defer { Self.discard(url) }
        let prepared = try await Self.prepared(url)
        var components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        components.scheme = "http"

        let socket = try await LiveKit.WebSocket(url: #require(components.url), headers: Self.headers, timeoutInterval: 5)
        defer { socket.close() }
        #expect(await socket.connection !== prepared)
        #expect(preparedConnection.copy()?.connection === prepared)
        #expect(server.acceptCount.copy() == 2)
    }

    /// A connection prepared under one set of TLS options is not taken once the host's options change: the socket's
    /// handshake runs under the new ones.
    @Test func connectionPreparedUnderOtherTLSOptionsIsNotTaken() async throws {
        let server = try TLSOptionsTests.server(TLSOptionsTests.serverP12)
        defer { server.cancel() }
        let url = try await server.url(host: Self.host)
        defer { Self.discard(url) }
        defer { LiveKitSDK.removeTLSOptions(forHost: "::1") }
        let roots = try TLSOptionsTests.rootCA()
        LiveKitSDK.setTLSOptions(TLSOptions(trustRoots: roots, serverIdentity: .name("localhost")), forHost: "::1")
        let prepared = try await Self.prepared(url)

        let evaluator = TLSOptionsTests.RecordingEvaluator(refuses: true)
        LiveKitSDK.setTLSOptions(TLSOptions(trustRoots: roots, serverIdentity: .name("localhost"), evaluator: evaluator.evaluate),
                                 forHost: "::1")
        await #expect(throws: LiveKitError.self) {
            try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 5)
        }
        #expect(evaluator.hosts.copy() == ["::1"])
        #expect(server.requests.copy().isEmpty)
        #expect(prepared.stateUpdateHandler == nil)
    }

    /// Registering the same options again also discards the prepared connection: the socket's handshake runs again,
    /// and with it the evaluator.
    @Test func connectionPreparedBeforeTheSameOptionsAreRegisteredAgainIsNotTaken() async throws {
        let server = try TLSOptionsTests.server(TLSOptionsTests.serverP12)
        defer { server.cancel() }
        let url = try await server.url(host: Self.host)
        defer { Self.discard(url) }
        defer { LiveKitSDK.removeTLSOptions(forHost: "::1") }
        let evaluator = TLSOptionsTests.RecordingEvaluator(refuses: false)
        let options = try TLSOptions(trustRoots: TLSOptionsTests.rootCA(), serverIdentity: .name("localhost"),
                                     evaluator: evaluator.evaluate)
        LiveKitSDK.setTLSOptions(options, forHost: "::1")
        let prepared = try await Self.prepared(url)
        #expect(evaluator.hosts.copy() == ["::1"])

        LiveKitSDK.setTLSOptions(options, forHost: "::1")
        #expect(preparedConnection.copy() == nil)
        let socket = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 5)
        defer { socket.close() }
        #expect(await socket.connection !== prepared)
        #expect(evaluator.hosts.copy() == ["::1", "::1"])
        #expect(prepared.stateUpdateHandler == nil)
    }

    @Test func untakenConnectionIsCancelledAfterItsLifetime() async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let url = try await server.url(host: Self.host)
        defer { Self.discard(url) }
        let prepared = try #require(LiveKit.WebSocket.prepare(url: url, lifetime: 0.2))
        try await poll(timeout: 5, for: "the lifetime to end") {
            preparedConnection.copy() == nil && prepared.stateUpdateHandler == nil
        }
    }

    /// Expiry holds when the socket takes the connection, whether or not the timer that cancels it has run.
    @Test func expiredConnectionIsNotTaken() async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let url = try await server.url(host: Self.host)
        defer { Self.discard(url) }
        let prepared = try await Self.prepared(url)
        preparedConnection.mutate { $0?.expiry = 0 }

        let socket = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 5)
        defer { socket.close() }
        #expect(await socket.connection !== prepared)
        #expect(server.acceptCount.copy() == 2)
        #expect(prepared.stateUpdateHandler == nil)
    }

    @Test func replacedConnectionIsClosed() async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let url = try await server.url(host: Self.host)
        defer { Self.discard(url) }
        let first = try #require(LiveKit.WebSocket.prepare(url: url))
        try await server.accepted.wait()
        let accepted = try #require(server.connections.first)

        LiveKit.WebSocket.prepare(url: url)
        #expect(preparedConnection.copy()?.connection !== first)
        try await poll(timeout: 5, for: "the server to see the replaced connection closed") {
            !server.connections.contains { $0 === accepted }
        }
    }

    /// The server reads the upgrade request on the prepared connection, then sends nothing, one byte, a FIN or a
    /// reset: the socket fails as on a fresh connection, and the request is sent once.
    @Test(arguments: [(Data(), false), (Data(), true), (Data("H".utf8), false)])
    func failureAfterTheRequestIsNotRetried(sending: Data, reset: Bool) async throws {
        let server = try FakeWebSocketServer(.dropUpgrade(sending: sending, reset: reset))
        defer { server.cancel() }
        let url = try await server.url(host: Self.host)
        defer { Self.discard(url) }
        _ = try await Self.prepared(url)

        let error = try await #require(throws: LiveKitError.self) {
            _ = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 5)
        }
        #expect(error.type == .network && ((error.internalError as? URLError)?.code == .networkConnectionLost) == (sending.isEmpty && !reset))
        #expect(server.acceptCount.copy() == 1)
        #expect(server.requests.copy().count == 1)
    }

    /// The server closes the prepared connection, or sends on it, before any socket takes it: the connection is
    /// discarded, and the socket opens its own and sends the request once.
    @Test(arguments: [true, false])
    func peerEndBeforeTheTakeDiscardsThePreparedConnection(closes: Bool) async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let url = try await server.url(host: Self.host)
        defer { Self.discard(url) }
        _ = try await Self.prepared(url)
        try await server.accepted.wait()
        let peer = try #require(server.connections.first)

        if closes { server.cancel(peer) } else { peer.send(content: Data("H".utf8), completion: .contentProcessed { _ in }) }
        try await poll(timeout: 5, for: "the slot to discard the prepared connection") { preparedConnection.copy() == nil }
        let socket = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 5)
        defer { socket.close() }
        #expect(server.acceptCount.copy() == 2)
        #expect(server.requests.copy().count == 1)
    }

    /// A take that rejects a connection still opening closes it and leaves no URL for its client certificate.
    @Test func rejectedTakeLeavesNoIdentityURL() async throws {
        let server = try FakeWebSocketServer(.tlsClientHello)
        defer { server.cancel() }
        let url = try await #require(URL(string: server.url(host: Self.host).absoluteString.replacingOccurrences(of: "ws:", with: "wss:")))
        defer { Self.discard(url) }
        _ = try #require(LiveKit.WebSocket.prepare(url: url))
        let ended = try await Self.ended(server)
        let entry = try #require(preparedConnection.copy())

        #expect(LiveKit.WebSocket.takePrepared(for: url.appendingPathComponent("v1")) == nil)
        try await ended.wait()
        withExtendedLifetime(entry.connection) {}
        #expect(entry.read.copy().takenBy == nil)
        #expect(preparedConnection.copy() == nil)
    }

    /// The first read reaches the socket once, whether its bytes arrive before or after the socket continues the read,
    /// and the read state keeps neither the completion nor the bytes.
    @Test(arguments: [true, false])
    func firstReadIsHandedOverOnce(bufferFirst: Bool) async throws {
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let url = try await server.url(host: Self.host)
        defer { Self.discard(url) }
        _ = try await Self.prepared(url)
        try await server.accepted.wait()
        let peer = try #require(server.connections.first)
        let taken = try #require(LiveKit.WebSocket.takePrepared(for: url))
        defer { LiveKit.WebSocket.cancel(taken.connection) }
        let received = StateSync<[Data?]>([])
        let completion: ParkedRead.Completion = { content, _, _ in received.mutate { $0.append(content) } }

        if !bufferFirst { LiveKit.WebSocket.receive(taken, completion) }
        peer.send(content: Data("H".utf8), completion: .contentProcessed { _ in })
        if bufferFirst {
            try await poll(timeout: 5, for: "the bytes to wait in the read") {
                if case .taken(_, _?) = taken.read.copy() { true } else { false }
            }
            LiveKit.WebSocket.receive(taken, completion)
        }
        try await poll(timeout: 5, for: "the bytes to reach the socket") { !received.copy().isEmpty }
        #expect(received.copy() == [Data("H".utf8)])
        let consumed = if case .consumed = taken.read.copy() { true } else { false }
        #expect(consumed)
    }

    enum Outcome: CaseIterable, Sendable { case closed, timedOut, cancelled }

    /// The read state outlives the socket, as the macOS client certificate block that holds it does. It must not keep
    /// the connection alive once the socket is done with it.
    @Test(arguments: Outcome.allCases)
    func socketReleasesThePreparedConnection(outcome: Outcome) async throws {
        let server = try FakeWebSocketServer(outcome == .closed ? .idle : .dropUpgrade(drops: false))
        defer { server.cancel() }
        let url = try await server.url(host: Self.host)
        defer { Self.discard(url) }
        let connection = try await WeakConnection(value: Self.prepared(url))
        let read = try #require(preparedConnection.copy()?.read)

        switch outcome {
        case .closed:
            try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 5).close()
        case .timedOut:
            let error = try await #require(throws: LiveKitError.self) {
                _ = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 1)
            }
            #expect(error.type == .timedOut)
        case .cancelled:
            let error = try await withThrowingTaskGroup(of: LiveKitError?.self) { group in
                group.addTask {
                    do {
                        _ = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 5)
                        return nil
                    } catch {
                        return error as? LiveKitError
                    }
                }
                try await poll(timeout: 5, for: "the socket to wait on the first read") {
                    if case .continued = read.copy() { true } else { false }
                }
                group.cancelAll()
                return try await group.next() ?? nil
            }
            #expect(error?.type == .cancelled)
        }
        try await poll(timeout: 5, for: "the connection to be released") { connection.value == nil }
        withExtendedLifetime(read) {}
    }

    /// An HTTP answer on the prepared connection is the server's answer: the request is not sent again.
    @Test(arguments: [401, 403])
    func rejectedUpgradeIsNotSentAgain(status: Int) async throws {
        let server = try FakeWebSocketServer(.reject(status: status))
        defer { server.cancel() }
        let url = try await server.url(host: Self.host)
        defer { Self.discard(url) }
        _ = try await Self.prepared(url)

        let error = try await #require(throws: LiveKitError.self) {
            _ = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 5)
        }
        #expect((error.internalError as? WebSocketUpgradeFailure)?.statusCode == status)
        #expect(server.requests.copy().count == 1)
        #expect(server.acceptCount.copy() == 1)
    }

    @Test func stalledUpgradeTimesOutOnce() async throws {
        let server = try FakeWebSocketServer(.dropUpgrade(drops: false))
        defer { server.cancel() }
        let url = try await server.url(host: Self.host)
        defer { Self.discard(url) }
        _ = try await Self.prepared(url)

        let error = try await #require(throws: LiveKitError.self) {
            _ = try await LiveKit.WebSocket(url: url, headers: Self.headers, timeoutInterval: 1)
        }
        #expect(error.type == .timedOut)
        #expect(server.acceptCount.copy() == 1)
        #expect(server.requests.copy().count == 1)
    }

    /// The slot publishes a connection with its state handler installed, so a take that finds it at once cancels it
    /// for good. Each connection the slot displaces, replaced or taken unready, loses its handler.
    @Test func slotPublishesWithTheHandlerAndCancelsWhatItDisplaces() throws {
        let url = try #require(URL(string: "ws://\(Self.host):\(FakeWebSocketServer.unusedTCPPort())/rtc"))
        let published = StateSync<[Bool]>([])
        let observer = preparedConnection.onDidMutate
        preparedConnection.onDidMutate = { entry, previous in
            observer?(entry, previous)
            guard let entry, entry.id != previous?.id, entry.connection.endpoint == .url(url) else { return }
            published.mutate { $0.append(entry.connection.stateUpdateHandler != nil) }
        }
        defer { preparedConnection.onDidMutate = observer; Self.discard(url) }

        let replaced = try #require(LiveKit.WebSocket.prepare(url: url))
        let unready = try #require(LiveKit.WebSocket.prepare(url: url))
        #expect(LiveKit.WebSocket.takePrepared(for: url) == nil)
        #expect(published.copy() == [true, true])
        #expect([replaced, unready].allSatisfy { $0.stateUpdateHandler == nil })
        #expect(preparedConnection.copy() == nil)
    }

    /// `prepareConnection`, then `connect`, to a loopback server that forwards to the test server and that only this
    /// test uses: the signal socket opens over the one connection the forwarder sees. The forwarder passes on the
    /// request as the client wrote it, with the loopback host, so the test server must route by path alone, as
    /// `livekit-server` does.
    @Test(.tags(.e2e)) func connectAfterPrepareConnection() async throws {
        let serverURL = TestEnvironment.liveKitServerUrl()
        try await TestEnvironment.waitForServer(serverURL)
        let upstream = try #require(URLComponents(string: serverURL))
        let tls = upstream.scheme == "wss"
        let forwarder = try FakeWebSocketServer(.forward(host: #require(upstream.host), port: UInt16(upstream.port ?? (tls ? 443 : 80)), tls: tls))
        defer { forwarder.cancel() }
        let url = try await "ws://\(Self.host):\(#require(forwarder.url(host: Self.host).port))\(upstream.percentEncodedPath)"
        let socketURL = try #require(URL(string: url))
        defer { Self.discard(socketURL) }
        let token = try TestEnvironment.liveKitServerToken(for: "prepared-\(UUID().uuidString)", identity: "prepared")
        let room = Room()
        try await room.prepareConnection(url: url, token: token)
        let prepared = try #require(preparedConnection.copy()?.connection)
        try await Self.parked(prepared)

        try await room.connect(url: url, token: token)
        #expect(room.connectionState == .connected)
        #expect(preparedConnection.copy() == nil)
        #expect(forwarder.acceptCount.copy() == 1)
        await room.disconnect()
    }
}

private extension WebSocketPreparedTests {
    static func prepared(_ url: URL) async throws -> NWConnection {
        let connection = try #require(LiveKit.WebSocket.prepare(url: url))
        try await parked(connection)
        return connection
    }

    /// Waits until a socket can take `connection`, and fails with its state at once if the slot discards it.
    static func parked(_ connection: NWConnection) async throws {
        let read: @Sendable () -> ParkedRead? = {
            preparedConnection.copy().flatMap { $0.connection === connection ? $0.read.copy() : nil }
        }
        try? await poll(timeout: 30, for: "the prepared connection to be ready") {
            if case .idle? = read() { false } else { true }
        }
        let armed = if case .armed? = read() { true } else { false }
        try #require(armed, "The prepared connection is \(connection.state), not ready in the slot")
    }

    /// Completes when the connection that sent `server` its ClientHello reads the end: a FIN or a reset.
    static func ended(_ server: FakeWebSocketServer) async throws -> AsyncCompleter<Void> {
        _ = try await server.clientHello.wait()
        let peer = try #require(server.connections.first)
        let ended = AsyncCompleter<Void>(label: "peer end", defaultTimeout: 5)
        @Sendable func receive() {
            peer.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, isComplete, error in
                if isComplete || error != nil { ended.resume(returning: ()) } else { receive() }
            }
        }
        receive()
        return ended
    }

    static func discard(_ url: URL) {
        _ = LiveKit.WebSocket.takePrepared(for: url).map { LiveKit.WebSocket.cancel($0.connection) }
    }
}

private struct WeakConnection: Sendable {
    weak var value: NWConnection?
}
