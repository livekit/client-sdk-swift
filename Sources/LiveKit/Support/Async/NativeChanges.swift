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

/// The latest values of one native object: a wait for a change, and then a read.
///
/// - Each iterator owns one `FfiChanges`, so iterators are independent.
/// - Nothing is buffered and no task runs between waits. Changes between two pulls are one
///   element, so a reader can skip intermediate values. Ordered delegates use the event cursor.
/// - The first element comes at once. The end of the object is one last element, and then
///   the sequence ends.
struct NativeChanges<Value: Sendable>: AsyncSequence, Sendable {
    typealias Element = Value

    /// A new reader of the object.
    let observe: @Sendable () -> FfiChanges
    /// The current values of the object.
    let read: @Sendable () -> Value

    func makeAsyncIterator() -> Iterator { Iterator(changes: observe(), read: read) }

    struct Iterator: AsyncIteratorProtocol, Sendable {
        /// Task cancellation cancels it through ``cancellingNative(_:_:)``, and it stays
        /// cancelled: later pulls return `nil`.
        private let changes: FfiChanges
        private let read: @Sendable () -> Value
        private var finished = false

        fileprivate init(changes: FfiChanges, read: @escaping @Sendable () -> Value) {
            self.changes = changes
            self.read = read
        }

        mutating func next() async throws -> Value? {
            guard !finished else { return nil }
            let changed = try await cancellingNative({ [changes] in changes.cancel() }) { [changes] in
                await changes.next()
            }
            // `false` is the end: the last change was seen, or the reader was cancelled.
            guard changed else { finished = true; return nil }
            return read()
        }
    }
}

extension FfiRoom {
    var states: NativeChanges<NativeRoomInfo> { .init(observe: observe, read: info) }
}
