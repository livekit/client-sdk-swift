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

// Cross-ref: Tests/LiveKitCoreTests/FrameMetadataE2ETests.swift
// Proves the frame metadata API is usable from Objective-C: publish options, a provider, the
// features a subscriber sees, and the lookup. Frames themselves are covered by the Swift tests,
// since BufferCapturer can't be fed from Objective-C.

@import XCTest;
@import LiveKit;
@import LiveKitTestSupport;

@interface LKTestFrameMetadataProvider : NSObject <FrameMetadataProvider>
@end

@implementation LKTestFrameMetadataProvider

- (FrameMetadata *)provideWithFrame:(VideoFrame *)frame current:(FrameMetadata *)current {
    const uint8_t bytes[] = {0x01, 0x02};
    return [[FrameMetadata alloc] initWithUserTimestampUs:current.userTimestampUs
                                                  frameId:current.frameId
                                                 userData:[NSData dataWithBytes:bytes length:sizeof(bytes)]];
}

@end

@interface FrameMetadataObjCTests : XCTestCase <RoomDelegate>
@property (nonatomic, strong) XCTestExpectation *subscribedExp;
@property (nonatomic, strong) RemoteTrackPublication *subscribedPublication;
@end

@implementation FrameMetadataObjCTests

- (void)room:(Room *)room participant:(RemoteParticipant *)participant didSubscribeTrack:(RemoteTrackPublication *)publication {
    self.subscribedPublication = publication;
    [self.subscribedExp fulfill];
}

- (void)testPublishOptionsProviderFeaturesAndLookup {
    FrameMetadataPublishOptions *frameMetadata = [[FrameMetadataPublishOptions alloc] initWithTimestamp:YES frameId:YES userData:YES];
    VideoPublishOptions *options = [[VideoPublishOptions alloc] initWithName:nil
                                                                    encoding:nil
                                                         screenShareEncoding:nil
                                                                   simulcast:NO
                                                             simulcastLayers:@[]
                                                  screenShareSimulcastLayers:@[]
                                                              preferredCodec:nil
                                                        preferredBackupCodec:nil
                                                       degradationPreference:DegradationPreferenceAuto
                                                                  streamName:nil
                                                               frameMetadata:frameMetadata];
    XCTAssertEqualObjects(options.frameMetadata, frameMetadata);

    NSString *roomName = [[NSUUID UUID] UUIDString];
    NSString *url = [LKObjCRoomHelper serverURL];
    NSError *error = nil;
    NSString *subToken = [LKObjCRoomHelper generateTokenWithRoomName:roomName
                                                            identity:@"fm-recv"
                                                          canPublish:NO
                                                      canPublishData:NO
                                                        canSubscribe:YES
                                                               error:&error];
    XCTAssertNil(error);
    NSString *pubToken = [LKObjCRoomHelper generateTokenWithRoomName:roomName
                                                            identity:@"fm-send"
                                                          canPublish:YES
                                                      canPublishData:NO
                                                        canSubscribe:NO
                                                               error:&error];
    XCTAssertNil(error);

    Room *subRoom = [[Room alloc] initWithDelegate:self connectOptions:nil roomOptions:nil];
    Room *pubRoom = [[Room alloc] initWithDelegate:nil connectOptions:nil roomOptions:nil];

    XCTestExpectation *connectSub = [self expectationWithDescription:@"connectSub"];
    [LKObjCRoomHelper connectWithRoom:subRoom url:url token:subToken completionHandler:^(NSError *err) {
        XCTAssertNil(err);
        [connectSub fulfill];
    }];
    XCTestExpectation *connectPub = [self expectationWithDescription:@"connectPub"];
    [LKObjCRoomHelper connectWithRoom:pubRoom url:url token:pubToken completionHandler:^(NSError *err) {
        XCTAssertNil(err);
        [connectPub fulfill];
    }];
    [self waitForExpectations:@[connectSub, connectPub] timeout:[LKObjCRoomHelper connectTimeout]];

    XCTestExpectation *createExp = [self expectationWithDescription:@"createTrack"];
    __block LocalVideoTrack *track = nil;
    BufferCaptureOptions *captureOptions = [[BufferCaptureOptions alloc] initWithDimensions:[[Dimensions alloc] initWithWidth:640 height:360] fps:30];
    [LocalVideoTrack createBufferTrackWithName:@"camera"
                                        source:TrackSourceCamera
                                       options:captureOptions
                              reportStatistics:NO
                             completionHandler:^(LocalVideoTrack *created) {
        track = created;
        [createExp fulfill];
    }];
    [self waitForExpectations:@[createExp] timeout:10];

    // The track holds the provider weakly, like its processor.
    LKTestFrameMetadataProvider *provider = [[LKTestFrameMetadataProvider alloc] init];
    track.frameMetadataProvider = provider;
    XCTAssertEqual(track.frameMetadataProvider, provider);

    // A publish waits for the capturer's dimensions, which need one frame.
    [LKObjCRoomHelper captureBlankFrameWithTrack:track];

    self.subscribedExp = [self expectationWithDescription:@"subscribed"];
    XCTestExpectation *publishExp = [self expectationWithDescription:@"publish"];
    [pubRoom.localParticipant publishWithVideoTrack:track options:options completionHandler:^(LocalTrackPublication *publication, NSError *err) {
        XCTAssertNil(err);
        XCTAssertNotNil(publication);
        [publishExp fulfill];
    }];
    [self waitForExpectations:@[publishExp, self.subscribedExp] timeout:30];

    NSArray<NSNumber *> *expected = @[@(FrameMetadataFeatureTimestamp), @(FrameMetadataFeatureFrameId), @(FrameMetadataFeatureUserData)];
    XCTAssertEqualObjects(self.subscribedPublication.frameMetadataFeatures, expected);

    RemoteVideoTrack *remoteTrack = (RemoteVideoTrack *)self.subscribedPublication.track;
    XCTAssertTrue([remoteTrack isKindOfClass:[RemoteVideoTrack class]]);
    // No frames are sent, so nothing is cached yet.
    XCTAssertNil([remoteTrack lookupFrameMetadataWithRtpTimestamp:0]);

    XCTestExpectation *disconnectSub = [self expectationWithDescription:@"disconnectSub"];
    XCTestExpectation *disconnectPub = [self expectationWithDescription:@"disconnectPub"];
    [subRoom disconnectWithCompletionHandler:^{ [disconnectSub fulfill]; }];
    [pubRoom disconnectWithCompletionHandler:^{ [disconnectPub fulfill]; }];
    [self waitForExpectations:@[disconnectSub, disconnectPub] timeout:10];
}

@end
