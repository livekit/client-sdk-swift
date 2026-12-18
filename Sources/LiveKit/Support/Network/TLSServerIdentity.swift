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

internal import CryptoKit
import Foundation
import Security

/// How the SDK decides that the server is the one the app meant.
@objcMembers
public final class TLSServerIdentity: NSObject, Sendable {
    enum Storage {
        case hostName
        case name(String)
        case publicKey([TLSPublicKeyPin])
    }

    @nonobjc let storage: Storage

    private init(_ storage: Storage) {
        self.storage = storage
    }

    /// The URL host, under the standard TLS server rules. The default.
    public static let hostName = TLSServerIdentity(.hostName)

    /// `name` in place of the URL host, under the standard TLS server rules: the certificate must be valid for it. For
    /// a server dialed by IP address whose certificate names it.
    ///
    /// The signal connection also sends `name` as the TLS server name (SNI). The SDK's HTTP requests check the
    /// certificate against `name` but send the URL host as SNI: URLSession cannot change it.
    ///
    /// - Important: Take `name` from what the app knows about the server it means to reach, such as pairing, never
    ///   from the certificate under test: otherwise any server with a certificate from the same CA passes.
    @objc(name:)
    public static func name(_ name: String) -> TLSServerIdentity {
        TLSServerIdentity(.name(name))
    }

    /// The server's certificate holds one of these keys. An empty list matches nothing.
    ///
    /// The SDK evaluates the chain against ``TLSOptions/trustRoots`` with the basic X.509 policy (signatures, CA
    /// constraints, validity dates), then requires the leaf's key to be in `pins` and at least RSA 2048 or EC P-256.
    /// The host name, the `serverAuth` usage and Apple's 825-day limit on server certificates are not checked: they
    /// bind a name to a key, and a pin names the key itself. For devices with long-lived certificates that are reached
    /// by IP address, and for development servers.
    ///
    /// Only the leaf is pinned: a pin of a CA's key matches nothing. A pinned key has no revocation: it is trusted
    /// until its certificate expires or the app removes the pin.
    ///
    /// - Important: Take the pins from what the app knows about the server it means to reach, such as pairing, never
    ///   from the certificate under test.
    @objc(publicKeyPins:)
    public static func publicKey(_ pins: [TLSPublicKeyPin]) -> TLSServerIdentity {
        TLSServerIdentity(.publicKey(pins))
    }
}

/// The SHA-256 of a certificate's DER-encoded SubjectPublicKeyInfo: the value of `sha256/…` in OkHttp's
/// `CertificatePinner`, `SPKI-SHA256-BASE64` in `NSPinnedDomains`, `<pin digest="SHA-256">` on Android and `sha256//…`
/// in curl. `openssl x509 -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64`
/// prints it in base64.
@objcMembers
public final class TLSPublicKeyPin: NSObject, Sendable {
    /// The 32-byte digest.
    public let sha256: Data

    /// - Parameter sha256: The 32-byte digest; `nil` for any other length.
    public init?(sha256: Data) {
        guard sha256.count == SHA256.byteCount else { return nil }
        self.sha256 = sha256
    }

    /// - Parameter base64: The digest in base64, as OkHttp and `NSPinnedDomains` write it, without a `sha256/` prefix.
    public convenience init?(base64: String) {
        guard let sha256 = Data(base64Encoded: base64) else { return nil }
        self.init(sha256: sha256)
    }

    /// The pin of `certificate`'s key; `nil` when its DER cannot be read.
    public convenience init?(certificate: SecCertificate) {
        guard let info = SecCertificate.subjectPublicKeyInfo(of: certificate) else { return nil }
        self.init(sha256: Data(SHA256.hash(data: info)))
    }

    override public func isEqual(_ object: Any?) -> Bool {
        (object as? TLSPublicKeyPin)?.sha256 == sha256
    }

    override public var hash: Int { sha256.hashValue }
}
