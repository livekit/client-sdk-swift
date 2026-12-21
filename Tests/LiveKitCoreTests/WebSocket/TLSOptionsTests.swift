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

/// The ``TLSOptions`` registered for a host apply to the signaling socket and the SDK's HTTP requests to it:
/// ``TLSOptions/trustRoots`` decide who may issue the server's certificate, ``TLSOptions/serverIdentity`` how the server
/// is recognized, the evaluator can only refuse, and the client identity answers a client certificate request. No
/// server here chains to a system root.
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

    /// Registers `options` for `host`, 127.0.0.1 by default, for the duration of `body`.
    @discardableResult
    static func with<T>(_ options: TLSOptions?, forHost host: String = "127.0.0.1",
                        _ body: () async throws -> T) async rethrows -> T
    {
        LiveKitSDK.setTLSOptions(options, forHost: host)
        defer { LiveKitSDK.removeTLSOptions(forHost: host) }
        return try await body()
    }

    /// A TLS server presenting the identity in `p12`, followed by `chain`.
    static func server(_ p12: String, chain: [SecCertificate] = [], requireClientCertificate: Bool = false,
                       clientCertificateAnchor: SecCertificate? = nil,
                       behavior: FakeWebSocketServer.Behavior = .idle) throws -> FakeWebSocketServer
    {
        try FakeWebSocketServer(behavior, tls: .init(identity: identity(p12), chain: chain,
                                                     requireClientCertificate: requireClientCertificate,
                                                     clientCertificateAnchor: clientCertificateAnchor))
    }

    static func connect(_ server: FakeWebSocketServer, host: String = "127.0.0.1") async throws {
        let socket = try await LiveKit.WebSocket(url: server.url(host: host), headers: [], timeoutInterval: 5)
        socket.close()
    }

    static func rootCA() throws -> TLSTrustRoots {
        try .systemPlus([certificate(rootCADER)])
    }

    // MARK: - Trust roots and the host name

    @Test func withoutOptionsAPrivateCAServerIsRejected() async throws {
        let server = try Self.server(Self.serverP12)
        defer { server.cancel() }

        await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
    }

    @Test func systemPlusTrustsAPrivateCAServer() async throws {
        let server = try Self.server(Self.serverP12)
        defer { server.cancel() }

        try await Self.with(TLSOptions(trustRoots: Self.rootCA())) {
            try await Self.connect(server)
        }
    }

    @Test func onlyTrustsAPrivateCAServer() async throws {
        let server = try Self.server(Self.serverP12)
        defer { server.cancel() }

        try await Self.with(TLSOptions(trustRoots: .only([Self.certificate(Self.rootCADER)]))) {
            try await Self.connect(server)
        }
    }

    @Test func onlyRefusesAServerUnderAnotherCA() async throws {
        let server = try Self.server(Self.serverP12)
        defer { server.cancel() }

        try await Self.with(TLSOptions(trustRoots: .only([Self.certificate(Self.otherCADER)]))) {
            await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
        }
    }

    /// A certificate under a trusted CA that names another server is refused at the URL host.
    @Test func theHostNameIsCheckedOnTheSignalConnection() async throws {
        let server = try Self.server(Self.hubP12)
        defer { server.cancel() }

        try await Self.with(TLSOptions(trustRoots: Self.rootCA())) {
            await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
        }
    }

    /// Network.framework may hand the verify block a trust whose policy names no host. The SDK sets its own: a trusted
    /// certificate for another name is still refused.
    @Test func aTrustWithoutAHostNameIsCheckedAgainstTheURLHost() throws {
        let options = try TLSOptions(trustRoots: Self.rootCA())
        func trust() throws -> SecTrust {
            var trust: SecTrust?
            try #require(SecTrustCreateWithCertificates(Self.leaf(Self.hubP12), SecPolicyCreateBasicX509(), &trust) == errSecSuccess)
            return try #require(trust)
        }

        #expect(try !options.isTrusted(trust(), host: "127.0.0.1"))
        #expect(try options.isTrusted(trust(), host: "hub.local"))
    }

    /// A link-local IPv6 URL names the interface, `fe80::1%en0`, so the socket can reach the server. The certificate's
    /// address carries no interface, so the name checked leaves it out.
    @Test func aScopedIPv6HostIsCheckedWithoutItsZone() throws {
        let linkLocal = try Self.certificate(Self.linkLocalDER)
        let options = TLSOptions(trustRoots: .only([linkLocal]))
        func trust() throws -> SecTrust {
            var trust: SecTrust?
            try #require(SecTrustCreateWithCertificates(linkLocal, SecPolicyCreateBasicX509(), &trust) == errSecSuccess)
            return try #require(trust)
        }

        #expect(try options.isTrusted(trust(), host: "fe80::1%en0"))
        #expect(try options.isTrusted(trust(), host: "fe80::1"))
        #expect(try !options.isTrusted(trust(), host: "fe80::2%en0"))
    }

    /// Whether the system may download a missing intermediate is the trust's setting, not the SDK's: every server
    /// identity keeps it as the trust arrived, though pinning swaps in the basic X.509 policy, which turns it off.
    @Test(arguments: [true, false])
    func theTrustKeepsItsNetworkFetchSetting(allowed: Bool) throws {
        let leaf = try Self.leaf(Self.serverP12)
        let identities: [TLSServerIdentity] = try [.hostName, .name("hub.local"), .publicKey([Self.pin(Self.devicePin)])]
        for identity in identities {
            var trust: SecTrust?
            try #require(SecTrustCreateWithCertificates(leaf, SecPolicyCreateSSL(true, nil), &trust) == errSecSuccess)
            let prepared = try #require(trust)
            try #require(SecTrustSetNetworkFetchAllowed(prepared, allowed) == errSecSuccess)

            try TLSOptions(trustRoots: Self.rootCA(), serverIdentity: identity).prepare(prepared, host: "127.0.0.1")

            var fetchAllowed = DarwinBoolean(!allowed)
            try #require(SecTrustGetNetworkFetchAllowed(prepared, &fetchAllowed) == errSecSuccess)
            #expect(fetchAllowed.boolValue == allowed, "\(identity.storage)")
        }
    }

    @Test func theEvaluatorRunsAfterTheSDKAndCanRefuse() async throws {
        let server = try Self.server(Self.serverP12)
        defer { server.cancel() }
        let evaluator = RecordingEvaluator(refuses: true)

        try await Self.with(TLSOptions(trustRoots: Self.rootCA(), evaluator: evaluator.evaluate)) {
            await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
        }
        #expect(evaluator.hosts.copy() == ["127.0.0.1"])
    }

    /// An evaluator that would accept anything is not asked about a server the SDK refused.
    @Test func theEvaluatorCannotAcceptWhatTheSDKRejects() async throws {
        let server = try Self.server(Self.serverP12)
        defer { server.cancel() }
        let evaluator = RecordingEvaluator(refuses: false)

        await Self.with(TLSOptions(evaluator: evaluator.evaluate)) {
            await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
        }
        #expect(evaluator.hosts.copy().isEmpty)
    }

    // MARK: - A name in place of the URL host

    /// The hub is dialed by IP address and its certificate names it `hub.local`.
    @Test func aNameTrustsAServerDialedByIP() async throws {
        let server = try Self.server(Self.hubP12)
        defer { server.cancel() }
        let evaluator = RecordingEvaluator(refuses: false)

        try await Self.with(TLSOptions(trustRoots: Self.rootCA(), serverIdentity: .name("hub.local"),
                                       evaluator: evaluator.evaluate))
        {
            try await Self.connect(server)
        }
        #expect(evaluator.hosts.copy() == ["127.0.0.1"])
    }

    @Test func aWrongNameIsRefused() async throws {
        let server = try Self.server(Self.hubP12)
        defer { server.cancel() }

        try await Self.with(TLSOptions(trustRoots: Self.rootCA(), serverIdentity: .name("other.local"))) {
            await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
        }
    }

    /// A name keeps the TLS server rules: a decade-long device certificate that names it is still refused.
    @Test func aNameKeepsTheServerCertificateLifetimeLimit() async throws {
        let server = try Self.server(Self.deviceP12)
        defer { server.cancel() }

        try await Self.with(TLSOptions(trustRoots: Self.rootCA(), serverIdentity: .name("device-1.local"))) {
            await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
        }
    }

    // MARK: - Client certificates

    @Test func theIdentityAnswersAClientCertificateRequest() async throws {
        let server = try Self.server(Self.serverP12, requireClientCertificate: true)
        defer { server.cancel() }

        try await Self.with(TLSOptions(trustRoots: Self.rootCA(), clientIdentity: Self.clientIdentity(Self.clientP12))) {
            try await Self.connect(server)
        }
        #expect(server.clientCertificatePresented.copy())
    }

    /// The client certificate is signed by an intermediate the server does not hold: the chain must carry it to reach
    /// the server's anchor.
    @Test func theChainCompletesTheClientCertificate() async throws {
        let server = try Self.server(Self.serverP12, requireClientCertificate: true,
                                     clientCertificateAnchor: Self.certificate(Self.clientRootDER))
        defer { server.cancel() }

        try await Self.with(TLSOptions(trustRoots: Self.rootCA(),
                                       clientIdentity: Self.clientIdentity(Self.chainedClientP12,
                                                                           chain: [Self.certificate(Self.clientIntermediateDER)])))
        {
            try await Self.connect(server)
        }
        #expect(server.clientCertificatePresented.copy())
    }

    /// The same certificate without its intermediate does not chain, so the server's check is a real one.
    @Test func aClientChainMissingItsIntermediateIsRefused() async throws {
        let server = try Self.server(Self.serverP12, requireClientCertificate: true,
                                     clientCertificateAnchor: Self.certificate(Self.clientRootDER))
        defer { server.cancel() }

        try await Self.with(TLSOptions(trustRoots: Self.rootCA(), clientIdentity: Self.clientIdentity(Self.chainedClientP12))) {
            await #expect(throws: (any Error).self) { try await Self.connect(server) }
        }
        #expect(!server.clientCertificatePresented.copy())
    }

    // MARK: - Per-host scoping

    /// The same server reached as `localhost` and as 127.0.0.1: only the host the identity was registered for
    /// presents it.
    @Test func anotherHostGetsNeitherTheRootsNorTheIdentity() async throws {
        let server = try Self.server(Self.serverP12, requireClientCertificate: true)
        defer { server.cancel() }
        let options = try TLSOptions(trustRoots: Self.rootCA(), clientIdentity: Self.clientIdentity(Self.clientP12))

        try await Self.with(TLSOptions(trustRoots: Self.rootCA()), forHost: "127.0.0.1") {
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
        let server = try Self.server(Self.serverP12)
        defer { server.cancel() }

        try LiveKitSDK.setTLSOptions(TLSOptions(trustRoots: Self.rootCA()), forHost: "127.0.0.1")
        try await Self.connect(server)
        LiveKitSDK.removeTLSOptions(forHost: "127.0.0.1")

        #expect(LiveKitSDK.tlsOptions(forHost: "127.0.0.1") == nil)
        await #expect(throws: LiveKitError.self) { try await Self.connect(server) }
    }
}
