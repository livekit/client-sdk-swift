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
import Network
import Security

/// Decides TLS for the connections the SDK opens itself: the signaling WebSocket and its HTTP requests (region
/// lookup, connection validation). Set one with ``LiveKitSDK/setTLSAuthenticator(_:)`` to pin a private CA or to
/// present a client certificate (mutual TLS). Without one, the system trust store decides and no client certificate is
/// sent (on macOS, the keychain's preferred identity for the URL is).
///
/// Media is not affected: WebRTC secures it with DTLS.
///
/// ```swift
/// struct PinnedCA: TLSAuthenticator {
///     let anchor: SecCertificate
///
///     func evaluate(serverTrust: SecTrust, host: String) async -> Bool {
///         SecTrustSetPolicies(serverTrust, SecPolicyCreateSSL(true, host as CFString))
///         SecTrustSetAnchorCertificates(serverTrust, [anchor] as CFArray)
///         SecTrustSetAnchorCertificatesOnly(serverTrust, true)
///         return SecTrustEvaluateWithError(serverTrust, nil)
///     }
///
///     func clientIdentity(host: String) async -> TLSClientIdentity? { nil }
/// }
///
/// LiveKitSDK.setTLSAuthenticator(PinnedCA(anchor: myCA))
/// ```
public protocol TLSAuthenticator: Sendable {
    /// Whether to trust `serverTrust`, presented by `host`. Replaces system evaluation entirely: call
    /// `SecTrustEvaluateWithError` yourself for hosts that should keep it.
    ///
    /// - Warning: On the signal connection `serverTrust` may carry no hostname. Set an SSL policy for `host`
    ///   (`SecTrustSetPolicies(serverTrust, SecPolicyCreateSSL(true, host as CFString))`) before evaluating, or a
    ///   valid certificate for any name passes.
    func evaluate(serverTrust: SecTrust, host: String) async -> Bool

    /// The identity to present when `host` asks for a client certificate, or `nil` to present none.
    func clientIdentity(host: String) async -> TLSClientIdentity?
}

/// A client certificate's identity and the certificates that chain it to the server's CA, the leaf excluded.
public struct TLSClientIdentity: @unchecked Sendable { // Security types are immutable and thread-safe.
    /// The private key and the leaf certificate presented to the server.
    public let identity: SecIdentity
    /// The intermediates after the leaf, in order; the leaf itself is not repeated here.
    public let certificates: [SecCertificate]

    /// - Parameters:
    ///   - identity: The private key and leaf certificate.
    ///   - certificates: The intermediates after the leaf, in order.
    public init(identity: SecIdentity, certificates: [SecCertificate] = []) {
        self.identity = identity
        self.certificates = certificates
    }
}

public extension LiveKitSDK {
    /// Set before connecting; `nil` restores system trust. Applies to connections opened after the call.
    static func setTLSAuthenticator(_ authenticator: (any TLSAuthenticator)?) {
        tlsAuthenticatorState.mutate { $0 = authenticator }
    }

    internal static var tlsAuthenticator: (any TLSAuthenticator)? {
        tlsAuthenticatorState.copy()
    }
}

private let tlsAuthenticatorState = StateSync<(any TLSAuthenticator)?>(nil)

extension TLSAuthenticator {
    /// Routes the handshake's trust decision and client-certificate request for `host` to this authenticator.
    func install(on options: sec_protocol_options_t, host: String, queue: DispatchQueue) {
        sec_protocol_options_set_verify_block(options, { _, trust, complete in
            let handshake = Unchecked((trust: sec_trust_copy_ref(trust).takeRetainedValue(), complete: complete))
            Task { handshake.value.complete(await self.evaluate(serverTrust: handshake.value.trust, host: host)) }
        }, queue)
        sec_protocol_options_set_challenge_block(options, { _, complete in
            let complete = Unchecked(complete)
            Task {
                let client = await self.clientIdentity(host: host)
                complete.value(client.flatMap { client in
                    client.certificates.isEmpty
                        ? sec_identity_create(client.identity)
                        : sec_identity_create_with_certificates(client.identity, client.certificates as CFArray)
                })
            }
        }, queue)
    }

    /// The same decisions for a `URLSession` challenge.
    func handle(_ challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = space.serverTrust, await evaluate(serverTrust: trust, host: space.host) else {
                return (.cancelAuthenticationChallenge, nil)
            }
            return (.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodClientCertificate:
            guard let client = await clientIdentity(host: space.host) else {
                return (.performDefaultHandling, nil)
            }
            let certificates = client.certificates.isEmpty ? nil : client.certificates as [Any]
            return (.useCredential, URLCredential(identity: client.identity, certificates: certificates, persistence: .forSession))
        default:
            return (.performDefaultHandling, nil)
        }
    }
}

/// Answers the SDK's HTTP challenges with the ``TLSAuthenticator`` set at the time, or the system default.
final class TLSAuthenticatorSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_: URLSession, task _: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?)
    {
        guard let authenticator = LiveKitSDK.tlsAuthenticator else { return (.performDefaultHandling, nil) }
        return await authenticator.handle(challenge)
    }
}

/// Network.framework hands its handshake callbacks a trust and a completion block that it calls from one queue; they
/// cross into the authenticator's `Task` once and are used once.
private struct Unchecked<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
