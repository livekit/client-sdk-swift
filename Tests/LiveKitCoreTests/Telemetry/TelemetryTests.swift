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

#if canImport(AVFAudio) && !os(macOS)
import AVFAudio
#endif
import CoreVideo
import Foundation
@testable import LiveKit
import LiveKitFFI
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif
#if canImport(UIKit)
import UIKit
#endif

/// End to end through the Rust core into a local OpenTelemetry collector: `livekit-server --dev`
/// and `otelcol-contrib --config .github/otelcol.yaml`, which writes every
/// OTLP request as a JSON line (CI starts both; see ci.yaml). The pipeline is process-wide, hence
/// explicit sequence for all checks that need telemetry before the irreversible opt-out.
/// Run the full test target serially, as LiveKitCI does: suite serialization alone cannot
/// isolate this process-wide pipeline from other suites that create Rooms.
@Suite(.serialized, .tags(.e2e), TestLimits.e2e)
struct TelemetryTests {
    static let fileCollector = ProcessInfo.processInfo.environment["LK_TEST_FILE_COLLECTOR"] ?? "http://127.0.0.1:4319"
    static let collectorOutput = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LK_TEST_COLLECTOR_OUTPUT"] ?? "/tmp/livekit-telemetry-otlp.jsonl")

    /// `ConnectOptions.reconnectAttempts` is a plain `Int`. A negative count makes the retry
    /// helper run its one final attempt with that count as the attempt number, which the
    /// reconnect span must record without trapping.
    private func aNegativeRetryCountStillReconnects() async throws {
        try await TestEnvironment.withRooms([RoomTestingOptions()]) { rooms in
            let room = rooms[0]
            try Self.requireCollecting()
            _ = try #require(room.telemetryScope)
            room._state.mutate {
                $0.connectOptions = ConnectOptions(reconnectAttempts: -1,
                                                   reconnectAttemptDelay: 0.1,
                                                   reconnectMaxDelay: 0.2)
            }

            try await room.startReconnect(reason: .debug)

            #expect(room.connectionState == .connected)
        }
    }

    /// A subscriber that may not subscribe: its publications are announced and never attach, so
    /// a subscribe stays pending until something ends it. The core's poll interval is the
    /// observable: fast while a subscribe is pending in the Room, slow once none is.
    private static func withUnattachedPublication(_ body: @escaping @Sendable (_ subscriber: Room, _ publish: @Sendable () async throws -> RemoteTrackPublication,
                                                                               _ pending: @escaping @Sendable () -> Bool) async throws -> Void) async throws
    {
        try requireCollecting()
        let room = WeakReference<Room>(), instrument = WeakReference<RTCTelemetry>()
        try await TestEnvironment.withRooms([RoomTestingOptions(canPublish: true), RoomTestingOptions(canSubscribe: false)]) { rooms in
            let publisher = rooms[0], subscriber = rooms[1]
            room.value = subscriber
            instrument.value = try #require(subscriber.rtcTelemetry)
            let scope = try #require(subscriber.telemetryScope)
            let identity = try #require(publisher.localParticipant.identity)
            let publish: @Sendable () async throws -> RemoteTrackPublication = {
                try await publisher.localParticipant.publish(audioTrack: TestAudioTrack())
                try await poll(timeout: 10, for: "the subscriber sees the publication") {
                    subscriber.remoteParticipants[identity]?.trackPublications.isEmpty == false
                }
                return try #require(subscriber.remoteParticipants[identity]?.trackPublications.values.first as? RemoteTrackPublication)
            }
            try await body(subscriber, publish) { scope.statsPollIntervalMs() <= 1000 }
        }
        // The ordering keeps no reference of its own: the Room and its instrument go with the call.
        try await poll(timeout: 10, for: "the Room was released") { room.value == nil }
        try await poll(timeout: 10, for: "its RTC instrument was released") { instrument.value == nil }
    }

    /// A subscribe taken back before its track attaches. No `didUnsubscribe` follows, so the
    /// publication itself must end the pending `lk.subscribe`: left open, the core keeps polling
    /// at its fast interval and ends the span as `timed_out` 30 s later. A subscribe after that
    /// opens a new intent.
    private func aSubscribeTakenBackBeforeItAttachesIsNotLeftPending() async throws {
        try await Self.withUnattachedPublication { _, publish, pending in
            let publication = try await publish()
            try await poll(timeout: 10, for: "the automatic intent reaches the core") { pending() }
            #expect(publication.track == nil)

            try await publication.set(subscribed: false)
            #expect(!pending())

            try await publication.set(subscribed: true)
            #expect(pending())

            try await publication.set(subscribed: false)
            #expect(!pending())
        }
    }

    /// The other order: the app takes the subscription back before the Room's delegate queue has
    /// delivered the remote publish, which is where the automatic intent starts. The queue is
    /// held here, so the order is fixed. The late start must not reopen `lk.subscribe`, and a
    /// subscribe after that still opens one.
    private func aPublishDeliveredAfterTheUnsubscribeDoesNotReopenIt() async throws {
        try await Self.withUnattachedPublication { subscriber, publish, pending in
            let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let armed = StateSync(true)
            subscriber.delegates.notify { _ in
                guard armed.mutate({ let first = $0; $0 = false; return first }) else { return }
                held.signal()
                _ = release.wait(timeout: .now() + 30)
            }
            defer { release.signal() }
            #expect(await Self.signalled(held))

            let publication = try await publish()
            #expect(!pending()) // the publish waits on the held queue: no intent yet
            try await publication.set(subscribed: false)

            release.signal()
            let delivered = DispatchSemaphore(value: 0)
            subscriber.delegates.notify { _ in delivered.signal() } // behind the publish on the same queue
            #expect(await Self.signalled(delivered))
            #expect(!pending())

            try await publication.set(subscribed: true)
            #expect(pending())
        }
    }

    /// Whether `semaphore` is signalled within 5 s, waited for off the cooperative pool.
    static func signalled(_ semaphore: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + 5) == .success)
            }
        }
    }

    /// A connected Room has a telemetry scope while the SDK is collecting.
    private func aConnectedRoomHasATelemetryScope() async throws {
        try Self.requireCollecting()
        try await TestEnvironment.withRoom(RoomTestingOptions()) { room in
            #expect(room.connectionState == .connected)
            _ = try #require(room.telemetryScope)
        }
    }

    /// `connect()` opens `lk.connect`, which holds cached uploads, before its URL and token reach
    /// `setServer`, which makes them routable. Observed inside that mutation, right after the
    /// Room's own observer: the order of the hold, not an upload. The connect then fails on a
    /// closed loopback port, or is cancelled at that moment (`cancelled`); either way the span
    /// must end (releasing the hold) and the Room must disconnect.
    private func aConnectHoldsUploadsBeforeItSetsTheServer(cancelled: Bool) async throws {
        try Self.requireCollecting()
        let room = Room()
        _ = try #require(room.telemetryScope)
        let atSetServer = StateSync<[(span: TelemetrySpan?, open: Bool)]>([])
        let observer = room._state.onDidMutate
        room._state.onDidMutate = { newState, oldState in
            observer?(newState, oldState)
            guard newState.token != nil, newState.token != oldState.token else { return }
            let span = newState.connectSpan?.telemetry
            atSetServer.mutate { $0.append((span, span.map { !$0.isEnded() } ?? false)) }
            // The observer runs synchronously on the connecting task, inside its mutation.
            if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
        }

        // A child task: cancelling it never reaches the story's own task.
        async let connect: Void = room.connect(url: "ws://127.0.0.1:1", token: "connect-order")
        do {
            try await connect
            Issue.record("the connect to a closed port succeeded")
        } catch {}
        let seen = atSetServer.copy()
        try #require(seen.count == 1, "one connect sets the server once")
        #expect(seen[0].open, "lk.connect was not open when setServer ran")
        #expect(seen[0].span?.isEnded() == true, "the connect ended but left lk.connect open")
        #expect(room.connectionState == .disconnected)
    }

    /// Every lifecycle helper must observe a live pipeline before the story opts out.
    static func requireCollecting() throws {
        try #require(!telemetryIsDisabled(), "the opt-out at the end of this suite already ran")
    }

    /// The Swift transport moves bytes: the collector's answer comes back untouched, and a
    /// credential-bearing request never follows a redirect to another origin.
    @Test func transportPassesAnswersThroughAndStaysOnItsOrigin() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CollectorStub.self]
        let transport = URLSessionTelemetryTransport(configuration: configuration)
        let session = URLSession(configuration: configuration)
        let request = ExportRequest(url: "http://collector.test/v1/logs", headers: ["Authorization": "Bearer token"], body: Data([1, 2, 3]))

        CollectorStub.answer.mutate { $0 = .success(.init(status: 429, headers: ["Retry-After": "7"], body: Data("quota".utf8))) }
        let throttled = try await transport.send(request: request)
        #expect(throttled.status == 429 && throttled.headers["Retry-After"] == "7" && throttled.body == Data("quota".utf8))

        CollectorStub.answer.mutate { $0 = .failure(URLError(.notConnectedToInternet)) }
        await #expect(throws: ExportError.self, "no answer is the transport's only error") {
            try await transport.send(request: request)
        }

        let task = try session.dataTask(with: URLRequest(url: #require(URL(string: "https://project.livekit.cloud/observability/client/logs/otlp/v0"))))
        for (target, follows) in [("https://project.livekit.cloud/other", true), ("https://elsewhere.test/v0", false),
                                  ("http://project.livekit.cloud/v0", false), ("https://project.livekit.cloud:8443/v0", false)]
        {
            let redirect = try URLRequest(url: #require(URL(string: target)))
            let followed = await withCheckedContinuation { continuation in
                transport.reader.urlSession(session, task: task, willPerformHTTPRedirection: HTTPURLResponse(),
                                            newRequest: redirect) { continuation.resume(returning: $0 != nil) }
            }
            #expect(followed == follows, "\(target)")
        }
    }

    /// A warning's message reaches the app's logger and the core from one description: the default
    /// logger and telemetry each described it before, so a costly or stateful description ran twice.
    @Test func aWarningIsDescribedOnce() {
        final class Counted: CustomStringConvertible, @unchecked Sendable {
            let count = StateSync(0)
            var description: String { count.mutate { $0 += 1; return "counted \($0)" } }
        }
        let message = Counted()
        Room().log(message, .warning)
        #expect(message.count.copy() == 1)
    }

    @Test func reconnectAttributionKeepsModeAndTarget() {
        #expect(ReconnectTrigger.peerConnection(singlePC: true, target: .publisher).telemetry == .transportFailed)
        #expect(ReconnectTrigger.peerConnection(singlePC: false, target: .publisher).telemetry == .publisherFailed)
        #expect(ReconnectTrigger.peerConnection(singlePC: false, target: .subscriber).telemetry == .subscriberFailed)
    }

    @Test func reconnectChecksRejectUnboundedOrIncompleteCycles() {
        func span(_ reason: String, _ mode: String, _ start: UInt64, _ end: UInt64, events: [String]? = nil, count: String = "1", outcome: String = "ok") -> OTLPFile.Span {
            .init(name: "lk.reconnect", traceId: "test", start: start, end: end,
                  attributes: ["lk.reconnect.reason": reason, "lk.reconnect.mode": mode, "lk.outcome": outcome, "lk.reconnect.attempts": count],
                  events: events ?? ["attempt 1 \(mode)"], eventTimes: [:])
        }
        let quick = span("debug", "quick", 1, 2), full = span("debug", "full", 5, 6)
        let inherited = span("signal_disconnected", "full", 3, 4)
        #expect(Self.validReconnects([quick, full]))
        #expect(Self.validReconnects([quick, inherited, full]))
        let retry = ["attempt 1 quick", "attempt 2 full"]
        let fallback = span("debug", "full", 1, 2, events: retry, count: "2")
        #expect(Self.validReconnects([full, inherited, fallback]))
        #expect(!Self.validReconnects([span("debug", "full", 1, 2), full]))
        #expect(!Self.validReconnects([span("debug", "quick", 1, 2, events: retry, count: "2"), full]))
        #expect(!Self.validReconnects([span("debug", "full", 1, 2, events: retry), full]))
        #expect(!Self.validReconnects([span("debug", "full", 1, 2, events: retry, count: "2", outcome: "error"), full]))
        #expect(!Self.validReconnects([span("debug", "full", 1, 2, events: ["attempt 1 quick", "attempt 3 full"], count: "2"), full]))
        #expect(!Self.validReconnects([quick, span("debug", "full", 5, 6, events: retry, count: "2")]))
        let tooMany = ConnectOptions().reconnectAttempts + 1
        let unbounded = ["attempt 1 quick"] + (2 ... tooMany).map { "attempt \($0) full" }
        #expect(!Self.validReconnects([span("debug", "full", 1, 2, events: unbounded, count: String(tooMany)), full]))
        #expect(!Self.validReconnects([span("debug", "quick", 1, 2, events: ["attempt 1 quick", "attempt 2 quick"], count: "2"), full]))
        #expect(!Self.validReconnects([quick, full] + Array(repeating: inherited, count: 100)))
        #expect(!Self.validReconnects([quick, span("signal_disconnected", "full", 3, 4, events: []), full]))
        #expect(!Self.validReconnects([quick, span("websocket", "quick", 3, 4), full]))
        #expect(!Self.validReconnects([quick, span("signal_disconnected", "full", 7, 8), full]))
        #expect(!Self.validReconnects([span("debug", "quick", 1, 2, events: []), full]))
    }

    @Test func memoryChecksRequireTheInjectedTransition() {
        func pressure(_ time: UInt64, _ value: String?, trace: String = "process") -> OTLPFile.Log {
            .init(time: time, eventName: "lk.device.memory.changed", body: nil, traceId: trace, spanId: "", severity: 9,
                  attributes: value.map { ["lk.device.memory.pressure": $0] } ?? [:])
        }
        func fence(_ time: UInt64) -> OTLPFile.Log {
            .init(time: time, eventName: "e2e.memory.boundary", body: "test", traceId: "process", spanId: "", severity: 9, attributes: [:])
        }
        // The host warned, then the thermal fixture reset pressure before the injected pair.
        // Another scope even reported recovery during the injection. Only our process can satisfy it.
        let outside = [pressure(1, "warning"), pressure(2, "normal"), fence(3), pressure(5, "normal", trace: "other"),
                       fence(9), pressure(10, "critical"), pressure(11, "normal")]
        let critical = pressure(4, "critical"), recovery = pressure(6, "normal")
        #expect(Self.validMemoryTransition(outside + [recovery, critical]))
        #expect(!Self.validMemoryTransition(outside + [critical, recovery, pressure(12, "normal")]))
        #expect(!Self.validMemoryTransition([critical, recovery]))
        for invalid in [[], [critical], [recovery], [pressure(4, "normal"), pressure(6, "critical")], [critical, critical, recovery],
                        [critical, recovery, recovery], [critical, pressure(5, nil), recovery]]
        {
            #expect(!Self.validMemoryTransition(outside + invalid))
        }
    }

    /// One call and its aftermath: connect → publish (one publish fails on a denied microphone) →
    /// subscribe to first media → quick and full reconnect → app data → disconnect → opt-out.
    @Test(.enabled(if: collectorAvailable, "no LK_TELEMETRY_ENDPOINT and no collector on 127.0.0.1:4319"))
    func aCallFromConnectToOptOut() async throws {
        try AudioManager.shared.setManualRenderingMode(true)
        try #require(AudioManager.shared.isManualRenderingMode)
        try await aNegativeRetryCountStillReconnects()
        try await aSubscribeTakenBackBeforeItAttachesIsNotLeftPending()
        try await aPublishDeliveredAfterTheUnsubscribeDoesNotReopenIt()
        try await aConnectedRoomHasATelemetryScope()
        try await aConnectHoldsUploadsBeforeItSetsTheServer(cancelled: false)
        try await aConnectHoldsUploadsBeforeItSetsTheServer(cancelled: true)

        // The core reads the override when the pipeline starts: restart it pointed at the collector,
        // or at a backend of your own when `LK_TELEMETRY_ENDPOINT` is already set (see the PR).
        setenv("LK_TELEMETRY_ENDPOINT", Self.fileCollector, 0)
        let configuredWindow = StateSync<UInt64?>(nil)
        Telemetry.$didConfigure.withValue({ config in configuredWindow.mutate { $0 = config.statsWindowMs } }) {
            Telemetry.configure()
        }
        // Observe this SDK install's base window, independently of live adaptive polling.
        #expect(try #require(configuredWindow.copy()) == 60000)
        let start = UInt64(Date().timeIntervalSince1970 * 1e9)
        let marker = UUID().uuidString

        let canary = "LK-P2-HANDLER-\(UUID().uuidString)"
        try await exerciseHandlerDiagnostics(canary: canary)
        let diagnosticsEnd = UInt64(Date().timeIntervalSince1970 * 1e9)
        let resubscribe = try await attachedSubscriptionEnds(networkDetach: false)
        let networkDetach = try await attachedSubscriptionEnds(networkDetach: true)
        let overlap = try await overlappingSubscription()
        let call = try await makeCall(marker: marker)
        guard ProcessInfo.processInfo.environment["LK_TELEMETRY_ENDPOINT"] == Self.fileCollector else {
            await telemetryFlush() // nothing to read back: browse the traces instead
            print("telemetry e2e: publisher trace \(call.publisher), subscriber trace \(call.subscriber), " +
                "late joiner trace \(call.lateJoiner), manual subscriber trace \(call.manualSubscriber)")
            return
        }
        let otlp = try await Self.flushedRecords(since: start) { otlp in
            call.rooms.allSatisfy { trace in
                otlp.spans.contains { $0.traceId == trace && $0.name == "lk.connect" }
                    && otlp.logs.contains { $0.traceId == trace && $0.eventName == "lk.room.disconnected" }
            }
        }
        try expectSpans(otlp, of: call)
        try expectRejoin(otlp, of: call)
        try expectRecords(otlp, of: call, marker: marker)
        try expectHandlerDiagnostics(otlp.logs.filter { $0.time <= diagnosticsEnd }, canary: canary)
        try expectSubscriptionSpans(otlp, resubscribe: resubscribe, networkDetach: networkDetach, overlap: overlap)
        try await expectOptOut(marker: marker, since: start)
    }
}
