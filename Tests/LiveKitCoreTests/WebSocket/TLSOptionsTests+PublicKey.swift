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
    /// `.publicKey` pins the leaf's key: the chain is evaluated against the trust roots with the basic X.509 policy,
    /// then the leaf's key must be pinned and strong enough. Nested, so it runs serialized with the other TLS tests.
    struct PublicKeyPins {
        /// The device's own CA alone, and the device's pin.
        static func deviceOptions(pins: [String] = [devicePin], roots: String = rootCADER) throws -> TLSOptions {
            try TLSOptions(trustRoots: .only([certificate(roots)]),
                           serverIdentity: .publicKey(pins.map(pin)))
        }

        /// What a handshake with `leaf`, dialed at 127.0.0.1, decides; and whether the chain alone passed.
        static func decide(_ options: TLSOptions, leaf p12: String) throws -> (trusted: Bool, chainPassed: Bool) {
            func trust() throws -> SecTrust {
                var trust: SecTrust?
                let policy = SecPolicyCreateSSL(true, "127.0.0.1" as CFString)
                try #require(SecTrustCreateWithCertificates(leaf(p12), policy, &trust) == errSecSuccess)
                return try #require(trust)
            }
            let evaluated = try trust()
            options.prepare(evaluated, host: "127.0.0.1")
            return try (options.isTrusted(trust(), host: "127.0.0.1"), SecTrustEvaluateWithError(evaluated, nil))
        }

        @Test func thePinIsTheSPKISHA256ThatOpenSSLPrints() throws {
            #expect(try TLSPublicKeyPin(certificate: leaf(deviceP12)) == pin(devicePin))
            #expect(try TLSPublicKeyPin(certificate: leaf(cameraP12)) == pin(cameraPin))
            #expect(try TLSPublicKeyPin(certificate: certificate(rootCADER)) == pin(rootCAPin))
            #expect(TLSPublicKeyPin(sha256: Data(count: 31)) == nil)
            #expect(TLSPublicKeyPin(base64: "not base64") == nil)
        }

        /// A decade-long device certificate dialed by IP: the TLS server policy refuses it, the pin trusts it.
        @Test func aPinnedDeviceDialedByIPIsTrusted() async throws {
            let server = try TLSOptionsTests.server(deviceP12)
            defer { server.cancel() }
            let evaluator = RecordingEvaluator(refuses: false)

            try await with(TLSOptions(trustRoots: .only([certificate(rootCADER)]),
                                      serverIdentity: .publicKey([pin(devicePin)]), evaluator: evaluator.evaluate))
            {
                try await connect(server)
            }
            #expect(evaluator.hosts.copy() == ["127.0.0.1"])
        }

        @Test func aWrongPinIsRefused() async throws {
            let server = try TLSOptionsTests.server(deviceP12)
            defer { server.cancel() }

            try await with(Self.deviceOptions(pins: [cameraPin])) {
                await #expect(throws: LiveKitError.self) { try await connect(server) }
            }
            #expect(try !Self.decide(Self.deviceOptions(pins: [cameraPin]), leaf: deviceP12).trusted)
        }

        @Test func anotherDeviceFromTheSameCAIsRefused() async throws {
            let server = try TLSOptionsTests.server(device2P12)
            defer { server.cancel() }

            try await with(Self.deviceOptions()) {
                await #expect(throws: LiveKitError.self) { try await connect(server) }
            }
            let decision = try Self.decide(Self.deviceOptions(), leaf: device2P12)
            #expect(decision.chainPassed && !decision.trusted)
        }

        /// A customer's client certificate carrying the device's name, from the same CA.
        @Test func aClientCertificateWithTheDevicesNameIsRefused() throws {
            let decision = try Self.decide(Self.deviceOptions(), leaf: phoneP12)
            #expect(decision.chainPassed && !decision.trusted)
        }

        @Test func anExpiredCertificateWithThePinnedKeyIsRefused() throws {
            #expect(try !Self.decide(Self.deviceOptions(), leaf: expiredP12).chainPassed)
            #expect(try !Self.decide(Self.deviceOptions(), leaf: expiredP12).trusted)
        }

        @Test func thePinnedKeyUnderAnotherCAIsRefused() throws {
            #expect(try !Self.decide(Self.deviceOptions(), leaf: othercaP12).trusted)
        }

        /// The basic X.509 policy accepts an RSA 1024 key: the SDK refuses it even when pinned.
        @Test func aWeakPinnedKeyIsRefused() throws {
            let weakPin = try #require(TLSPublicKeyPin(certificate: leaf(weakP12)))
            let options = try TLSOptions(trustRoots: .only([certificate(rootCADER)]), serverIdentity: .publicKey([weakPin]))
            let decision = try Self.decide(options, leaf: weakP12)
            #expect(decision.chainPassed && !decision.trusted)
        }

        /// Only the leaf is pinned: the CA's key matches nothing.
        @Test func aPinOfTheCAMatchesNothing() throws {
            let decision = try Self.decide(Self.deviceOptions(pins: [rootCAPin]), leaf: deviceP12)
            #expect(decision.chainPassed && !decision.trusted)
        }

        @Test func anEmptyPinSetMatchesNothing() throws {
            #expect(try !Self.decide(Self.deviceOptions(pins: []), leaf: deviceP12).trusted)
        }

        @Test func theEvaluatorCanStillRefuseAPinnedServer() async throws {
            let server = try TLSOptionsTests.server(deviceP12)
            defer { server.cancel() }
            let evaluator = RecordingEvaluator(refuses: true)

            try await with(TLSOptions(trustRoots: .only([certificate(rootCADER)]),
                                      serverIdentity: .publicKey([pin(devicePin)]), evaluator: evaluator.evaluate))
            {
                await #expect(throws: LiveKitError.self) { try await connect(server) }
            }
            #expect(evaluator.hosts.copy() == ["127.0.0.1"])
        }

        /// A camera as shipped: an RSA 4096 leaf signed with SHA-512 under a factory intermediate, valid twelve years,
        /// dialed by IP, trusted under the root alone with its pin, and presented a client certificate.
        @Test func aShippedCameraDialedByIPIsTrusted() async throws {
            let server = try TLSOptionsTests.server(cameraP12, chain: [certificate(factoryDER)], requireClientCertificate: true)
            defer { server.cancel() }

            try await with(TLSOptions(trustRoots: .only([certificate(rootCADER)]),
                                      serverIdentity: .publicKey([pin(cameraPin)]),
                                      clientIdentity: clientIdentity(clientP12)))
            {
                try await connect(server)
            }
            #expect(server.clientCertificatePresented.copy())
        }

        @Test func theShippedCameraUnderAnotherRootIsRefused() async throws {
            let server = try TLSOptionsTests.server(cameraP12, chain: [certificate(factoryDER)])
            defer { server.cancel() }

            try await with(TLSOptions(trustRoots: .only([certificate(otherCADER)]),
                                      serverIdentity: .publicKey([pin(cameraPin)])))
            {
                await #expect(throws: LiveKitError.self) { try await connect(server) }
            }
        }
    }
}
