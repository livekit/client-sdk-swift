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

extension TLSOptionsTests {
    /// The SDK's own HTTP requests use the options of the host they go to. Nested, so they run serialized with the
    /// socket tests that register options for the same host.
    struct HTTPRequests {
        static func https(_ url: URL) throws -> URL {
            var components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            components.scheme = "https"
            return try #require(components.url)
        }

        /// A server presenting `p12` that answers every request with a 404, and its https URL at 127.0.0.1.
        static func notFound(_ p12: String, chain: [SecCertificate] = [],
                             requireClientCertificate: Bool = false) async throws -> (FakeWebSocketServer, URL)
        {
            let server = try TLSOptionsTests.server(p12, chain: chain, requireClientCertificate: requireClientCertificate,
                                                    behavior: .reject(status: 404))
            return try await (server, https(server.url()))
        }

        @Test func anHTTPRequestUsesTheHostsTrustRoots() async throws {
            let (server, url) = try await Self.notFound(serverP12)
            defer { server.cancel() }

            await #expect(throws: (any Error).self) { try await HTTP.request(URLRequest(url: url)) }
            let (_, response) = try await with(TLSOptions(trustRoots: rootCA())) {
                try await HTTP.request(URLRequest(url: url))
            }
            #expect(response.statusCode == 404)
        }

        /// A server the evaluator refuses never receives the request, or the token it carries.
        @Test func anHTTPRequestToARefusedServerIsNotSent() async throws {
            let (server, url) = try await Self.notFound(serverP12)
            defer { server.cancel() }
            let evaluator = RecordingEvaluator(refuses: true)

            let error = try await with(TLSOptions(trustRoots: rootCA(), evaluator: evaluator.evaluate)) {
                await #expect(throws: LiveKitError.self) { try await HTTP.request(URLRequest(url: url)) }
            }
            #expect(Self.isUntrusted(error))
            #expect(evaluator.hosts.copy() == ["127.0.0.1"])
            #expect(server.requests.copy().isEmpty)
        }

        /// A refusal reads as an untrusted certificate, not as a cancelled request.
        static func isUntrusted(_ error: LiveKitError?) -> Bool {
            error?.type == .network && (error?.internalError as? URLError)?.code == .serverCertificateUntrusted
        }

        /// A host without options that redirects to a host whose options refuse the server: the refusal still reads as
        /// an untrusted certificate, though the host requested has no options.
        @Test func aRefusalAtARedirectTargetReadsAsUntrusted() async throws {
            let target = try TLSOptionsTests.server(serverP12, behavior: .reject(status: 404))
            defer { target.cancel() }
            let destination = try await Self.https(target.url(host: "localhost"))
            let redirect = try FakeWebSocketServer(.upgradeResponse(
                head: "HTTP/1.1 302 Found\r\nLocation: \(destination.absoluteString)\r\nContent-Length: 0\r\n\r\n",
            ))
            defer { redirect.cancel() }
            let redirectURL = try await redirect.url()
            var components = try #require(URLComponents(url: redirectURL, resolvingAgainstBaseURL: false))
            components.scheme = "http"
            let url = try #require(components.url)
            let evaluator = RecordingEvaluator(refuses: true)

            let error = try await with(TLSOptions(trustRoots: rootCA(), evaluator: evaluator.evaluate), forHost: "localhost") {
                await #expect(throws: LiveKitError.self) { try await HTTP.request(URLRequest(url: url)) }
            }
            #expect(Self.isUntrusted(error))
            #expect(evaluator.hosts.copy() == ["localhost"])
            #expect(redirect.requests.copy().count == 1)
            #expect(target.requests.copy().isEmpty)
        }

        /// Options removed between the refusal and the failure of the request: the refusal still reads as an
        /// untrusted certificate.
        @Test func aRefusalReadsAsUntrustedOnceTheOptionsAreRemoved() async throws {
            let (server, url) = try await Self.notFound(serverP12)
            defer { server.cancel() }
            let evaluator = RecordingEvaluator(refuses: true)

            let error = try await with(TLSOptions(trustRoots: rootCA(), evaluator: { trust, host in
                LiveKitSDK.removeTLSOptions(forHost: host)
                try evaluator.evaluate(trust, host: host)
            })) {
                await #expect(throws: LiveKitError.self) { try await HTTP.request(URLRequest(url: url)) }
            }
            #expect(Self.isUntrusted(error))
            #expect(evaluator.hosts.copy() == ["127.0.0.1"])
            #expect(server.requests.copy().isEmpty)
        }

        /// The session keeps a connection alive between requests: options registered since its handshake still apply
        /// to the next request.
        @Test func newOptionsApplyToTheNextHTTPRequest() async throws {
            let server = try TLSOptionsTests.server(serverP12, behavior: .respond(status: 404))
            defer { server.cancel() }
            let url = try await Self.https(server.url())
            let evaluator = RecordingEvaluator(refuses: true)

            try await with(TLSOptions(trustRoots: rootCA())) {
                let (_, response) = try await HTTP.request(URLRequest(url: url))
                #expect(response.statusCode == 404)
                try LiveKitSDK.setTLSOptions(TLSOptions(trustRoots: rootCA(), evaluator: evaluator.evaluate),
                                             forHost: "127.0.0.1")
                await #expect(throws: (any Error).self) { try await HTTP.request(URLRequest(url: url)) }
            }
            #expect(evaluator.hosts.copy() == ["127.0.0.1"])
            #expect(server.requests.copy().count == 1)
        }

        /// Registering options replaces the session, also while requests are starting on it: each request still runs,
        /// on the old session or the new one.
        @Test(.timeLimit(.minutes(1)))
        func requestsRunWhileTheOptionsChange() async throws {
            let server = try TLSOptionsTests.server(serverP12, behavior: .respond(status: 404))
            defer { server.cancel() }
            let url = try await Self.https(server.url())

            try await with(TLSOptions(trustRoots: rootCA())) {
                try await withThrowingTaskGroup(of: Int.self) { group in
                    group.addTask {
                        for _ in 0 ..< 2000 {
                            LiveKitSDK.setTLSOptions(nil, forHost: "other.example")
                        }
                        return 404
                    }
                    for _ in 0 ..< 200 {
                        group.addTask { try await HTTP.request(URLRequest(url: url)).1.statusCode }
                    }
                    for try await status in group {
                        #expect(status == 404)
                    }
                }
            }
        }

        /// URLSession checks the certificate against the name, though it sends the URL host as SNI.
        @Test func anHTTPRequestChecksTheName() async throws {
            let (server, url) = try await Self.notFound(hubP12)
            defer { server.cancel() }

            // Refused first: the session would reuse a connection it already trusts.
            try await with(TLSOptions(trustRoots: rootCA(), serverIdentity: .name("other.local"))) {
                await #expect(throws: (any Error).self) { try await HTTP.request(URLRequest(url: url)) }
            }
            #expect(server.requests.copy().isEmpty)
            let (_, response) = try await with(TLSOptions(trustRoots: rootCA(), serverIdentity: .name("hub.local"))) {
                try await HTTP.request(URLRequest(url: url))
            }
            #expect(response.statusCode == 404)
        }

        @Test func anHTTPRequestToAPinnedCameraIsTrusted() async throws {
            let (server, url) = try await Self.notFound(cameraP12, chain: [certificate(factoryDER)])
            defer { server.cancel() }

            // Refused first: the session would reuse a connection it already trusts.
            try await with(TLSOptions(trustRoots: .only([certificate(rootCADER)]),
                                      serverIdentity: .publicKey([pin(devicePin)])))
            {
                await #expect(throws: (any Error).self) { try await HTTP.request(URLRequest(url: url)) }
            }
            let (_, response) = try await with(TLSOptions(trustRoots: .only([certificate(rootCADER)]),
                                                          serverIdentity: .publicKey([pin(cameraPin)])))
            {
                try await HTTP.request(URLRequest(url: url))
            }
            #expect(response.statusCode == 404)
        }

        @Test func anHTTPRequestPresentsTheIdentity() async throws {
            let (server, url) = try await Self.notFound(serverP12, requireClientCertificate: true)
            defer { server.cancel() }

            let (_, response) = try await with(TLSOptions(trustRoots: rootCA(), clientIdentity: clientIdentity(clientP12))) {
                try await HTTP.request(URLRequest(url: url))
            }
            #expect(response.statusCode == 404)
            #expect(server.clientCertificatePresented.copy())
        }

        @Test func theRegionLookupStopsAtARefusedServer() async throws {
            let server = try TLSOptionsTests.server(serverP12, behavior: .reject(status: 404))
            defer { server.cancel() }
            let url = try await server.url()
            let evaluator = RecordingEvaluator(refuses: true)

            let error = try await with(TLSOptions(trustRoots: rootCA(), evaluator: evaluator.evaluate)) {
                await #expect(throws: LiveKitError.self) {
                    try await RegionManager.fetchRegionSettings(providedUrl: url, token: "token")
                }
            }
            #expect(Self.isUntrusted(error))
            #expect(evaluator.hosts.copy() == ["127.0.0.1"])
            #expect(server.requests.copy().isEmpty)
        }

        @Test func theRegionLookupUsesTheHostsOptions() async throws {
            let server = try TLSOptionsTests.server(serverP12, behavior: .reject(status: 404))
            defer { server.cancel() }
            let url = try await server.url()
            let evaluator = RecordingEvaluator(refuses: false)

            // The 404 reaching the lookup proves the request got past TLS to the server.
            try await with(TLSOptions(trustRoots: rootCA(), evaluator: evaluator.evaluate)) {
                await #expect(throws: LiveKitError.self) {
                    try await RegionManager.fetchRegionSettings(providedUrl: url, token: "token")
                }
            }
            #expect(evaluator.hosts.copy() == ["127.0.0.1"])
        }
    }
}
