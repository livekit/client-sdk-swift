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

#if os(macOS) // exit tests run only there
/// An app tracer that reads the Room back. A process of its own: the SDK keeps the first tracer
/// it uses. No server: the connect targets a closed local port.
struct ConnectTracerTests {
    /// The app's tracer reads the Room it traces while `connect()` opens its span.
    @Test func aTracerThatReadsTheRoomLetsConnectFinish() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            final class RoomReadingTracer: Tracing, @unchecked Sendable {
                weak var room: Room?
                let began = StateSync(0)
                let ended = StateSync(0)

                func beginSpan(_ name: String) -> Span {
                    if let room { _ = room.connectionState }
                    began.mutate { $0 += 1 }
                    let span = Span(label: name)
                    span.onEnd = { [ended] _ in ended.mutate { $0 += 1 } }
                    return span
                }
            }
            // A deadlock must fail the case, not hang it.
            DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
                FileHandle.standardError.write(Data("probe timed out\n".utf8))
                exit(3)
            }
            let tracer = RoomReadingTracer()
            LiveKitSDK.setTracing(tracer)
            let room = Room()
            tracer.room = room
            let failed = await (try? room.connect(url: "ws://127.0.0.1:1", token: "closed-port")) == nil
            FileHandle.standardError.write(Data("probe failed=\(failed) began=\(tracer.began.copy())\n".utf8))
        }
        let output = result.flatMap { String(bytes: $0.standardErrorContent, encoding: .utf8) } ?? ""
        #expect(output.contains("probe failed=true began=1"), "\(output.split(separator: "\n").filter { $0.hasPrefix("probe") })")
    }
}
#endif
