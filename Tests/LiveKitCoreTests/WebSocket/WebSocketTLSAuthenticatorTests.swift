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

/// The signaling socket asks a TLSAuthenticator to trust the server and for a client identity, so an app that pins
/// its own CA or uses mutual TLS can connect. Both servers here present a self-signed certificate, which system trust
/// rejects.
@Suite(.serialized)
struct WebSocketTLSAuthenticatorTests {
    final class RecordingAuthenticator: TLSAuthenticator, @unchecked Sendable {
        let trusts: Bool
        let identity: TLSClientIdentity?
        let trustHosts = StateSync<[String]>([])
        let identityHosts = StateSync<[String]>([])

        init(trusts: Bool, identity: TLSClientIdentity? = nil) {
            self.trusts = trusts
            self.identity = identity
        }

        func evaluate(serverTrust _: SecTrust, host: String) async -> Bool {
            trustHosts.mutate { $0.append(host) }
            return trusts
        }

        func clientIdentity(host: String) async -> TLSClientIdentity? {
            identityHosts.mutate { $0.append(host) }
            return identity
        }
    }

    @Test func withoutAnAuthenticatorASelfSignedServerIsRejected() async throws {
        LiveKitSDK.setTLSAuthenticator(nil)
        let server = try FakeWebSocketServer(.idle, tls: .init(identity: Self.identity(Self.serverP12)))
        defer { server.cancel() }
        let url = try await server.url()

        await #expect(throws: LiveKitError.self) {
            try await LiveKit.WebSocket(url: url, headers: [], timeoutInterval: 5)
        }
    }

    @Test func theAuthenticatorDecidesServerTrust() async throws {
        let authenticator = RecordingAuthenticator(trusts: true)
        LiveKitSDK.setTLSAuthenticator(authenticator)
        defer { LiveKitSDK.setTLSAuthenticator(nil) }
        let server = try FakeWebSocketServer(.idle, tls: .init(identity: Self.identity(Self.serverP12)))
        defer { server.cancel() }
        let url = try await server.url()

        let socket = try await LiveKit.WebSocket(url: url, headers: [], timeoutInterval: 5)
        socket.close()

        #expect(authenticator.trustHosts.copy() == ["127.0.0.1"])
    }

    @Test func aServerTheAuthenticatorDistrustsIsRejected() async throws {
        let authenticator = RecordingAuthenticator(trusts: false)
        LiveKitSDK.setTLSAuthenticator(authenticator)
        defer { LiveKitSDK.setTLSAuthenticator(nil) }
        let server = try FakeWebSocketServer(.idle, tls: .init(identity: Self.identity(Self.serverP12)))
        defer { server.cancel() }
        let url = try await server.url()

        await #expect(throws: LiveKitError.self) {
            try await LiveKit.WebSocket(url: url, headers: [], timeoutInterval: 5)
        }
        #expect(authenticator.trustHosts.copy() == ["127.0.0.1"])
    }

    @Test func theAuthenticatorsIdentityAnswersAClientCertificateRequest() async throws {
        let authenticator = try RecordingAuthenticator(trusts: true, identity: TLSClientIdentity(identity: Self.identity(Self.clientP12)))
        LiveKitSDK.setTLSAuthenticator(authenticator)
        defer { LiveKitSDK.setTLSAuthenticator(nil) }
        let server = try FakeWebSocketServer(
            .idle,
            tls: .init(identity: Self.identity(Self.serverP12), requireClientCertificate: true),
        )
        defer { server.cancel() }
        let url = try await server.url()

        let socket = try await LiveKit.WebSocket(url: url, headers: [], timeoutInterval: 5)
        socket.close()

        #expect(server.clientCertificatePresented.copy())
        // Network.framework may ask more than once in one handshake.
        let asked = authenticator.identityHosts.copy()
        #expect(!asked.isEmpty && asked.allSatisfy { $0 == "127.0.0.1" })
    }

    /// The client certificate is signed by an intermediate the server does not hold: the authenticator's
    /// `certificates` must carry it for the chain to reach the server's anchor.
    @Test func theAuthenticatorsIntermediatesCompleteTheClientChain() async throws {
        let client = try TLSClientIdentity(identity: Self.identity(Self.chainedClientP12),
                                           certificates: [Self.certificate(Self.clientIntermediateDER)])
        LiveKitSDK.setTLSAuthenticator(RecordingAuthenticator(trusts: true, identity: client))
        defer { LiveKitSDK.setTLSAuthenticator(nil) }
        let server = try FakeWebSocketServer(.idle, tls: Self.chainCheckingTLS())
        defer { server.cancel() }

        let socket = try await LiveKit.WebSocket(url: server.url(), headers: [], timeoutInterval: 5)
        socket.close()

        #expect(server.clientCertificatePresented.copy())
    }

    /// The same certificate without its intermediate does not chain, so the server's check is a real one.
    @Test func aClientChainMissingItsIntermediateIsRefused() async throws {
        let client = try TLSClientIdentity(identity: Self.identity(Self.chainedClientP12))
        LiveKitSDK.setTLSAuthenticator(RecordingAuthenticator(trusts: true, identity: client))
        defer { LiveKitSDK.setTLSAuthenticator(nil) }
        let server = try FakeWebSocketServer(.idle, tls: Self.chainCheckingTLS())
        defer { server.cancel() }
        let url = try await server.url()

        await #expect(throws: (any Error).self) {
            try await LiveKit.WebSocket(url: url, headers: [], timeoutInterval: 5)
        }
        #expect(!server.clientCertificatePresented.copy())
    }

    static func chainCheckingTLS() throws -> FakeWebSocketServer.TLS {
        try .init(identity: identity(serverP12), requireClientCertificate: true,
                  clientCertificateAnchor: certificate(clientRootDER))
    }

    /// Suspends every trust decision until its task is cancelled, and says whether it was.
    final class SuspendingAuthenticator: TLSAuthenticator, @unchecked Sendable {
        let started = AsyncCompleter<Void>(label: "SuspendingAuthenticator.started", defaultTimeout: 5)
        let cancelled = StateSync(false)
        private let waiting = StateSync<CheckedContinuation<Void, Never>?>(nil)

        func evaluate(serverTrust _: SecTrust, host _: String) async -> Bool {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    waiting.mutate { $0 = continuation }
                    started.resume(returning: ())
                }
            } onCancel: {
                cancelled.mutate { $0 = true }
                waiting.mutate { continuation in
                    continuation?.resume()
                    continuation = nil
                }
            }
            return false
        }

        func clientIdentity(host _: String) async -> TLSClientIdentity? { nil }
    }

    /// A handshake abandoned mid-evaluation (the socket's timeout here) cancels the evaluation, and nothing keeps
    /// the authenticator once the app clears it.
    @Test func anAbandonedHandshakeCancelsItsEvaluationAndReleasesTheAuthenticator() async throws {
        let server = try FakeWebSocketServer(.idle, tls: .init(identity: Self.identity(Self.serverP12)))
        defer { server.cancel() }
        let url = try await server.url()
        weak var released: SuspendingAuthenticator?
        do {
            let authenticator = SuspendingAuthenticator()
            released = authenticator
            LiveKitSDK.setTLSAuthenticator(authenticator)
            await #expect(throws: (any Error).self) {
                try await LiveKit.WebSocket(url: url, headers: [], timeoutInterval: 0.2)
            }
            try await authenticator.started.wait()
            LiveKitSDK.setTLSAuthenticator(nil)
            for _ in 0 ..< 100 where !authenticator.cancelled.copy() {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            #expect(authenticator.cancelled.copy())
        }
        for _ in 0 ..< 100 where released != nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(released == nil)
    }

    // MARK: - The SDK's own HTTP requests

    /// A server the authenticator distrusts never receives the request, or the token it carries.
    @Test func anHTTPRequestToADistrustedServerIsRefused() async throws {
        let authenticator = RecordingAuthenticator(trusts: false)
        LiveKitSDK.setTLSAuthenticator(authenticator)
        defer { LiveKitSDK.setTLSAuthenticator(nil) }
        let server = try FakeWebSocketServer(.reject(status: 404), tls: .init(identity: Self.identity(Self.serverP12)))
        defer { server.cancel() }
        let url = try await Self.https(server.url())

        await #expect(throws: (any Error).self) {
            try await HTTP.request(URLRequest(url: url))
        }
        #expect(authenticator.trustHosts.copy() == ["127.0.0.1"])
        #expect(server.requests.copy().isEmpty)
    }

    @Test func theRegionLookupStopsAtADistrustedServer() async throws {
        let authenticator = RecordingAuthenticator(trusts: false)
        LiveKitSDK.setTLSAuthenticator(authenticator)
        defer { LiveKitSDK.setTLSAuthenticator(nil) }
        let server = try FakeWebSocketServer(.reject(status: 404), tls: .init(identity: Self.identity(Self.serverP12)))
        defer { server.cancel() }
        let url = try await server.url()

        await #expect(throws: (any Error).self) {
            try await RegionManager.fetchRegionSettings(providedUrl: url, token: "token")
        }
        #expect(authenticator.trustHosts.copy() == ["127.0.0.1"])
        #expect(server.requests.copy().isEmpty)
    }

    /// A server the authenticator never sees must not receive these requests' tokens either.
    @Test func theValidationRequestAsksTheAuthenticator() async throws {
        let authenticator = RecordingAuthenticator(trusts: true)
        LiveKitSDK.setTLSAuthenticator(authenticator)
        defer { LiveKitSDK.setTLSAuthenticator(nil) }
        let server = try FakeWebSocketServer(.reject(status: 404), tls: .init(identity: Self.identity(Self.serverP12)))
        defer { server.cancel() }
        let url = try await Self.https(server.url())

        let (_, response) = try await HTTP.request(URLRequest(url: url))

        #expect(response.statusCode == 404)
        #expect(authenticator.trustHosts.copy() == ["127.0.0.1"])
    }

    @Test func theRegionLookupAsksTheAuthenticator() async throws {
        let authenticator = RecordingAuthenticator(trusts: true)
        LiveKitSDK.setTLSAuthenticator(authenticator)
        defer { LiveKitSDK.setTLSAuthenticator(nil) }
        let server = try FakeWebSocketServer(.reject(status: 404), tls: .init(identity: Self.identity(Self.serverP12)))
        defer { server.cancel() }
        let url = try await server.url()

        // The 404 reaching the lookup proves the request got past TLS to the server.
        await #expect(throws: LiveKitError.self) {
            try await RegionManager.fetchRegionSettings(providedUrl: url, token: "token")
        }
        #expect(authenticator.trustHosts.copy() == ["127.0.0.1"])
    }

    struct ServerTokenSource: EndpointTokenSource {
        let url: URL
    }

    @Test func theTokenServerRequestAsksTheAuthenticator() async throws {
        let authenticator = RecordingAuthenticator(trusts: true)
        LiveKitSDK.setTLSAuthenticator(authenticator)
        defer { LiveKitSDK.setTLSAuthenticator(nil) }
        let server = try FakeWebSocketServer(.reject(status: 404), tls: .init(identity: Self.identity(Self.serverP12)))
        defer { server.cancel() }
        let source = try await ServerTokenSource(url: Self.https(server.url()))

        await #expect(throws: LiveKitError.self) {
            try await source.fetch(TokenRequestOptions(roomName: "room"))
        }
        #expect(authenticator.trustHosts.copy() == ["127.0.0.1"])
    }

    static func https(_ url: URL) throws -> URL {
        var components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        components.scheme = "https"
        return try #require(components.url)
    }

    // MARK: - Identities

    /// A client certificate signed by an intermediate, which a root signs (P-256, password "livekit"); the P12 holds
    /// only the leaf and its key.
    static let chainedClientP12 = "MIIDkgIBAzCCA1AGCSqGSIb3DQEHAaCCA0EEggM9MIIDOTCCAi8GCSqGSIb3DQEHBqCCAiAwggIcAgEAMIICFQYJKoZIhvcNAQcBMBwGCiqGSIb3DQEMAQYwDgQIU67F6r/S2mQCAggAgIIB6OSWiUP74QpG6c3M6PT4PUtHC+bzUKWFAgOcTfdWTmx7wejtsKOh0qdMqMTRl3ak0m0EL5SsIGmSDq3WdiuT5Q2DpVdn7H7kYtF9266PFqVfSlYcSRupe0ers2bMK1ct3Xm2AngvV9j23JcwBddNIPovgolyg4nGjqDnKnptiv3oEYFodgaJD4JhEUEMxpDvrX53220pJrgHk3nRMq9Pte7kW157hHvSffpzwfUtY7TuKV+Csn7gRXJPFrK4RPKzMGjNdyAgDgV7uz+c0VhPm/72P4aLoRjiNyVDk5FFkt/307MpqJQSyZATvexZHV436bVQH+1LJ3Sv++p0i1oM4nUH2aCHDzBp4hiBp2EwYOhhX2mVgC+nTFIohhCWhBYx/poqg/JxknLNsXhVTb2i9me4asEIaLcH1rvy3YygHjExM3cAT+BgYJIL9EmOTyIGHCDTgrQ1W9NU97Ol2WK161N8jXgipqNwygVJ7sDSf9BJgR7Z2IDjonwXWK29XaVu85q8hbRz6ksMq05a6hLy00IulRHEKonYXzyc0yGLGjD5FpaNS52uU6QSkfCRR+SAawJkAXy52H5xd7Ey9SVWr28DTgOEPiL9boLqVE09zsO0YH6amWeFyXI9iR5DA1rKN3vogpeDkXGNMIIBAgYJKoZIhvcNAQcBoIH0BIHxMIHuMIHrBgsqhkiG9w0BDAoBAqCBtDCBsTAcBgoqhkiG9w0BDAEDMA4ECBvnKISAf5gyAgIIAASBkLahwnzi6HBqzR7AuPVXIJId/9FRecNaD7KrVZtpjtcVqyljEZZGjLfemcOzFAuN9eXV+ftm0MPDkx7okSRmIAZqR5EX4y5V7UgBZCIPGrMIOI4tkzJ79CYbQkD7mdxdgbGDe4lqB3nUYA9ezCX+OydLPc76FGoONpjnfFpMRtvITYC+frSw2D+IupWJXAonMTElMCMGCSqGSIb3DQEJFTEWBBRU+Mb0wNd3wM5Co2W/akx7wSKp0TA5MCEwCQYFKw4DAhoFAAQU3+n3ukMOtW9Phdl9jMOyVUkREG4EELmshoIcjwBj0DD3tPcBXoICAggA"
    static let clientIntermediateDER = "MIIBeDCCAR6gAwIBAgIUUWaIhlRUKuvk72bwm9fLJb5d1OQwCgYIKoZIzj0EAwIwIzEhMB8GA1UEAwwYTGl2ZUtpdCBUZXN0IENsaWVudCBSb290MCAXDTI2MTIxMjA2NDExN1oYDzIxMjYxMTE4MDY0MTE3WjArMSkwJwYDVQQDDCBMaXZlS2l0IFRlc3QgQ2xpZW50IEludGVybWVkaWF0ZTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABNoB6QcN2H5gbL1lXAmr8mTjv1RUJtBmv+OgtInhnBF7X8efc3CXroA2xZFBt2UGxVd+3BuAvD4eppXGYo6xhRWjJjAkMBIGA1UdEwEB/wQIMAYBAf8CAQAwDgYDVR0PAQH/BAQDAgEGMAoGCCqGSM49BAMCA0gAMEUCICfK3zSFFDBZpHbjKB5siPxYEOB/GOK4Mlgrlm5iWotoAiEA4XMSqzjG4ArDryt5Do8yjrdg+ZpL3xoqGllAMKIUPB0="
    static let clientRootDER = "MIIBizCCATKgAwIBAgIUD7HeTVtjFzlPeC/61RJfIpMGKu0wCgYIKoZIzj0EAwIwIzEhMB8GA1UEAwwYTGl2ZUtpdCBUZXN0IENsaWVudCBSb290MCAXDTI2MTIxMjA2NDExN1oYDzIxMjYxMTE4MDY0MTE3WjAjMSEwHwYDVQQDDBhMaXZlS2l0IFRlc3QgQ2xpZW50IFJvb3QwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAATxqO+/N9XHPK0uwUIaITBVWH/8dlDBc37gvgPhUtLdDT4ihh0cHMw9aXtf6AhaVGTPaH38+B92fV1onmQnOfKyo0IwQDAdBgNVHQ4EFgQUlyTRIIIjTx0cljU8ELEcDPJ/p18wDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAQYwCgYIKoZIzj0EAwIDRwAwRAIgFBz9LEoHOZ0rvmUqTDMGxNDAnksXA9kdbObxuAKfAksCIAbWDC/pxZyvht/farKXX7NwDrUn9FyVsxyGGJLSY9Km"

    static func certificate(_ base64: String) throws -> SecCertificate {
        let data = try #require(Data(base64Encoded: base64))
        return try #require(SecCertificateCreateWithData(nil, data as CFData))
    }

    /// Self-signed P-256 identities for 127.0.0.1 and a test client, password "livekit".
    static let serverP12 = "MIIDegIBAzCCAzgGCSqGSIb3DQEHAaCCAykEggMlMIIDITCCAhcGCSqGSIb3DQEHBqCCAggwggIEAgEAMIIB/QYJKoZIhvcNAQcBMBwGCiqGSIb3DQEMAQMwDgQIyTTdy/aGkzcCAggAgIIB0EOIgBYpV/Z3f6zh/BY5fLbWqozRsl0qu9gzlcjIQJGNPB+EyuFejcJDwxfaO8A2VC9ALzru5lbwMHL4kdK/u2XlshWpZbd6Sq9jubPOejNmX9O0QyeOycdq/5Lm/lzHv/aMBYELuxhvhFrJUxnvXGxKy/LQbkM35eL4nGQZVs80c3ozk8m+G9C+JEQ1ALF6Mtfwq9aifTOqePhEeHbRPbmxx+KYvR5wPtn5zLBtDRUqnctk0VRDGY83LkTSBDEfbyhyyYSzd8r6RF6UqqBAr66Z+2FVCRDCfAYDTTg0oJjroe5YJXq290ubGBJJ7Z+dbfjlHGgpcgGrx7SNRKXGJkMlCBI1Upm5L5NzRa1QjSsFWCKY/wGVtFjWgHNkZAF/sj91A1QDjAau+/pmjIkR8/K1NwkxWKruIk6AQp60MtI9BMdS9LsSlukzu9DQGFEGXk1wLhr53UswS2UskrlGvu9pvQxnRk1+WqZjyiCJjOvPfdfF7TFK8UoFgV48Nqe9qNd9kxamRr0PvI1L9P7V/ycSz4i2p5BOns4dTKMuYCpdLcaemLubOW3arBaz7rd7/cvY5UFeGRT7VVWVgMiIMLiga2jiP+5GacZDMEFo4VH2MIIBAgYJKoZIhvcNAQcBoIH0BIHxMIHuMIHrBgsqhkiG9w0BDAoBAqCBtDCBsTAcBgoqhkiG9w0BDAEDMA4ECOaxCbiI5+cPAgIIAASBkMbBPVCAhxszPX2nqjnorp08yY/oCijfKgkW2dibmL5mHwE7qH3GahPkf7X/WMl/11Ho3t7jZysowB0DB8pgRO1MSiehyvO5drPetUTgZtdvNgQp7bZ9Y87EO3nzCNadgDvKX3vq9bMk8Kp0GhTkqmjUgHbArh4EHi2wgI1LDMX6pyx/5IsR/kDSb7fvHaKU+TElMCMGCSqGSIb3DQEJFTEWBBQgjjUsbMIuyl0ququRkM5aEjRsyTA5MCEwCQYFKw4DAhoFAAQUdW14nsqXvflkCVrAHsyYW3m4QcsEEO9xnlMvxOrZ2dBB0TSUfyQCAggA"
    static let clientP12 = "MIIDcgIBAzCCAzAGCSqGSIb3DQEHAaCCAyEEggMdMIIDGTCCAg8GCSqGSIb3DQEHBqCCAgAwggH8AgEAMIIB9QYJKoZIhvcNAQcBMBwGCiqGSIb3DQEMAQMwDgQIpEuNpTCJLvYCAggAgIIByHYCZ2BTbP1JChYaJH2mtUwlpczwcgZCnxR1iZEPY8GcKyKBmkVODPHVkBmsPay84MxWriDSzGQsE9mqROvVtYEmwvy5X6/wkVb6zt8FfAfw8xXfQx87pV41mGHUDScLNhVgChxvXMHslqfbIgylRE8nMViMW0GMFYGQxy16cmTjOHX5h5WnerWHPbWL7R5pUQksaS/dAlP7ifpibi0ZSLmw7Uv7fMc8tmmLM1e5itjacjaKnNns02CSPRQz7URMJdy2XZCcc8PBgFtr16ViplBcsCeJ/Fc6YUuqPA7X8Ij9JG+9cbylaeWORG/CWPuuzHS8tLbhcVdIqqMk3NWsBHdCBJCD8qszT5pUeT23GMfIwfjU02N9JVMxjFthNfdflyeSmcfUKkFvIW3rlKZ/x8DokpYTPTjaKlF+bFmkbxoeYqHdkchuNUORUGInIeNiIZoXWU4CYz54j6SRZPQcsAZXL9axqaQeV1fOQ84+toJf7Q3Ht1n4ShNyUStxb8XzQXkwqZiw7z33PciesISP5r7SPOPWcOowgYJvjSAWbbNvb9xeo06p42fNQgWp3oIl3NcgVU5BC6PhwpbZT5ijmgHQkQ18+zGmRTCCAQIGCSqGSIb3DQEHAaCB9ASB8TCB7jCB6wYLKoZIhvcNAQwKAQKggbQwgbEwHAYKKoZIhvcNAQwBAzAOBAiRQ1F8oXuBywICCAAEgZCwIm0mekdnBu3Nm6yVPQlwWdFveClt0qUSJFJGU92EzJFTgrRUVeFPD549YUZcS5JL0QYUuxo8XRVC1T9HLSXNheKBhF3y0Yu4kOsFPg/V/HQ/eRmtbi9n7aUarhNTJ+s5OVLtNXq7sIo/HMPiOJGqK7wA1VhOh8f45CV8JdWYp82rchsGUkUpeRuVsVnE90sxJTAjBgkqhkiG9w0BCRUxFgQUg5zSe1VN20viRuQmJfSIp+jXuYIwOTAhMAkGBSsOAwIaBQAEFBplpGUp8P3cMiTlAbvW/REYZ3e+BBBCQo/CPCmcuPb+mCsqnam7AgIIAA=="

    static func identity(_ base64: String) throws -> SecIdentity {
        let data = try #require(Data(base64Encoded: base64))
        var options: [String: Any] = [kSecImportExportPassphrase as String: "livekit"]
        #if os(macOS)
        // Keep the test identities out of the login keychain.
        if #available(macOS 15, *) { options[kSecImportToMemoryOnly as String] = true }
        #endif
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        try #require(status == errSecSuccess, "SecPKCS12Import: \(status)")
        let first = try #require((items as? [[String: Any]])?.first)
        let identity = try #require(first[kSecImportItemIdentity as String])
        return identity as! SecIdentity // swiftlint:disable:this force_cast
    }
}
