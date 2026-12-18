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
/// requests (connection validation and the Cloud region lookup). Register them with
/// ``LiveKitSDK/setTLSOptions(_:forHost:)``. An ``EndpointTokenSource`` keeps `URLSession.shared`: a token server that
/// needs its own trust takes a ``TokenSourceConfigurable`` of the app's.
///
/// Two closed choices decide whether the server is trusted: ``trustRoots``, who may issue its certificate, and
/// ``serverIdentity``, how the SDK knows the server is the one the app meant. No combination accepts any certificate
/// from a CA for any host, and ``evaluator`` can only refuse.
///
/// ```swift
/// // A private CA with compliant certificates, dialed by IP address:
/// TLSOptions(trustRoots: .systemPlus([ca]), serverIdentity: .name("hub-17.local"))
/// // A paired device, or a development server, with a long-lived certificate:
/// TLSOptions(trustRoots: .only([vendorCA]), serverIdentity: .publicKey([pinFromPairing]))
/// // Mutual TLS with a public certificate:
/// TLSOptions(clientIdentity: TLSClientIdentity(identity: identity, chain: [intermediate]))
/// ```
///
/// Media is not affected: WebRTC secures it with DTLS.
@objcMembers
public final class TLSOptions: NSObject, @unchecked Sendable { // Immutable; SecTrust is not Sendable-annotated.
    /// The certificate authorities that may issue the server certificate.
    public let trustRoots: TLSTrustRoots

    /// How the SDK decides that the server is the one the app meant.
    public let serverIdentity: TLSServerIdentity

    /// Presented, with its chain, when the server asks for a client certificate. With none, the system default
    /// applies: on macOS, the keychain's preferred identity for the URL; elsewhere, no certificate.
    public let clientIdentity: TLSClientIdentity?

    /// Runs only after the SDK's evaluation passes, with the evaluated trust and the URL host. It can refuse, by
    /// throwing, but never accept a certificate the SDK refused.
    ///
    /// It runs synchronously during the TLS handshake, on a queue the SDK owns: keep it quick and do not wait on other
    /// work from it.
    @nonobjc public let evaluator: (@Sendable (SecTrust, _ host: String) throws -> Void)?

    /// - Parameters:
    ///   - trustRoots: Who may issue the server certificate.
    ///   - serverIdentity: How the server is recognized.
    ///   - clientIdentity: Presented, with its chain, when the server asks for a client certificate.
    ///   - evaluator: Runs after the SDK's evaluation passes; throw to refuse the server.
    @nonobjc public init(trustRoots: TLSTrustRoots = .system,
                         serverIdentity: TLSServerIdentity = .hostName,
                         clientIdentity: TLSClientIdentity? = nil,
                         evaluator: (@Sendable (SecTrust, _ host: String) throws -> Void)? = nil)
    {
        self.trustRoots = trustRoots
        self.serverIdentity = serverIdentity
        self.clientIdentity = clientIdentity
        self.evaluator = evaluator
    }

    // MARK: - Objective-C

    /// The options without a client certificate or an evaluator, for Objective-C.
    @available(swift, obsoleted: 1.0)
    public convenience init(trustRoots: TLSTrustRoots, serverIdentity: TLSServerIdentity) {
        self.init(trustRoots: trustRoots, serverIdentity: serverIdentity, clientIdentity: nil, evaluator: nil)
    }

    /// The options without an evaluator, for Objective-C.
    @available(swift, obsoleted: 1.0)
    public convenience init(trustRoots: TLSTrustRoots, serverIdentity: TLSServerIdentity, clientIdentity: TLSClientIdentity?) {
        self.init(trustRoots: trustRoots, serverIdentity: serverIdentity, clientIdentity: clientIdentity, evaluator: nil)
    }

    /// The options with an evaluator, for Objective-C. `evaluator` runs as ``evaluator`` does, and returns `NO` to
    /// refuse the server.
    @available(swift, obsoleted: 1.0)
    public convenience init(trustRoots: TLSTrustRoots, serverIdentity: TLSServerIdentity, clientIdentity: TLSClientIdentity?,
                            evaluator: @escaping @Sendable (SecTrust, _ host: String) -> Bool)
    {
        self.init(trustRoots: trustRoots, serverIdentity: serverIdentity, clientIdentity: clientIdentity,
                  evaluator: { trust, host in
                      guard evaluator(trust, host) else { throw RefusedByEvaluator() }
                  })
    }

    /// ``evaluator`` for Objective-C, as a block that returns `NO` where the Swift closure throws.
    @available(swift, obsoleted: 1.0)
    @objc(evaluator)
    public var objCEvaluator: (@Sendable (SecTrust, _ host: String) -> Bool)? {
        guard let evaluator else { return nil }
        return { trust, host in (try? evaluator(trust, host)) != nil }
    }

    private struct RefusedByEvaluator: Error {}
}

public extension LiveKitSDK {
    /// Applies `options` to the SDK's own TLS connections to `host`, and to no other host: not to a region or a
    /// redirect target elsewhere. `host` is matched without regard to case, as the server URL names it (a name or an
    /// IP address). Applies to connections opened after the call: one opened before it, prepared or kept alive, is not
    /// used again. Registering again replaces the options, for example once a client certificate renews.
    ///
    /// - Parameters:
    ///   - options: The options, or `nil` to remove them.
    ///   - host: The host they apply to.
    static func setTLSOptions(_ options: TLSOptions?, forHost host: String) {
        let key = TLSOptions.key(host)
        tlsOptionsByHost.mutate { $0[key] = options }
        // A prepared or kept-alive connection would carry on under the decision of its handshake.
        WebSocket.discardPrepared(forHostKey: key)
        HTTP.closeConnections()
    }

    /// Removes the options for `host`: its connections go back to the system's defaults.
    static func removeTLSOptions(forHost host: String) {
        setTLSOptions(nil, forHost: host)
    }

    /// The options registered for `host`, if any.
    @nonobjc internal static func tlsOptions(forHost host: String) -> TLSOptions? {
        tlsOptionsByHost.copy()[TLSOptions.key(host)]
    }
}

private let tlsOptionsByHost = StateSync<[String: TLSOptions]>([:])

// MARK: - The trust decision

@nonobjc extension TLSOptions {
    /// `host` as the registry keys it: lowercased, without IPv6 brackets or a trailing dot.
    static func key(_ host: String) -> String {
        var host = host.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.hasSuffix(".") { host.removeLast() }
        return host
    }

    /// `host` as a certificate names it: a scoped IPv6 address without its interface zone (`fe80::1%en0` is
    /// `fe80::1`). The zone routes the socket; a certificate's IP address never carries one.
    static func certificateName(_ host: String) -> String {
        guard host.contains(":"), let zone = host.firstIndex(of: "%") else { return host }
        return String(host[..<zone])
    }

    /// Sets the anchors and the policy on `trust` before the system evaluates it. The policy always names the server:
    /// a trust handed over without a host name would otherwise accept a certificate for any name. Whether the system
    /// may download a missing intermediate stays as the trust had it: replacing the policy would reset it, and the
    /// basic X.509 policy of a pin would turn it off.
    func prepare(_ trust: SecTrust, host: String) {
        var fetchAllowed: DarwinBoolean = true
        SecTrustGetNetworkFetchAllowed(trust, &fetchAllowed)
        defer { SecTrustSetNetworkFetchAllowed(trust, fetchAllowed.boolValue) }

        switch trustRoots.storage {
        case .system:
            break
        case let .systemPlus(anchors):
            SecTrustSetAnchorCertificates(trust, anchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, false)
        case let .only(anchors):
            SecTrustSetAnchorCertificates(trust, anchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
        }
        switch serverIdentity.storage {
        case .hostName:
            SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, Self.certificateName(host) as CFString))
        case let .name(name):
            SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, name as CFString))
        case .publicKey:
            SecTrustSetPolicies(trust, SecPolicyCreateBasicX509())
        }
    }

    /// The decision once the system has evaluated `trust`: refused if it did, then the pins, then ``evaluator``.
    func decide(_ trust: SecTrust, trusted: Bool, host: String) -> Bool {
        guard trusted else { return false }
        if case let .publicKey(pins) = serverIdentity.storage {
            guard let leaf = SecCertificate.leaf(of: trust),
                  let pin = TLSPublicKeyPin(certificate: leaf),
                  pins.contains(pin),
                  SecCertificate.hasStrongKey(leaf) else { return false }
        }
        do {
            try evaluator?(trust, host)
            return true
        } catch {
            return false
        }
    }

    /// The whole decision, synchronously.
    func isTrusted(_ trust: SecTrust, host: String) -> Bool {
        prepare(trust, host: host)
        return decide(trust, trusted: SecTrustEvaluateWithError(trust, nil), host: host)
    }

    /// Applies the options to the signal connection's handshake with `host`: the server name, the trust decision in
    /// the verify block, the client identity as the local identity. Without an identity the caller keeps the default
    /// selection.
    func install(on options: sec_protocol_options_t, host: String, queue: DispatchQueue) {
        if case let .name(name) = serverIdentity.storage {
            sec_protocol_options_set_tls_server_name(options, name)
        }
        sec_protocol_options_set_verify_block(options, { [self] _, secTrust, complete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            prepare(trust, host: host)
            SecTrustEvaluateAsyncWithError(trust, queue) { [self] trust, trusted, _ in
                complete(decide(trust, trusted: trusted, host: host))
            }
        }, queue)
        if let secIdentity = clientIdentity?.secIdentity {
            sec_protocol_options_set_local_identity(options, secIdentity)
        }
    }

    /// The same decisions for a `URLSession` challenge, or `nil` for the system default.
    func answer(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?)? {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = space.serverTrust, isTrusted(trust, host: space.host) else {
                return (.cancelAuthenticationChallenge, nil)
            }
            return (.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodClientCertificate:
            guard let clientIdentity else { return nil }
            return (.useCredential, clientIdentity.credential)
        default:
            return nil
        }
    }
}

/// Answers the SDK's HTTP challenges with the ``TLSOptions`` registered for the challenge's host, or the system
/// default. The answer is synchronous: nothing outlives the challenge.
final class TLSOptionsSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    /// The tasks whose server the options refused, which the session then fails as cancelled. Kept by the task, and
    /// not by the host of its request: a redirect takes the task to another host, and the options can change before
    /// the task fails.
    private static let refused = StateSync<Set<ObjectIdentifier>>([])

    /// Whether the options refused the server of `task`, which has failed: true once.
    static func takeRefusal(of task: URLSessionTask) -> Bool {
        refused.mutate { $0.remove(ObjectIdentifier(task)) != nil }
    }

    func urlSession(_: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void)
    {
        let answer = LiveKitSDK.tlsOptions(forHost: challenge.protectionSpace.host)?.answer(challenge)
        if answer?.0 == .cancelAuthenticationChallenge {
            Self.refused.mutate { _ = $0.insert(ObjectIdentifier(task)) }
        }
        completionHandler(answer?.0 ?? .performDefaultHandling, answer?.1)
    }
}
