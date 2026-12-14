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
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

#if os(macOS) // exit tests run only there
/// Holds the first connect span until released.
private final class HoldingTracer: Tracing, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let connects = StateSync(0)

    func beginSpan(_ name: String) -> Span {
        if name == "connect", connects.mutate({ $0 += 1; return $0 }) == 1 {
            entered.signal()
            _ = release.wait(timeout: .now() + 60)
        }
        return Span(label: name)
    }

    /// Whether the first connect reached the tracer, waited for off the cooperative pool.
    func held() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: self.entered.wait(timeout: .now() + 30) == .success) }
        }
    }
}

/// A connect that another connect overtakes while the app's tracer opens its span. A process of
/// its own: the SDK keeps the first tracer it uses.
@Suite(.tags(.e2e))
struct ConnectTakeoverTests {
    /// The first connect's tracer is held until a second connect on the same Room has joined. The
    /// first then stops with a cancellation, and the second stays connected on its own signal
    /// socket: the first never reaches the shared signal client or `cleanUp()`.
    @Test func aConnectOvertakenDuringItsTracerLeavesTheReplacementConnected() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            func report(_ text: String) { FileHandle.standardError.write(Data("probe \(text)\n".utf8)) }
            // A deadlock must fail the case, not hang it.
            DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
                report("timed out")
                exit(3)
            }
            let tracer = HoldingTracer()
            LiveKitSDK.setTracing(tracer)
            let url = TestEnvironment.liveKitServerUrl()
            do {
                try await TestEnvironment.waitForServer(url)
                let first = try TestEnvironment.liveKitServerToken(for: "takeover-a-\(UUID().uuidString)", identity: "first")
                let second = try TestEnvironment.liveKitServerToken(for: "takeover-b-\(UUID().uuidString)", identity: "second")
                let room = Room()
                let overtaken = Task { try await room.connect(url: url, token: first) }
                let held = await tracer.held()
                try await room.connect(url: url, token: second)
                let joined = room.connectionState == .connected
                let socket = await room.signalClient._state.socket
                tracer.release.signal()
                let stopped: String = switch await overtaken.result {
                case .success: "connected"
                case let .failure(error): (error as? LiveKitError)?.type == .cancelled ? "cancelled" : "\(error)"
                }
                // Long enough for a stray signal cleanup or JOIN failure to tear the Room down.
                try await Task.sleep(nanoseconds: 3_000_000_000)
                let identity = room.localParticipant.identity?.stringValue ?? "none"
                // The replacement's own socket: a stray signal cleanup or dial replaces it.
                let current = await room.signalClient._state.socket
                let kept = socket != nil && current === socket
                report("held=\(held) joined=\(joined) first=\(stopped) after=\(room.connectionState) identity=\(identity) socket=\(kept ? "kept" : "replaced")")
                await room.disconnect()
            } catch {
                report("error \(error)")
            }
        }
        let output = result.flatMap { String(bytes: $0.standardErrorContent, encoding: .utf8) } ?? ""
        #expect(output.contains("probe held=true joined=true first=cancelled after=.connected identity=second socket=kept"),
                "\(output.split(separator: "\n").filter { $0.hasPrefix("probe") })")
    }
}
#endif
