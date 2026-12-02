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
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

/// `Room.connect` through the released core, in a process of its own: the case replaces the
/// process pipeline with one that sends to a spy, which would disturb every other telemetry case.
/// It runs only when `LK_TELEMETRY_ORDER_CASE` names it, without `LK_TELEMETRY_ENDPOINT` (the
/// override uploads without a destination, so it would hide the window this case looks at):
///
///     LK_TELEMETRY_ORDER_CASE=connectHold swift test --filter TelemetryConnectOrderProcessTests
///
/// No server is needed: the region fetch is answered by a stub and the connect is cancelled.
@Suite(.serialized, TestLimits.unit) struct TelemetryConnectOrderProcessTests {
    private static let selected = ProcessInfo.processInfo.environment["LK_TELEMETRY_ORDER_CASE"]

    /// Unsigned, with the `observability.write` grant the core requires before it uploads.
    private static let token = "eyJhbGciOiJub25lIn0.eyJvYnNlcnZhYmlsaXR5Ijp7IndyaXRlIjp0cnVlfX0."

    /// The longest the barrier holds the connecting task, so a failed case cannot hang it.
    private static let hold = 30.0

    /// Records what the pipeline sends; answers every request with 200.
    final class Spy: TelemetryTransport, Sendable {
        private let sent = StateSync(0)
        var count: Int { sent.copy() }

        func send(request _: ExportRequest) async throws -> ExportResponse {
            sent.mutate { $0 += 1 }
            return ExportResponse(status: 200, headers: [:], body: Data())
        }
    }

    /// Fails the Room's region fetch at once, so the case makes no request off this machine.
    final class RegionSettingsStub: URLProtocol, @unchecked Sendable {
        static let host = "connect-order.livekit.cloud"

        override static func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
        override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        }
    }

    /// Holds the task that logs the first `-> .connecting` transition until `release`. The Room's
    /// state observer writes that line inside the mutation that sets the URL and token, after
    /// `setServer`, so the hold sits in the window between the destination and what follows.
    final class ConnectingBarrier: Logger, Sendable {
        let reached = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        private let armed = StateSync(true)

        // swiftlint:disable:next function_parameter_count
        func log(_ message: @autoclosure () -> CustomStringConvertible, _: LogLevel, source _: @autoclosure () -> String?,
                 file _: StaticString, type _: Any.Type, function _: StaticString, line _: UInt, metaData _: ScopedMetadataContainer)
        {
            guard message().description.contains("-> .connecting"),
                  armed.mutate({ let first = $0; $0 = false; return first }) else { return }
            reached.signal()
            _ = release.wait(timeout: .now() + TelemetryConnectOrderProcessTests.hold)
        }
    }

    /// Whether `semaphore` is signalled within `seconds`, waited for off the cooperative pool.
    private static func signalled(_ semaphore: DispatchSemaphore, within seconds: Double = 10) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + seconds) == .success)
            }
        }
    }

    /// A Room's cached backlog stays unsent from the moment its URL and token reach the core
    /// until the connect attempt ends, and is sent after.
    @Test(.enabled(if: selected == "connectHold"))
    func cachedBacklogWaitsForTheConnectAttempt() async throws {
        try #require(ProcessInfo.processInfo.environment["LK_TELEMETRY_ENDPOINT"] == nil)
        _ = Telemetry.scope() // the SDK installs first, so the spy pipeline replaces it and not the reverse
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lk-connect-order-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let spy = Spy()
        try telemetryConfigure(config: TelemetryConfig(storageDir: directory.path), transport: spy, instruments: [])

        let room = Room()
        try #require(room.telemetryScope).emitCustom(name: "connect-order.backlog", attributes: [:])
        await telemetryFlush()
        try #require(try FileManager.default.contentsOfDirectory(atPath: directory.path).count > 0, "no cached backlog")
        try #require(spy.count == 0, "sent before any destination")

        URLProtocol.registerClass(RegionSettingsStub.self)
        defer { URLProtocol.unregisterClass(RegionSettingsStub.self) }
        let barrier = ConnectingBarrier()
        LiveKitSDK.setLogger(barrier)
        defer { LiveKitSDK.setLogger(OSLogger()) }

        let connect = Task { try await room.connect(url: "wss://\(RegionSettingsStub.host)", token: Self.token) }
        let reached = await Self.signalled(barrier.reached)
        await telemetryFlush() // an exporter turn while the Room is held inside the window
        let sentInWindow = spy.count
        connect.cancel()
        barrier.release.signal()
        _ = await connect.result

        try #require(reached, "the connect never reached the barrier")
        #expect(sentInWindow == 0, "a cached batch was sent before lk.connect held uploads")
        await telemetryFlush()
        #expect(spy.count > 0, "the backlog is sent once the attempt ends") // so the zero above is not vacuous
        await room.disconnect()
    }
}
