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

extension SecCertificate {
    /// The certificate the server presented first: `SecTrustCopyCertificateChain` from iOS 15 and macOS 12,
    /// `SecTrustGetCertificateAtIndex` before (deprecated there, but the only way on the SDK's older targets).
    static func leaf(of trust: SecTrust) -> SecCertificate? {
        if #available(iOS 15, macOS 12, macCatalyst 15, tvOS 15, visionOS 1, *) {
            return (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
        }
        guard SecTrustGetCertificateCount(trust) > 0 else { return nil }
        return SecTrustGetCertificateAtIndex(trust, 0)
    }

    /// The certificates in an array from Objective-C, which cannot type it.
    static func certificates(in objects: [Any]) -> [SecCertificate] {
        objects.compactMap { object in
            let object = object as CFTypeRef
            guard CFGetTypeID(object) == SecCertificateGetTypeID() else { return nil }
            return unsafeDowncast(object, to: SecCertificate.self)
        }
    }

    /// Whether `certificate`'s key is at least RSA 2048 or EC P-256. Other key types do not count.
    static func hasStrongKey(_ certificate: SecCertificate) -> Bool {
        guard let key = SecCertificateCopyKey(certificate),
              let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
              let type = attributes[kSecAttrKeyType] as? String,
              let bits = (attributes[kSecAttrKeySizeInBits] as? NSNumber)?.intValue else { return false }
        if type == kSecAttrKeyTypeRSA as String { return bits >= 2048 }
        if type == kSecAttrKeyTypeECSECPrimeRandom as String { return bits >= 256 }
        return false
    }

    /// `certificate`'s DER-encoded SubjectPublicKeyInfo, read from its DER (RFC 5280, section 4.1): the public API
    /// gives the key without that wrapper.
    static func subjectPublicKeyInfo(of certificate: SecCertificate) -> Data? {
        let der = SecCertificateCopyData(certificate) as Data
        var reader = DERReader(der)
        guard let certificate = reader.next(), certificate.tag == 0x30 else { return nil }
        var tbs = DERReader(certificate.contents)
        guard let tbsCertificate = tbs.next(), tbsCertificate.tag == 0x30 else { return nil }
        var fields = DERReader(tbsCertificate.contents)
        guard var field = fields.next() else { return nil }
        if field.tag == 0xA0 { // [0] version
            guard let next = fields.next() else { return nil }
            field = next
        }
        // serialNumber is `field`; then signature, issuer, validity and subject.
        for _ in 0 ..< 4 {
            guard fields.next() != nil else { return nil }
        }
        guard let info = fields.next(), info.tag == 0x30 else { return nil }
        return info.encoded
    }
}

/// Reads DER elements one after the other, with tags of a single byte.
private struct DERReader {
    struct Element {
        let tag: UInt8
        let contents: Data
        let encoded: Data
    }

    private let data: Data
    private var offset: Data.Index

    init(_ data: Data) {
        self.data = data
        offset = data.startIndex
    }

    mutating func next() -> Element? {
        let start = offset
        guard offset < data.endIndex else { return nil }
        let tag = data[offset]
        offset += 1
        guard offset < data.endIndex else { return nil }
        var length = Int(data[offset])
        offset += 1
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard (1 ... 4).contains(count), data.endIndex - offset >= count else { return nil }
            length = 0
            for _ in 0 ..< count {
                length = length << 8 | Int(data[offset])
                offset += 1
            }
        }
        guard data.endIndex - offset >= length else { return nil }
        let contents = data[offset ..< offset + length]
        offset += length
        return Element(tag: tag, contents: Data(contents), encoded: Data(data[start ..< offset]))
    }
}
