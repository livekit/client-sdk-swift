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

struct DataTrackRejoinTests {
    @Test(arguments: [false, true])
    func sameBatchRejoin(disconnectFirst: Bool) async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        let oldInfo = info(sid: "PA_old", tracks: [trackInfo("old")])
        try await update(room, [oldInfo])
        try await poll(for: "old track publication") { events.published.copy().count == 1 }
        let old = try #require(room.remoteParticipants[identity])
        let track = try #require(old.dataTracks["old"])
        let disconnected = oldInfo.modifying { $0.state = .disconnected; $0.dataTracks = [] }
        let replacement = info(sid: "PA_new")

        try await update(room, disconnectFirst ? [disconnected, replacement] : [replacement, disconnected])
        try await barrier(room, events: events)

        let current = try #require(room.remoteParticipants[identity])
        #expect(current.sid == Participant.Sid(from: "PA_new"))
        #expect(current.dataTracks.isEmpty)
        #expect(!track.isPublished)
        #expect(events.published.copy().map(\.track) == ["old", "barrier"])
        let unpublished = events.unpublished.copy()
        #expect(unpublished.count == 1)
        #expect(unpublished.first?.participant === old)
        if disconnectFirst {
            #expect(current !== old)
            #expect(!unpublished.contains { $0.participant === current })
        } else {
            #expect(current === old)
        }
        await room.cleanUp()
    }

    @Test(arguments: [false, true])
    func replacementCanReusePublisherHandle(parked: Bool) async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        let oldInfo = info(sid: "PA_old", tracks: [trackInfo("old")])
        try await update(room, [oldInfo])
        try await poll(for: "old track publication") { events.published.copy().count == 1 }
        let old = try #require(room.remoteParticipants[identity])
        let track = try #require(old.dataTracks["old"])
        if parked {
            await room.cleanUp(isFullReconnect: true)
        }
        let replacementTrack = trackInfo("old").modifying { $0.sid = "DTR_new" }
        try await update(room, [oldInfo.modifying { $0.state = .disconnected; $0.dataTracks = [] },
                                info(sid: "PA_new", tracks: [replacementTrack])])
        try await barrier(room, events: events)
        let current = try #require(room.remoteParticipants[identity])
        #expect(current.dataTracks["old"]?.info.sid == DataTrack.Sid(from: "DTR_new"))
        #expect(current.dataTracks["old"] !== track)
        #expect(events.unpublished.copy().count == 1)
        #expect(events.published.copy().map(\.track) == ["old", "old", "barrier"])
        await room.cleanUp()
    }

    @Test(arguments: [false, true])
    func unpublishAllRetiresCache(notify: Bool) async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        try await update(room, [info(sid: "PA_old", tracks: [trackInfo("old")])])
        try await poll(for: "old track publication") { events.published.copy().count == 1 }
        let old = try #require(room.remoteParticipants[identity])
        await old.unpublishAll(notify: notify)
        // Force a reattachment pass while Rust still considers the old publication live.
        try await update(room, [])
        await room.delegates.notifyAsync { _ in }
        #expect(old.dataTracks.isEmpty)
        #expect(events.published.copy().count == 1)
        #expect(events.unpublished.copy().count == (notify ? 1 : 0))
        try await update(room, [info(sid: "PA_old")])
        try await barrier(room, events: events)
        #expect(events.unpublished.copy().count == (notify ? 1 : 0))
        await room.cleanUp()
    }

    @Test(arguments: [false, true])
    func parkedTrackOnlyAttachesWhenAnnounced(keepTrack: Bool) async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        let publication = info(sid: "PA_old", tracks: [trackInfo("old")])
        let encoded = try Livekit_SignalResponse.with {
            $0.update = .with { $0.participants = [publication] }
        }.serializedData()
        // Feed an announcement before its participant exists, then wait for the real manager.
        room.dataTracks?.handleParticipantUpdate(encoded, localIdentity: "local")
        try await barrier(room, events: events, name: "parked")
        #expect(events.published.copy().map(\.track) == ["parked"])
        try await update(room, [info(sid: "PA_new", tracks: keepTrack ? [trackInfo("old")] : [])])
        try await barrier(room, events: events)
        let participant = try #require(room.remoteParticipants[identity])
        #expect(participant.dataTracks.count == (keepTrack ? 1 : 0))
        #expect(events.published.copy().map(\.track) == (keepTrack ? ["parked", "old", "barrier"] : ["parked", "barrier"]))
        #expect(events.unpublished.copy().isEmpty)
        await room.cleanUp()
    }

    @Test(arguments: [false, true])
    func fullReconnectPreservesCache(reassignSid: Bool) async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        let publisher = info(sid: "PA_old", tracks: [trackInfo("old")])
        try await update(room, [publisher])
        try await poll(for: "old track publication") { events.published.copy().count == 1 }
        let old = try #require(room.remoteParticipants[identity])
        let track = try #require(old.dataTracks["old"])
        await room.cleanUp(isFullReconnect: true)
        let rejoined = publisher.modifying {
            if reassignSid {
                $0.dataTracks = [trackInfo("old").modifying { $0.sid = "DTR_republished" }]
            }
        }
        try await update(room, [rejoined])
        try await barrier(room, events: events)
        let current = try #require(room.remoteParticipants[identity])
        #expect(current !== old)
        #expect(current.dataTracks["old"] === track)
        #expect(track.isPublished)
        #expect(events.unpublished.copy().isEmpty)
        #expect(events.published.copy().map(\.track) == ["old", "old", "barrier"])
        await room.cleanUp()
    }

    @Test func queuedPublishSurvivesSameSessionSidReassignment() async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        let participant = info(sid: "PA_old", tracks: [trackInfo("old")])
        await room.signalClient(room.signalClient, didUpdateParticipants: [participant])
        // Queue successive republications without waiting for the first Rust callback.
        for index in 0 ..< 20 {
            let response = Livekit_SignalResponse.with {
                $0.update = .with { $0.participants = [participant.modifying {
                    $0.dataTracks = [trackInfo("old").modifying { $0.sid = "DTR_\(index)" }]
                }] }
            }
            try room.dataTracks?.handleParticipantUpdate(response.serializedData(), localIdentity: "local")
        }
        try await barrier(room, events: events)
        let current = try #require(room.remoteParticipants[identity])
        #expect(current.dataTracks["old"]?.info.sid == DataTrack.Sid(from: "DTR_19"))
        #expect(events.published.copy().filter { $0.track == "old" }.count == 1)
        #expect(events.unpublished.copy().isEmpty)
        await room.cleanUp()
    }

    private let identity = Participant.Identity(from: "remote")

    private func makeRoom(_ events: RejoinDataTrackEvents) throws -> Room {
        let room = Room(delegate: events)
        room._state.onDidMutate = nil
        room.localParticipant.set(info: .with { $0.identity = "local"; $0.sid = "PA_local" }, connectionState: .connected)
        let connection = ConnectionDependencies(idle: room._state.stage.idle, room: room, roomOptions: RoomOptions())
        try room._state.mutate {
            try $0.stage.begin(connection)
            $0.connectionState = .connected
        }
        return room
    }

    private func info(sid: String, tracks: [Livekit_DataTrackInfo] = []) -> Livekit_ParticipantInfo {
        .with {
            $0.identity = identity.stringValue
            $0.sid = sid
            $0.joinedAt = sid == "PA_old" ? 100 : 200
            $0.state = .active
            $0.dataTracks = tracks
        }
    }

    private func trackInfo(_ name: String) -> Livekit_DataTrackInfo {
        .with { $0.sid = "DTR_\(name)"; $0.name = name; $0.pubHandle = 1 }
    }

    private func update(_ room: Room, _ participants: [Livekit_ParticipantInfo]) async throws {
        let forwarder = RejoinUpdateForwarder(room: room)
        let client = try await SignalClient(testingResponse: .with {
            $0.update = .with { $0.participants = participants }
        }, requestProcessor: { _ in }, responseProcessed: {})
        await client._state.mutate { $0.connectionState = .connected }
        await client._delegate.set(delegate: forwarder)
        await client.resumeQueues()
        try await forwarder.forwarded.wait()
        await client.cleanUp()
    }

    private func barrier(_ room: Room, events: RejoinDataTrackEvents, name: String = "barrier") async throws {
        // A separate input ensures the manager and its FIFO callback stream have processed
        // the preceding update before we assert the absence of duplicate events.
        try await update(room, [info(sid: "PA_\(name)", tracks: [trackInfo(name)]).modifying {
            $0.identity = name
        }])
        try await poll(for: "manager callback barrier") { events.published.copy().contains { $0.track == name } }
        await room.delegates.notifyAsync { _ in }
    }
}

private final class RejoinUpdateForwarder: SignalClientTestDelegate {
    let room: Room
    let forwarded = AsyncCompleter<Void>(label: "Encoded data track update", defaultTimeout: 5)

    init(room: Room) { self.room = room }

    func signalClient(_ client: SignalClient, didUpdateParticipants participants: [Livekit_ParticipantInfo]) async -> IndexSet {
        await room.signalClient(client, didUpdateParticipants: participants)
    }

    func signalClient(_ client: SignalClient, didReceiveEncodedResponse response: SignalClient.EncodedResponse) async {
        await room.signalClient(client, didReceiveEncodedResponse: response)
        forwarded.resume(returning: ())
    }
}

private final class RejoinDataTrackEvents: RoomDelegate, Sendable {
    struct Event: Sendable {
        let participant: RemoteParticipant
        let track: String
    }

    let published = StateSync([Event]())
    let unpublished = StateSync([Event]())

    func room(_: Room, participant: RemoteParticipant, didPublishDataTrack track: RemoteDataTrack) {
        published.mutate { $0.append(Event(participant: participant, track: track.name)) }
    }

    func room(_: Room, participant: RemoteParticipant, didUnpublishDataTrack sid: DataTrack.Sid) {
        unpublished.mutate { $0.append(Event(participant: participant, track: sid.stringValue)) }
    }
}
