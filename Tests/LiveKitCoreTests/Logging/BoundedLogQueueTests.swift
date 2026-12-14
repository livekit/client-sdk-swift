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
import Testing

struct BoundedLogQueueTests {
    /// A stalled logger holds at most `limit` waiting records. The rest are counted and reported
    /// by the next record that runs, and the queue accepts work again once it drains.
    @Test func aStalledLoggerHoldsOnlyTheLimit() throws {
        let queue = BoundedLogQueue(label: "test.bounded-log", limit: 4)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let ran = StateSync<[Int]>([])

        queue.submit { skipped in
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
            ran.mutate { $0.append(skipped) }
        }
        try #require(entered.wait(timeout: .now() + 10) == .success)
        for _ in 0 ..< 10 {
            queue.submit { skipped in ran.mutate { $0.append(skipped) } }
        }
        release.signal()

        let deadline = Date().addingTimeInterval(10)
        while ran.copy().count < 5, Date() < deadline {
            usleep(1000)
        }
        #expect(ran.copy() == [0, 6, 0, 0, 0])

        let done = DispatchSemaphore(value: 0)
        queue.submit { skipped in
            ran.mutate { $0.append(skipped) }
            done.signal()
        }
        try #require(done.wait(timeout: .now() + 10) == .success)
        #expect(ran.copy() == [0, 6, 0, 0, 0, 0])
    }
}
