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

struct NativeStateObservationTests {
    @Test func independentIteratorsStartImmediatelyAndFinishIndependently() async throws {
        let room = FfiRoom()
        defer { room.cancel() }
        var first = room.states.makeAsyncIterator()
        var second = room.states.makeAsyncIterator()
        let initial = try #require(try await first.next())
        #expect(initial.values.connection == .idle)
        #expect(try await second.next()?.revision == initial.revision)
        room.cancel()
        let terminal = try #require(try await first.next())
        #expect(terminal.terminal)
        #expect(try await second.next()?.terminal == true)
        #expect(try await first.next() == nil)
        #expect(try await second.next() == nil)
        var late = room.states.makeAsyncIterator()
        #expect(try await late.next()?.terminal == true)
    }

    @Test func cancellingOneWaitKeepsRoomAndOtherIteratorAlive() async throws {
        let room = FfiRoom()
        defer { room.cancel() }
        let entered = AsyncCompleter<Void>(label: "state wait entered", defaultTimeout: 5)
        let task = Task {
            var iterator = room.states.makeAsyncIterator()
            _ = try await iterator.next()
            entered.resume(returning: ())
            return try await iterator.next()
        }
        defer { task.cancel() }
        try await entered.wait()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(room.observation().values.connection == .idle)
        var other = room.states.makeAsyncIterator()
        #expect(try await other.next()?.values.connection == .idle)
        room.cancel()
        #expect(try await other.next()?.terminal == true)
    }

    @Test(arguments: [false, true])
    func cancelledIteratorStaysDoneWhenANewerStateExists(preCancelled: Bool) async throws {
        let room = FfiRoom()
        defer { room.cancel() }
        let entered = AsyncCompleter<Void>(label: "state wait entered", defaultTimeout: 5)
        let task = Task {
            var iterator = room.states.makeAsyncIterator()
            _ = try await iterator.next()
            if preCancelled { withUnsafeCurrentTask { $0?.cancel() } }
            entered.resume(returning: ())
            do {
                let state = try await iterator.next()
                Issue.record("The cancelled pull returned \(String(describing: state))")
            } catch is CancellationError {}
            return iterator
        }
        try await entered.wait()
        task.cancel()
        var cancelled = try await task.value
        // A newer state now exists: an independent iterator sees it.
        room.cancel()
        var other = room.states.makeAsyncIterator()
        #expect(try await other.next()?.terminal == true)
        // The cancelled iterator kept its one cancelled wait, so it does not wait or read again.
        #expect(try await cancelled.next() == nil)
        #expect(try await cancelled.next() == nil, "The end stays the end")
    }

    @Test func terminalStateComesBeforeTheEndAndTheEndNeedsNoNativeCall() async throws {
        let room = FfiRoom()
        var iterator = room.states.makeAsyncIterator()
        #expect(try await iterator.next()?.terminal == false)
        room.cancel()
        // The terminal state was not seen yet, so it comes first.
        #expect(try await iterator.next()?.terminal == true)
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

    @Test func cancelledWaitReleasesItsRoom() async throws {
        var room: FfiRoom? = FfiRoom()
        weak var released = room
        do {
            let states = try #require(room).states
            let entered = AsyncCompleter<Void>(label: "state wait entered", defaultTimeout: 5)
            let task = Task {
                var iterator = states.makeAsyncIterator()
                _ = try await iterator.next()
                entered.resume(returning: ())
                return try await iterator.next()
            }
            try await entered.wait()
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
        }
        // The joined cancel leaves no pending native wait, so nothing else holds the room.
        #expect(room?.observation().values.connection == .idle)
        room = nil
        #expect(released == nil)
    }

    @Test func waitSkipsToLatestStateAndIteratorsKeepTheirOwnRevision() async throws {
        let room = FfiRoom()
        var early = room.states.makeAsyncIterator()
        let idle = try #require(try await early.next())
        // Two changes happen before the next pull: a cancel disconnects, then finishes.
        room.cancel()
        let latest = try #require(try await early.next())
        #expect(latest.terminal)
        #expect(latest.revision > idle.revision + 1, "Intermediate revisions were skipped, not queued")
        #expect(try await early.next() == nil)
        #expect(try await early.next() == nil, "The end stays the end")
        // A copy of an iterator continues from the revision that the original saw.
        var late = room.states.makeAsyncIterator()
        #expect(try await late.next()?.revision == latest.revision)
        var copy = late
        #expect(try await copy.next() == nil)
        #expect(room.observation().revision == latest.revision)
    }

    @Test func equalObservedContentDoesNotMutateRoomForNewRevisions() {
        let native = FfiRoom()
        defer { native.cancel() }
        let room = Room()
        let mutations = StateSync(0)
        let original = room._state.onDidMutate
        room._state.onDidMutate = { new, old in
            mutations.mutate { $0 += 1 }
            original?(new, old)
        }
        var observation = native.observation()
        observation.values.room = roomInfo(name: "first", count: 1)
        room.applyNativeRoomValues(observation.values.room)
        #expect(mutations.copy() == 1)
        observation.revision += 1
        observation.values.room?.metadata = "newer event payload"
        observation.values.room?.activeRecording = true
        observation.values.room?.emptyTimeout = 42
        room.applyNativeRoomValues(observation.values.room)
        #expect(mutations.copy() == 1)

        observation.values.room?.name = "second"
        observation.values.room?.numParticipants = 9
        room.applyNativeRoomValues(observation.values.room)
        #expect(mutations.copy() == 2)
        #expect(room.name == "second")
        #expect(room.participantCount == 9)

        var event = roomInfo(name: "stale", count: 1)
        event.metadata = "ordered metadata"
        event.activeRecording = true
        room.applyNativeRoomEventValues(event)
        #expect(mutations.copy() == 3)
        room.applyNativeRoomValues(observation.values.room)
        #expect(mutations.copy() == 3)
        #expect(room.metadata == "ordered metadata")
        #expect(room.isRecording)
        #expect(room.name == "second")
    }

    @Test func delayedEventSnapshotCannotOverwriteObservedRoomValues() async throws {
        let native = FfiRoom()
        let room = Room()
        defer { native.cancel() }
        room.nativeRoom.mutate { $0 = native }
        var stale = LiveKit.NativeRoomState(native.events(options: .init()).startState())
        stale.room = roomInfo(name: "old", count: 1)
        room.applyNativeRoomValues(roomInfo(name: "new", count: 9))
        // Simulate an event invocation queued before the observation, resumed later.
        try room.applyNativeRoomEventValues(#require(stale.room))
        await room.applyNativeSnapshot(stale)
        #expect(room.name == "new")
        #expect(room.participantCount == 9)
        #expect(room.maxParticipants == 9)
        room.nativeRoom.mutate { $0 = nil }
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

    private func roomInfo(name: String, count: UInt32) -> NativeRoomInfo {
        NativeRoomInfo(sid: "RM_test", name: name, metadata: "event metadata", state: .connected,
                       lossyDcOptions: .init(bufferedAmountLowThreshold: 0), reliableDcOptions: .init(bufferedAmountLowThreshold: 0),
                       emptyTimeout: 0, departureTimeout: 0, maxParticipants: count, creationTime: 0,
                       numPublishers: 0, numParticipants: count, activeRecording: false)
    }

    private final class RecordingWatcher: NSObject, RoomDelegate, Sendable {
        let values = StateSync<[Bool]>([])
        let completed = AsyncCompleter<[Bool]>(label: "ordered recording", defaultTimeout: 5)
        func room(_: Room, didUpdateIsRecording isRecording: Bool) {
            let recorded = values.mutate { $0.append(isRecording); return $0 }
            if recorded.count == 3 { completed.resume(returning: recorded) }
        }
    }

    @Test func contentEqualityIgnoresOrderedEventRevision() {
        let room = FfiRoom()
        defer { room.cancel() }
        var first = LiveKit.NativeRoomState(room.events(options: .init()).startState())
        var second = first
        first.revision = 10
        second.revision = 20
        #expect(first == second)
        second.connection = .connecting
        #expect(first != second)
    }
}
