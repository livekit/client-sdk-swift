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

/// A serial queue that holds at most `limit` items waiting to run. Work offered while it is full
/// is dropped and counted, and the next item that runs receives that count.
final class BoundedLogQueue: Sendable {
    private let queue: DispatchQueue
    private let limit: Int
    private let counts = StateSync((waiting: 0, skipped: 0))

    init(label: String, limit: Int, qos: DispatchQoS = .utility) {
        queue = DispatchQueue(label: label, qos: qos)
        self.limit = limit
    }

    /// Runs `work` on the queue, unless `limit` items are already waiting.
    func submit(_ work: @escaping @Sendable (_ skipped: Int) -> Void) {
        let admitted = counts.mutate { counts in
            guard counts.waiting < limit else {
                counts.skipped += 1
                return false
            }
            counts.waiting += 1
            return true
        }
        guard admitted else { return }
        queue.async { [counts] in
            let skipped = counts.mutate { counts in
                defer { counts.skipped = 0 }
                counts.waiting -= 1
                return counts.skipped
            }
            work(skipped)
        }
    }
}
