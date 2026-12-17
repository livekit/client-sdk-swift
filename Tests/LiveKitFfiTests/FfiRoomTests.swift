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
        let name = "direct-\(round)-\(UUID())"
        weak var releasedParticipant: FfiParticipant?
        weak var releasedPublication: FfiTrackPublication?
        weak var releasedTrack: FfiTrack?
        do {
            let source = try await NativeLocalAudioTrack(name: "startup", channels: 1)
            let track = try source.info()
            releasedTrack = track
            let connection = try await connect(name: name, tracks: [startupTrack(track: track)])
            let room = connection.room
            let events = connection.events
            let initial = connection.state
            do {
                #expect(initial.room.name == name)
                #expect(initial.localParticipant.identity() == "direct")
                let participant = initial.localParticipant
                let relationship = try #require(initial.publications.first)
                let publication = relationship.publication
                releasedParticipant = participant
                releasedPublication = publication
                checkCoreObjects(participant: participant, publication: publication, track: track)
                #expect(relationship.participant.identity() == "direct")
                try await room.setMetadata(metadata: "direct metadata")
                await expectMetadata(events: events)
                #expect(participant.info().metadata == "direct metadata", "A retained core handle observes the update")
                try await relationship.publication.setMuted(muted: true)
                #expect(publication.isMuted())
                room.shutdown()
                await room.closed()
                #expect(participant.info().metadata == "direct metadata")
                await #expect(throws: FfiRoomError.Closed) { try await room.setName(name: "closed") }
                #expect(room.info().state == .disconnected)
                while await events.next() != nil {}
            } catch {
                room.shutdown()
                await room.closed()
                throw error
            }
        }

        #expect(releasedParticipant == nil)
        #expect(releasedPublication == nil)
        #expect(releasedTrack == nil)
    }

    @Test func generatedTypedObservationOwnsValuesAndCancellation() async throws {
        LiveKitTransport.initialize()
        let source = try await NativeLocalAudioTrack(name: "observed", channels: 1)
        let track = try source.info()
        let connection = try await connect(name: "observe-\(UUID())", tracks: [startupTrack(track: track)])
        let room = connection.room
        let events = connection.events
        let participant = connection.state.localParticipant
        let publication = try #require(connection.state.publications.first?.publication)
        let observer = participant.observe()
        let sibling = participant.observe()
        let trackChanges = track.observe()
        // The first call of each reader returns at once: it is the start value.
        #expect(await observer.next())
        #expect(await sibling.next())
        #expect(await trackChanges.next())
        let historical = participant.info()
        let historicalTrack = track.values()
        #expect(publication.values().publishOptions?.source == .microphone)
        #expect(publication.currentTrack()?.values().name == "observed")
        try await room.setMetadata(metadata: "direct metadata")
        await expectMetadata(events: events)
        #expect(await observer.next())
        let changed = participant.info()
        #expect(changed.metadata == "direct metadata")
        #expect(historical.metadata != changed.metadata, "A read value does not change")
        #expect(await sibling.next())
        try await source.setMuted(muted: true)
        #expect(await trackChanges.next())
        #expect(track.values().muted)
        #expect(!historicalTrack.muted)
        await Task.detached { observer.cancel() }.value
        #expect(await observer.next() == false)
        #expect(room.info().state == .connected)
        room.shutdown()
        await room.closed()
        // The end is one last change of the reader that was not cancelled.
        #expect(await sibling.next())
        #expect(await sibling.next() == false)
        // A local track keeps its lifetime after the room: it still changes.
        try await source.setMuted(muted: false)
        #expect(await trackChanges.next())
        #expect(!track.values().muted)
    }

    @Test(arguments: [false, true]) func remoteRemovalFinishesOnlyRemovedObjects(closeReceiver: Bool) async throws {
        LiveKitTransport.initialize()
        let name = "removed-\(UUID())"
        let receiving = try await connect(name: name)
        let receiver = receiving.room
        let events = receiving.events
        let audio = try await NativeLocalAudioTrack(name: "remote observation", channels: 1)
        let sender = try await connect(name: name, identity: "sender", tracks: [startupTrack(track: audio.info())]).room
        let entry = try await subscribedPublication(events)
        let participant = entry.participant
        let publication = entry.publication
        let track = try #require(publication.currentTrack())
        #expect(!publication.isEnded())
        if closeReceiver {
            receiver.shutdown()
            await receiver.closed()
        } else {
            sender.shutdown()
            await sender.closed()
            while let event = await events.next() {
                if case .participantDisconnected = event { break }
            }
        }
        #expect(publication.isEnded())
        // A new reader of an ended object gets its start, and then the end at once.
        for changes in [participant.observe(), publication.observe(), track.observe()] {
            #expect(await changes.next())
            #expect(await changes.next() == false)
        }
        #expect(receiver.info().state == (closeReceiver ? .disconnected : .connected))
        receiver.shutdown()
        await receiver.closed()
        sender.shutdown()
        await sender.closed()
    }

    /// A room that loses its last handle without a disconnect leaves the server room.
    @Test func droppedRoomLeavesTheServerRoom() async throws {
        LiveKitTransport.initialize()
        let name = "dropped-\(UUID())"
        let watching = try await connect(name: name)
        var dropped: FfiRoomConnection? = try await connect(name: name, identity: "dropped")
        // The server announces a join in batches, and the core ignores the leave of an unknown participant.
        while let event = await watching.events.next() {
            if case let .participantConnected(participant) = event, participant.identity() == "dropped" { break }
        }
        #expect(dropped != nil)
        dropped = nil
        var left = false
        while let event = await watching.events.next() {
            if case let .participantDisconnected(participant) = event, participant.identity() == "dropped" { left = true; break }
        }
        #expect(left)
        watching.room.shutdown()
        await watching.room.closed()
    }

    private func connect(name: String, identity: String = "direct", tracks: [NativeStartupTrack] = []) async throws -> FfiRoomConnection {
        let url = ProcessInfo.processInfo.environment["LIVEKIT_TESTING_URL"] ?? "ws://127.0.0.1:19980"
        return try await connectRoom(url: url, token: roomToken(name: name, identity: identity), options: defaultRoomOptions(), tracks: tracks, cancel: FfiCancellation())
    }

    private func subscribedPublication(_ events: FfiRoomEvents) async throws -> FfiPublication {
        while let event = await events.next() {
            if case let .trackSubscribed(publication, _) = event { return publication }
        }
        throw FfiRoomError.Closed
    }

    private func expectMetadata(events: FfiRoomEvents) async {
        var received = false
        while let event = await events.next() {
            if case let .participantMetadataChanged(participant, _, metadata) = event {
                #expect(metadata == "direct metadata")
                #expect(participant.info().metadata == metadata)
                received = true
                break
            }
        }
        #expect(received)
    }

    private func checkCoreObjects(participant: FfiParticipant, publication: FfiTrackPublication, track: FfiTrack) {
        #expect(participant.isLocal())
        #expect(publication.values().name == "startup")
        #expect(publication.values().publishOptions?.source == .microphone)
        #expect(!publication.isRemote())
        #expect(publication.currentTrack()?.values().name == "startup")
        #expect(publication.values().width == 0)
        #expect(track.values().streamState == .active)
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
        let cancel = FfiCancellation()
        await Task.detached { cancel.cancel() }.value
        await #expect(throws: FfiRoomError.Cancelled) {
            _ = try await connectRoom(url: url, token: token, options: defaultRoomOptions(), tracks: [], cancel: cancel)
        }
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
        // A media handle needs no room.
        let source = try await NativeLocalVideoTrack(name: "options", width: 640, height: 360, screencast: false)
        let track = try source.info()
        let startup = NativeStartupTrack(track: track, options: publish)
        #expect(startup.options == publish)
        #expect(configured.maxStreamPayloadBytes == 1 << 33)
        #expect(track.values().name == "options")
        try await source.setMuted(muted: true)
        #expect(track.values().muted)
        await source.release()
        #expect(throws: FfiRoomError.self) { try source.info() }
    }
}
