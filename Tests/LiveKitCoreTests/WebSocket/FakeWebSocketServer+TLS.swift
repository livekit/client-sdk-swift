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
    /// and ``FakeWebSocketServer/clientCertificatePresented`` records that it did.
    struct TLS: @unchecked Sendable { // SecIdentity is immutable
        let identity: SecIdentity
        var requireClientCertificate = false
    }

    static func makeParameters(tls: TLS?, clientCertificatePresented: StateSync<Bool>) -> NWParameters {
        guard let tls, let identity = sec_identity_create(tls.identity) else { return .tcp }
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(options.securityProtocolOptions, identity)
        if tls.requireClientCertificate {
            sec_protocol_options_set_peer_authentication_required(options.securityProtocolOptions, true)
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, _, complete in
                clientCertificatePresented.mutate { $0 = true }
                complete(true)
            }, queue)
        }
        return NWParameters(tls: options)
    }
}
