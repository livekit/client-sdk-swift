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
import Security
import Testing

/// The ``TLSOptions`` registered for a host apply to the signaling socket and the SDK's HTTP requests to it: their
/// anchors decide trust together with the system, their evaluator can only refuse, and their identity answers a client
/// certificate request. No server here chains to a system root.
@Suite(.serialized)
struct TLSOptionsTests {
    /// Records the hosts it was asked about, and throws when it refuses.
    final class RecordingEvaluator: Sendable {
        struct Refused: Error {}

        let refuses: Bool
        let hosts = StateSync<[String]>([])

        init(refuses: Bool) {
            self.refuses = refuses
        }

        func evaluate(_: SecTrust, host: String) throws {
            hosts.mutate { $0.append(host) }
            if refuses { throw Refused() }
        }
    }

    /// Registers `options` for 127.0.0.1, the fake server's host, for the duration of `body`.
    @discardableResult
    static func with<T>(_ options: TLSOptions?, forHost host: String = "127.0.0.1",
                        _ body: () async throws -> T) async rethrows -> T
    {
        LiveKitSDK.setTLSOptions(options, forHost: host)
        defer { LiveKitSDK.removeTLSOptions(forHost: host) }
        return try await body()
    }

    /// A server for 127.0.0.1 under the private test CA, short-lived as the TLS server policy wants.
    static func hostServer(requireClientCertificate: Bool = false,
                           clientCertificateAnchor: SecCertificate? = nil,
                           behavior: FakeWebSocketServer.Behavior = .idle) throws -> FakeWebSocketServer
    {
        try FakeWebSocketServer(behavior, tls: .init(identity: identity(hostP12),
                                                     requireClientCertificate: requireClientCertificate,
                                                     clientCertificateAnchor: clientCertificateAnchor))
    }

    /// A device under the private test CA, whose certificate names it rather than the address it is reached at, and
    /// lasts a century.
    static func deviceServer() throws -> FakeWebSocketServer {
        try FakeWebSocketServer(.idle, tls: .init(identity: identity(deviceP12)))
    }

    static func connect(_ server: FakeWebSocketServer, host: String = "127.0.0.1") async throws {
        let socket = try await LiveKit.WebSocket(url: server.url(host: host), headers: [], timeoutInterval: 5)
        socket.close()
    }

    // MARK: - Server trust on the signal connection

    @Test func withoutOptionsAPrivateCAServerIsRejected() async throws {
        let server = try Self.hostServer()
        defer { server.cancel() }

        await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
    }

    @Test func anAdditionalAnchorTrustsAPrivateCAServer() async throws {
        let server = try Self.hostServer()
        defer { server.cancel() }

        try await Self.with(TLSOptions(additionalTrustAnchors: [Self.certificate(Self.deviceCADER)])) {
            try await Self.connect(server)
        }
    }

    @Test func theEvaluatorRunsAfterTheSystemAndCanRefuse() async throws {
        let server = try Self.hostServer()
        defer { server.cancel() }
        let evaluator = RecordingEvaluator(refuses: true)

        try await Self.with(TLSOptions(additionalTrustAnchors: [Self.certificate(Self.deviceCADER)],
                                       evaluator: evaluator.evaluate))
        {
            await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
        }
        #expect(evaluator.hosts.copy() == ["127.0.0.1"])
    }

    /// An evaluator that would accept anything is not asked about a server the system refused.
    @Test func theEvaluatorCannotAcceptWhatTheSystemRejects() async throws {
        let server = try Self.hostServer()
        defer { server.cancel() }
        let evaluator = RecordingEvaluator(refuses: false)

        await Self.with(TLSOptions(evaluator: evaluator.evaluate)) {
            await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
        }
        #expect(evaluator.hosts.copy().isEmpty)
    }

    // MARK: - Private CA mode

    /// The TLS server policy refuses a device certificate that does not name the address dialed and outlasts 825
    /// days, even with its CA as an anchor.
    @Test func theDefaultModeRejectsALongLivedDeviceCertificateReachedByIP() async throws {
        let server = try Self.deviceServer()
        defer { server.cancel() }
        let evaluator = RecordingEvaluator(refuses: false)

        try await Self.with(TLSOptions(additionalTrustAnchors: [Self.certificate(Self.deviceCADER)],
                                       evaluator: evaluator.evaluate))
        {
            await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
        }
        #expect(evaluator.hosts.copy().isEmpty)
    }

    @Test func trustAnchorsOnlyTrustsTheDeviceUnderItsCA() async throws {
        let server = try Self.deviceServer()
        defer { server.cancel() }
        let evaluator = RecordingEvaluator(refuses: false)

        try await Self.with(TLSOptions(additionalTrustAnchors: [Self.certificate(Self.deviceCADER)],
                                       trustAnchorsOnly: true, evaluator: evaluator.evaluate))
        {
            try await Self.connect(server)
        }
        #expect(evaluator.hosts.copy() == ["127.0.0.1"])
    }

    @Test func trustAnchorsOnlyRejectsTheDeviceUnderAnotherCA() async throws {
        let server = try Self.deviceServer()
        defer { server.cancel() }
        let evaluator = RecordingEvaluator(refuses: false)

        try await Self.with(TLSOptions(additionalTrustAnchors: [Self.certificate(Self.otherCADER)],
                                       trustAnchorsOnly: true, evaluator: evaluator.evaluate))
        {
            await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
        }
        #expect(evaluator.hosts.copy().isEmpty)
    }

    @Test func trustAnchorsOnlyStillLetsTheEvaluatorRefuse() async throws {
        let server = try Self.deviceServer()
        defer { server.cancel() }
        let evaluator = RecordingEvaluator(refuses: true)

        try await Self.with(TLSOptions(additionalTrustAnchors: [Self.certificate(Self.deviceCADER)],
                                       trustAnchorsOnly: true, evaluator: evaluator.evaluate))
        {
            await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
        }
        #expect(evaluator.hosts.copy() == ["127.0.0.1"])
    }

    /// Without the system roots and with no anchors, nothing is trusted.
    @Test func trustAnchorsOnlyWithoutAnchorsTrustsNothing() async throws {
        let server = try Self.deviceServer()
        defer { server.cancel() }

        await Self.with(TLSOptions(trustAnchorsOnly: true)) {
            await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
        }
    }

    // MARK: - Client certificates

    @Test func theIdentityAnswersAClientCertificateRequest() async throws {
        let server = try Self.hostServer(requireClientCertificate: true)
        defer { server.cancel() }

        try await Self.with(TLSOptions(additionalTrustAnchors: [Self.certificate(Self.deviceCADER)],
                                       clientIdentity: Self.identity(Self.clientP12)))
        {
            try await Self.connect(server)
        }
        #expect(server.clientCertificatePresented.copy())
    }

    /// The client certificate is signed by an intermediate the server does not hold: the chain must carry it to reach
    /// the server's anchor.
    @Test func theChainCompletesTheClientCertificate() async throws {
        let server = try Self.hostServer(requireClientCertificate: true,
                                         clientCertificateAnchor: Self.certificate(Self.clientRootDER))
        defer { server.cancel() }

        try await Self.with(TLSOptions(additionalTrustAnchors: [Self.certificate(Self.deviceCADER)],
                                       clientIdentity: Self.identity(Self.chainedClientP12),
                                       clientCertificateChain: [Self.certificate(Self.clientIntermediateDER)]))
        {
            try await Self.connect(server)
        }
        #expect(server.clientCertificatePresented.copy())
    }

    /// The same certificate without its intermediate does not chain, so the server's check is a real one.
    @Test func aClientChainMissingItsIntermediateIsRefused() async throws {
        let server = try Self.hostServer(requireClientCertificate: true,
                                         clientCertificateAnchor: Self.certificate(Self.clientRootDER))
        defer { server.cancel() }

        try await Self.with(TLSOptions(additionalTrustAnchors: [Self.certificate(Self.deviceCADER)],
                                       clientIdentity: Self.identity(Self.chainedClientP12)))
        {
            await #expect(throws: (any Error).self) { try await Self.connect(server) }
        }
        #expect(!server.clientCertificatePresented.copy())
    }

    // MARK: - Per-host scoping

    /// The same server reached as `localhost` and as 127.0.0.1: only the host the identity was registered for
    /// presents it.
    @Test func anotherHostGetsNeitherTheAnchorsNorTheIdentity() async throws {
        let server = try Self.hostServer(requireClientCertificate: true)
        defer { server.cancel() }
        let anchor = try Self.certificate(Self.deviceCADER)
        let options = try TLSOptions(additionalTrustAnchors: [anchor], clientIdentity: Self.identity(Self.clientP12))

        try await Self.with(TLSOptions(additionalTrustAnchors: [anchor]), forHost: "127.0.0.1") {
            try await Self.with(options, forHost: "LOCALHOST.") {
                await #expect(throws: (any Error).self) { try await Self.connect(server) }
                #expect(!server.clientCertificatePresented.copy())

                try await Self.connect(server, host: "localhost")
                #expect(server.clientCertificatePresented.copy())
            }
        }
        await #expect(throws: LiveKitError.self) { try await Self.connect(server, host: "localhost") }
    }

    @Test func removingTheOptionsRestoresTheSystemDefault() async throws {
        let server = try Self.hostServer()
        defer { server.cancel() }

        try LiveKitSDK.setTLSOptions(TLSOptions(additionalTrustAnchors: [Self.certificate(Self.deviceCADER)]),
                                     forHost: "127.0.0.1")
        try await Self.connect(server)
        LiveKitSDK.removeTLSOptions(forHost: "127.0.0.1")

        #expect(LiveKitSDK.tlsOptions(forHost: "127.0.0.1") == nil)
        await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
    }
}
