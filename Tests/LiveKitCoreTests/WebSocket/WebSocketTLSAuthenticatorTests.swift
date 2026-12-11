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

    // MARK: - Identities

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
