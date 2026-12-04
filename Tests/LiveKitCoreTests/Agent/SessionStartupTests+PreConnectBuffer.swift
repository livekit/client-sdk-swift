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
import LiveKitTestSupport
import Testing

extension SessionStartupTests {
    @Test @MainActor func existingSubscriberStopsBufferAfterDelayedCapture() async throws {
        try await SessionTestAudioSource.withAudio {
            try await Self.withDelayedBufferPeer()
        }
    }

    @Test @MainActor func expiredBufferDoesNotAdvertisePreConnectAudio() async throws {
        try await SessionTestAudioSource.withAudio {
            try await Self.checkExpiredBufferFeatures()
        }
    }

    /// Capture now runs ahead of credentials, so the buffer's timeout can flush it before JOIN.
    @MainActor private static func checkExpiredBufferFeatures() async throws {
        let room = Room(roomOptions: RoomOptions(singlePeerConnection: true))
        let attempt = SessionStartup(room: room)
        let token = try TestEnvironment.liveKitServerToken(for: UUID().uuidString, identity: "expired-buffer",
                                                           canPublish: true, canPublishData: true)
        let expired = AsyncCompleter<Void>(label: "buffer flushed before JOIN", defaultTimeout: 15)
        var dependencies = SessionStartup.Dependencies()
        dependencies.makeTrack = { _ in await RTC.run { TestAudioTrack() } }
        let starting = Task {
            try await attempt.run(preConnectAudio: true, timeout: 10, dependencies: dependencies, fetch: {
                try await expired.wait()
                return try TokenSourceResponse(serverURL: #require(URL(string: TestEnvironment.liveKitServerUrl())),
                                               participantToken: token)
            }, recording: {})
        }
        do {
            try await poll(timeout: 10, for: "recording to start while credentials are pending") {
                room.preConnectBuffer.recorder?.isRecording == true
            }
            // Stand in for the timeout firing: the stream is taken and drained, so publication
            // has nothing left to send even though the Session asked for pre-connect audio.
            room.preConnectBuffer.stopRecording(flush: true)
            #expect(room.preConnectBuffer.recorder?.isRecording == false)
            expired.resume(returning: ())
            _ = try await starting.value
            let publication = try #require(room.localParticipant.localAudioTracks.first)
            let features = try #require(publication._state.latestInfo).audioFeatures
            #expect(!features.contains(.tfPreconnectBuffer),
                    "A flushed buffer sends no byte stream, so the feature must not be advertised")
        } catch {
            expired.resume(throwing: CancellationError())
            attempt.cancel()
            await attempt.waitForTeardown()
            await room.disconnect()
            throw error
        }
        await room.disconnect()
    }

    private static func withDelayedBufferPeer() async throws {
        let name = UUID().uuidString
        try await TestEnvironment.withRoom(RoomTestingOptions(roomName: name, isE2eeEnabled: false,
                                                              singlePeerConnection: true, canPublishData: true, canSubscribe: true))
        { agent in
            try await Self.checkDelayedBuffer(agent: agent, name: name)
        }
    }

    @MainActor private static func checkDelayedBuffer(agent: Room, name: String) async throws {
        let room = Room(roomOptions: RoomOptions(singlePeerConnection: true))
        let session = try SessionStartupTests().makeSession(room: room, roomName: name)
        let captured = AsyncCompleter<Void>(label: "delayed microphone permission", defaultTimeout: 10)
        let received = AsyncCompleter<Data>(label: "agent buffer EOF", defaultTimeout: 10)
        try await agent.registerByteStreamHandler(for: PreConnectAudioBuffer.dataTopic) { reader, _ in
            do {
                let data = try await reader.readAll()
                received.resume(returning: data)
            } catch { received.resume(throwing: error) }
        }
        session.startupDependencies.makeTrack = { _ in await RTC.run { TestAudioTrack() } }
        session.startupDependencies.startCapture = { track in
            try await captured.wait()
            try await track.start()
        }
        let starting = Task { await session.start() }
        do {
            try await poll(timeout: 10, for: "room connection before capture") { room.connectionState == .connected }
            let identity = try #require(room.localParticipant.identity)
            try await poll(timeout: 5, for: "subscriber to discover the participant") { agent.remoteParticipants[identity] != nil }
            #expect(agent.remoteParticipants[identity]?.audioTracks.isEmpty == true, "Permission prompts must not expose phantom microphones")
            captured.resume(returning: ())
            await starting.value
            #expect(session.error == nil)
            agent.localParticipant._state.mutate { $0.kind = .agent }
            room.preConnectBuffer.room(room, participant: agent.localParticipant, didUpdateState: .active)
            _ = try await received.wait()
            #expect(room.preConnectBuffer.recorder?.isRecording == false, "Subscription must stop recording before its timeout")
        } catch {
            captured.resume(throwing: CancellationError())
            await session.end()
            await starting.value
            throw error
        }
        await session.end()
    }
}
