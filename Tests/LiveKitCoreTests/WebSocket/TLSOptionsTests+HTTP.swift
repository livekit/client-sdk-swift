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
        @Test func anHTTPRequestUsesTheHostsAnchors() async throws {
            let server = try TLSOptionsTests.hostServer(behavior: .reject(status: 404))
            defer { server.cancel() }
            let url = try await Self.https(server.url())

            await #expect(throws: (any Error).self) { try await HTTP.request(URLRequest(url: url)) }
            let (_, response) = try await TLSOptionsTests.with(TLSOptions(additionalTrustAnchors: [TLSOptionsTests.certificate(TLSOptionsTests.deviceCADER)])) {
                try await HTTP.request(URLRequest(url: url))
            }
            #expect(response.statusCode == 404)
        }

        /// A server the evaluator refuses never receives the request, or the token it carries.
        @Test func anHTTPRequestToARefusedServerIsNotSent() async throws {
            let server = try TLSOptionsTests.hostServer(behavior: .reject(status: 404))
            defer { server.cancel() }
            let url = try await Self.https(server.url())
            let evaluator = RecordingEvaluator(refuses: true)

            try await TLSOptionsTests.with(TLSOptions(additionalTrustAnchors: [TLSOptionsTests.certificate(TLSOptionsTests.deviceCADER)],
                                                      evaluator: evaluator.evaluate))
            {
                await #expect(throws: (any Error).self) { try await HTTP.request(URLRequest(url: url)) }
            }
            #expect(evaluator.hosts.copy() == ["127.0.0.1"])
            #expect(server.requests.copy().isEmpty)
        }

        @Test func anHTTPRequestToADeviceUsesTrustAnchorsOnly() async throws {
            let server = try FakeWebSocketServer(.reject(status: 404), tls: .init(identity: TLSOptionsTests.identity(TLSOptionsTests.deviceP12)))
            defer { server.cancel() }
            let url = try await Self.https(server.url())

            let (_, response) = try await TLSOptionsTests.with(TLSOptions(additionalTrustAnchors: [TLSOptionsTests.certificate(TLSOptionsTests.deviceCADER)],
                                                                          trustAnchorsOnly: true))
            {
                try await HTTP.request(URLRequest(url: url))
            }
            #expect(response.statusCode == 404)
        }

        @Test func anHTTPRequestPresentsTheIdentity() async throws {
            let server = try TLSOptionsTests.hostServer(requireClientCertificate: true, behavior: .reject(status: 404))
            defer { server.cancel() }
            let url = try await Self.https(server.url())

            let (_, response) = try await TLSOptionsTests.with(TLSOptions(additionalTrustAnchors: [TLSOptionsTests.certificate(TLSOptionsTests.deviceCADER)],
                                                                          clientIdentity: TLSOptionsTests.identity(TLSOptionsTests.clientP12)))
            {
                try await HTTP.request(URLRequest(url: url))
            }
            #expect(response.statusCode == 404)
            #expect(server.clientCertificatePresented.copy())
        }

        @Test func theRegionLookupStopsAtARefusedServer() async throws {
            let server = try TLSOptionsTests.hostServer(behavior: .reject(status: 404))
            defer { server.cancel() }
            let url = try await server.url()
            let evaluator = RecordingEvaluator(refuses: true)

            try await TLSOptionsTests.with(TLSOptions(additionalTrustAnchors: [TLSOptionsTests.certificate(TLSOptionsTests.deviceCADER)],
                                                      evaluator: evaluator.evaluate))
            {
                await #expect(throws: (any Error).self) {
                    try await RegionManager.fetchRegionSettings(providedUrl: url, token: "token")
                }
            }
            #expect(evaluator.hosts.copy() == ["127.0.0.1"])
            #expect(server.requests.copy().isEmpty)
        }

        @Test func theRegionLookupUsesTheHostsOptions() async throws {
            let server = try TLSOptionsTests.hostServer(behavior: .reject(status: 404))
            defer { server.cancel() }
            let url = try await server.url()
            let evaluator = RecordingEvaluator(refuses: false)

            // The 404 reaching the lookup proves the request got past TLS to the server.
            try await TLSOptionsTests.with(TLSOptions(additionalTrustAnchors: [TLSOptionsTests.certificate(TLSOptionsTests.deviceCADER)],
                                                      evaluator: evaluator.evaluate))
            {
                await #expect(throws: LiveKitError.self) {
                    try await RegionManager.fetchRegionSettings(providedUrl: url, token: "token")
                }
            }
            #expect(evaluator.hosts.copy() == ["127.0.0.1"])
        }

        struct ServerTokenSource: EndpointTokenSource {
            let url: URL
        }

        @Test func theTokenServerRequestUsesTheHostsOptions() async throws {
            let server = try TLSOptionsTests.hostServer(behavior: .reject(status: 404))
            defer { server.cancel() }
            let source = try await ServerTokenSource(url: Self.https(server.url()))
            let evaluator = RecordingEvaluator(refuses: false)

            try await TLSOptionsTests.with(TLSOptions(additionalTrustAnchors: [TLSOptionsTests.certificate(TLSOptionsTests.deviceCADER)],
                                                      evaluator: evaluator.evaluate))
            {
                await #expect(throws: LiveKitError.self) {
                    try await source.fetch(TokenRequestOptions(roomName: "room"))
                }
            }
            #expect(evaluator.hosts.copy() == ["127.0.0.1"])
        }

        static func https(_ url: URL) throws -> URL {
            var components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            components.scheme = "https"
            return try #require(components.url)
        }
    }
}
