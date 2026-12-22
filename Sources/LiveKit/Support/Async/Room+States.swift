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

internal import LiveKitFFI

extension LiveKitFFI.Room {
    /// Each iterator has an independent cursor. Read the initial and final values and
    /// coalesce intermediate changes between pulls. Delegates use the ordered events.
    var states: States { States(room: self) }

    struct States: AsyncSequence, Sendable {
        typealias Element = LiveKitFFI.RoomInfo
        let room: LiveKitFFI.Room

        func makeAsyncIterator() -> Iterator { Iterator(room: room, changes: room.observe()) }

        struct Iterator: AsyncIteratorProtocol, Sendable {
            let room: LiveKitFFI.Room
            let changes: Changes
            var finished = false

            mutating func next() async throws -> Element? {
                guard !finished else { return nil }
                let changed = try await cancellingNative({ [changes] in changes.cancel() }) { [changes] in
                    await changes.next()
                }
                guard changed else { finished = true; return nil }
                return room.info()
            }
        }
    }
}
