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

/// The latest immutable values of one native object, pulled by revision.
///
/// - Each iterator owns the revision that it saw last and one `NativeStateWait`, so iterators
///   are independent.
/// - Nothing is buffered and no task runs between waits. A wait returns the newest state, so it
///   can skip intermediate states. Ordered delegates use the event cursor.
/// - The sequence ends after the terminal state of the object.
struct NativeStateObservation<Value: Sendable>: AsyncSequence, Sendable {
    typealias Element = Value

    private let changed: @Sendable (NativeStateWait, UInt64?) async -> Value?
    private let revision: @Sendable (Value) -> UInt64

    /// - Parameters:
    ///   - changed: Waits for a state with a revision that is not the given one.
    ///   - revision: The revision of a state.
    init(changed: @escaping @Sendable (NativeStateWait, UInt64?) async -> Value?,
         revision: @escaping @Sendable (Value) -> UInt64)
    {
        self.changed = changed
        self.revision = revision
    }

    func makeAsyncIterator() -> Iterator { Iterator(changed: changed, revision: revision) }

    struct Iterator: AsyncIteratorProtocol, Sendable {
        private let changed: @Sendable (NativeStateWait, UInt64?) async -> Value?
        private let revision: @Sendable (Value) -> UInt64
        /// The one native wait of this iterator. Task cancellation cancels it through
        /// ``cancellingNative(_:_:)``, and it stays cancelled: later pulls return `nil`.
        private let wait = NativeStateWait()
        private var since: UInt64?
        private var finished = false

        fileprivate init(changed: @escaping @Sendable (NativeStateWait, UInt64?) async -> Value?,
                         revision: @escaping @Sendable (Value) -> UInt64)
        {
            self.changed = changed
            self.revision = revision
        }

        mutating func next() async throws -> Value? {
            guard !finished else { return nil }
            let value = try await cancellingNative({ [wait] in wait.cancel() }) { [changed, wait, since] in
                await changed(wait, since)
            }
            // `nil` is the end: the terminal state was seen, or the wait was cancelled.
            if let value { since = revision(value) } else { finished = true }
            return value
        }
    }
}

extension FfiRoom {
    var states: NativeStateObservation<NativeRoomObservation> {
        .init(changed: { [self] in await $0.roomDidChange(room: self, since: $1) }, revision: { $0.revision })
    }
}

extension FfiParticipant {
    var states: NativeStateObservation<LiveKitFFI.NativeParticipantState> {
        .init(changed: { [self] in await $0.participantDidChange(participant: self, since: $1) }, revision: { $0.revision })
    }
}

extension FfiTrackPublication {
    var states: NativeStateObservation<LiveKitFFI.NativePublicationState> {
        .init(changed: { [self] in await $0.publicationDidChange(publication: self, since: $1) }, revision: { $0.revision })
    }
}

extension FfiTrack {
    var states: NativeStateObservation<LiveKitFFI.NativeTrackState> {
        .init(changed: { [self] in await $0.trackDidChange(track: self, since: $1) }, revision: { $0.revision })
    }
}
