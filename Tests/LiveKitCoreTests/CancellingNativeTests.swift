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

struct CancellingNativeTests {
    @Test(arguments: [false, true])
    func cancellationClosesOnceAndJoins(preCancelled: Bool) async throws {
        let entered = AsyncCompleter<Void>(label: "native call entered", defaultTimeout: 5)
        let finished = AsyncCompleter<Bool>(label: "native call finished", defaultTimeout: 5)
        let pending = StateSync<CheckedContinuation<Int?, Never>?>(nil)
        let closes = StateSync(0)
        let closed = StateSync(false)
        let next: @Sendable () async -> Int? = {
            await withCheckedContinuation { (continuation: CheckedContinuation<Int?, Never>) in
                pending.mutate { waiter in
                    if closes.copy() > 0 { continuation.resume(returning: nil) } else { waiter = continuation }
                }
                entered.resume(returning: ())
            }
        }
        let cancel: @Sendable () -> Void = {
            // Resume the read before finishing close, to exercise the join after native wakeup.
            pending.mutate { waiter in
                closes.mutate { $0 += 1 }
                waiter?.resume(returning: nil)
                waiter = nil
            }
            closed.mutate { $0 = true }
        }
        let task = Task {
            if preCancelled { withUnsafeCurrentTask { $0?.cancel() } }
            do {
                _ = try await cancellingNative(cancel, next)
                finished.resume(returning: false)
            } catch {
                finished.resume(returning: error is CancellationError && closes.copy() == 1 && closed.copy())
            }
        }
        defer { task.cancel() }
        try await entered.wait()
        task.cancel()
        #expect(try await finished.wait())
        await task.value
        #expect(closes.copy() == 1)
    }

    @Test func completionAndDomainErrorDoNotCancel() async throws {
        let closes = StateSync(0)
        let cancel: @Sendable () -> Void = { closes.mutate { $0 += 1 } }
        #expect(try await cancellingNative(cancel) { 1 } == 1)
        await #expect(throws: FfiRoomError.Closed) {
            try await cancellingNative(cancel) { throw FfiRoomError.Closed }
        }
        #expect(closes.copy() == 0)
    }
}

extension NativeRoomTests {
    @Test func taskCancellationEndsThePendingEventPull() async throws {
        let connection = try await connectNative("pull")
        let events = connection.events
        let task = Task {
            while try await cancellingNative({ events.cancel() }, { await events.next() }) != nil {}
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        // The cancel was joined: the stream is already final when the pull returns.
        #expect(await events.next() == nil)
        // Only the stream ended. The room is still connected.
        #expect(connection.room.observation().values.connection == .connected)
        connection.room.shutdown()
        await connection.room.closed()
    }

    func connectNative(_ identity: String) async throws -> FfiRoomConnection {
        try await connectRoom(url: url, token: token(identity, room: "native-\(UUID())"), options: defaultRoomOptions(), tracks: [], cancel: NativeStateWait())
    }
}
