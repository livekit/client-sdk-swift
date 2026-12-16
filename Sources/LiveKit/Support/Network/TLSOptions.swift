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

/// TLS settings for the connections the SDK opens itself to one host: the signaling WebSocket and the SDK's HTTP
/// requests (connection validation, the Cloud region lookup, an ``EndpointTokenSource``'s token request). Register
/// them with ``LiveKitSDK/setTLSOptions(_:forHost:)``.
///
/// The options are data plus a check that can only refuse: the system always evaluates the server's certificate, and
/// ``evaluator`` runs only once that evaluation has passed. No setting turns validation off.
///
/// - A server under a private CA: put the CA in ``additionalTrustAnchors``. It is trusted alongside the system roots.
/// - Mutual TLS: set ``clientIdentity``, and ``clientCertificateChain`` when the server needs intermediates to reach
///   its anchor.
/// - Certificate pinning: check the evaluated chain in ``evaluator`` and throw to refuse it.
/// - A device on a private CA that is reached by IP or holds a long-lived certificate: set ``trustAnchorsOnly``.
///
/// Media is not affected: WebRTC secures it with DTLS.
///
/// ```swift
/// let options = TLSOptions(additionalTrustAnchors: [privateCA],
///                          clientIdentity: identity,
///                          clientCertificateChain: [intermediate]) { trust, host in
///     guard isPinned(SecTrustCopyCertificateChain(trust)) else { throw PinningError(host: host) }
/// }
/// LiveKitSDK.setTLSOptions(options, forHost: "livekit.example.com")
/// ```
@objcMembers
public final class TLSOptions: NSObject, @unchecked Sendable { // Immutable; Security types are thread-safe.
    /// Certificates trusted as anchors for this host. Added to the system roots, never replacing them, unless
    /// ``trustAnchorsOnly`` is set.
    @nonobjc public let additionalTrustAnchors: [SecCertificate]

    /// Trust ``additionalTrustAnchors`` alone, without the system roots, and evaluate the chain with the basic X.509
    /// policy instead of the TLS server policy.
    ///
    /// For devices on a private CA, such as cameras or hubs on a local network. They are reached by an IP address that
    /// was not known when their certificate was issued, and they hold long-lived certificates, so the TLS server
    /// policy refuses them even with their CA as an anchor: it requires the name dialed in the certificate and limits
    /// its validity to 825 days.
    ///
    /// The basic X.509 policy still checks the signatures, the validity dates and that the chain ends at one of
    /// ``additionalTrustAnchors``; it skips the host name match and those limits. That makes ``evaluator`` the place
    /// to confirm that the certificate belongs to the device meant: anything the CA signed passes the evaluation.
    /// It is narrower than the default in what it trusts: no public CA, only the anchors given. With no anchors,
    /// nothing is trusted.
    public let trustAnchorsOnly: Bool

    /// Presented when the server asks for a client certificate. With none, the system default applies: on macOS, the
    /// keychain's preferred identity for the URL; elsewhere, no certificate.
    public let clientIdentity: SecIdentity?

    /// The certificates after ``clientIdentity``'s own, in order, that chain it to the server's anchor. The leaf is not
    /// repeated here.
    @nonobjc public let clientCertificateChain: [SecCertificate]

    /// Runs only after the system evaluation passes, with the evaluated trust and the host dialed. It can refuse, by
    /// throwing, but never accept a certificate the system refused.
    ///
    /// It runs synchronously during the TLS handshake, on a queue the SDK owns: keep it quick and do not wait on other
    /// work from it.
    public let evaluator: (@Sendable (SecTrust, _ host: String) throws -> Void)?

    /// - Parameters:
    ///   - additionalTrustAnchors: Trusted alongside the system roots, or alone with `trustAnchorsOnly`.
    ///   - trustAnchorsOnly: Trust only `additionalTrustAnchors`, evaluated with the basic X.509 policy. See
    ///     ``trustAnchorsOnly``.
    ///   - clientIdentity: Presented when the server asks for a client certificate.
    ///   - clientCertificateChain: The intermediates after `clientIdentity`'s certificate, in order.
    ///   - evaluator: Runs after the system evaluation passes; throw to refuse the server.
    @nonobjc public init(additionalTrustAnchors: [SecCertificate] = [],
                         trustAnchorsOnly: Bool = false,
                         clientIdentity: SecIdentity? = nil,
                         clientCertificateChain: [SecCertificate] = [],
                         evaluator: (@Sendable (SecTrust, _ host: String) throws -> Void)? = nil)
    {
        self.additionalTrustAnchors = additionalTrustAnchors
        self.trustAnchorsOnly = trustAnchorsOnly
        self.clientIdentity = clientIdentity
        self.clientCertificateChain = clientCertificateChain
        self.evaluator = evaluator
    }

    // MARK: - Objective-C

    /// The options without an evaluator, for Objective-C. The arrays hold `SecCertificateRef`s; anything else in them
    /// is ignored.
    @available(swift, obsoleted: 1.0)
    public convenience init(additionalTrustAnchors: [Any],
                            trustAnchorsOnly: Bool,
                            clientIdentity: SecIdentity?,
                            clientCertificateChain: [Any])
    {
        self.init(additionalTrustAnchors: Self.certificates(additionalTrustAnchors),
                  trustAnchorsOnly: trustAnchorsOnly,
                  clientIdentity: clientIdentity,
                  clientCertificateChain: Self.certificates(clientCertificateChain),
                  evaluator: nil)
    }

    /// ``additionalTrustAnchors`` for Objective-C, as `SecCertificateRef`s.
    @available(swift, obsoleted: 1.0)
    @objc(additionalTrustAnchors) public var objCAdditionalTrustAnchors: [Any] { additionalTrustAnchors }

    /// ``clientCertificateChain`` for Objective-C, as `SecCertificateRef`s.
    @available(swift, obsoleted: 1.0)
    @objc(clientCertificateChain) public var objCClientCertificateChain: [Any] { clientCertificateChain }

    /// The certificates in an array from Objective-C, which cannot type it.
    private static func certificates(_ objects: [Any]) -> [SecCertificate] {
        objects.compactMap { object in
            let object = object as CFTypeRef
            guard CFGetTypeID(object) == SecCertificateGetTypeID() else { return nil }
            return unsafeDowncast(object, to: SecCertificate.self)
        }
    }
}

public extension LiveKitSDK {
    /// Applies `options` to the SDK's own TLS connections to `host`, and to no other host: not to a region or a
    /// redirect target elsewhere. `host` is matched without regard to case, as the server URL names it (a name or an
    /// IP address). Applies to connections opened after the call; registering again replaces the options, for example
    /// once a client certificate renews.
    ///
    /// - Parameters:
    ///   - options: The options, or `nil` to remove them.
    ///   - host: The host they apply to.
    static func setTLSOptions(_ options: TLSOptions?, forHost host: String) {
        tlsOptionsByHost.mutate { $0[TLSOptions.key(host)] = options }
    }

    /// Removes the options for `host`: its connections go back to the system's defaults.
    static func removeTLSOptions(forHost host: String) {
        setTLSOptions(nil, forHost: host)
    }

    /// The options registered for `host`, if any.
    internal static func tlsOptions(forHost host: String) -> TLSOptions? {
        tlsOptionsByHost.copy()[TLSOptions.key(host)]
    }
}

private let tlsOptionsByHost = StateSync<[String: TLSOptions]>([:])

extension TLSOptions {
    /// `host` as the registry keys it: lowercased, without IPv6 brackets or a trailing dot.
    static func key(_ host: String) -> String {
        var host = host.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.hasSuffix(".") { host.removeLast() }
        return host
    }

    /// Sets the anchors and, with ``trustAnchorsOnly``, the policy on `trust` before the system evaluates it.
    func prepare(_ trust: SecTrust) {
        if trustAnchorsOnly {
            SecTrustSetPolicies(trust, SecPolicyCreateBasicX509())
            SecTrustSetAnchorCertificates(trust, additionalTrustAnchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
        } else if !additionalTrustAnchors.isEmpty {
            SecTrustSetAnchorCertificates(trust, additionalTrustAnchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, false)
        }
    }

    /// The decision once the system has evaluated `trust`: refused if it did, else whatever ``evaluator`` says.
    func decide(_ trust: SecTrust, trusted: Bool, host: String) -> Bool {
        guard trusted else { return false }
        do {
            try evaluator?(trust, host)
            return true
        } catch {
            return false
        }
    }

    /// The whole decision, synchronously.
    func evaluate(_ trust: SecTrust, host: String) -> Bool {
        prepare(trust)
        return decide(trust, trusted: SecTrustEvaluateWithError(trust, nil), host: host)
    }

    /// The client identity with its chain, as Network.framework presents it.
    var secIdentity: sec_identity_t? {
        guard let clientIdentity else { return nil }
        return clientCertificateChain.isEmpty
            ? sec_identity_create(clientIdentity)
            : sec_identity_create_with_certificates(clientIdentity, clientCertificateChain as CFArray)
    }

    /// Applies the options to the signal connection's handshake with `host`: the trust decision in the verify block,
    /// the client identity as the local identity. Without an identity the caller keeps the default selection.
    func install(on options: sec_protocol_options_t, host: String, queue: DispatchQueue) {
        sec_protocol_options_set_verify_block(options, { [self] _, secTrust, complete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            prepare(trust)
            SecTrustEvaluateAsyncWithError(trust, queue) { [self] trust, trusted, _ in
                complete(decide(trust, trusted: trusted, host: host))
            }
        }, queue)
        if let secIdentity {
            sec_protocol_options_set_local_identity(options, secIdentity)
        }
    }

    /// The same decisions for a `URLSession` challenge, or `nil` for the system default.
    func answer(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?)? {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = space.serverTrust, evaluate(trust, host: space.host) else {
                return (.cancelAuthenticationChallenge, nil)
            }
            return (.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodClientCertificate:
            guard let clientIdentity else { return nil }
            let certificates = clientCertificateChain.isEmpty ? nil : clientCertificateChain as [Any]
            return (.useCredential, URLCredential(identity: clientIdentity, certificates: certificates, persistence: .none))
        default:
            return nil
        }
    }
}

/// Answers the SDK's HTTP challenges with the ``TLSOptions`` registered for the challenge's host, or the system
/// default. The answer is synchronous: nothing outlives the challenge.
final class TLSOptionsSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_: URLSession, task _: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void)
    {
        let answer = LiveKitSDK.tlsOptions(forHost: challenge.protectionSpace.host)?.answer(challenge)
        completionHandler(answer?.0 ?? .performDefaultHandling, answer?.1)
    }
}
