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
import Security

/// A client certificate for mutual TLS: the identity, and the certificates that chain it to the server's anchor.
@objcMembers
public final class TLSClientIdentity: NSObject, @unchecked Sendable { // Immutable; SecIdentity is not Sendable-annotated.
    /// The certificate and its private key.
    public let identity: SecIdentity

    /// The certificates after ``identity``'s own, in order, that chain it to the server's anchor. The leaf is not
    /// repeated here.
    @nonobjc public let chain: [SecCertificate]

    /// - Parameters:
    ///   - identity: The certificate and its private key.
    ///   - chain: The intermediates after `identity`'s certificate, in order.
    @nonobjc public init(identity: SecIdentity, chain: [SecCertificate] = []) {
        self.identity = identity
        self.chain = chain
    }

    /// The identity with its chain, as Network.framework presents it.
    @nonobjc var secIdentity: sec_identity_t? {
        chain.isEmpty ? sec_identity_create(identity) : sec_identity_create_with_certificates(identity, chain as CFArray)
    }

    /// The identity with its chain, as `URLSession` presents it.
    @nonobjc var credential: URLCredential {
        URLCredential(identity: identity, certificates: chain.isEmpty ? nil : chain as [Any], persistence: .none)
    }

    // MARK: - Objective-C

    /// For Objective-C. `chain` holds `SecCertificateRef`s; anything else in it is ignored.
    @available(swift, obsoleted: 1.0)
    public convenience init(identity: SecIdentity, chain: [Any]) {
        self.init(identity: identity, chain: SecCertificate.certificates(in: chain))
    }

    /// ``chain`` for Objective-C, as `SecCertificateRef`s.
    @available(swift, obsoleted: 1.0)
    @objc(chain) public var objCChain: [Any] { chain }
}
