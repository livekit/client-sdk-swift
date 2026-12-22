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

extension WebSocketPreparedTests {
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
}

private extension WebSocketPreparedTests {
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
}
