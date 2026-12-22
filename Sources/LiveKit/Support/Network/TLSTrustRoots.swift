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

/// The certificate authorities that may issue a server certificate.
@objcMembers
public final class TLSTrustRoots: NSObject, @unchecked Sendable { // Immutable; Security types are thread-safe.
    enum Storage {
        case system
        case systemPlus([SecCertificate])
        case only([SecCertificate])
    }

    @nonobjc let storage: Storage

    private init(_ storage: Storage) {
        self.storage = storage
    }

    /// The system roots. The default.
    public static let system = TLSTrustRoots(.system)

    /// The system roots and these certificates.
    @nonobjc public static func systemPlus(_ certificates: [SecCertificate]) -> TLSTrustRoots {
        TLSTrustRoots(.systemPlus(certificates))
    }

    /// These certificates and no system roots. An empty list trusts nothing.
    @nonobjc public static func only(_ certificates: [SecCertificate]) -> TLSTrustRoots {
        TLSTrustRoots(.only(certificates))
    }

    /// ``systemPlus(_:)`` for Objective-C, with `SecCertificateRef`s; anything else in the array is ignored.
    @available(swift, obsoleted: 1.0)
    @objc(systemPlusCertificates:)
    public static func systemPlus(certificates: [Any]) -> TLSTrustRoots {
        systemPlus(SecCertificate.certificates(in: certificates))
    }

    /// ``only(_:)`` for Objective-C, with `SecCertificateRef`s; anything else in the array is ignored.
    @available(swift, obsoleted: 1.0)
    @objc(onlyCertificates:)
    public static func only(certificates: [Any]) -> TLSTrustRoots {
        only(SecCertificate.certificates(in: certificates))
    }
}
