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

import Combine
@testable import LiveKit
import LiveKitWebRTC
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

/// ``RoomOptions/flexFEC`` and the per-track FEC protection switches, without a server.
@Suite(.serialized, .tags(.media))
struct FlexFECRoomSwitchTests {
    @Test func publishOptionsReplaceProtection() {
        let options = VideoPublishOptions(simulcast: false, preferredCodec: .vp8, degradationPreference: .maintainResolution,
                                          streamName: "stream", fecProtection: .disabled)
        let switched = options.copyWith(fecProtection: .minimum(.medium))
        #expect(switched.fecProtection == .minimum(.medium))
        #expect(switched == VideoPublishOptions(simulcast: false, preferredCodec: .vp8, degradationPreference: .maintainResolution,
                                                streamName: "stream", fecProtection: .minimum(.medium)))
    }

    @Test func roomEnablesFlexFECByDefault() {
        #expect(RoomOptions().flexFEC)
        #expect(RoomOptions(adaptiveStream: true).flexFEC)
        #expect(RoomOptions(dataStreamOptions: DataStreamOptions(), singlePeerConnection: false).flexFEC)
        #expect(!RoomOptions(flexFEC: false).flexFEC)
        #expect(RoomOptions(flexFEC: false) != RoomOptions())
        #expect(RoomOptions().defaultVideoPublishOptions.fecProtection == .adaptive)
        let isProcessFlexFECEnabled = RTC.pcFactoryState.read { $0.isFlexFECEnabled }
        #expect(isProcessFlexFECEnabled, "The process-wide switch defaults to enabled")
    }

    @Test func subscribedVideoDefaultsToAdaptive() {
        typealias Publication = RemoteTrackPublication
        #expect(Publication.initialFECProtection(isVideo: true, isFlexFECEnabled: true, current: nil, restored: nil) == .adaptive)
        #expect(Publication.initialFECProtection(isVideo: true, isFlexFECEnabled: true, current: nil, restored: .fixed(.high)) == .fixed(.high))
        // a value the app set, or chose for an earlier track, is kept
        #expect(Publication.initialFECProtection(isVideo: true, isFlexFECEnabled: true, current: .disabled, restored: nil) == nil)
        #expect(Publication.initialFECProtection(isVideo: true, isFlexFECEnabled: false, current: nil, restored: nil) == nil)
        #expect(Publication.initialFECProtection(isVideo: false, isFlexFECEnabled: true, current: nil, restored: nil) == nil)
    }

    @Test func fullReconnectRestoresRequestedProtection() async throws {
        let room = Room()
        let participant = room._state.mutate { $0.updateRemoteParticipant(info: Self.participantInfo, room: room) }
        let protected = try #require(participant.trackPublications[Track.Sid(from: "TR_protected")] as? RemoteTrackPublication)
        protected._state.mutate { $0.fecProtection = .fixed(.high) }
        #expect(room.fecProtectionsToRestore()[Track.Sid(from: "TR_protected")] == .fixed(.high))

        // a full reconnect recreates the participant and its publications; a failed region of a
        // failover cleans up again, with no participants left to snapshot
        await room.cleanUp(isFullReconnect: true)
        await room.cleanUp(isFullReconnect: true)
        #expect(room._state.remoteParticipants.isEmpty)
        #expect(room._state.fecProtectionsToRestore == [Track.Sid(from: "TR_protected"): .fixed(.high), Track.Sid(from: "TR_other"): .adaptive])

        let recreated = room._state.mutate { $0.updateRemoteParticipant(info: Self.participantInfo, room: room) }
        let publications = recreated.trackPublications.mapValues { $0 as? RemoteTrackPublication }
        #expect(publications[Track.Sid(from: "TR_protected")]??.fecProtection == .fixed(.high))
        #expect(publications[Track.Sid(from: "TR_other")]??.fecProtection == .adaptive)
        #expect(publications[Track.Sid(from: "TR_audio")]??._state.fecProtection == nil)
        #expect(room._state.fecProtectionsToRestore.isEmpty)
    }

    @Test func disconnectClearsProtectionsToRestore() async {
        let room = Room()
        room._state.mutate { $0.fecProtectionsToRestore = [Track.Sid(from: "TR_protected"): .fixed(.high)] }
        await room.cleanUp()
        #expect(room._state.fecProtectionsToRestore.isEmpty)
    }

    @Test func protectionSetBeforeSubscriptionIsKept() async throws {
        let room = Room()
        let participant = room._state.mutate { $0.updateRemoteParticipant(info: Self.participantInfo, room: room) }
        let publication = try #require(participant.trackPublications[Track.Sid(from: "TR_other")] as? RemoteTrackPublication)
        #expect(publication.fecProtection == .adaptive, "The default is chosen when the publication is created")

        try await publication.set(fecProtection: .disabled)
        #expect(publication.fecProtection == .disabled)
        try await publication.set(fecProtection: .fixed(.low))
        #expect(publication.fecProtection == .fixed(.low))

        // a later participant update keeps the value the app set
        room._state.mutate { $0.update(participant, info: Self.participantInfo) }
        #expect(publication.fecProtection == .fixed(.low))
    }

    @Test func concurrentTrackSettingsUpdatesAreSerialized() async throws {
        let room = Room()
        await room.signalClient._state.mutate { $0.connectionState = .connecting }
        let participant = room._state.mutate { $0.updateRemoteParticipant(info: Self.participantInfo, room: room) }
        let publication = try #require(participant.trackPublications[Track.Sid(from: "TR_other")] as? RemoteTrackPublication)

        // each update used to throw while another was in flight, and must not overwrite the others
        async let quality: Void = publication.send { $0.copyWith(videoQuality: .value(.high)) }
        async let fps: Void = publication.send { $0.copyWith(preferredFPS: .value(30)) }
        async let protection: Void = publication.send(fecProtection: .value(.fixed(.medium)))
        _ = try await (quality, fps, protection)

        #expect(publication._state.trackSettings.videoQuality == .high)
        #expect(publication._state.trackSettings.preferredFPS == 30)
        #expect(publication.fecProtection == .fixed(.medium))
        await room.signalClient._state.mutate { $0.connectionState = .disconnected }
    }

    @Test func unchangedUpdateSendsNothing() async throws {
        let room = Room()
        let participant = room._state.mutate { $0.updateRemoteParticipant(info: Self.participantInfo, room: room) }
        let publication = try #require(participant.trackPublications[Track.Sid(from: "TR_other")] as? RemoteTrackPublication)
        #expect(publication.fecProtection == .adaptive)

        // the comparison happens when the update's turn comes, and finds nothing to change: no
        // signal connection is needed, and no manual settings are recorded
        try await publication.send(fecProtection: .value(.adaptive), skipIfUnchanged: true)
        try await publication.send(trackSettings: { $0.copyWith(videoQuality: .value(TrackSettings().videoQuality)) }, skipIfUnchanged: true)
        #expect(!publication._state.hasManualTrackSettings)
        #expect(publication.fecProtection == .adaptive)
    }

    @Test func unchangedSetterCallDoesNotThrowWhenUnsubscribed() async throws {
        let room = Room()
        let participant = room._state.mutate { $0.updateRemoteParticipant(info: Self.participantInfo, room: room) }
        let publication = try #require(participant.trackPublications[Track.Sid(from: "TR_other")] as? RemoteTrackPublication)
        let settings = publication._state.trackSettings

        // a call that changes nothing returns, as it did before updates were queued
        try await publication.set(enabled: settings.isEnabled)
        try await publication.set(preferredFPS: settings.preferredFPS)
        try await publication.set(preferredDimensions: settings.dimensions)
        try await publication.set(videoQuality: settings.videoQuality)

        await #expect(throws: LiveKitError.self) { try await publication.set(enabled: !settings.isEnabled) }
        #expect(publication._state.trackSettings == settings)
    }

    @Test func changingBackToPreviousValueIsSent() async throws {
        let room = Room()
        await room.signalClient._state.mutate { $0.connectionState = .connecting }
        let participant = room._state.mutate { $0.updateRemoteParticipant(info: Self.participantInfo, room: room) }
        let publication = try #require(participant.trackPublications[Track.Sid(from: "TR_other")] as? RemoteTrackPublication)

        // each update is compared against the state the previous one left, not the state at call time
        try await publication.send(fecProtection: .value(.fixed(.high)), skipIfUnchanged: true)
        #expect(publication.fecProtection == .fixed(.high))
        try await publication.send(fecProtection: .value(.adaptive), skipIfUnchanged: true)
        #expect(publication.fecProtection == .adaptive)
        await room.signalClient._state.mutate { $0.connectionState = .disconnected }
    }

    @Test func localProtectionChangeNotifiesObservers() async throws {
        let room = Room()
        let track = await LocalVideoTrack.createBufferTrack()
        track._state.mutate { $0.lastPublishOptions = VideoPublishOptions(simulcast: false, fecProtection: .disabled) }
        let publication = LocalTrackPublication(info: Self.localVideoInfo, participant: room.localParticipant)
        await publication.set(track: track)

        let notified = StateSync(false)
        let cancellable = publication.objectWillChange.sink { notified.mutate { $0 = true } }
        try await publication.set(fecProtection: .fixed(.low))
        for _ in 0 ..< 50 where !notified.copy() {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(notified.copy())
        cancellable.cancel()

        await publication.set(track: nil)
    }

    @Test func roomWithoutFlexFECIgnoresSubscriberProtection() async throws {
        let room = Room(roomOptions: RoomOptions(flexFEC: false))
        let participant = room._state.mutate { $0.updateRemoteParticipant(info: Self.participantInfo, room: room) }
        let publication = try #require(participant.trackPublications[Track.Sid(from: "TR_other")] as? RemoteTrackPublication)
        #expect(publication._state.fecProtection == nil)

        try await publication.set(fecProtection: .fixed(.high))
        #expect(publication.fecProtection == .disabled)
    }

    @Test func localPublicationKeepsSwitchedProtection() async throws {
        let room = Room()
        let track = await LocalVideoTrack.createBufferTrack()
        track._state.mutate { $0.lastPublishOptions = VideoPublishOptions(simulcast: false, fecProtection: .disabled) }
        let publication = LocalTrackPublication(info: Self.localVideoInfo, participant: room.localParticipant)
        await publication.set(track: track)
        #expect(publication.fecProtection == .disabled)

        try await publication.set(fecProtection: .fixed(.medium))
        let options = try #require(track.publishOptions as? VideoPublishOptions)
        #expect(options.fecProtection == .fixed(.medium), "A republish must use the switched protection")
        #expect(!options.simulcast)
        #expect(publication.fecProtection == .fixed(.medium))

        await publication.set(track: nil)
    }

    @Test func roomWithoutFlexFECIgnoresPublisherProtection() async throws {
        let room = Room(roomOptions: RoomOptions(flexFEC: false))
        let track = await LocalVideoTrack.createBufferTrack()
        track._state.mutate { $0.lastPublishOptions = VideoPublishOptions(simulcast: false) }
        let publication = LocalTrackPublication(info: Self.localVideoInfo, participant: room.localParticipant)
        await publication.set(track: track)

        try await publication.set(fecProtection: .fixed(.high))
        #expect((track.publishOptions as? VideoPublishOptions)?.fecProtection == .adaptive)
        #expect(publication.fecProtection == .disabled)

        await publication.set(track: nil)
    }

    @Test func sendersEndOnLastStoredProtection() async throws {
        try await withLiveTransport { transport in
            let room = Room()
            let track = await LocalVideoTrack.createBufferTrack()
            let (primary, backup) = try await RTC.run {
                let primary = try transport.addTransceiver(ofType: .video, transceiverInit: LKRTCRtpTransceiverInit())
                let backup = try transport.addTransceiver(ofType: .video, transceiverInit: LKRTCRtpTransceiverInit())
                return (RTCSender(primary.sender), RTCSender(backup.sender))
            }
            track._state.mutate {
                $0.lastPublishOptions = VideoPublishOptions(simulcast: false, fecProtection: .disabled)
                $0.rtpSender = primary
                $0.rtpSenderForCodec[.vp9] = backup
            }
            let publication = LocalTrackPublication(info: Self.localVideoInfo, participant: room.localParticipant)
            await publication.set(track: track)

            // hold the RTC executor, so a newer value is stored before this update applies its own
            let release = DispatchSemaphore(value: 0)
            let (started, startedContinuation) = AsyncStream<Void>.makeStream()
            let blocker = Task.detached { await RTC.run { startedContinuation.yield(); release.wait() } }
            for await _ in started { break }
            let update = Task { try await publication.set(fecProtection: .fixed(.high)) }
            while publication.fecProtection != .fixed(.high) {
                await Task.yield()
            }
            track._state.mutate { $0.lastPublishOptions = VideoPublishOptions(simulcast: false, fecProtection: .fixed(.low)) }
            release.signal()
            await blocker.value
            try await update.value

            let modes = await RTC.run { [primary.raw.parameters.fecProtection, backup.raw.parameters.fecProtection].map { $0?.protectionFactor } }
            let expected = await RTC.run {
                primary.raw.set(fecProtection: .fixed(.low))
                return primary.raw.parameters.fecProtection?.protectionFactor
            }
            #expect(modes == [expected, expected])

            await publication.set(track: nil)
        }
    }

    @Test func senderSwitchesProtection() async throws {
        try await withLiveTransport { transport in
            let modes = try await RTC.run {
                let transceiver = try transport.addTransceiver(ofType: .video, transceiverInit: LKRTCRtpTransceiverInit())
                transceiver.sender.set(fecProtection: .fixed(.medium))
                let first = transceiver.sender.parameters.fecProtection
                transceiver.sender.set(fecProtection: .disabled)
                return (first?.mode, first?.protectionFactor, transceiver.sender.parameters.fecProtection?.mode)
            }
            #expect(modes.0 == .fixed)
            #expect(modes.1 == 0.25)
            #expect(modes.2 == .disabled)
        }
    }

    private static var participantInfo: Livekit_ParticipantInfo {
        Livekit_ParticipantInfo.with {
            $0.identity = "remote"
            $0.sid = "PA_remote"
            $0.tracks = [
                Livekit_TrackInfo.with { $0.sid = "TR_protected"; $0.type = .video },
                Livekit_TrackInfo.with { $0.sid = "TR_other"; $0.type = .video },
                Livekit_TrackInfo.with { $0.sid = "TR_audio"; $0.type = .audio },
            ]
        }
    }

    private static var localVideoInfo: Livekit_TrackInfo {
        Livekit_TrackInfo.with {
            $0.sid = "TR_local"
            $0.type = .video
            $0.source = .camera
        }
    }
}
