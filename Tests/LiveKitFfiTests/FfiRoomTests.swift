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
import LiveKitFFI
import LiveKitTransport
import Testing

// This target has no dependency on the v2 LiveKit module.
@Suite(.timeLimit(.minutes(1)))
struct FfiRoomTests {
    @Test(arguments: 0 ..< 3) func generatedRoomLifecycle(round: Int) async throws {
        LiveKitTransport.initialize()
        let url = ProcessInfo.processInfo.environment["LIVEKIT_TESTING_URL"] ?? "ws://127.0.0.1:19980"
        let name = "direct-\(round)-\(UUID())"
        let token = try roomToken(name: name)
        let room = FfiRoom()
        let events = room.events(options: .init())
        weak var releasedParticipant: FfiParticipant?
        weak var releasedPublication: FfiTrackPublication?
        weak var releasedTrack: FfiTrack?
        do {
            let source = try await room.createAudioTrack(name: "startup", channels: 1)
            let track = try source.info()
            releasedTrack = track
            let startup = startupTrack(track: track)
            let initial = try await room.connectWithTracks(url: url, token: token, options: defaultRoomOptions(), tracks: [startup])
            #expect(initial.room?.name == name)
            #expect(initial.localParticipant?.identity() == "direct")
            let participant = try #require(initial.localParticipant)
            let relationship = try #require(initial.publications.first)
            let publication = relationship.publication
            releasedParticipant = participant
            releasedPublication = publication
            checkCoreObjects(participant: participant, publication: publication, track: track)
            #expect(relationship.participant.identity() == "direct")
            try await room.setMetadata(metadata: "direct metadata")
            try await expectMetadata(events: events, after: initial.revision)
            #expect(participant.observation().values.metadata == "direct metadata", "A retained core handle observes the update")
            try await room.setPublicationMuted(publication: relationship, muted: true)
            #expect(publication.isMuted())
            try await room.disconnect()
            #expect(participant.observation().values.metadata == "direct metadata")
            await #expect(throws: FfiRoomError.Closed) { try await room.setName(name: "closed") }
            #expect(room.observation().values.connection == .disconnected)
            while try await events.next() != nil {}
        } catch {
            try await room.disconnect()
            throw error
        }

        #expect(releasedParticipant == nil)
        #expect(releasedPublication == nil)
        #expect(releasedTrack == nil)
    }

    @Test func generatedTypedObservationOwnsValuesAndCancellation() async throws {
        LiveKitTransport.initialize()
        let url = ProcessInfo.processInfo.environment["LIVEKIT_TESTING_URL"] ?? "ws://127.0.0.1:19980"
        let room = FfiRoom()
        let events = room.events(options: .init())
        defer { events.cancel(); room.cancel() }
        let source = try await room.createAudioTrack(name: "observed", channels: 1)
        let track = try source.info()
        let initial = try await room.connectWithTracks(url: url, token: roomToken(name: "observe-\(UUID())"), options: defaultRoomOptions(), tracks: [startupTrack(track: track)])
        let participant = try #require(initial.localParticipant)
        let publication = try #require(initial.publications.first?.publication)
        let observer = NativeStateWait()
        let sibling = NativeStateWait()
        let historical = try #require(await observer.participantDidChange(participant: participant, since: nil))
        let historicalTrack = track.observation()
        let publicationState = publication.observation()
        #expect(publicationState.values.publishOptions?.source == .microphone)
        #expect(publicationState.track?.observation().values.name == "observed")
        try await room.setMetadata(metadata: "direct metadata")
        try await expectMetadata(events: events, after: initial.revision)
        let changed = try #require(await observer.participantDidChange(participant: participant, since: historical.revision))
        #expect(changed.values.metadata == "direct metadata")
        #expect(historical.values.metadata != changed.values.metadata)
        #expect(await sibling.participantDidChange(participant: participant, since: historical.revision)?.values.metadata == "direct metadata")
        try await source.setMuted(muted: true)
        #expect(await sibling.trackDidChange(track: track, since: historicalTrack.revision)?.values.muted == true)
        #expect(!historicalTrack.values.muted)
        await Task.detached { observer.cancel() }.value
        #expect(await observer.participantDidChange(participant: participant, since: changed.revision) == nil)
        #expect(room.observation().values.connection == .connected)
        try await room.disconnect()
        let terminal = participant.observation()
        #expect(terminal.terminal)
        #expect(await sibling.participantDidChange(participant: participant, since: terminal.revision) == nil)
        #expect(!track.observation().terminal, "Local tracks retain their reusable lifetime")
    }

    @Test(arguments: [false, true]) func remoteRemovalFinishesOnlyRemovedObjects(closeReceiver: Bool) async throws {
        LiveKitTransport.initialize()
        let url = ProcessInfo.processInfo.environment["LIVEKIT_TESTING_URL"] ?? "ws://127.0.0.1:19980"
        let name = "removed-\(UUID())"
        let receiver = FfiRoom()
        let sender = FfiRoom()
        let events = receiver.events(options: .init())
        defer { events.cancel(); receiver.cancel(); sender.cancel() }
        _ = try await receiver.connect(url: url, token: roomToken(name: name), options: defaultRoomOptions())
        let audio = try await sender.createAudioTrack(name: "remote observation", channels: 1)
        _ = try await sender.connectWithTracks(url: url, token: roomToken(name: name, identity: "sender"), options: defaultRoomOptions(), tracks: [startupTrack(track: audio.info())])
        let entry = try await subscribedPublication(events)
        let participant = entry.participant
        let publication = entry.publication
        let original = publication.observation()
        let track = try #require(original.track)
        #expect(!participant.observation().terminal)
        #expect(!original.terminal)
        #expect(!track.observation().terminal)
        if closeReceiver {
            try await receiver.disconnect()
        } else {
            try await sender.disconnect()
            while let update = try await events.next() {
                if case .participantDisconnected = update.event { break }
            }
        }
        #expect(participant.observation().terminal)
        #expect(publication.observation().terminal)
        #expect(track.observation().terminal)
        #expect(!original.terminal, "Historical values do not change on removal")
        #expect(receiver.observation().values.connection == (closeReceiver ? .disconnected : .connected))
        let ended = await NativeStateWait().publicationDidChange(publication: publication, since: publication.observation().revision)
        #expect(ended == nil)
        try await receiver.disconnect()
    }

    private func subscribedPublication(_ events: NativeRoomEventCursor) async throws -> FfiPublication {
        while let update = try await events.next() {
            if case let .trackSubscribed(publication, _) = update.event { return publication }
        }
        throw FfiRoomError.Closed
    }

    private func expectMetadata(events: NativeRoomEventCursor, after revision: UInt64) async throws {
        var received = false
        while let update = try await events.next() {
            if case let .participantMetadataChanged(participant, _, metadata) = update.event {
                #expect(metadata == "direct metadata")
                #expect(participant.observation().values.metadata == metadata)
                #expect(update.revision > revision)
                received = true
                break
            }
        }
        #expect(received)
    }

    private func checkCoreObjects(participant: FfiParticipant, publication: FfiTrackPublication, track: FfiTrack) {
        #expect(publication.observation().values.name == "startup")
        #expect(participant.observation().publications.first { $0.sid() == publication.sid() }?.observation().values.name == "startup")
        #expect(publication.observation().values.publishOptions?.source == .microphone)
        #expect(!publication.isRemote())
        #expect(publication.observation().track?.observation().values.name == "startup")
        #expect(publication.observation().values.width == 0)
        #expect(track.observation().values.streamState == .active)
    }

    private func startupTrack(track: FfiTrack) -> NativeStartupTrack {
        var publish = defaultTrackPublishOptions()
        publish.source = .microphone
        return NativeStartupTrack(track: track, options: publish)
    }

    private func roomToken(name: String, identity: String = "direct") throws -> String {
        try tokenGenerate(options: .init(videoGrants: .init(
            roomCreate: false, roomList: false, roomRecord: false, roomAdmin: false,
            roomJoin: true, room: name, destinationRoom: "", canPublish: true,
            canSubscribe: true, canPublishData: true, canPublishSources: [],
            canUpdateOwnMetadata: true, ingressAdmin: false, hidden: false,
            recorder: false, agent: false,
        ), identity: identity), credentials: .init(key: "devkey", secret: "secret"))
    }

    @Test func cancellationBeforeConnect() async throws {
        let url = ProcessInfo.processInfo.environment["LIVEKIT_TESTING_URL"] ?? "ws://127.0.0.1:19980"
        let token = try roomToken(name: "cancelled")
        let cancelled = FfiRoom()
        await Task.detached { cancelled.cancel() }.value
        await #expect(throws: FfiRoomError.Cancelled) {
            _ = try await cancelled.connect(url: url, token: token, options: defaultRoomOptions())
        }
        try await cancelled.disconnect()
    }

    @Test func ffiOptionsKeepCoreDefaultsAndNestedValues() async throws {
        let defaults = defaultRoomOptions()
        var configured = defaults
        configured.connectTimeout = 1.234567
        configured.sdk = "probe"
        configured.sdkVersion = "1"
        configured.otherSdks = "components:2"
        configured.maxStreamPayloadBytes = 1 << 33
        configured.iceServers = [.init(urls: ["turn:localhost"], username: "u", password: "p")]
        configured.iceTransportPolicy = .relay
        configured.continualGatheringPolicy = .gatherOnce
        configured.enableSctpSnap = true
        #expect(defaults.autoSubscribe)
        #expect(defaults.singlePeerConnection)
        #expect(defaults.joinRetries == 3)
        #expect(defaults.iceServers.isEmpty)
        #expect(abs(configured.connectTimeout - 1.234567) < 0.000001)
        #expect(configured.otherSdks == "components:2")
        #expect(configured.iceServers.first?.password == "p")
        #expect(configured.enableSctpSnap)
        var publish = defaultTrackPublishOptions()
        #expect(publish.simulcast)
        #expect(publish.dtx && publish.red)
        #expect(publish.videoCodec == .vp8)
        #expect(publish.videoEncoding == nil)
        publish.videoEncoding = .init(maxBitrate: 500_000, maxFramerate: 30)
        publish.simulcastLayers = [.init(encoding: .init(maxBitrate: 100_000, maxFramerate: 15), width: 320, height: 180)]
        publish.videoCodec = .vp9
        publish.scalabilityMode = "L3T3_KEY"
        publish.frameMetadataFeatures = .init(userTimestamp: true, frameId: true, userData: true)
        #expect(publish.simulcastLayers?.first?.encoding.maxFramerate == 15)
        #expect(publish.frameMetadataFeatures.userData)
        let room = FfiRoom()
        do {
            let source = try await room.createVideoTrack(name: "options", width: 640, height: 360, screencast: false)
            let track = try source.info()
            let startup = NativeStartupTrack(track: track, options: publish)
            #expect(startup.options == publish)
            #expect(configured.maxStreamPayloadBytes == 1 << 33)
            #expect(track.observation().values.name == "options")
            try await source.setMuted(muted: true)
            #expect(track.observation().values.muted)
            try await room.disconnect()
        } catch {
            try await room.disconnect()
            throw error
        }
    }
}
