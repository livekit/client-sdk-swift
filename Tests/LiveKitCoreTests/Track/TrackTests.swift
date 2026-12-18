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

import AVFoundation
import Foundation
@testable import LiveKit
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

@Suite(.serialized, .tags(.media))
struct TrackTests {
    @Test func concurrentStartStop() async throws {
        let track1 = TestAudioTrack()
        let track2 = TestAudioTrack()

        try await withThrowingTaskGroup { group in
            for _ in 0 ..< 1000 {
                group.addTask {
                    let track = Bool.random() ? track1 : track2
                    if Bool.random() {
                        try await track.start()
                    } else {
                        try await track.stop()
                    }
                }
            }

            try await group.waitForAll()
        }

        try await track1.stop()
        try await track2.stop()

        #expect(track1.trackState == .stopped)
        #expect(track2.trackState == .stopped)
    }
}
