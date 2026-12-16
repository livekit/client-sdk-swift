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
import Network
import Security

extension FakeWebSocketServer {
    /// Serve TLS with `identity`; with `requireClientCertificate`, the handshake fails unless the client presents one,
    /// and ``FakeWebSocketServer/clientCertificatePresented`` records that it did. With `clientCertificateAnchor`, the
    /// client's chain must also lead to that anchor, through the intermediates the client sends. `chain` holds the
    /// intermediates the server sends after its own certificate.
    struct TLS: @unchecked Sendable { // Security types are immutable
        let identity: SecIdentity
        var chain: [SecCertificate] = []
        var requireClientCertificate = false
        var clientCertificateAnchor: SecCertificate?
    }

    static func makeParameters(tls: TLS?, clientCertificatePresented: StateSync<Bool>) -> NWParameters {
        guard let tls, let identity = tls.chain.isEmpty
            ? sec_identity_create(tls.identity)
            : sec_identity_create_with_certificates(tls.identity, tls.chain as CFArray) else { return .tcp }
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(options.securityProtocolOptions, identity)
        if tls.requireClientCertificate {
            sec_protocol_options_set_peer_authentication_required(options.securityProtocolOptions, true)
            let anchor = tls.clientCertificateAnchor
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, complete in
                var valid = true
                if let anchor {
                    let trust = sec_trust_copy_ref(trust).takeRetainedValue()
                    SecTrustSetPolicies(trust, SecPolicyCreateBasicX509())
                    SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
                    SecTrustSetAnchorCertificatesOnly(trust, true)
                    valid = SecTrustEvaluateWithError(trust, nil)
                }
                clientCertificatePresented.mutate { $0 = valid }
                complete(valid)
            }, queue)
        }
        return NWParameters(tls: options)
    }
}
