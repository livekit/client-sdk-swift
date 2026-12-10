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

// swiftlint:disable file_length

import AVFAudio
import Foundation
@testable import LiveKit
import LiveKitFFI
@preconcurrency import LiveKitWebRTC
import class Network.NWConnection
import OSLog
import Testing
#if canImport(ScreenCaptureKit)
import ScreenCaptureKit
#endif
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

private let logSinkSelected = ProcessInfo.processInfo.environment["LK_LOG_SINK_TESTS"] != nil

/// SDK warnings and errors as both sinks see them: the app's logger, here the default
/// ``OSLogger`` (minimum level info) read back from this process's unified log, and the local
/// collector that `livekit-server --dev` exports to (see ``TelemetryTests``). Each case reads only
/// what arrived after it began, and checks that its canaries reached the app's logger at most,
/// never the export.
///
/// Opt-in, in a process of its own: ``TelemetryTests`` ends the process's telemetry for good, and
/// the app-log checks count lines that a parallel suite could also write.
///
///     LK_LOG_SINK_TESTS=1 swift test --filter LogSinkProcessTests
@Suite(.serialized, .tags(.e2e), TestLimits.e2e, .enabled(if: logSinkSelected))
// swiftlint:disable:next type_body_length
struct LogSinkProcessTests {
    struct AppLine { let level: OSLogEntryLog.Level, message: String }

    /// The core reads the endpoint when its pipeline starts: restart it once, at the collector.
    private static let pointedAtCollector: Void = {
        setenv("LK_TELEMETRY_ENDPOINT", TelemetryTests.fileCollector, 1)
        Telemetry.configure()
    }()

    init() throws {
        try #require(sharedLogger is OSLogger, "the app-log checks read the default logger")
        try TelemetryTests.requireCollecting()
        try AudioManager.shared.setManualRenderingMode(true)
        try #require(AudioManager.shared.isManualRenderingMode)
        Self.pointedAtCollector
    }

    /// What reached either sink since the window opened.
    struct Window {
        let start = UInt64(Date().timeIntervalSince1970 * 1e9)
        let offset = (try? FileManager.default.attributesOfItem(atPath: TelemetryTests.collectorOutput.path)[.size] as? NSNumber)?.uint64Value ?? 0
        /// The window's first line in the app's logger. Entry dates cannot bound a window: they run
        /// behind `Date()`, and the store returns the process's whole log.
        let marker = "sink window opened: \(UUID().uuidString.lowercased())"

        init() {
            LKLog.log(marker, .info, type: Window.self)
        }

        /// The default logger's lines whose message starts with `prefix`, after this window's marker,
        /// and before `end`'s marker if given. The logger writes on one queue of its own, in order: once
        /// `end`'s marker is read, so is every line before it. Without `end`, this waits until `count`
        /// lines arrived (at most 5 s), then returns them all.
        func app(_ prefix: String, count: Int = 1, until end: Window? = nil) async throws -> [AppLine] {
            var lines: [AppLine]?
            for _ in 0 ..< 50 {
                lines = try read(prefix, until: end)
                if let lines, end != nil || lines.count >= count { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            return try #require(lines, "a window's marker never reached the app's logger")
        }

        /// The lines between the markers, or nil until each marker was read.
        private func read(_ prefix: String, until end: Window?) throws -> [AppLine]? {
            let entries = try OSLogStore(scope: .currentProcessIdentifier)
                .getEntries(matching: NSPredicate(format: "subsystem == %@", "io.livekit.sdk"))
                .compactMap { $0 as? OSLogEntryLog }
            guard let first = entries.firstIndex(where: { $0.composedMessage.contains(marker) }) else { return nil }
            var rest = entries[(first + 1)...]
            if let end {
                guard let last = rest.firstIndex(where: { $0.composedMessage.contains(end.marker) }) else { return nil }
                rest = rest[..<last]
            }
            return rest.filter { $0.composedMessage.contains("] \(prefix)") }.map { AppLine(level: $0.level, message: $0.composedMessage) }
        }

        /// The collector's records once `prefixes` each arrived at least `count` times.
        func exported(_ prefixes: [String], count: Int = 1) async throws -> [OTLPFile.Log] {
            let otlp = try await TelemetryTests.flushedRecords(since: start) { otlp in
                prefixes.allSatisfy { prefix in otlp.logs.count(where: { $0.body?.hasPrefix(prefix) == true }) >= count }
            }
            return otlp.logs
        }

        /// Every byte the collector wrote since the window opened, any record and any process.
        func raw() throws -> String {
            let handle = try FileHandle(forReadingFrom: TelemetryTests.collectorOutput)
            defer { try? handle.close() }
            try handle.seek(toOffset: offset)
            return try String(bytes: handle.readToEnd() ?? Data(), encoding: .utf8) ?? ""
        }
    }

    private static func canary(_ name: String) -> String {
        "\(name)-\(UUID().uuidString.lowercased())"
    }

    /// Records whose body starts with `prefix`.
    private static func records(_ logs: [OTLPFile.Log], _ prefix: String) -> [OTLPFile.Log] {
        logs.filter { $0.body?.hasPrefix(prefix) == true }
    }

    /// Records whose body starts with `prefix`, logged after `window` opened and before `next` did.
    private static func records(_ logs: [OTLPFile.Log], _ prefix: String, from window: Window, to next: Window) -> [OTLPFile.Log] {
        records(logs, prefix).filter { $0.time >= window.start && $0.time < next.start }
    }

    private static let warn = 13, error = 17

    @Test func packetDecryptErrorsAreBoundedOnlyInTheCollector() async throws {
        try await TestEnvironment.withRoom { room in
            let window = Window()
            let trace = try #require(room.telemetryScope?.traceId())
            let identity = try #require(room.localParticipant.identity?.stringValue)
            let manager = E2EEManager(options: .sharedKey(Self.canary("key")))
            let pair = room.subscriberDataChannel
            pair.set(e2eeManager: manager)
            defer { manager.cleanUp() }
            let bad = try Livekit_DataPacket.with { $0.encryptedPacket = Livekit_EncryptedPacket() }.serializedData()
            for _ in 0 ..< 4 { pair.handle(received: bad, isReliable: false) }
            pair.handle(received: Data([0xFF]), isReliable: false)

            // Install the missing cryptor and receive one valid encrypted packet.
            manager.setup(room: room)
            let payload = try Livekit_EncryptedPacketPayload.with { $0.user = Livekit_UserPacket() }.serializedData()
            let encrypted = try manager.encrypt(data: payload)
            let valid = try Livekit_DataPacket.with {
                $0.encryptedPacket = Livekit_EncryptedPacket(rtcPacket: encrypted)
                $0.participantIdentity = identity
            }.serializedData()
            pair.handle(received: valid, isReliable: false)
            manager.cleanUp()
            pair.handle(received: bad, isReliable: false)

            let failure = "failed to decrypt data packet; dropping it:"
            let summary = "media diagnostic repeated: event=data.packet_decryption_failed repeated_count=3"
            let unrelated = "Could not decode data message"
            let app = try await window.app(failure, count: 5)
            #expect(app.count == 5 && app.allSatisfy { $0.level == .error && $0.message.contains("Cryptor is nil") })
            let logs = try await window.exported([failure, summary, unrelated])
            #expect(Self.records(logs, failure).map(\.severity) == [Self.error, Self.error])
            #expect(Self.records(logs, summary).map(\.severity) == [Self.error])
            #expect(Self.records(logs, unrelated).map(\.severity) == [Self.error])
            #expect(logs.filter { $0.attributes["lk.log.logger"] == "DataChannelPair" }.allSatisfy { $0.traceId == trace })
            #expect(try !window.raw().contains("Cryptor is nil"))
        }
    }

    @Test func metricsFailureKeepsItsDetailInTheApp() async throws {
        struct MetricsFailure: Error, CustomStringConvertible { let description: String }
        try await TestEnvironment.withRoom(RoomTestingOptions(canPublish: true, canPublishSources: [.microphone])) { room in
            let track = TestAudioTrack()
            _ = try await room.localParticipant.publish(audioTrack: track)
            try await poll(for: "metrics registered") { track.delegates.allDelegates.contains { $0 === room.metricsManager } }
            let canary = Self.canary("metrics")
            room.publisherDataChannel = MockDataChannelPair { _ in throw MetricsFailure(description: canary) }
            let window = Window()
            room.metricsManager.track(track, didUpdateStatistics: TrackStatistics(from: [], prevStatistics: nil), simulcastStatistics: [:])
            let prefix = "Failed to send metrics: "
            #expect(try await window.app(prefix + canary).map(\.level) == [.notice])
            let records = try await Self.records(window.exported([prefix]), prefix)
            let trace = try #require(room.telemetryScope?.traceId())
            #expect(records.map(\.severity) == [Self.warn])
            #expect(records.allSatisfy { $0.traceId == trace && $0.body?.hasPrefix(prefix + "error_type=MetricsFailure") == true })
            #expect(try !window.raw().contains(canary))
        }
    }

    // MARK: - Reconnect

    /// Each refused callback keeps its historical error and records the admission reason once.
    @Test func refusedReconnectsLogOncePerCallback() async throws {
        try await TestEnvironment.withRoom { room in
            let window = Window()
            let trace = try #require(room.telemetryScope?.traceId())
            room._state.mutate { $0.isReconnectingWithMode = .quick } // one already runs
            await room.signalClient(room.signalClient, didUpdateConnectionState: .disconnected, oldState: .connected,
                                    disconnectError: LiveKitError(.network))
            let mode = try #require(room._state.transport)
            let primary = try #require([mode.publisher, mode.subscriber].first { $0.isPrimary })
            room.transport(primary, didUpdateState: .disconnected)
            let refusal = "[Connect] Reconnect already in progress"
            let app = try await window.app(refusal, count: 2)
            room._state.mutate { $0.isReconnectingWithMode = nil }
            #expect(app.map(\.level) == [.error, .error])
            #expect(try await window.app("Failed calling startReconnect", count: 0).isEmpty)

            let logs = try await window.exported([refusal], count: 2).filter { $0.traceId == trace }
            #expect(Self.records(logs, refusal).map(\.severity) == [Self.error, Self.error])
            #expect(Self.records(logs, "Failed calling startReconnect").isEmpty)
        }
    }

    /// The other admission refusal: a Room that is not connected.
    @Test func aReconnectOfAnUnconnectedRoomIsAnError() async throws {
        let window = Window()
        await #expect(throws: LiveKitError.self) { try await Room().startReconnect(reason: .debug) }
        #expect(try await window.app("[Connect] Must be called with connected state").map(\.level) == [.error])
    }

    /// Each failed attempt produces one error, including the last attempt.
    /// Telemetry gets the error's category: a connect error can name the host.
    @Test func failedReconnectAttemptsAreErrors() async throws {
        try await TestEnvironment.withRoom { room in
            let window = Window()
            let trace = try #require(room.telemetryScope?.traceId())
            let host = Self.canary("reconnect-host") + ".invalid"
            room._state.mutate {
                $0.connectOptions = ConnectOptions(reconnectAttempts: 2, reconnectAttemptDelay: 0.1, reconnectMaxDelay: 0.2)
                $0.connectedUrl = URL(string: "ws://\(host):7880")
            }

            try await room.startReconnect(reason: .debug)
            #expect(room.connectionState == .disconnected)

            #expect(try await window.app("reconnect attempt failed: attempt=1").map(\.level) == [.error])
            #expect(try await window.app("reconnect attempt failed: attempt=2").map(\.level) == [.error])
            #expect(try await window.app("failed to reconnect; disconnecting", count: 0).isEmpty)

            let logs = try await window.exported(["reconnect attempt failed"], count: 2).filter { $0.traceId == trace }
            let attempts = Self.records(logs, "reconnect attempt failed:")
            #expect(attempts.map(\.severity) == [Self.error, Self.error])
            #expect(["attempt=1 ", "attempt=2 "].allSatisfy { number in attempts.contains { $0.body?.contains(number) == true } })
            #expect(attempts.allSatisfy { $0.body?.contains("error_type=") == true })
            let terminal = Self.records(logs, "failed to reconnect; disconnecting")
            #expect(terminal.isEmpty)

            #expect(try !window.raw().contains(host), "the host reached the export")
        }
    }

    /// Disconnect during a live retry. Its diagnostic remains in the app at the historical level.
    @Test func disconnectDuringReconnectKeepsTheAttemptErrorLocal() async throws {
        let stalled = try FakeWebSocketServer(.upgradeOnly)
        defer { stalled.cancel() }
        let url = try await stalled.url()
        try await TestEnvironment.withRoom { room in
            let window = Window()
            let trace = try #require(room.telemetryScope?.traceId())
            room._state.mutate {
                $0.connectedUrl = url
                $0.connectOptions = ConnectOptions(reconnectAttempts: 2)
            }
            let retry = Task { try await room.startReconnect(reason: .debug) }
            try await poll(timeout: 5, for: "the reconnect socket") { !stalled.connections.isEmpty }
            await room.disconnect()
            try await retry.value
            #expect(try await window.app("reconnect attempt failed:").map(\.level) == [.error])
            let marker = Self.canary("cancelled-reconnect-control")
            room.log(marker, .warning)
            let logs = try await window.exported([marker])
            #expect(Self.records(logs, marker).map(\.traceId) == [trace])
            #expect(Self.records(logs, "reconnect attempt failed:").isEmpty)
            #expect(Self.records(logs, "failed to reconnect; disconnecting").isEmpty)
        }
    }

    // MARK: - Privacy of exported errors

    /// A region lookup that fails with an HTTP body, then with an error naming the settings host:
    /// the app's logger keeps both, the export only their category.
    @Test func aFailedRegionLookupExportsOnlyItsCategory() async throws {
        let host = Self.canary("region-host") + ".livekit.cloud"
        let body = Self.canary("region-body")
        let provided = try #require(URL(string: "https://\(host)"))
        URLProtocol.registerClass(MockURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(MockURLProtocol.self)
            MockURLProtocol.reset()
        }
        MockURLProtocol.setAllowedHosts([host])
        MockURLProtocol.setAllowedPaths([provided.regionSettingsUrl().path])
        let lookups = StateSync(0)
        MockURLProtocol.setRequestHandler { request in
            guard lookups.mutate({ $0 += 1; return $0 }) > 1 else {
                return MockURLProtocol.Response(statusCode: 503, headers: [:], body: Data(body.utf8))
            }
            throw URLError(.cannotFindHost, userInfo: [NSURLErrorFailingURLStringErrorKey: request.url?.absoluteString ?? host])
        }

        try await TestEnvironment.withRoom { room in
            let window = Window()
            // Files the other Room's records under this Room's trace, which has a server to export to.
            let span = try #require(room.telemetryScope?.start(name: .connect, parent: nil))
            let failover = Room()
            let initial = try #require(URL(string: "ws://127.0.0.1:1"))
            for _ in 0 ..< 2 {
                await TelemetrySpan.$current.withValue(span) {
                    await #expect(throws: (any Error).self) {
                        _ = try await failover.connectWithCloudRegionFailover(regionManager: RegionManager(providedUrl: provided),
                                                                              initialUrl: initial, initialRegion: nil, token: "token")
                    }
                }
            }
            span.end(outcome: .ok, error: nil)

            let app = try await window.app("Failed to resolve next region", count: 2)
            #expect(app.map(\.level) == [.notice, .notice])
            #expect(app.first?.message.contains(body) == true, "the app's logger keeps the response body")
            #expect(app.last?.message.contains(host) == true, "the app's logger keeps the failing URL")

            let logs = try await Self.records(window.exported(["Failed to resolve next region"], count: 2), "Failed to resolve next region: error_type=")
            #expect(logs.map(\.severity) == [Self.warn, Self.warn])
            #expect(logs.allSatisfy { $0.attributes["lk.log.logger"] == "Room" && $0.spanId.isEmpty == false })

            // The settings fetch itself is an error, as before telemetry. Outside any span, the manager's
            // own Room is where its record lands.
            let trace = try #require(room.telemetryScope?.traceId())
            let scoped = try #require(await room.regionManager(for: provided))
            await #expect(throws: (any Error).self) { _ = try await scoped.resolveBest(token: "token") }
            let fetch = "[Region] Failed to fetch region settings"
            let fetchApp = try await window.app(fetch, count: 3)
            #expect(fetchApp.map(\.level) == [.error, .error, .error] && fetchApp.first?.message.contains(body) == true, "\(fetchApp.map(\.message))")
            let fetches = try await Self.records(window.exported([fetch], count: 3), fetch + ": error_type=")
            #expect(fetches.map(\.severity) == [Self.error, Self.error, Self.error])
            #expect(fetches.filter { $0.spanId.isEmpty }.map(\.traceId) == [trace], "the unscoped fetch is filed under its Room")
            try await Self.checkCancelledLookup(scoped, room: room, prefix: fetch)
            #expect(try !window.raw().contains(host) && !window.raw().contains(body), "the lookup error reached the export")
        }
    }

    private static func checkCancelledLookup(_ scoped: RegionManager, room: Room, prefix: String) async throws {
        MockURLProtocol.setRequestHandler { _ in throw URLError(.cancelled) }
        let cancelled = Window()
        await #expect(throws: (any Error).self) { _ = try await scoped.resolveBest(token: "token") }
        #expect(try await cancelled.app(prefix).map(\.level) == [.error])
        let control = Self.canary("after-cancelled-fetch")
        room.log(control, .warning)
        let afterCancellation = try await cancelled.exported([control])
        #expect(Self.records(afterCancellation, control).count == 1)
        #expect(Self.records(afterCancellation, prefix).isEmpty)
    }

    // MARK: - ICE send

    /// One diagnostic per missing socket. The app sees the error even during teardown.
    /// Only active losses reach the collector. Subscriber candidates isolate the injected sends.
    @Test func aFailedActiveIceSendIsOneError() async throws {
        let canaries = [Self.canary("ice-teardown"), Self.canary("ice-active")]
        try await TestEnvironment.withRoom { room in
            let mode = try #require(room._state.transport)
            try #require(mode.dedicatedSubscriber == nil, "the Room's own candidates target the subscriber too")
            let probe = try await Transport(config: .liveKitDefault(), target: .subscriber, primary: false, delegate: room)
            let prefix = "Failed to send iceCandidate", own = "Failed to send iceCandidate: target=subscriber"
            let mute = "failed to send queued signal request: request=mute"

            // The session ends: the send returns once its catch ran.
            let teardown = Window()
            let socket = await room.signalClient.replaceSocket(nil, awaitingConnectResponse: true)
            try? await room.signalClient.sendCandidate(candidate: Self.candidate(canaries[0]), target: .subscriber)
            // Active, through the Room's own callback: its task reports in both sinks before the phase closes.
            let active = Window()
            await room.signalClient.replaceSocket(nil)
            room.transport(probe, didGenerateIceCandidate: Self.candidate(canaries[1]))
            _ = try await active.app(own)
            _ = try await active.exported([own])
            let unrelated = Window()
            try? await room.signalClient.sendMuteTrack(trackSid: Track.Sid(from: "TR_unrelated"), muted: true)
            // Back well before the signal ping times out and reconnects.
            let end = Window()
            await room.signalClient.replaceSocket(socket)
            await probe.close()

            // Waits out the export for a second record of this case's candidates.
            let logs = try await teardown.exported([own, mute], count: 2)
            // Each phase between the window it opened and the next: this case's candidate reports only in the active one.
            let phases: [(OSLogEntryLog.Level, Int?)?] = [(.error, nil), (.error, Self.error), nil]
            for ((phase, next), reports) in zip([(teardown, active), (active, unrelated), (unrelated, end)], phases) {
                let app = try await phase.app(own, until: next), exported = Self.records(logs, own, from: phase, to: next)
                #expect(app.map(\.level) == (reports.map { [$0.0] } ?? []), "app, phase from \(phase.marker): \(app.map(\.message))")
                #expect(exported.map(\.severity) == (reports?.1.map { [$0] } ?? []), "export, phase from \(phase.marker): \(exported.map(\.body))")
                #expect(exported.allSatisfy { $0.body == "\(own) error_type=LiveKitError.104 code=104" })
            }
            #expect(try await unrelated.app(mute, until: end).map(\.level) == [.error], "a missing socket also fails unrelated requests")
            #expect(Self.records(logs, mute, from: unrelated, to: end).map(\.severity) == [Self.error])

            #expect(try await teardown.app("WebSocket is nil", count: 0, until: end).isEmpty)
            #expect(Self.records(logs, "WebSocket is nil").isEmpty)
            // Any additional candidates in the active phase are genuine send errors.
            let app = try await teardown.app(prefix, until: end), exported = Self.records(logs, prefix, from: teardown, to: end)
            #expect(app.allSatisfy { [.notice, .error].contains($0.level) } && exported.allSatisfy { [Self.warn, Self.error].contains($0.severity) },
                    "\(app.map(\.level))")
            #expect(try await exported.count == (active.app(prefix, until: end)).count, "one export per active socket loss")
            #expect(app.allSatisfy { line in canaries.allSatisfy { !line.message.contains($0) } }, "a candidate reached the app's logger")
            let raw = try teardown.raw()
            #expect(canaries.allSatisfy { !raw.contains($0) }, "a candidate reached the export")
        }
    }

    /// Real loopback sockets in the signal client's place, with no `cleanUp()` in between, in two
    /// matched pairs: a socket the server closed with code 1000 against one that a TCP reset failed
    /// (both fail the send as cancelled), and a send stalled on its socket that a reset fails after a
    /// reconnect replaced that socket against one that a reset fails while its socket is current.
    /// Each case sends its own candidate, in a window of its own: only the two current failures
    /// report, at error in both sinks, with the target and the category. Between cases the closed
    /// socket stays in place, where the Room's own candidates (see above) fail quietly too.
    @Test func anIceSendOnAClosedOrReplacedSocketIsQuiet() async throws {
        let servers = try [FakeWebSocketServer(.closeFrame), FakeWebSocketServer(.reset)]
        defer { servers.forEach { $0.cancel() } }
        var sockets: [LiveKit.WebSocket] = []
        for server in servers {
            try await sockets.append(WebSocket(url: server.url(), headers: [], timeoutInterval: 5))
        }
        // Each ends after one frame from the client: one with a close frame, one with a reset.
        for socket in sockets {
            try await socket.send(data: Data([0]))
            await #expect(throws: LiveKitError.self) { for try await _ in socket {} }
        }
        try #require(sockets[0].isClosedByPeer && !sockets[1].isClosedByPeer)

        try await TestEnvironment.withRoom { room in
            let mode = try #require(room._state.transport)
            try #require(mode.dedicatedSubscriber == nil, "the Room's own candidates target the subscriber too")
            let target = Livekit_SignalTarget.subscriber
            let client = room.signalClient
            let parked = sockets[0]
            let signal = await client.replaceSocket(parked)

            // One window per case, each opened as the previous case's send returned, and a last one that closes them.
            let names = ["closed-by-peer", "reset-current", "stalled-replaced", "stalled-current"]
            var windows: [Window] = [], canaries: [String] = []
            for (name, socket) in zip(names, sockets) {
                windows.append(Window())
                canaries.append(Self.canary("ice-\(name)"))
                await client.replaceSocket(socket)
                try? await client.sendCandidate(candidate: Self.candidate(canaries[canaries.count - 1]), target: target)
                await client.replaceSocket(parked)
            }
            for (name, replacedFirst) in zip(names[2...], [true, false]) {
                windows.append(Window())
                try await canaries.append(Self.failStalledSend(name, target, client, replacedFirst: replacedFirst, parked: parked))
            }
            windows.append(Window())
            await client.replaceSocket(signal)

            let prefix = "Failed to send iceCandidate", own = "\(prefix): target=\(target.logName)"
            // Waits out the export for a third record: only the two current failures may report.
            let logs = try await windows[0].exported([own], count: 3)
            for (index, reports) in [false, true, false, true].enumerated() {
                let (phase, next) = (windows[index], windows[index + 1])
                let app = try await phase.app(own, until: next), exported = Self.records(logs, own, from: phase, to: next)
                #expect(app.map(\.level) == (reports ? [.error] : [.notice]), "\(names[index]) app: \(app.map(\.message))")
                #expect(exported.map(\.severity) == (reports ? [Self.error] : []), "\(names[index]) export: \(exported.map(\.body))")
                #expect(exported.allSatisfy { $0.body == "\(own) error_type=LiveKitError.202 code=202" })
            }
            // A current failure can take the Room's own candidates with it: each one an error, once in each sink.
            let app = try await windows[0].app(prefix, until: windows[names.count])
            let exported = Self.records(logs, prefix, from: windows[0], to: windows[names.count])
            #expect(app.allSatisfy { [.error, .notice].contains($0.level) } && exported.allSatisfy { $0.severity == Self.error }, "\(app.map(\.level))")
            #expect(app.count(where: { $0.level == .error }) == exported.count, "one export per unexpected loss")
            #expect(app.allSatisfy { line in canaries.allSatisfy { !line.message.contains($0) } }, "a candidate reached the app's logger")
            let raw = try windows[0].raw()
            #expect(canaries.allSatisfy { !raw.contains($0) }, "a candidate reached the export")
        }
    }

    /// A candidate whose SDP starts with `canary`. A padding of `padding` bytes follows it.
    private static func candidate(_ canary: String, padding: Int = 0) -> IceCandidate {
        IceCandidate(sdp: "candidate:1 1 udp 2122260223 \(canary) 54321 typ host" + String(repeating: "x", count: padding),
                     sdpMLineIndex: 0, sdpMid: "0")
    }

    /// Sends a candidate of its own through `client` on a socket whose server reads only the first
    /// bytes. The candidate is larger than loopback TCP buffers, so its send waits on that socket
    /// until a reset fails it. The server must read the candidate's first bytes first: proof that the
    /// send took this socket. With `replacedFirst`, a reconnect swaps in a replacement before the
    /// reset; otherwise right after the failure. A later candidate must then reach the replacement,
    /// which must never see the stalled one. Leaves `parked` in place. Returns the stalled candidate's canary.
    private static func failStalledSend(_ name: String, _ target: Livekit_SignalTarget, _ client: SignalClient,
                                        replacedFirst: Bool, parked: LiveKit.WebSocket) async throws -> String
    {
        let stalled = try FakeWebSocketServer(.upgradeOnly)
        let replacement = try FakeWebSocketServer(.idle)
        defer { stalled.cancel(); replacement.cancel() }
        let socket = try await WebSocket(url: stalled.url(), headers: [], timeoutInterval: 5)
        let next = try await WebSocket(url: replacement.url(), headers: [], timeoutInterval: 5)
        let canary = Self.canary("ice-\(name)")
        await client.replaceSocket(socket)
        let send = Task { try? await client.sendCandidate(candidate: Self.candidate(canary, padding: 32 << 20), target: target) }

        try await readFrame(containing: canary, from: #require(stalled.connections.first))
        if replacedFirst { await client.replaceSocket(next) }
        stalled.connections.forEach { stalled.cancel($0, force: true) }
        await send.value
        if !replacedFirst { await client.replaceSocket(next) }

        // The Room's pings reach the replacement too: decode its frames and keep only candidates.
        let candidates: @Sendable () -> [String] = {
            replacement.frames.copy().compactMap { try? Livekit_SignalRequest(serializedBytes: $0.payload) }
                .compactMap { request -> String? in
                    guard case let .trickle(trickle) = request.message else { return nil }
                    return trickle.candidateInit
                }
        }
        let later = Self.canary("ice-\(name)-later")
        try await client.sendCandidate(candidate: Self.candidate(later), target: target)
        try await poll(timeout: 5, for: "the replacement read the later candidate") { candidates().contains { $0.contains(later) } }
        #expect(!candidates().contains { $0.contains(canary) }, "\(name): the stalled candidate reached the replacement")
        // Before the servers go: a send on a socket whose server left would fail while current.
        await client.replaceSocket(parked)
        return canary
    }

    /// Reads the client's frames on the server's side of `connection` until one whose payload, as far
    /// as it arrived, holds `canary`. Whole frames before it, such as the Room's pings, are skipped.
    private static func readFrame(containing canary: String, from connection: NWConnection) async throws {
        var bytes = Data()
        var start = 0
        while true {
            let chunk = AsyncCompleter<Data>(label: "stalled.read", defaultTimeout: 5)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { content, _, _, error in
                guard let content, !content.isEmpty else { return chunk.resume(throwing: error ?? LiveKitError(.network)) }
                chunk.resume(returning: content)
            }
            bytes += try await chunk.wait()
            let all = [UInt8](bytes)
            // A client frame: two header bytes, a 16- or 64-bit length when the 7-bit one is 126 or 127,
            // a 4-byte mask key, then the payload.
            while all.count - start >= 2 {
                let short = Int(all[start + 1] & 0x7F)
                let header = 2 + (short == 126 ? 2 : short == 127 ? 8 : 0) + 4
                guard all.count - start >= header else { break }
                let length = short < 126 ? short : all[start + 2 ..< start + header - 4].reduce(0) { $0 << 8 | Int($1) }
                let mask = Array(all[start + header - 4 ..< start + header])
                let available = all[start + header ..< min(all.count, start + header + length)]
                let payload = Data(available.enumerated().map { $1 ^ mask[$0 % 4] })
                if payload.range(of: Data(canary.utf8)) != nil { return }
                guard available.count == length else { break }
                start += header + length
            }
        }
    }

    /// A candidate gathered after signal close reports a local error.
    @Test func anIceSendAfterCloseIsQuiet() async throws {
        let window = Window()
        let room = Room()
        let transport = try await Transport(config: .liveKitDefault(), target: .publisher, primary: true, delegate: room)
        room.transport(transport, didGenerateIceCandidate: IceCandidate(sdp: "candidate:closed", sdpMLineIndex: 0, sdpMid: "0"))

        let app = try await window.app("Failed to send iceCandidate").filter { $0.message.contains("connectionState is .disconnected") }
        #expect(app.map(\.level) == [.error], "the app retains the failed send")
        let control = Self.canary("after-close")
        LKLog.log(control, .warning, type: Self.self)
        let logs = try await window.exported([control])
        #expect(Self.records(logs, control).count == 1)
        #expect(Self.records(logs, "Failed to send iceCandidate").isEmpty)
        await transport.close()
    }

    #if os(macOS)

    // MARK: - Screen capture

    private final class Frames: NSObject, LKRTCVideoCapturerDelegate {
        func capturer(_: LKRTCVideoCapturer, didCapture _: LKRTCVideoFrame) {}
    }

    private final class Source: MacOSScreenCaptureSource {}

    /// The real delegate callback with a system error whose text is a canary, on two captures that
    /// two balanced starts each keep counted. The first gets the end of a stream that a stop
    /// released before a new one replaced it, then a failure of its current stream. The second's
    /// current stream ends by the user's stop. A third capture's stream fails after the app's final
    /// stop took the last count, before any teardown. Each end is an error, as before telemetry. Only
    /// the current streams' ends take a stop, one of two, so each stream stays for the other. The
    /// app's logger keeps the system's text, the export gets the code.
    @available(macOS 12.3, *)
    @Test func aScreenStreamEndExportsOnlyItsCode() async throws {
        let canary = Self.canary("scstream")
        let window = Window()
        let failing = MacOSScreenCapturer(delegate: Frames(), captureSource: Source(), options: ScreenShareCaptureOptions())
        let userStopped = MacOSScreenCapturer(delegate: Frames(), captureSource: Source(), options: ScreenShareCaptureOptions())
        let released = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        let current = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        let stoppedByUser = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        for (capturer, stream) in [(failing, current), (userStopped, stoppedByUser)] {
            capturer._state.mutate { $0.startStopCounter = 2 }
            capturer._screenCapturerState.mutate { $0.scStream = stream }
        }

        failing.stream(released, didStopWithError: SCStreamError(.internalError, userInfo: [NSLocalizedDescriptionKey: canary]))
        failing.stream(current, didStopWithError: SCStreamError(.internalError, userInfo: [NSLocalizedDescriptionKey: canary]))
        userStopped.stream(stoppedByUser, didStopWithError: SCStreamError(.userStopped, userInfo: [NSLocalizedDescriptionKey: canary]))
        // The base capturer's stop releases nothing: its stream stays installed, as under a teardown.
        let finalStopped = ScreenCapturer(delegate: Frames(), options: ScreenShareCaptureOptions())
        let underStop = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        finalStopped._state.mutate { $0.startStopCounter = 1 }
        finalStopped._screenCapturerState.mutate { $0.scStream = underStop }
        #expect(try await finalStopped.stopCapture())
        finalStopped.stream(underStop, didStopWithError: SCStreamError(.internalError, userInfo: [NSLocalizedDescriptionKey: canary]))
        try await poll(timeout: 5, for: "each current stream's end took one stop") {
            failing._state.startStopCounter == 1 && userStopped._state.startStopCounter == 1
        }
        #expect(failing.scStream === current && userStopped.scStream === stoppedByUser, "one stop of two released a stream")

        let prefix = "screen capture stream stopped; stopping capture: "
        let app = try await window.app(prefix, count: 4)
        #expect(app.map(\.level) == [.error, .error, .error, .error], "\(app.map(\.message))")
        #expect(app.allSatisfy { $0.message.contains(canary) }, "the app's logger keeps the system's text")
        let logs = try await Self.records(window.exported([prefix], count: 1), prefix)
        #expect(logs.map(\.severity) == [Self.error])
        #expect(logs.allSatisfy { $0.body?.hasPrefix(prefix + "error_type=") == true && $0.body?.contains(" code=-38") == true },
                "\(logs.map(\.body))")
        #expect(try !window.raw().contains(canary), "the system's text reached the export")

        // These streams never started in ScreenCaptureKit. Remove the fixtures before the final stop.
        for capturer in [failing, userStopped] {
            capturer._screenCapturerState.mutate { $0.scStream = nil }
            #expect(try await capturer.stopCapture())
            #expect(capturer.captureState == .stopped && capturer.scStream == nil)
        }
    }
    #endif

    // MARK: - Recorder

    /// One 48 kHz frame resampled to 24 kHz fits no output frame, so the converter itself fails.
    /// The app's logger keeps the converter's text, the export only its code.
    @Test func aConverterErrorExportsOnlyItsCode() async throws {
        let window = Window()
        let recorder = LocalAudioTrackRecorder(track: TestAudioTrack(), format: .pcmFormatFloat32, sampleRate: 24000)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1))
        buffer.frameLength = 1
        let stream = try await recorder.start()
        recorder.render(pcmBuffer: buffer)
        recorder.stop()
        withExtendedLifetime(stream) {}

        let prefix = "dropping recorded audio buffer: reason=pcm_conversion_failed detail="
        let app = try await window.app(prefix + "Conversion failed: ")
        #expect(app.map(\.level) == [.error])
        let text = try #require(app.first?.message.components(separatedBy: "Conversion failed: ").last)
        #expect(text.contains("-50"), "the app lost the converter's text: \(text)")

        let exported = prefix + "converter_error error_type=NSError code=-50"
        let logs = try await window.exported([exported])
        #expect(Self.records(logs, prefix).map(\.body) == [exported])
        #expect(Self.records(logs, prefix).map(\.severity) == [Self.error])
        #expect(try !window.raw().contains(text), "the converter's text reached the export")
    }

    /// A second registration of one method through the deprecated participant API: the catch
    /// stays an error and keeps the method in the app's logger; the export gets the category.
    @available(*, deprecated)
    @Test func aDuplicateRegistrationExportsNoMethodName() async throws {
        let method = Self.canary("rpc-method")
        try await TestEnvironment.withRoom { room in
            let window = Window()
            let trace = try #require(room.telemetryScope?.traceId())
            await room.localParticipant.registerRpcMethod(method) { _ in "" }
            #expect(try await window.app("RPC method", count: 0).isEmpty, "the first registration logs nothing")
            await room.localParticipant.registerRpcMethod(method) { _ in "" }

            let app = try await window.app("RPC method '\(method)' already registered")
            #expect(app.map(\.level) == [.error])
            let logs = try await window.exported(["RPC method registration failed"])
            #expect(Self.records(logs, "RPC method registration failed: error_type=LiveKitError").map(\.severity) == [Self.error])
            #expect(Self.records(logs, "RPC method registration failed").allSatisfy { $0.traceId == trace })
            #expect(try !window.raw().contains(method), "the method name reached the export")
        }
    }

    // MARK: - Media conversion

    /// What `body` printed to stdout.
    private static func stdout(_ body: () throws -> Void) rethrows -> String {
        fflush(Darwin.stdout)
        let pipe = Pipe()
        let saved = dup(STDOUT_FILENO)
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        defer {
            fflush(Darwin.stdout)
            dup2(saved, STDOUT_FILENO)
            close(saved)
        }
        try body()
        fflush(Darwin.stdout)
        dup2(saved, STDOUT_FILENO)
        try? pipe.fileHandleForWriting.close()
        return String(bytes: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }

    /// Four buffers the recorder cannot convert: one error with the helper's reason, one repeat
    /// summary at stop, and nothing on stdout, where the helper printed once per buffer before.
    @Test func repeatedRecordingConversionFailuresAreCounted() async throws {
        let window = Window()
        let recorder = LocalAudioTrackRecorder(track: TestAudioTrack(), format: .pcmFormatInt16, sampleRate: 24000)
        let stream = try await recorder.start()
        // Float32 in, Int16 out: a conversion the helper does not do.
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
        let failing = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 240))
        failing.frameLength = 240

        let printed = Self.stdout {
            for _ in 0 ..< 4 { recorder.render(pcmBuffer: failing) }
            recorder.stop()
        }
        #expect(!printed.contains("Unsupported conversion"), "the helper printed: \(printed)")
        withExtendedLifetime(stream) {}

        let first = "dropping recorded audio buffer: reason=pcm_conversion_failed detail=Unsupported conversion"
        let summary = "media diagnostic repeated: event=audio.record_conversion_failed repeated_count=3"
        #expect(try await window.app(first).map(\.level) == [.error])
        #expect(try await window.app(summary).map(\.level) == [.error])
        let logs = try await window.exported([first, summary])
        #expect(Self.records(logs, first).map(\.severity) == [Self.error])
        #expect(Self.records(logs, summary).map(\.severity) == [Self.error], "one summary of the three repeats")
    }

    /// Both directions of a v2 RPC stream that its sender ends with a reason: the reader's error
    /// carries that reason. The response to the caller is unchanged, and only the category is exported.
    @Test func rpcStreamTrailersStayOutOfTheExport() async throws { // swiftlint:disable:this function_body_length
        let requestReason = Self.canary("request-trailer")
        let responseReason = Self.canary("response-trailer")
        try await TestEnvironment.withRooms([RoomTestingOptions(), RoomTestingOptions()]) { rooms in
            let room = rooms[0]
            let traces = try (#require(room.telemetryScope?.traceId()), #require(rooms[1].telemetryScope?.traceId()))
            let window = Window()
            let responses = StateSync<[String]>([])
            room.publisherDataChannel = MockDataChannelPair { packet in
                guard case let .rpcResponse(response) = packet.value, case let .error(error) = response.value else { return }
                responses.mutate { $0.append(error.message) }
            }

            // Request direction: this Room serves the call.
            await room.rpcServer.handleIncomingRequestStream(
                reader: StubTextStreamReader(topic: RpcStreamTopic.request,
                                             attributes: [RpcStreamAttribute.requestId: Self.canary("request"),
                                                          RpcStreamAttribute.method: "method",
                                                          RpcStreamAttribute.timeoutMs: "8000",
                                                          RpcStreamAttribute.version: RPC_STREAM_VERSION],
                                             result: .failure(StreamError.abnormalEnd(reason: requestReason))),
                callerIdentity: Participant.Identity(from: "caller"),
            )
            #expect(responses.copy() == ["Error reading RPC request payload"], "the caller still gets its error response")

            // Response direction: this Room makes the call.
            let destination = Participant.Identity(from: "destination")
            let remote = RemoteParticipant(info: .with {
                $0.identity = destination.stringValue
                $0.sid = "PA_destination"
                $0.clientProtocol = Int32(ClientProtocol.v1.rawValue)
            }, room: room, connectionState: .connected)
            room._state.mutate { $0.remoteParticipants[destination] = remote }
            await room.rpcClient.setAfterPublish { [weak room] requestId in
                guard let room else { return }
                await room.rpcClient.handleIncomingAck(requestId: requestId)
                await room.rpcClient.handleIncomingResponseStream(
                    reader: StubTextStreamReader(topic: RpcStreamTopic.response, attributes: [RpcStreamAttribute.requestId: requestId],
                                                 result: .failure(StreamError.abnormalEnd(reason: responseReason))),
                    senderIdentity: destination,
                )
            }
            await #expect { _ = try await room.localParticipant.performRpc(destinationIdentity: destination, method: "method",
                                                                           payload: "x", responseTimeout: 10) }
                throws: { ($0 as? RpcError)?.message == "Error reading RPC response payload" }

            let request = try await window.app("[Rpc] Failed to read v2 RPC request payload")
            let response = try await window.app("[Rpc] Failed to read v2 RPC response payload")
            #expect(request.map(\.level) == [.error] && request.first?.message.contains(requestReason) == true)
            #expect(response.map(\.level) == [.error] && response.first?.message.contains(responseReason) == true)

            let logs = try await window.exported(["[Rpc] Failed to read v2 RPC request payload", "[Rpc] Failed to read v2 RPC response payload"])
            let category = "error_type=StreamError code=0"
            #expect(Self.records(logs, "[Rpc] Failed to read v2 RPC request payload").map(\.body) == ["[Rpc] Failed to read v2 RPC request payload: \(category)"])
            #expect(Self.records(logs, "[Rpc] Failed to read v2 RPC response payload").map(\.body) == ["[Rpc] Failed to read v2 RPC response payload: \(category)"])
            #expect(Self.records(logs, "[Rpc] Failed to read v2 RPC").allSatisfy { $0.severity == Self.error && $0.traceId == traces.0 },
                    "filed under the Room that served and made the call, not the process or the other Room")
            #expect(!logs.contains { $0.traceId == traces.1 && $0.body?.hasPrefix("[Rpc]") == true })
            let raw = try window.raw()
            #expect(!raw.contains(requestReason) && !raw.contains(responseReason), "a stream trailer reached the export")
        }
    }
}

private extension SignalClient {
    /// Swaps the signal socket out from under a connected client, returning the previous one.
    /// `awaitingConnectResponse` set stands for `cleanUp()` running.
    @discardableResult
    func replaceSocket(_ socket: LiveKit.WebSocket?, awaitingConnectResponse: Bool = false) -> LiveKit.WebSocket? {
        _state.mutate { state in
            defer {
                state.socket = socket
                state.isAwaitingConnectResponse = awaitingConnectResponse
            }
            return state.socket
        }
    }
}
