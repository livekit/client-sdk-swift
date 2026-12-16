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
import Testing

extension TLSOptionsTests {
    /// A private test CA (P-256) and its servers (password "livekit"), made with openssl:
    /// - `host`: for 127.0.0.1 and localhost, with the server EKU. Its validity starts in June 2019, before Apple's
    ///   825-day limit, so the TLS server policy accepts it for a century under the CA as an added anchor.
    /// - `device`: for `device.local` and 10.42.0.1 only, valid from December 2026 for a century, as a camera's
    ///   certificate might be. The TLS server policy refuses it at 127.0.0.1 on both counts.
    /// - `otherCA`: an unrelated CA.
    static let deviceCADER = "MIIBiDCCAS6gAwIBAgIUFSRQDvsfkt2Yj1gZjP2UPLFmXw0wCgYIKoZIzj0EAwIwITEfMB0GA1UEAwwWTGl2ZUtpdCBUZXN0IERldmljZSBDQTAgFw0xOTA2MDEwMDAwMDBaGA8yMTI2MTIzMTAwMDAwMFowITEfMB0GA1UEAwwWTGl2ZUtpdCBUZXN0IERldmljZSBDQTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABM2AsEfdKor+L1bkglBqCoE7u319B90eh1g54g4Gn4F4oLpGpeMUaoFfWEpv8EDEKykKPVuEea8ZrF2eWBAn+R2jQjBAMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMB0GA1UdDgQWBBS54EVuYk8HREuZqnJfr6d0GNUV/DAKBggqhkjOPQQDAgNIADBFAiEAi+RdQnAYJOIw2j/4OXugVTc7/PcO8aiTpDUpVE3onusCIGibp/tuUjBPnJX6WBAZSbMDz1xNFjDUDtoimdR5KNvx"
    static let otherCADER = "MIIBhTCCASygAwIBAgIUCKYr7lYEflyQie3QdAVPTxbo7kcwCgYIKoZIzj0EAwIwIDEeMBwGA1UEAwwVTGl2ZUtpdCBUZXN0IE90aGVyIENBMCAXDTE5MDYwMTAwMDAwMFoYDzIxMjYxMjMxMDAwMDAwWjAgMR4wHAYDVQQDDBVMaXZlS2l0IFRlc3QgT3RoZXIgQ0EwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAT3hYIFoH5oZPR2/UhUGdlFxtRSWsmmAjs/tTBn74FP+49X5FnNFHRhR51j2H6tO9imVVjiipfZa5ONrZjD7rdVo0IwQDAPBgNVHRMBAf8EBTADAQH/MA4GA1UdDwEB/wQEAwIBBjAdBgNVHQ4EFgQUW+jioa0VFDbkiQcz1VdNRbwdZwswCgYIKoZIzj0EAwIDRwAwRAIgHzQBNg2GDeoXmqUBtlta1ExaMvc10+klgyAf1QrNv28CIHy2tFt+YP79OSJdP08Ig6g8UTS6mbrIVvWgXrDv5HKW"
    static let deviceP12 = "MIIDugIBAzCCA3gGCSqGSIb3DQEHAaCCA2kEggNlMIIDYTCCAlcGCSqGSIb3DQEHBqCCAkgwggJEAgEAMIICPQYJKoZIhvcNAQcBMBwGCiqGSIb3DQEMAQMwDgQIK99DuBZ4jWsCAggAgIICEDTzzQYveAUBBb7Mj+rnnGHvblPoGTcjUMyXbVSbHBO8Dnx8BNfJ/bfxiPSAAKpRcZVIDw360bOVjNrvgS9uh8cUyT8OASB5zKXvAlb5lyo+g9WX9XL2lmTvOP9znTduxb7MDNsD7xp/X65SVVGLnXvMpt/qwHu7ZfWRj1r8Z1ivF51UbXSk4733HJ1wGSJ+NvU/K7REY0CG8ypg01yhGpGcnGK/sKJTV6pee7wk0IVFyyG1nwA2s8l8PldpsMD+xeptDWRMq4owp/53xjdhkRWBbQEF4sGdRHr89pt7wjC/8b5jq48HCe7Qs0nFEm0NRLJQFnh2DH4GlCpPJ6+szOVIRkMeSJ96FtB9IEUyA1342lq8b41q3pGGjCNHmGyTGORVfam6K8s7jWajxKuaJ77ALF0xZ6vGsh9JKbsInAywc3tDGoCtywTw2QA6FnVKEkemFdHmqsoadMfgNpIBi0LKuaRYzAeJ+QvigjqKtbTby+HRhf5ZVS0mfxrdtXf/SExAaVhum8F6LH68dI5KmOKVGlSfo5+T3PHPNUhcifTHkyMhhQ8CSZVLAyw0KyBkZEo1LfRGWJD709ail9waHrJqVYHRtN7DSE0IXl4xyRNFzkyUWazddZ5/h9xDBw9iebD1PLwjx52H2siG2RmUcbk1atkFXwqASUEDR13z55bN8RuBXDUeFlgtf3MOCH4T9TCCAQIGCSqGSIb3DQEHAaCB9ASB8TCB7jCB6wYLKoZIhvcNAQwKAQKggbQwgbEwHAYKKoZIhvcNAQwBAzAOBAj7MHW+zCnRigICCAAEgZActFMYqlggxR39mDoa6BOJ4SwYoF4OTPWCxzZbvwATzU1oefyEOXEA84I12DItzHcxny8gemyKR8IywInr6KrAetGtVxtu+mU26M1w9XiUlh9PvcAy4XHkrIrbmz0a94wlRUNnZdgcIn3IwoBspJMvHwAU62+xS3k10PJfmDceESx4Y0p+lX5cGHyT9sHJEAoxJTAjBgkqhkiG9w0BCRUxFgQUSbthEYOs3Ux/8nIC5kxg/KJPNsswOTAhMAkGBSsOAwIaBQAEFId2mywcKRJ6n5rebnuKzF6T0LnpBBDAQdWvZGSEpyxywt2g8X0kAgIIAA=="
    static let hostP12 = "MIIDwgIBAzCCA4AGCSqGSIb3DQEHAaCCA3EEggNtMIIDaTCCAl8GCSqGSIb3DQEHBqCCAlAwggJMAgEAMIICRQYJKoZIhvcNAQcBMBwGCiqGSIb3DQEMAQMwDgQIP4Vgsb/RD74CAggAgIICGNjBZ58tqoPuv1sRTO/UeHwdXF5grtAy9YL9up/tkl9fj4/HvGJZL3XG1wTLPnTmQH1m0YWeOU/RzxroNj3hQCYhVFjWk6hUVTg+L+E3/TG6J+bmMXYWGuNjUdsKIYbzhHRZUra3gcAPJBJzcq9EkrOyhy5MkW8WlfrO409Kaf64DhK+py7mg+NvQc3i90oLAEBFUhsPeMN5Y58rBJTbQCldpncmyIslIAbBEDSZsh6bsuJqTKcpbDtQCsgi835ilbyvEpWaIy/nkVfJVdBi9wl7Unwu3D5MY27DLXALc9IpXrwXDi/YCuBjRs+7XpJvIwTrLY9kcHnvE3hxICzs3OAuNhGy/Tl3IwGUyStLdbUbajwiAfgUk9ARqWZKnH4iphF+icWoSgKSe9DBOoYXbObDeKziOn1BHV3L0XSB5jKg4SGVdWhpynSHIqCGJvHfLGcdj9MLSL0we7IPb0AgbcCspD7E9AdEMcy83q8MklB6NKIupQMLSGEnZvLQpx5GmL9zN3xeGON780dff8Vb/ZnkV/I8FbhFWA99r1f6ZhMrzvxc9Z0bgE+HYGHikrfHbK6Kt5dRup8teM8xT60l2eY4BAcC6zCODK4NpFb58tR0LGLUpDgkPU59wJIAsqi3cKlHPPjMYCcDdQ998x/dj8oqihhe7u7Pk9P4gTIhRVQw+Nksa4D+mvX4+2cxQ+9IjjqnB1SS7uR2MIIBAgYJKoZIhvcNAQcBoIH0BIHxMIHuMIHrBgsqhkiG9w0BDAoBAqCBtDCBsTAcBgoqhkiG9w0BDAEDMA4ECHV6sqepzM5yAgIIAASBkLeDnWMkDw6c4l+g8+lgGjohFzlv4ZJSGRnJV1BVzS/yOk8vUuIhuUrcr7xpbdQL0ae3hyZFSvP2YFUWdPyEJVmTe/+UZfS8njby+tT7+QRPq9PtjEUSsdGA3G0UVbk04pYzIwDATU3y1HLAprHI/3uQ0Rbpmst0uEcKgudIM/czOLhMuzWt/VC3Al/TY6aIKzElMCMGCSqGSIb3DQEJFTEWBBTXFnvnnuEijIM/LzQGB+9+gJ1I8zA5MCEwCQYFKw4DAhoFAAQUVSwl7SX4VfDRPtEowuiF/YbWkf0EEKGQvni+uKq3Z7eqPx6AyKkCAggA"

    /// A client certificate signed by an intermediate, which a root signs (P-256, password "livekit"); the P12 holds
    /// only the leaf and its key.
    static let chainedClientP12 = "MIIDkgIBAzCCA1AGCSqGSIb3DQEHAaCCA0EEggM9MIIDOTCCAi8GCSqGSIb3DQEHBqCCAiAwggIcAgEAMIICFQYJKoZIhvcNAQcBMBwGCiqGSIb3DQEMAQYwDgQIU67F6r/S2mQCAggAgIIB6OSWiUP74QpG6c3M6PT4PUtHC+bzUKWFAgOcTfdWTmx7wejtsKOh0qdMqMTRl3ak0m0EL5SsIGmSDq3WdiuT5Q2DpVdn7H7kYtF9266PFqVfSlYcSRupe0ers2bMK1ct3Xm2AngvV9j23JcwBddNIPovgolyg4nGjqDnKnptiv3oEYFodgaJD4JhEUEMxpDvrX53220pJrgHk3nRMq9Pte7kW157hHvSffpzwfUtY7TuKV+Csn7gRXJPFrK4RPKzMGjNdyAgDgV7uz+c0VhPm/72P4aLoRjiNyVDk5FFkt/307MpqJQSyZATvexZHV436bVQH+1LJ3Sv++p0i1oM4nUH2aCHDzBp4hiBp2EwYOhhX2mVgC+nTFIohhCWhBYx/poqg/JxknLNsXhVTb2i9me4asEIaLcH1rvy3YygHjExM3cAT+BgYJIL9EmOTyIGHCDTgrQ1W9NU97Ol2WK161N8jXgipqNwygVJ7sDSf9BJgR7Z2IDjonwXWK29XaVu85q8hbRz6ksMq05a6hLy00IulRHEKonYXzyc0yGLGjD5FpaNS52uU6QSkfCRR+SAawJkAXy52H5xd7Ey9SVWr28DTgOEPiL9boLqVE09zsO0YH6amWeFyXI9iR5DA1rKN3vogpeDkXGNMIIBAgYJKoZIhvcNAQcBoIH0BIHxMIHuMIHrBgsqhkiG9w0BDAoBAqCBtDCBsTAcBgoqhkiG9w0BDAEDMA4ECBvnKISAf5gyAgIIAASBkLahwnzi6HBqzR7AuPVXIJId/9FRecNaD7KrVZtpjtcVqyljEZZGjLfemcOzFAuN9eXV+ftm0MPDkx7okSRmIAZqR5EX4y5V7UgBZCIPGrMIOI4tkzJ79CYbQkD7mdxdgbGDe4lqB3nUYA9ezCX+OydLPc76FGoONpjnfFpMRtvITYC+frSw2D+IupWJXAonMTElMCMGCSqGSIb3DQEJFTEWBBRU+Mb0wNd3wM5Co2W/akx7wSKp0TA5MCEwCQYFKw4DAhoFAAQU3+n3ukMOtW9Phdl9jMOyVUkREG4EELmshoIcjwBj0DD3tPcBXoICAggA"
    static let clientIntermediateDER = "MIIBeDCCAR6gAwIBAgIUUWaIhlRUKuvk72bwm9fLJb5d1OQwCgYIKoZIzj0EAwIwIzEhMB8GA1UEAwwYTGl2ZUtpdCBUZXN0IENsaWVudCBSb290MCAXDTI2MTIxMjA2NDExN1oYDzIxMjYxMTE4MDY0MTE3WjArMSkwJwYDVQQDDCBMaXZlS2l0IFRlc3QgQ2xpZW50IEludGVybWVkaWF0ZTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABNoB6QcN2H5gbL1lXAmr8mTjv1RUJtBmv+OgtInhnBF7X8efc3CXroA2xZFBt2UGxVd+3BuAvD4eppXGYo6xhRWjJjAkMBIGA1UdEwEB/wQIMAYBAf8CAQAwDgYDVR0PAQH/BAQDAgEGMAoGCCqGSM49BAMCA0gAMEUCICfK3zSFFDBZpHbjKB5siPxYEOB/GOK4Mlgrlm5iWotoAiEA4XMSqzjG4ArDryt5Do8yjrdg+ZpL3xoqGllAMKIUPB0="
    static let clientRootDER = "MIIBizCCATKgAwIBAgIUD7HeTVtjFzlPeC/61RJfIpMGKu0wCgYIKoZIzj0EAwIwIzEhMB8GA1UEAwwYTGl2ZUtpdCBUZXN0IENsaWVudCBSb290MCAXDTI2MTIxMjA2NDExN1oYDzIxMjYxMTE4MDY0MTE3WjAjMSEwHwYDVQQDDBhMaXZlS2l0IFRlc3QgQ2xpZW50IFJvb3QwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAATxqO+/N9XHPK0uwUIaITBVWH/8dlDBc37gvgPhUtLdDT4ihh0cHMw9aXtf6AhaVGTPaH38+B92fV1onmQnOfKyo0IwQDAdBgNVHQ4EFgQUlyTRIIIjTx0cljU8ELEcDPJ/p18wDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAQYwCgYIKoZIzj0EAwIDRwAwRAIgFBz9LEoHOZ0rvmUqTDMGxNDAnksXA9kdbObxuAKfAksCIAbWDC/pxZyvht/farKXX7NwDrUn9FyVsxyGGJLSY9Km"

    static func certificate(_ base64: String) throws -> SecCertificate {
        let data = try #require(Data(base64Encoded: base64))
        return try #require(SecCertificateCreateWithData(nil, data as CFData))
    }

    /// A self-signed P-256 client identity, password "livekit".
    static let clientP12 = "MIIDcgIBAzCCAzAGCSqGSIb3DQEHAaCCAyEEggMdMIIDGTCCAg8GCSqGSIb3DQEHBqCCAgAwggH8AgEAMIIB9QYJKoZIhvcNAQcBMBwGCiqGSIb3DQEMAQMwDgQIpEuNpTCJLvYCAggAgIIByHYCZ2BTbP1JChYaJH2mtUwlpczwcgZCnxR1iZEPY8GcKyKBmkVODPHVkBmsPay84MxWriDSzGQsE9mqROvVtYEmwvy5X6/wkVb6zt8FfAfw8xXfQx87pV41mGHUDScLNhVgChxvXMHslqfbIgylRE8nMViMW0GMFYGQxy16cmTjOHX5h5WnerWHPbWL7R5pUQksaS/dAlP7ifpibi0ZSLmw7Uv7fMc8tmmLM1e5itjacjaKnNns02CSPRQz7URMJdy2XZCcc8PBgFtr16ViplBcsCeJ/Fc6YUuqPA7X8Ij9JG+9cbylaeWORG/CWPuuzHS8tLbhcVdIqqMk3NWsBHdCBJCD8qszT5pUeT23GMfIwfjU02N9JVMxjFthNfdflyeSmcfUKkFvIW3rlKZ/x8DokpYTPTjaKlF+bFmkbxoeYqHdkchuNUORUGInIeNiIZoXWU4CYz54j6SRZPQcsAZXL9axqaQeV1fOQ84+toJf7Q3Ht1n4ShNyUStxb8XzQXkwqZiw7z33PciesISP5r7SPOPWcOowgYJvjSAWbbNvb9xeo06p42fNQgWp3oIl3NcgVU5BC6PhwpbZT5ijmgHQkQ18+zGmRTCCAQIGCSqGSIb3DQEHAaCB9ASB8TCB7jCB6wYLKoZIhvcNAQwKAQKggbQwgbEwHAYKKoZIhvcNAQwBAzAOBAiRQ1F8oXuBywICCAAEgZCwIm0mekdnBu3Nm6yVPQlwWdFveClt0qUSJFJGU92EzJFTgrRUVeFPD549YUZcS5JL0QYUuxo8XRVC1T9HLSXNheKBhF3y0Yu4kOsFPg/V/HQ/eRmtbi9n7aUarhNTJ+s5OVLtNXq7sIo/HMPiOJGqK7wA1VhOh8f45CV8JdWYp82rchsGUkUpeRuVsVnE90sxJTAjBgkqhkiG9w0BCRUxFgQUg5zSe1VN20viRuQmJfSIp+jXuYIwOTAhMAkGBSsOAwIaBQAEFBplpGUp8P3cMiTlAbvW/REYZ3e+BBBCQo/CPCmcuPb+mCsqnam7AgIIAA=="

    static func identity(_ base64: String) throws -> SecIdentity {
        let data = try #require(Data(base64Encoded: base64))
        var options: [String: Any] = [kSecImportExportPassphrase as String: "livekit"]
        #if os(macOS)
        // Keep the test identities out of the login keychain.
        if #available(macOS 15, *) { options[kSecImportToMemoryOnly as String] = true }
        #endif
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        try #require(status == errSecSuccess, "SecPKCS12Import: \(status)")
        let first = try #require((items as? [[String: Any]])?.first)
        let identity = try #require(first[kSecImportItemIdentity as String])
        return identity as! SecIdentity // swiftlint:disable:this force_cast
    }
}
