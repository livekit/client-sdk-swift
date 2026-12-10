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

import AVFAudio
import Foundation
@testable import LiveKit
import LiveKitTestSupport
import Testing

/// The microphone starts alongside `Room.connect` and is published once both are ready.
@Suite(.serialized, .tags(.e2e, .audio), TestLimits.e2e)
@MainActor
struct ConcurrentMicrophoneTests {
    @Test(arguments: [true, false])
    func preConnectJoinsBeforeCaptureAndPublishesOnce(singlePC: Bool) async throws {
        let room = Room(connectOptions: ConnectOptions(enableMicrophone: true),
                        roomOptions: RoomOptions(singlePeerConnection: singlePC))
        let (url, token) = try Self.credentials()
        let track = await RTC.run { GatedAudioTrack() }
        let starting = Task {
            try await room.withPreConnectAudio(timeout: 20, recorder: Self.recorder(track), onRecording: {}, {
                try await room.connect(url: url, token: token)
            }, onError: nil)
        }
        do {
            try await poll(timeout: 10, for: "JOIN before capture") { room.connectionState == .connected }
            #expect(room.localParticipant.localAudioTracks.isEmpty)
            #expect(room.preConnectBuffer.recorder?.isRecording != true)
            track.gate.resume(returning: ())
            try await starting.value
            #expect(room.localParticipant.localAudioTracks.count == 1)
            #expect(room.localParticipant.localAudioTracks.first?.track === track)
            #expect((track.publishOptions as? AudioPublishOptions)?.preConnect == true)
        } catch {
            track.gate.resume(throwing: CancellationError())
            _ = await starting.result
            await room.disconnect()
            throw error
        }
        room.preConnectBuffer.stopRecording(flush: true)
        await room.disconnect()
    }

    @Test(arguments: [false, true])
    nonisolated func agentReceivesBufferForTrackPublishedAfterCapture(captureAfterJoin: Bool) async throws {
        try await TestEnvironment.withRooms([RoomTestingOptions(canSubscribe: true)]) { rooms in
            let agentRoom = rooms[0]
            let received = AsyncCompleter<(String, Data)>(label: "buffered audio", defaultTimeout: 30)
            try await agentRoom.registerByteStreamHandler(for: PreConnectAudioBuffer.dataTopic) { reader, _ in
                do {
                    try await received.resume(returning: (reader.info.attributes["trackId"] ?? "", reader.readAll()))
                } catch {
                    received.resume(throwing: error)
                }
            }
            let roomName = try #require(agentRoom.name)
            let token = try TestEnvironment.liveKitServerToken(for: roomName, identity: "user", canPublish: true, canPublishData: true)
            let url = TestEnvironment.liveKitServerUrl()
            let room = Room()
            let track = await RTC.run { GatedAudioTrack() }
            let recorder = Self.recorder(track)
            if !captureAfterJoin { track.gate.resume(returning: ()) }
            let starting = Task {
                try await room.withPreConnectAudio(timeout: 20, recorder: recorder, onRecording: {}, {
                    try await room.connect(url: url, token: token)
                }, onError: nil)
            }
            if captureAfterJoin {
                try await poll(timeout: 10, for: "JOIN before capture") { room.connectionState == .connected }
                track.gate.resume(returning: ())
            }
            try await starting.value
            let publication = try #require(room.localParticipant.localAudioTracks.first)

            try recorder.render(pcmBuffer: Self.pcmBuffer())
            agentRoom.localParticipant._state.mutate { $0.kind = .agent }
            room.preConnectBuffer.room(room, participant: agentRoom.localParticipant, didUpdateState: .active)
            room.preConnectBuffer.stopRecording()

            let (trackId, data) = try await received.wait()
            #expect(trackId == publication.sid.stringValue)
            #expect(!data.isEmpty)
            await room.disconnect()
        }
    }

    @Test func disconnectDuringCaptureNeitherPublishesNorTearsDownTheNextConnect() async throws {
        let room = Room(roomOptions: RoomOptions(singlePeerConnection: true))
        let (url, token) = try Self.credentials()
        let track = await RTC.run { GatedAudioTrack() }
        let first = Task {
            try await room.withPreConnectAudio(timeout: 20, recorder: Self.recorder(track), onRecording: {}, {
                try await room.connect(url: url, token: token)
            }, onError: nil)
        }
        do {
            try await poll(timeout: 10, for: "JOIN before capture") { room.connectionState == .connected }
            await room.disconnect()
            try await room.connect(url: url, token: token)
            track.gate.resume(returning: ())
            await #expect(throws: LiveKitError.self) { try await first.value }
            #expect(room.connectionState == .connected, "The abandoned attempt must not disconnect the next one")
            #expect(room.localParticipant.localAudioTracks.isEmpty)
            #expect(room.preConnectBuffer.recorder?.isRecording != true)
        } catch {
            track.gate.resume(throwing: CancellationError())
            _ = await first.result
            await room.disconnect()
            throw error
        }
        await room.disconnect()
    }

    @Test func captureFailureDisconnects() async throws {
        let room = Room(roomOptions: RoomOptions(singlePeerConnection: true))
        let (url, token) = try Self.credentials()
        let track = await RTC.run { GatedAudioTrack() }
        let starting = Task {
            try await room.withPreConnectAudio(timeout: 20, recorder: Self.recorder(track), onRecording: {}, {
                try await room.connect(url: url, token: token)
            }, onError: nil)
        }
        try await poll(timeout: 10, for: "JOIN before capture") { room.connectionState == .connected }
        track.gate.resume(throwing: LiveKitError(.deviceAccessDenied))
        await #expect(throws: LiveKitError.self) { try await starting.value }
        #expect(room.connectionState == .disconnected)
        #expect(room.localParticipant.localAudioTracks.isEmpty)
    }

    @Test func publishFailureDisconnects() async throws {
        let room = Room(roomOptions: RoomOptions(singlePeerConnection: true))
        let (url, token) = try Self.credentials(canPublish: false)
        let track = await RTC.run { GatedAudioTrack() }
        track.gate.resume(returning: ())
        await #expect(throws: LiveKitError.self) {
            try await room.withPreConnectAudio(timeout: 20, recorder: Self.recorder(track), onRecording: {}, {
                try await room.connect(url: url, token: token)
            }, onError: nil)
        }
        #expect(room.connectionState == .disconnected)
        #expect(room.preConnectBuffer.recorder?.isRecording != true)
    }

    @Test func encryptedRoomEncryptsTheConcurrentMicrophone() async throws {
        let room = Room(roomOptions: RoomOptions(encryptionOptions: EncryptionOptions(keyProvider: BaseKeyProvider(isSharedKey: true, sharedKey: "key")),
                                                 singlePeerConnection: true))
        let (url, token) = try Self.credentials()
        let track = await RTC.run { GatedAudioTrack() }
        let starting = Task {
            try await room.withPreConnectAudio(timeout: 20, recorder: Self.recorder(track), onRecording: {}, {
                try await room.connect(url: url, token: token)
            }, onError: nil)
        }
        try await poll(timeout: 10, for: "JOIN before capture") { room.connectionState == .connected }
        track.gate.resume(returning: ())
        try await starting.value
        #expect(room.localParticipant.localAudioTracks.first?.encryptionType == .gcm)
        room.preConnectBuffer.stopRecording(flush: true)
        await room.disconnect()
    }

    /// The audio engine start blocks WebRTC's worker thread; the room must join before it ends.
    @Test func slowEngineStartDoesNotDelayJoin() async throws {
        let delay = EngineStartDelay()
        try await StartupAudioSource.withAudio(delay: delay) {
            let (url, token) = try Self.credentials()
            let room = Room(connectOptions: ConnectOptions(enableMicrophone: true),
                            roomOptions: RoomOptions(singlePeerConnection: true))
            delay.arm(milliseconds: 3000)
            let start = Date()
            let connecting = Task { try await room.connect(url: url, token: token) }
            do {
                try await poll(timeout: 10, for: "the JOIN response") { room.localParticipant.sid != nil }
                #expect(Date().timeIntervalSince(start) < 2.5, "JOIN waited for the audio engine")
                try await connecting.value
                #expect(room.localParticipant.localAudioTracks.count == 1)
            } catch {
                _ = await connecting.result
                await room.disconnect()
                throw error
            }
            await room.disconnect()
        }
    }

    @Test func sessionWithoutPreConnectFailsAtomicallyWhenPublishingIsDenied() async throws {
        try await StartupAudioSource.withAudio(delay: EngineStartDelay()) {
            let room = Room(roomOptions: RoomOptions(singlePeerConnection: true))
            let (url, token) = try Self.credentials(canPublish: false)
            let session = try Session(tokenSource: LiteralTokenSource(serverURL: #require(URL(string: url)), participantToken: token),
                                      options: SessionOptions(room: room, preConnectAudio: false))
            await session.start()
            #expect(session.error != nil)
            #expect(room.connectionState == .disconnected)
            #expect(room.localParticipant.localAudioTracks.isEmpty)
        }
    }

    @Test func endingSessionDuringCaptureReportsNoErrorAndPublishesNothing() async throws {
        let delay = EngineStartDelay()
        try await StartupAudioSource.withAudio(delay: delay) {
            let room = Room(roomOptions: RoomOptions(singlePeerConnection: true))
            let (url, token) = try Self.credentials()
            let session = try Session(tokenSource: LiteralTokenSource(serverURL: #require(URL(string: url)), participantToken: token),
                                      options: SessionOptions(room: room, preConnectAudio: true))
            delay.arm(milliseconds: 2000)
            let starting = Task { await session.start() }
            try await poll(timeout: 10, for: "the session to start connecting") { room.connectionState != .disconnected }
            await session.end()
            await starting.value
            #expect(session.error == nil)
            #expect(room.connectionState == .disconnected)
            #expect(room.localParticipant.localAudioTracks.isEmpty)
            #expect(room.preConnectBuffer.recorder?.isRecording != true)
        }
    }

    // MARK: - Helpers

    nonisolated static func credentials(canPublish: Bool = true) throws -> (url: String, token: String) {
        try (TestEnvironment.liveKitServerUrl(),
             TestEnvironment.liveKitServerToken(for: UUID().uuidString, identity: "user", canPublish: canPublish, canPublishData: true))
    }

    nonisolated static func recorder(_ track: LocalAudioTrack) -> LocalAudioTrackRecorder {
        LocalAudioTrackRecorder(track: track, format: .pcmFormatInt16,
                                sampleRate: PreConnectAudioBuffer.Constants.sampleRate,
                                maxSize: PreConnectAudioBuffer.Constants.maxSize)
    }

    nonisolated static func pcmBuffer() throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16,
                                                sampleRate: Double(PreConnectAudioBuffer.Constants.sampleRate),
                                                channels: 1, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 240))
        buffer.frameLength = 240
        return buffer
    }
}

/// Holds capture until the test releases it, as a permission prompt does.
private final class GatedAudioTrack: LocalAudioTrack, @unchecked Sendable {
    let gate = AsyncCompleter<Void>(label: "capture gate", defaultTimeout: 30)

    @RTC init() {
        let native = RTC.createAudioTrack(source: RTC.createAudioSource(nil))
        native.isEnabled = true
        super.init(name: Track.microphoneName, source: .microphone, track: RTCMediaTrack(native),
                   reportStatistics: false, captureOptions: AudioCaptureOptions())
    }

    override func startCapture() async throws {
        try await gate.wait()
    }

    override func stopCapture() async throws {}
    override func startWaitingForFrames() async throws {}
}
