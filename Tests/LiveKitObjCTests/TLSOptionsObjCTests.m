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

// TLSOptions' data fields and its registration are reachable from Objective-C.
@interface TLSOptionsObjCTests : XCTestCase
@end

@implementation TLSOptionsObjCTests

- (void)testOptionsForAHost {
    NSData *der = [[NSData alloc] initWithBase64EncodedString:@"MIIBiDCCAS6gAwIBAgIUFSRQDvsfkt2Yj1gZjP2UPLFmXw0wCgYIKoZIzj0EAwIwITEfMB0GA1UEAwwWTGl2ZUtpdCBUZXN0IERldmljZSBDQTAgFw0xOTA2MDEwMDAwMDBaGA8yMTI2MTIzMTAwMDAwMFowITEfMB0GA1UEAwwWTGl2ZUtpdCBUZXN0IERldmljZSBDQTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABM2AsEfdKor+L1bkglBqCoE7u319B90eh1g54g4Gn4F4oLpGpeMUaoFfWEpv8EDEKykKPVuEea8ZrF2eWBAn+R2jQjBAMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMB0GA1UdDgQWBBS54EVuYk8HREuZqnJfr6d0GNUV/DAKBggqhkjOPQQDAgNIADBFAiEAi+RdQnAYJOIw2j/4OXugVTc7/PcO8aiTpDUpVE3onusCIGibp/tuUjBPnJX6WBAZSbMDz1xNFjDUDtoimdR5KNvx" options:0];
    SecCertificateRef anchor = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)der);
    XCTAssertTrue(anchor != NULL);

    TLSOptions *options = [[TLSOptions alloc] initWithAdditionalTrustAnchors:@[ (__bridge id)anchor ]
                                                            trustAnchorsOnly:YES
                                                              clientIdentity:NULL
                                                      clientCertificateChain:@[]];
    CFRelease(anchor);
    XCTAssertEqual(options.additionalTrustAnchors.count, 1);
    XCTAssertTrue(options.trustAnchorsOnly);
    XCTAssertTrue(options.clientIdentity == NULL);
    XCTAssertEqual(options.clientCertificateChain.count, 0);

    [LiveKitSDK setTLSOptions:options forHost:@"camera.example"];
    [LiveKitSDK removeTLSOptionsForHost:@"camera.example"];
}

@end
