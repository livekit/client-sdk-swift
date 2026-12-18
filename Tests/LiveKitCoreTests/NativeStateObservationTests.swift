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
import LiveKitFFI
import Testing

// A room exists only after a connection, so these iterator tests use a real room.
extension NativeRoomTests {
    @Test func independentIteratorsStartImmediatelyAndFinishIndependently() async throws {
        let room = try await connectNative("iterators").room
        var first = room.states.makeAsyncIterator()
        var second = room.states.makeAsyncIterator()
        #expect(try await first.next()?.state == .connected)
        #expect(try await second.next() != nil)
        room.shutdown()
        await room.closed()
        // The end is one last element of each iterator.
        #expect(try await first.next()?.state == .disconnected)
        #expect(try await second.next()?.state == .disconnected)
        #expect(try await first.next() == nil)
        #expect(try await second.next() == nil)
        var late = room.states.makeAsyncIterator()
        #expect(try await late.next()?.state == .disconnected)
        #expect(try await late.next() == nil)
    }

    @Test func cancellingOneWaitKeepsRoomAndOtherIteratorAlive() async throws {
        let room = try await connectNative("one-wait").room
        let entered = AsyncCompleter<Void>(label: "state wait entered", defaultTimeout: 5)
        let task = Task {
            var iterator = room.states.makeAsyncIterator()
            _ = try await iterator.next()
            entered.resume(returning: ())
            // A live room can change. Pull until the cancel ends the wait.
            while try await iterator.next() != nil {}
        }
        defer { task.cancel() }
        try await entered.wait()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(room.info().state == .connected)
        var other = room.states.makeAsyncIterator()
        #expect(try await other.next()?.state == .connected)
        room.shutdown()
        await room.closed()
        #expect(try await other.next()?.state == .disconnected)
    }

    @Test(arguments: [false, true])
    func cancelledIteratorStaysDoneWhenANewerStateExists(preCancelled: Bool) async throws {
        let room = try await connectNative("stays-done").room
        let entered = AsyncCompleter<Void>(label: "state wait entered", defaultTimeout: 5)
        let task = Task {
            var iterator = room.states.makeAsyncIterator()
            _ = try await iterator.next()
            if preCancelled { withUnsafeCurrentTask { $0?.cancel() } }
            entered.resume(returning: ())
            do {
                while try await iterator.next() != nil {}
                Issue.record("The cancelled pull reached the end")
            } catch is CancellationError {}
            return iterator
        }
        try await entered.wait()
        task.cancel()
        var cancelled = try await task.value
        // A newer state now exists: an independent iterator sees it.
        room.shutdown()
        await room.closed()
        var other = room.states.makeAsyncIterator()
        #expect(try await other.next()?.state == .disconnected)
        // The cancelled iterator kept its one cancelled reader, so it does not wait or read again.
        #expect(try await cancelled.next() == nil)
        #expect(try await cancelled.next() == nil, "The end stays the end")
    }

    @Test func lastValuesComeBeforeTheEndAndTheEndNeedsNoNativeCall() async throws {
        let room = try await connectNative("terminal").room
        var iterator = room.states.makeAsyncIterator()
        #expect(try await iterator.next()?.state == .connected)
        room.shutdown()
        await room.closed()
        // The last values were not seen yet, so they come first.
        #expect(try await iterator.next()?.state == .disconnected)
        #expect(try await iterator.next() == nil)
        // After the end, a pull from a cancelled task returns the end and does not throw.
        let done = iterator
        let late = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var iterator = done
            return try await iterator.next()
        }
        #expect(try await late.value == nil)
    }

    /// The Rust core closes a room whose last handle is released, so no disconnect is needed.
    @Test func cancelledWaitReleasesItsRoom() async throws {
        var room: LiveKitFFI.Room? = try await connectNative("released").room
        weak var released = room
        do {
            let states = try #require(room).states
            let entered = AsyncCompleter<Void>(label: "state wait entered", defaultTimeout: 5)
            let task = Task {
                var iterator = states.makeAsyncIterator()
                _ = try await iterator.next()
                entered.resume(returning: ())
                while try await iterator.next() != nil {}
            }
            try await entered.wait()
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
        }
        // The joined cancel leaves no pending native wait, so nothing else holds the room.
        #expect(room?.info().state == .connected)
        room = nil
        #expect(released == nil)
    }

    @Test func pullSkipsToLatestValuesAndIteratorsAreIndependent() async throws {
        let room = try await connectNative("latest").room
        var early = room.states.makeAsyncIterator()
        #expect(try await early.next()?.state == .connected)
        // Several changes happen before the next pull: the room disconnects, then ends.
        room.shutdown()
        await room.closed()
        #expect(try await early.next()?.state == .disconnected, "Intermediate values are skipped, not queued")
        #expect(try await early.next() == nil)
        #expect(try await early.next() == nil, "The end stays the end")
        // A new iterator starts from the current values. Its copy shares its reader.
        var late = room.states.makeAsyncIterator()
        #expect(try await late.next()?.state == .disconnected)
        var copy = late
        #expect(try await copy.next() == nil)
    }

    @Test func delayedEventSnapshotCannotOverwriteObservedRoomValues() async throws {
        let connection = try await connectNative("delayed")
        let room = Room()
        room.nativeRoom.mutate { $0 = connection.room }
        var stale = LiveKit.NativeRoomState(connection)
        stale.room = roomInfo(name: "old", count: 1)
        room.applyNativeRoomValues(roomInfo(name: "new", count: 9))
        // Simulate an event invocation queued before the observation, resumed later.
        try room.applyNativeRoomEventValues(#require(stale.room))
        await room.applyNativeSnapshot(stale)
        #expect(room.name == "new")
        #expect(room.participantCount == 9)
        #expect(room.maxParticipants == 9)
        room.nativeRoom.mutate { $0 = nil }
        connection.room.shutdown()
        await connection.room.closed()
    }
}

private func roomInfo(name: String, count: UInt32) -> NativeRoomInfo {
    NativeRoomInfo(sid: "RM_test", name: name, metadata: "event metadata", state: .connected,
                   lossyDcOptions: .init(bufferedAmountLowThreshold: 0), reliableDcOptions: .init(bufferedAmountLowThreshold: 0),
                   emptyTimeout: 0, departureTimeout: 0, maxParticipants: count, creationTime: 0,
                   numPublishers: 0, numParticipants: count, activeRecording: false)
}

struct NativeStateObservationTests {
    @Test func equalObservedContentDoesNotMutateRoomAgain() {
        let room = Room()
        let mutations = StateSync(0)
        let original = room._state.onDidMutate
        room._state.onDidMutate = { new, old in
            mutations.mutate { $0 += 1 }
            original?(new, old)
        }
        var info = roomInfo(name: "first", count: 1)
        room.applyNativeRoomValues(info)
        #expect(mutations.copy() == 1)
        info.metadata = "newer event payload"
        info.activeRecording = true
        info.emptyTimeout = 42
        room.applyNativeRoomValues(info)
        #expect(mutations.copy() == 1)

        info.name = "second"
        info.numParticipants = 9
        room.applyNativeRoomValues(info)
        #expect(mutations.copy() == 2)
        #expect(room.name == "second")
        #expect(room.participantCount == 9)

        var event = roomInfo(name: "stale", count: 1)
        event.metadata = "ordered metadata"
        event.activeRecording = true
        room.applyNativeRoomEventValues(event)
        #expect(mutations.copy() == 3)
        room.applyNativeRoomValues(info)
        #expect(mutations.copy() == 3)
        #expect(room.metadata == "ordered metadata")
        #expect(room.isRecording)
        #expect(room.name == "second")
    }

    @Test func observedValuesDoNotCoalesceOrderedRecordingDelegates() async throws {
        let watcher = RecordingWatcher()
        let room = Room(delegate: watcher)
        room._state.mutate { $0.connectionState = .connected }
        var info = roomInfo(name: "latest", count: 9)
        info.activeRecording = true
        room.applyNativeRoomValues(info)
        #expect(!room.isRecording)
        for recording in [true, false, true] {
            var event = roomInfo(name: "older", count: 1)
            event.activeRecording = recording
            room.applyNativeRoomEventValues(event)
            room.applyNativeRoomValues(info)
        }
        #expect(try await watcher.completed.wait() == [true, false, true])
        #expect(room.name == "latest")
        #expect(room.participantCount == 9)
    }

    private final class RecordingWatcher: NSObject, RoomDelegate, Sendable {
        let values = StateSync<[Bool]>([])
        let completed = AsyncCompleter<[Bool]>(label: "ordered recording", defaultTimeout: 5)
        func room(_: Room, didUpdateIsRecording isRecording: Bool) {
            let recorded = values.mutate { $0.append(isRecording); return $0 }
            if recorded.count == 3 { completed.resume(returning: recorded) }
        }
    }
}
