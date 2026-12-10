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

/// Peer Connection Signaling Tests
///
/// Ported from rust-sdks `peer_connection_signaling_test.rs`.
/// Tests verify that both V0 (dual PC) and V1 (single PC) signaling modes work correctly.
///
/// V0 (Dual PC): Traditional mode with separate publisher and subscriber peer connections.
/// V1 (Single PC): Single peer connection for both publish and subscribe.
///
/// V1 tests reject fallback to V0 unless the fixture opts in with `toleratesTransportFallback`.

import Combine
import CoreVideo
@testable import LiveKit
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

// MARK: - SignalingMode

enum SignalingMode: CustomStringConvertible, CaseIterable {
    /// V0: Dual peer connection (/rtc path)
    case dualPC
    /// V1: Single peer connection (/rtc/v1 path)
    case singlePC

    var isSinglePeerConnection: Bool { self == .singlePC }

    var description: String {
        switch self {
        case .dualPC: "V0 (Dual PC)"
        case .singlePC: "V1 (Single PC)"
        }
    }
}

// MARK: - ReconnectWatcher

/// Watches for reconnect completion via RoomDelegate.
///
/// Delegate callbacks set flags via `StateSync`, and tests poll with `waitForReconnect()`.
private final class ReconnectWatcher: NSObject, RoomDelegate, @unchecked Sendable {
    private struct State {
        var reconnectStarted = false
        var reconnectCompleted = false
        var tracksRepublished = false
        var expectedTrackCount: Int = 0
        var publishedTrackCount: Int = 0
        var isCountingRepublishedTracks = false
    }

    private let _state = StateSync(State())

    func prepareForReconnect(expectedTrackCount: Int = 0) {
        _state.mutate {
            $0.reconnectStarted = false
            $0.reconnectCompleted = false
            $0.tracksRepublished = false
            $0.expectedTrackCount = expectedTrackCount
            $0.publishedTrackCount = 0
            $0.isCountingRepublishedTracks = false
        }
    }

    /// Polls until reconnect start + complete (and optionally tracks republished).
    func waitForReconnect(withTracks: Bool = false, timeout: TimeInterval = 30) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let state = _state.copy()
            if state.reconnectStarted, state.reconnectCompleted,
               !withTracks || state.tracksRepublished
            {
                return
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        let state = _state.copy()
        Issue.record("Reconnect timed out — started: \(state.reconnectStarted), completed: \(state.reconnectCompleted), tracks: \(state.tracksRepublished)")
    }

    // MARK: - RoomDelegate

    func room(_: Room, didStartReconnectWithMode _: ReconnectMode) {
        _state.mutate { $0.reconnectStarted = true }
    }

    func room(_: Room, didCompleteReconnectWithMode _: ReconnectMode) {
        _state.mutate {
            $0.reconnectCompleted = true
            $0.isCountingRepublishedTracks = true
        }
    }

    func room(_: Room, participant _: LocalParticipant, didPublishTrack _: LocalTrackPublication) {
        _state.mutate {
            guard $0.isCountingRepublishedTracks else { return }
            $0.publishedTrackCount += 1
            if $0.publishedTrackCount >= $0.expectedTrackCount {
                $0.tracksRepublished = true
            }
        }
    }
}

// MARK: - PeerConnectionSignalingTests

@Suite(.serialized, .tags(.e2e), TestLimits.e2e)
struct PeerConnectionSignalingTests {
    // MARK: - Helpers

    private func roomTestingOptions(
        mode: SignalingMode,
        delegate: RoomDelegate? = nil,
        canPublish: Bool = false,
        canPublishData: Bool = false,
        canSubscribe: Bool = false,
    ) -> RoomTestingOptions {
        RoomTestingOptions(
            delegate: delegate,
            singlePeerConnection: mode.isSinglePeerConnection,
            canPublish: canPublish,
            canPublishData: canPublishData,
            canSubscribe: canSubscribe,
        )
    }

    private func assertSignalingModeState(_ room: Room, mode: SignalingMode) {
        guard let transport = room._state.transport else {
            Issue.record("Transport is nil after connection")
            return
        }

        switch transport {
        case .publisherOnly:
            if mode == .dualPC {
                Issue.record("DualPC test should not have single-PC mode active")
            }
        case .subscriberPrimary, .publisherPrimary:
            if mode == .singlePC {
                let url = room.url ?? ""
                if url.contains("localhost") || url.contains("127.0.0.1") {
                    print("[\(mode)] SinglePC on localhost: fell back to dual PC (expected on older servers)")
                } else {
                    Issue.record("SinglePC requested on non-localhost URL should stay in single-PC mode")
                }
            }
        }
    }

    /// Polls `objectWillChange` for a condition to become true.
    private func waitForPublish<T: ObservableObject & Sendable>(
        on participant: T,
        timeout: TimeInterval = 30,
        _ condition: @Sendable @escaping (T) -> Bool,
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition(participant) { return }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        Issue.record("Timed out waiting for participant publish condition")
    }

    // MARK: - Parameterized Tests

    @Test(arguments: SignalingMode.allCases)
    func connect(mode: SignalingMode) async throws {
        try await TestEnvironment.withRooms([roomTestingOptions(mode: mode, canPublish: true)]) { rooms in
            let room = rooms[0]

            #expect(room.connectionState == .connected)
            #expect(room.localParticipant.identity != nil, "LocalParticipant.identity should not be nil")
            assertSignalingModeState(room, mode: mode)
        }
    }

    @Test(arguments: SignalingMode.allCases)
    func twoParticipants(mode: SignalingMode) async throws {
        try await TestEnvironment.withRooms([
            roomTestingOptions(mode: mode, canPublish: true, canSubscribe: true),
            roomTestingOptions(mode: mode, canPublish: true, canSubscribe: true),
        ]) { rooms in
            #expect(rooms[0].remoteParticipants.count == 1, "Room1 should see 1 remote participant")
            #expect(rooms[1].remoteParticipants.count == 1, "Room2 should see 1 remote participant")

            assertSignalingModeState(rooms[0], mode: mode)
            assertSignalingModeState(rooms[1], mode: mode)
        }
    }

    @Test(arguments: SignalingMode.allCases)
    func audioTrack(mode: SignalingMode) async throws {
        try await TestEnvironment.withRooms([
            roomTestingOptions(mode: mode, canPublish: true),
            roomTestingOptions(mode: mode, canSubscribe: true),
        ]) { rooms in
            let room1 = rooms[0]
            let room2 = rooms[1]

            let publisherIdentity = try #require(room1.localParticipant.identity)
            let remoteParticipant = try #require(room2.remoteParticipants[publisherIdentity])

            // Publish audio via TestAudioTrack (bypasses AudioManager)
            let audioTrack = TestAudioTrack()
            try await room1.localParticipant.publish(audioTrack: audioTrack)

            // Wait for remote audio track subscription
            try await waitForPublish(on: remoteParticipant) {
                $0.firstAudioPublication?.track is RemoteAudioTrack
            }

            let remoteAudioTrack = try #require(
                remoteParticipant.firstAudioPublication?.track as? RemoteAudioTrack,
            )

            // Wait for actual audio frames via polling
            let audioWatcher = AudioTrackWatcher(id: "audio-watcher")
            remoteAudioTrack.add(audioRenderer: audioWatcher)
            defer { remoteAudioTrack.remove(audioRenderer: audioWatcher) }

            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline, !audioWatcher.didRenderFirstFrame {
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            #expect(audioWatcher.didRenderFirstFrame, "Should have received audio frames")
        }
    }

    @Test(arguments: SignalingMode.allCases)
    func reconnect(mode: SignalingMode) async throws {
        let reconnectWatcher = ReconnectWatcher()

        try await TestEnvironment.withRooms([
            roomTestingOptions(mode: mode, delegate: reconnectWatcher, canPublish: true),
            roomTestingOptions(mode: mode, canSubscribe: true),
        ]) { rooms in
            let room1 = rooms[0]
            let room2 = rooms[1]

            let audioTrack = TestAudioTrack()
            try await room1.localParticipant.publish(audioTrack: audioTrack)

            let publisherIdentity = try #require(room1.localParticipant.identity)
            let remoteParticipant = try #require(room2.remoteParticipants[publisherIdentity])

            // Wait for initial track subscription
            try await waitForPublish(on: remoteParticipant) {
                $0.firstAudioPublication?.track != nil
            }

            let tracksBefore = room1.localParticipant.trackPublications.count

            // Trigger quick reconnect
            reconnectWatcher.prepareForReconnect()
            try await room1.debug_simulate(scenario: .quickReconnect)
            try await reconnectWatcher.waitForReconnect()

            #expect(room1.connectionState == .connected, "Room should be connected after reconnect")
            #expect(room1.localParticipant.trackPublications.count == tracksBefore, "Track count should be preserved")
        }
    }

    @Test(arguments: SignalingMode.allCases)
    func fullReconnect(mode: SignalingMode) async throws {
        let reconnectWatcher = ReconnectWatcher()

        try await TestEnvironment.withRooms([
            roomTestingOptions(mode: mode, delegate: reconnectWatcher, canPublish: true),
        ]) { rooms in
            let room = rooms[0]

            let audioTrack = TestAudioTrack()
            try await room.localParticipant.publish(audioTrack: audioTrack)

            let tracksBefore = room.localParticipant.trackPublications.count

            reconnectWatcher.prepareForReconnect(expectedTrackCount: tracksBefore)
            try await room.debug_simulate(scenario: .fullReconnect)
            try await reconnectWatcher.waitForReconnect(withTracks: true)

            #expect(room.connectionState == .connected, "Room should be connected after full reconnect")
            #expect(room.localParticipant.trackPublications.count == tracksBefore, "Tracks should be restored")
        }
    }

    /// A full reconnect after a `/rtc` fallback stays connected.
    ///
    /// `fullConnectSequence` used to re-read `roomOptions.singlePeerConnection` rather than what
    /// the session negotiated, so against a server with no `/rtc/v1` the reconnect asked for single
    /// PC again and rebuilt the v1 join URL. The fallback does not fire a second time — the
    /// reconnect skips the validation that raises `serviceNotFound` — so the room stayed
    /// disconnected. Only reachable once single PC is the default, which is why it rides with it.
    ///
    /// `useV0SignalPath` is set directly because the dev server does serve `/rtc/v1`: the flag is
    /// exactly what a real fallback records, and setting it reproduces the state without needing a
    /// legacy server.
    @Test func fullReconnectHonoursALegacyFallback() async throws {
        try await TestEnvironment.withRooms([
            roomTestingOptions(mode: .singlePC, canPublish: true),
        ]) { rooms in
            let room = rooms[0]

            await room.signalClient._state.mutate { $0.useV0SignalPath = true }

            try await room.debug_simulate(scenario: .fullReconnect)

            try #require(room.connectionState == .connected, "the reconnect must honour the recorded fallback")
            let reconnectedTransport = try #require(room._state.transport)
            if case .publisherOnly = reconnectedTransport {
                Issue.record("the reconnect asked for single PC again instead of honouring the fallback")
            }

            let url = try #require(room.url)
            let token = try #require(room.token)
            await room.disconnect()
            try await room.connect(url: url, token: token)

            try #require(room.connectionState == .connected)
            let freshTransport = try #require(room._state.transport)
            #expect(freshTransport == .publisherOnly(publisher: freshTransport.publisher),
                    "a fresh connect must probe /rtc/v1 again")
        }
    }

    @Test(arguments: SignalingMode.allCases)
    func publishManyTracks(mode: SignalingMode) async throws {
        try await TestEnvironment.withRooms([
            roomTestingOptions(mode: mode, canPublish: true),
            roomTestingOptions(mode: mode, canSubscribe: true),
        ]) { rooms in
            let room1 = rooms[0]
            let room2 = rooms[1]

            let audioCount = 3
            let videoCount = 3
            let totalExpected = audioCount + videoCount

            for i in 0 ..< audioCount {
                let track = TestAudioTrack(name: "audio-\(i)")
                try await room1.localParticipant.publish(audioTrack: track)
                try await Task.sleep(nanoseconds: 500_000_000)
            }

            let frame = try #require(TestFrame())

            for i in 0 ..< videoCount {
                let track = await LocalVideoTrack.createBufferTrack(name: "video-\(i)")
                let capturer = try #require(track.capturer as? BufferCapturer)

                // Resolve dimensions directly (captured frames resolve them on the
                // capture queue, which can lag past the publish timeout); the feeding
                // task supplies media so the subscriber sees the tracks.
                capturer.set(dimensions: Dimensions(width: 320, height: 240))
                let frames = Task.detached {
                    while !Task.isCancelled {
                        capturer.capture(frame.buffer)
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                }
                defer { frames.cancel() }

                try await room1.localParticipant.publish(videoTrack: track)
                try await Task.sleep(nanoseconds: 500_000_000)
            }

            let publisherIdentity = try #require(room1.localParticipant.identity)
            let remoteParticipant = try #require(room2.remoteParticipants[publisherIdentity])

            // Poll until subscriber sees all tracks
            try await waitForPublish(on: remoteParticipant, timeout: 60) {
                $0.trackPublications.count >= totalExpected
            }

            #expect(remoteParticipant.trackPublications.count >= totalExpected,
                    "Subscriber should see all \(totalExpected) published tracks")
        }
    }

    @Test(arguments: SignalingMode.allCases)
    func doubleReconnect(mode: SignalingMode) async throws {
        let reconnectWatcher = ReconnectWatcher()

        try await TestEnvironment.withRooms([
            roomTestingOptions(mode: mode, delegate: reconnectWatcher, canPublish: true),
        ]) { rooms in
            let room = rooms[0]

            assertSignalingModeState(room, mode: mode)

            for attempt in 1 ... 2 {
                reconnectWatcher.prepareForReconnect()
                try await room.debug_simulate(scenario: .quickReconnect)
                try await reconnectWatcher.waitForReconnect()
                #expect(room.connectionState == .connected, "Room should be connected after reconnect #\(attempt)")
            }
        }
    }

    /// A blank frame, boxed for feeding from a task. Only ever read.
    private final class TestFrame: @unchecked Sendable {
        let buffer: CVPixelBuffer

        init?() {
            var pixelBuffer: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, 320, 240, kCVPixelFormatType_32BGRA, nil, &pixelBuffer) == kCVReturnSuccess,
                  let pixelBuffer
            else { return nil }
            buffer = pixelBuffer
        }
    }

    private static var isLocalhost: Bool {
        let url = TestEnvironment.liveKitServerUrl()
        return url.contains("localhost") || url.contains("127.0.0.1")
    }

    @Test(.enabled(if: isLocalhost, "Requires localhost server"))
    func v1LocalhostFallback() async throws {
        // The fallback is this case's subject, so it opts out of the negotiated-mode check that
        // every other case wants: against a server with no `/rtc/v1` the check would fail the run
        // before the body could observe the fallback it exists to tolerate.
        let options = RoomTestingOptions(singlePeerConnection: true,
                                         toleratesTransportFallback: true,
                                         canPublish: true)
        try await TestEnvironment.withRooms([options]) { rooms in
            let room = rooms[0]
            #expect(room.connectionState == .connected)

            let transport = try #require(room._state.transport, "Transport is nil")

            switch transport {
            case .publisherOnly:
                print("Localhost server supports /rtc/v1 (single PC active)")
            case .subscriberPrimary, .publisherPrimary:
                print("Localhost server fell back to V0 as expected")
            }
        }
    }
}

extension PeerConnectionSignalingTests {
    @Test func lateJoinerAttachesPublishedAudioAndVideo() async throws {
        let roomName = UUID().uuidString
        let publisher = RoomTestingOptions(roomName: roomName, identity: "publisher", isE2eeEnabled: false,
                                           singlePeerConnection: true, canPublish: true)
        let subscriber = RoomTestingOptions(roomName: roomName, identity: "subscriber", isE2eeEnabled: false,
                                            singlePeerConnection: true, canSubscribe: true)

        try await TestEnvironment.withRoom(publisher) { room in
            let video = await LocalVideoTrack.createBufferTrack()
            let capturer = try #require(video.capturer as? BufferCapturer)
            let feeder = capturer.startFeedingFrames(dimensions: .h180_169)
            defer { feeder.cancel() }

            let audioPub = try await room.localParticipant.publish(audioTrack: TestAudioTrack())
            let videoPub = try await room.localParticipant.publish(videoTrack: video)
            let identity = try #require(room.localParticipant.identity)

            try await TestEnvironment.withRoom(subscriber) { joiner in
                try await poll(timeout: 20, for: "both existing publications to have attached remote tracks") {
                    let tracks = joiner.remoteParticipants[identity]?.trackPublications
                    return tracks?[audioPub.sid]?.track is RemoteAudioTrack && tracks?[videoPub.sid]?.track is RemoteVideoTrack
                }

                let offer = try #require(await joiner._state.transport?.publisher.localDescription?.sdp)
                let sections = SDP(parsing: offer).mediaSections.filter(\.isRTP)
                #expect(sections.map(\.mediaType) == ["audio", "audio", "audio", "video", "video", "video"])
                #expect(sections.allSatisfy { $0.direction == .recvonly })
            }
        }
    }

    @Test func lateJoinerAttachesFourthAudioPublication() async throws {
        let roomName = UUID().uuidString
        let publisher = RoomTestingOptions(roomName: roomName, identity: "publisher", isE2eeEnabled: false,
                                           singlePeerConnection: true, canPublish: true)
        let subscriber = RoomTestingOptions(roomName: roomName, identity: "subscriber", isE2eeEnabled: false,
                                            singlePeerConnection: true, canSubscribe: true)

        try await TestEnvironment.withRoom(publisher) { room in
            var existing = [LocalTrackPublication]()
            for index in 1 ... 3 {
                try await existing.append(room.localParticipant.publish(audioTrack: TestAudioTrack(name: "audio-\(index)")))
            }
            let identity = try #require(room.localParticipant.identity)
            try await TestEnvironment.withRoom(subscriber) { [existing] joiner in
                func waitForAttachments(_ publications: [LocalTrackPublication]) async throws {
                    try await poll(timeout: 20, for: "audio publications \(publications.map(\.name)) to attach") {
                        let remote = joiner.remoteParticipants[identity]?.trackPublications
                        return publications.allSatisfy {
                            (remote?[$0.sid]?.track as? RemoteAudioTrack)?._state.rtpReceiver != nil
                        }
                    }
                }

                try await waitForAttachments(existing)
                let fourth = try await room.localParticipant.publish(audioTrack: TestAudioTrack(name: "audio-4"))
                let publications = existing + [fourth]
                try await waitForAttachments(publications)

                let answer = try #require(await joiner._state.transport?.publisher.remoteDescription?.sdp)
                let sections = SDP(parsing: answer).mediaSections
                let remote = try #require(joiner.remoteParticipants[identity])
                for publication in publications {
                    let track = try #require(remote.trackPublications[publication.sid]?.track as? RemoteAudioTrack)
                    #expect(track.name == publication.name)
                    let section = try #require(sections.first { $0.msidTrackId == publication.sid.stringValue })
                    let ssrc = try #require(section.attributeValue("ssrc")?.split(separator: " ").first)
                    let receiver = try #require(track._state.rtpReceiver)
                    let receiverSSRC = await RTC.run { receiver.raw.parameters.encodings.first?.ssrc?.stringValue }
                    #expect(receiverSSRC == String(ssrc))
                }
            }
        }
    }
}

// MARK: - Data channel

/// Split into an extension purely to keep the suite's own body under SwiftLint's type-body limit.
extension PeerConnectionSignalingTests {
    @Test(arguments: SignalingMode.allCases)
    func dataChannel(mode: SignalingMode) async throws {
        struct TestPayload: Codable {
            let content: String
        }

        try await TestEnvironment.withRooms([
            roomTestingOptions(mode: mode, canPublish: true, canPublishData: true, canSubscribe: true),
            roomTestingOptions(mode: mode, canPublish: true, canPublishData: true, canSubscribe: true),
        ]) { rooms in
            let room1 = rooms[0]
            let room2 = rooms[1]

            let topic = "test_signaling_data"
            let testPayload = TestPayload(content: UUID().uuidString)
            let jsonData = try JSONEncoder().encode(testPayload)

            let room2Watcher: RoomWatcher<TestPayload> = room2.createWatcher()

            // Reliable, because this asserts delivery. `DataPublishOptions.reliable` defaults to
            // `false`, and the lossy channel neither retransmits nor guarantees arrival — a single
            // datagram published this soon after connect is exactly the packet a best-effort
            // channel is allowed to lose, so the default made this test assert a guarantee the
            // transport does not make.
            try await room1.localParticipant.publish(data: jsonData, options: DataPublishOptions(topic: topic, reliable: true))

            let received = try await room2Watcher.didReceiveDataCompleters.completer(for: topic).wait()
            #expect(received.content == testPayload.content, "Received data should match sent data")
        }
    }

    /// A burst issued with no settling delay after `connect()` — the shape that broke in the modes
    /// where the publisher is primary.
    ///
    /// `connect()` returns once the *primary* transport is connected and never waits on the data
    /// channels, which open on the SCTP association afterwards. Publishes issued in that window
    /// used to skip the open gate outside subscriber-primary and land in the drain's queue. What
    /// happened next depends on the channel: the lossy drain is drop-oldest with room for one
    /// group, so each new write evicted the one waiting and resolved its submitter *successfully*,
    /// and the burst collapsed to its last packet. The reliable drain parks instead and shipped
    /// everything once the channel opened — so the lossy case is the regression this guards, and
    /// the reliable case shows the gate costs it nothing.
    ///
    /// The lossy assertion is a floor, not a count: the channel offers best-effort delivery, so it
    /// may lose the odd datagram, but the defect loses all but one. These payloads total well under
    /// the 8 KiB the SFU keeps queued per subscriber before it drops unreliable data, so on a
    /// healthy channel essentially all of them arrive.
    ///
    /// Single PC is the mode that matters here (it is becoming the default), but the hole was in
    /// publisher-primary too, so this runs on every mode rather than only the new one.
    @Test(arguments: SignalingMode.allCases, [Livekit_DataPacket_Kind.reliable, .lossy])
    func dataChannelBurstImmediatelyAfterConnect(mode: SignalingMode, kind: Livekit_DataPacket_Kind) async throws {
        struct TestPayload: Codable {
            let content: String
        }

        try await TestEnvironment.withRooms([
            roomTestingOptions(mode: mode, canPublish: true, canPublishData: true, canSubscribe: true),
            roomTestingOptions(mode: mode, canPublish: true, canPublishData: true, canSubscribe: true),
        ]) { rooms in
            let room2Watcher: RoomWatcher<TestPayload> = rooms[1].createWatcher()
            let topics = (0 ..< 25).map { "burst-\($0)" }

            try await withThrowingTaskGroup(of: Void.self) { group in
                for topic in topics {
                    group.addTask {
                        let payload = try JSONEncoder().encode(TestPayload(content: topic))
                        try await rooms[0].localParticipant.publish(
                            data: payload,
                            options: DataPublishOptions(topic: topic, reliable: kind == .reliable),
                        )
                    }
                }
                try await group.waitForAll()
            }

            // Every arrival is checked for content; how many must arrive depends on the channel.
            let arrived = await withTaskGroup(of: Bool.self) { group in
                for topic in topics {
                    group.addTask {
                        guard let received = try? await room2Watcher.didReceiveDataCompleters.completer(for: topic).wait() else { return false }
                        #expect(received.content == topic)
                        return true
                    }
                }
                return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
            }

            switch kind {
            case .reliable:
                #expect(arrived == topics.count, "Reliable: every packet is owed")
            default:
                #expect(arrived >= topics.count * 4 / 5, "Lossy: a healthy channel delivers essentially all of a burst this small; the defect delivers one")
            }
        }
    }
}
