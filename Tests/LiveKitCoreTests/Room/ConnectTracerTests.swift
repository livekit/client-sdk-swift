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

/// A tracer that counts the spans it opens and ends, and runs a hook while it opens one.
private final class CountingTracer: Tracing, @unchecked Sendable {
    let began = StateSync(0)
    let ended = StateSync(0)
    var onBegin: () -> Void = {}

    func beginSpan(_ name: String) -> Span {
        onBegin()
        began.mutate { $0 += 1 }
        let span = Span(label: name)
        span.onEnd = { [ended] _ in ended.mutate { $0 += 1 } }
        return span
    }
}

/// Admission of one `connect()`: the app's tracer runs only for an admitted attempt, outside the
/// Room's state lock, and its span becomes the Room's only while the attempt is still staged.
struct ConnectAdmissionTests {
    private func dependencies(_ room: Room) -> ConnectionDependencies {
        ConnectionDependencies(idle: room._state.stage.idle, room: room, roomOptions: RoomOptions())
    }

    @Test func anAdmittedConnectOpensOneSpan() throws {
        let room = Room()
        let tracer = CountingTracer()
        let connection = dependencies(room)
        let (span, _) = try room.beginConnectAttempt(connection, url: #require(URL(string: "ws://127.0.0.1:1")), token: "t", tracing: tracer)
        #expect(tracer.began.copy() == 1)
        #expect(room.connectSpan === span)
        #expect(room._state.stage.connection === connection)
        #expect(room.connectionState == .connecting)
        span.end()
        #expect(tracer.ended.copy() == 1)
    }

    /// Staging refuses a connect while another is staged: the tracer is never called, and the
    /// Room's state is the other connect's.
    @Test func aRefusedConnectNeverCallsTheTracer() throws {
        let room = Room()
        let tracer = CountingTracer()
        let staged = dependencies(room)
        try room._state.mutate { try $0.stage.begin(staged) }
        #expect(throws: LiveKitError.self) {
            try room.beginConnectAttempt(dependencies(room), url: URL(string: "ws://127.0.0.1:1")!, token: "t", tracing: tracer)
        }
        #expect(tracer.began.copy() == 0)
        #expect(room._state.stage.connection === staged)
        #expect(room._state.providedUrl == nil)
        #expect(room.connectionState == .disconnected)
    }

    /// A concurrent connect takes over while the tracer runs (its `cleanUp` retires this attempt's
    /// stage, then it stages its own): the tracer can read the Room, this attempt ends its span and
    /// stops, and the other connect keeps its span and stage.
    @Test func aConnectOvertakenDuringTheTracerStopsAndKeepsTheOtherSpan() {
        let room = Room()
        let tracer = CountingTracer()
        let other = dependencies(room)
        let otherSpan = Span(label: "connect")
        tracer.onBegin = { [unowned room] in
            _ = room.connectionState // the lock is free
            room._state.mutate { _ = $0.stage.end() }
            try? room._state.mutate { try $0.stage.begin(other) }
            room._state.mutate { $0.connectSpan = otherSpan }
        }
        let error = #expect(throws: LiveKitError.self) {
            try room.beginConnectAttempt(dependencies(room), url: URL(string: "ws://127.0.0.1:1")!, token: "t", tracing: tracer)
        }
        #expect(error?.type == .cancelled)
        #expect(tracer.began.copy() == 1)
        #expect(tracer.ended.copy() == 1)
        #expect(room.connectSpan === otherSpan)
        #expect(room._state.stage.connection === other)
    }
}

#if os(macOS) // exit tests run only there
/// `connect()` with the app's tracer. A process of its own: the SDK keeps the first tracer it uses.
/// No server: the connect targets a closed local port.
struct ConnectTracerTests {
    /// A tracer whose begin and end both read the Room: each admitted connect opens one span and
    /// ends it, also when the connect fails, and every refused connect opens none.
    @Test func everyAdmittedConnectEndsItsSpanAndRefusedOnesOpenNone() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            final class RoomReadingTracer: Tracing, @unchecked Sendable {
                weak var room: Room?
                let began = StateSync(0)
                let ended = StateSync(0)

                func beginSpan(_ name: String) -> Span {
                    if let room { _ = room.connectionState }
                    began.mutate { $0 += 1 }
                    let span = Span(label: name)
                    span.onEnd = { [weak room, ended] _ in
                        if let room { _ = (room.connectionState, room.connectSpan) }
                        ended.mutate { $0 += 1 }
                    }
                    return span
                }
            }
            // A deadlock must fail the case, not hang it.
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
                FileHandle.standardError.write(Data("probe timed out\n".utf8))
                exit(3)
            }
            let tracer = RoomReadingTracer()
            LiveKitSDK.setTracing(tracer)
            let room = Room()
            tracer.room = room
            let url = "ws://127.0.0.1:1"

            // One call that fails normally.
            let failed = await (try? room.connect(url: url, token: "closed-port")) == nil
            let single = "failed=\(failed) began=\(tracer.began.copy()) ended=\(tracer.ended.copy())"

            // Overlapping calls: whichever interleaving runs, refused calls open no span.
            let refusal = "Cannot begin a connection while one is staged"
            var refused = 0
            for _ in 0 ..< 10 {
                refused += await withTaskGroup(of: Int.self) { group in
                    for _ in 0 ..< 3 {
                        group.addTask {
                            do { try await room.connect(url: url, token: "closed-port") } catch {
                                return "\(error)".contains(refusal) ? 1 : 0
                            }
                            return 0
                        }
                    }
                    return await group.reduce(0, +)
                }
            }
            let calls = 1 + 30
            let report = "\(single) overlap admitted=\(tracer.began.copy() == calls - refused) balanced=\(tracer.began.copy() == tracer.ended.copy())"
            FileHandle.standardError.write(Data("probe \(report) refused=\(refused)\n".utf8))
        }
        let output = result.flatMap { String(bytes: $0.standardErrorContent, encoding: .utf8) } ?? ""
        #expect(output.contains("probe failed=true began=1 ended=1 overlap admitted=true balanced=true"),
                "\(output.split(separator: "\n").filter { $0.hasPrefix("probe") })")
    }
}
#endif
