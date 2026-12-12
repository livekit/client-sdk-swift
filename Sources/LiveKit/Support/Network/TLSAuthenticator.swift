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

/// Decides TLS for the connections the SDK opens itself: the signaling WebSocket and its HTTP requests (connection
/// validation, the Cloud region lookup, an ``EndpointTokenSource``'s token request). Set one with ``LiveKitSDK/setTLSAuthenticator(_:)`` to pin a private CA or to
/// present a client certificate (mutual TLS). Without one, the system trust store decides and no client certificate is
/// sent (on macOS, the keychain's preferred identity for the URL is).
///
/// An authenticator takes over both decisions, even one written only to pin certificates: on macOS the keychain's
/// preferred identity is no longer looked up, so an app that relies on it returns that identity from
/// ``clientIdentity(host:)`` itself.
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

    /// The identity to present when `host` asks for a client certificate, or `nil` to present none: `nil` never falls
    /// back to the keychain's preferred identity.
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
    /// Routes the handshake's trust decision and client-certificate request for `host` to this authenticator. Their
    /// tasks belong to `handshakes`: once it ends they are cancelled, and an unanswered decision is answered no.
    /// The blocks reach the authenticator only through `handshakes`, which lets it go when it ends: Network.framework
    /// may keep the blocks after the connection is gone.
    func install(on options: sec_protocol_options_t, host: String, queue: DispatchQueue, handshakes: TLSHandshakes) {
        handshakes.adopt(self)
        sec_protocol_options_set_verify_block(options, { _, trust, complete in
            let trust = Unchecked(sec_trust_copy_ref(trust).takeRetainedValue())
            let complete = AnswerOnce(complete)
            handshakes.run(abandon: { complete(false) }) { authenticator in
                await complete(authenticator.evaluate(serverTrust: trust.value, host: host))
            }
        }, queue)
        sec_protocol_options_set_challenge_block(options, { _, complete in
            let complete = AnswerOnce(complete)
            handshakes.run(abandon: { complete(nil) }) { authenticator in
                let client = await authenticator.clientIdentity(host: host)
                complete(client.flatMap { client in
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

/// The authenticator's tasks for one connection's handshake. The connection ends them when it no longer needs them:
/// handshake done, failed, timed out or abandoned. Ending cancels each task still running, answers its handshake
/// callback with a refusal, and lets the authenticator go; a task asked for after the end is not started at all.
final class TLSHandshakes: Sendable {
    private struct Pending {
        let task: AnyTaskCancellable
        let abandon: @Sendable () -> Void
    }

    private struct State {
        var authenticator: (any TLSAuthenticator)?
        var pending: [UUID: Pending] = [:]
    }

    private let state = StateSync(State())

    func adopt(_ authenticator: any TLSAuthenticator) {
        state.mutate { $0.authenticator = authenticator }
    }

    func run(abandon: @escaping @Sendable () -> Void, _ work: @escaping @Sendable (any TLSAuthenticator) async -> Void) {
        let id = UUID()
        let started = state.mutate { state -> Bool in
            guard let authenticator = state.authenticator else { return false }
            state.pending[id] = Pending(task: AnyTaskCancellable(Task { [state = self.state] in
                await work(authenticator)
                state.mutate { $0.pending[id] = nil }
            }), abandon: abandon)
            return true
        }
        if !started { abandon() }
    }

    func end() {
        let pending = state.mutate { state in
            state.authenticator = nil
            defer { state.pending = [:] }
            return Array(state.pending.values)
        }
        for entry in pending {
            entry.task.cancel()
            entry.abandon()
        }
    }
}

/// A handshake callback's completion block, called once: by the authenticator's answer or by the connection's end,
/// whichever comes first.
private final class AnswerOnce<Answer>: @unchecked Sendable { // Network.framework's blocks may be called from any thread.
    private let complete: StateSync<((Answer) -> Void)?>

    init(_ complete: @escaping (Answer) -> Void) {
        self.complete = StateSync(complete)
    }

    func callAsFunction(_ answer: Answer) {
        let complete = complete.mutate { complete in
            defer { complete = nil }
            return complete
        }
        complete?(answer)
    }
}

/// Network.framework hands its verify block a trust that crosses into the authenticator's task once.
private struct Unchecked<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
