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

/// A serial queue for log work that holds at most `limit` items waiting to start.
///
/// The item that is running does not count, so at most `limit + 1` closures are retained. While
/// `limit` items wait, ``submit(_:)`` drops the work: it never runs, and only a counter grows. The
/// next item to start receives that count and resets it. A drop happens only while items wait, so
/// with `limit > 0` a later item always reports it. Work may call ``submit(_:)`` again: no lock is
/// held while it runs.
final class BoundedLogQueue: Sendable {
    private let queue: DispatchQueue
    private let limit: Int
    private let counts = StateSync((waiting: 0, skipped: 0))

    init(label: String, limit: Int, qos: DispatchQoS = .utility) {
        precondition(limit > 0, "A drop count needs a waiting item to report it")
        queue = DispatchQueue(label: label, qos: qos)
        self.limit = limit
    }

    /// Runs `work` on the queue, unless `limit` items are already waiting. `work` receives the
    /// number of items dropped since the previous item started.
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
