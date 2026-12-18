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

@import XCTest;
@import Security;
@import LiveKit;

// TLSOptions, its trust roots, server identities, pins, client identity and evaluator, and their registration are
// reachable from Objective-C.
@interface TLSOptionsObjCTests : XCTestCase
@end

@implementation TLSOptionsObjCTests

- (void)testOptionsForAHost {
    NSData *der = [[NSData alloc] initWithBase64EncodedString:@"MIIBhDCCASqgAwIBAgIUHJjFXmJrVSgLuWqy4l8rQTKMm4kwCgYIKoZIzj0EAwIwHzEdMBsGA1UEAwwUTGl2ZUtpdCBUZXN0IFJvb3QgQ0EwIBcNMTkwNjAxMDAwMDAwWhgPMjEyNjEyMzEwMDAwMDBaMB8xHTAbBgNVBAMMFExpdmVLaXQgVGVzdCBSb290IENBMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEq9czmRdfvKM0TT1lQVcviHo3pZOjBy2A94EbR3/Jl2LBdnRfsnz3UYUC+jEsZdanT3xm0I9lKh8hM1Ew3dmIc6NCMEAwDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAQYwHQYDVR0OBBYEFOBTGepfYjtPIVS911CmPos/J2akMAoGCCqGSM49BAMCA0gAMEUCIQCAinRVgfLDEm6p2fGeozA3F7qcY37sZ9Gmd/3Z+I6h+gIgNHA5tw9D/An6jsEAQdg0hZ51bRpOKDnvo2F2FL61bcU=" options:0];
    SecCertificateRef anchor = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)der);
    XCTAssertTrue(anchor != NULL);

    TLSPublicKeyPin *pin = [[TLSPublicKeyPin alloc] initWithBase64:@"iPAPqdRUqV/BQcPt9Y0l/4QqGatP3YVaOd4aE/PD6Pg="];
    XCTAssertNotNil(pin);
    XCTAssertEqual(pin.sha256.length, 32);
    XCTAssertNotNil([[TLSPublicKeyPin alloc] initWithCertificate:anchor]);
    XCTAssertNil([[TLSPublicKeyPin alloc] initWithSha256:[NSData data]]);

    TLSOptions *pinned = [[TLSOptions alloc] initWithTrustRoots:[TLSTrustRoots onlyCertificates:@[ (__bridge id)anchor ]]
                                                 serverIdentity:[TLSServerIdentity publicKeyPins:@[ pin ]]];
    TLSOptions *named = [[TLSOptions alloc] initWithTrustRoots:[TLSTrustRoots systemPlusCertificates:@[ (__bridge id)anchor ]]
                                                serverIdentity:[TLSServerIdentity name:@"hub.local"]
                                                clientIdentity:nil];
    TLSOptions *standard = [[TLSOptions alloc] initWithTrustRoots:TLSTrustRoots.system serverIdentity:TLSServerIdentity.hostName];
    TLSOptions *evaluated = [[TLSOptions alloc] initWithTrustRoots:TLSTrustRoots.system
                                                    serverIdentity:TLSServerIdentity.hostName
                                                    clientIdentity:nil
                                                         evaluator:^BOOL(SecTrustRef trust, NSString *host) {
                                                           return [host isEqualToString:@"camera.example"];
                                                         }];
    SecTrustRef trust = NULL;
    SecPolicyRef policy = SecPolicyCreateBasicX509();
    XCTAssertEqual(SecTrustCreateWithCertificates(anchor, policy, &trust), errSecSuccess);
    CFRelease(policy);
    CFRelease(anchor);
    XCTAssertNotNil(pinned.trustRoots);
    XCTAssertNotNil(named.serverIdentity);
    XCTAssertNil(standard.clientIdentity);
    XCTAssertNil(named.clientIdentity);
    XCTAssertNotNil(evaluated.serverIdentity);
    XCTAssertNil(standard.evaluator);
    XCTAssertNotNil(evaluated.evaluator);
    XCTAssertTrue(evaluated.evaluator(trust, @"camera.example"));
    XCTAssertFalse(evaluated.evaluator(trust, @"other.example"));
    CFRelease(trust);
    XCTAssertTrue([TLSClientIdentity instancesRespondToSelector:@selector(initWithIdentity:chain:)]);

    [LiveKitSDK setTLSOptions:pinned forHost:@"camera.example"];
    [LiveKitSDK removeTLSOptionsForHost:@"camera.example"];
}

@end
