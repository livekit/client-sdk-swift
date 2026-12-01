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
    private let identity = Participant.Identity(from: "remote")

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
        let coordinator = try #require(room.dataTracks)
        let participant = info(sid: "PA_old", tracks: [trackInfo("old")])
        try await update(room, [participant])
        try await poll(for: "initial publication") { events.published.copy().count == 1 }
        let publisher = try #require(room.remoteParticipants[identity])
        let original = try #require(publisher.dataTracks["old"])
        // Obtain the opaque Rust track, then replay its Swift callback after the next
        // announcement. Rust has not reassigned its SID yet: no scheduling race is needed.
        coordinator.retireRemoteTracks([original])
        publisher.detachDataTracks()
        events.published.mutate { $0 = [] }
        let republished = participant.modifying {
            $0.dataTracks = [trackInfo("old").modifying { $0.sid = "DTR_new" }]
        }
        coordinator.reconcileRemoteSessions([republished])
        coordinator.remoteTrackPublished(original)
        #expect(publisher.dataTracks["old"] === original)
        try await update(room, [republished])
        try await barrier(room, events: events)
        #expect(original.info.sid == DataTrack.Sid(from: "DTR_new"))
        #expect(events.published.copy().filter { $0.track == "old" }.count == 1)
        #expect(events.unpublished.copy().isEmpty)
        await room.cleanUp()
    }
}

extension DataTrackRejoinTests {
    @Test func joinSnapshotPreservesOriginalSubscription() async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        let coordinator = try #require(room.dataTracks)
        try await update(room, [info(sid: "PA_old", tracks: [trackInfo("old")])])
        try await poll(for: "old track publication") { events.published.copy().count == 1 }
        let original = try #require(room.remoteParticipants[identity]?.dataTracks["old"])
        let reader = try await subscribe(original, coordinator: coordinator).reader()
        coordinator.handlePacket(framePacket(handle: 1, frame: 1))
        #expect(await reader.next(within: 2)?.payload == Data([1]))

        await room.cleanUp(isFullReconnect: true)
        let republished = info(sid: "PA_new", tracks: [trackInfo("old").modifying { $0.sid = "DTR_new" }])
        await room.signalClient(room.signalClient, didUpdateParticipants: [republished])
        let snapshot = Livekit_SignalResponse.with {
            $0.join = .with { $0.otherParticipants = [republished] }
        }
        try coordinator.handleJoinResponse(snapshot.serializedData())
        try await barrier(room, events: events)
        try assignHandle(coordinator, sid: "DTR_new", handle: 2)
        coordinator.handlePacket(framePacket(handle: 2, frame: 2))

        #expect(await reader.next(within: 2)?.payload == Data([2]), "The original subscription must resume without subscribe()")
        #expect(room.remoteParticipants[identity]?.dataTracks["old"] === original)
        #expect(original.info.sid == DataTrack.Sid(from: "DTR_new"))
        #expect(original.isPublished)
        #expect(events.unpublished.copy().isEmpty)
        await room.cleanUp()
    }

    @Test func roomMovePublishesNewRoomDataTracks() async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        try await update(room, [info(sid: "PA_old", tracks: [trackInfo("old")])])
        try await poll(for: "old track publication") { events.published.copy().count == 1 }
        await room.signalClient(room.signalClient, didReceiveRoomMoved: .with {
            $0.otherParticipants = [info(sid: "PA_new", tracks: [trackInfo("moved")])]
        })
        try await barrier(room, events: events)
        let participant = try #require(room.remoteParticipants[identity])
        #expect(participant.dataTracks["moved"]?.info.sid == DataTrack.Sid(from: "DTR_moved"))
        #expect(participant.dataTracks["old"] == nil)
        #expect(events.published.copy().map(\.track) == ["old", "moved", "barrier"])
        #expect(events.unpublished.copy().map(\.track) == ["DTR_old"])
        await room.cleanUp()
    }

    @Test func detachedPublisherStillReceivesUnpublish() async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        try await update(room, [info(sid: "PA_old", tracks: [trackInfo("old")])])
        try await poll(for: "old track publication") { events.published.copy().count == 1 }
        let isReleased: @Sendable () -> Bool = { [weak participant = room.remoteParticipants[identity]] in participant == nil }
        await room.cleanUp(isFullReconnect: true)
        events.published.mutate { $0 = [] } // Release the recorder's only reference to the old participant.
        // Drain transient notification references. A retained cache owner need not be released.
        try? await poll(timeout: 0.5, for: "transient participant references to be released", until: isReleased)
        try await update(room, [info(sid: "PA_new")])
        try await barrier(room, events: events)
        #expect(events.unpublished.copy().map(\.track) == ["DTR_old"])
        await room.cleanUp()
    }

    @Test(arguments: [false, true])
    func joinSnapshotRejectsChangedPublication(changeHandle: Bool) async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        try await update(room, [info(sid: "PA_old", tracks: [trackInfo("old")])])
        try await poll(for: "old track publication") { events.published.copy().count == 1 }
        let original = try #require(room.remoteParticipants[identity]?.dataTracks["old"])
        await room.cleanUp(isFullReconnect: true)
        let changed = trackInfo("old").modifying {
            $0.sid = "DTR_new"
            if changeHandle { $0.pubHandle = 2 } else { $0.name = "changed" }
        }
        let publisher = info(sid: "PA_new", tracks: [changed])
        await room.signalClient(room.signalClient, didUpdateParticipants: [publisher])
        try room.dataTracks?.handleJoinResponse(Livekit_SignalResponse.with {
            $0.join = .with { $0.otherParticipants = [publisher] }
        }.serializedData())
        try await barrier(room, events: events)
        let current = try #require(room.remoteParticipants[identity]?.dataTracks[changed.name])
        #expect(current !== original)
        #expect(!original.isPublished)
        #expect(events.unpublished.copy().map(\.track) == ["DTR_old"])
        #expect(events.published.copy().map(\.track) == ["old", changed.name, "barrier"])
        await room.cleanUp()
    }
}

private extension DataTrackRejoinTests {
    private func subscribe(_ track: RemoteDataTrack, coordinator: DataTracks) async throws -> DataTrackStream {
        let subscribed = AsyncCompleter<DataTrackStream>(label: "Offline subscription", defaultTimeout: 2)
        let subscription = Task {
            do {
                let stream = try await track.subscribe()
                subscribed.resume(returning: stream)
            } catch {
                subscribed.resume(throwing: error)
            }
        }.cancellable()
        // Retry the SFU acknowledgement until Rust has processed the subscribe request.
        let handles = try handleResponse(sid: track.info.sid.stringValue, handle: 1)
        let acknowledgements = Task {
            while !Task.isCancelled {
                coordinator.handleSignalResponse(handles)
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }.cancellable()
        defer { subscription.cancel(); acknowledgements.cancel() }
        return try await subscribed.wait()
    }

    private func handleResponse(sid: String, handle: UInt32) throws -> Data {
        try Livekit_SignalResponse.with {
            $0.dataTrackSubscriberHandles = .with {
                $0.subHandles = [handle: .with { $0.trackSid = sid }]
            }
        }.serializedData()
    }

    private func assignHandle(_ coordinator: DataTracks, sid: String, handle: UInt32) throws {
        try coordinator.handleSignalResponse(handleResponse(sid: sid, handle: handle))
    }

    private func framePacket(handle: UInt8, frame: UInt8) -> Data {
        // Pinned Rust packet v0: single-frame marker, handle, sequence, frame number, timestamp.
        Data([0x18, 0, 0, handle, 0, frame, 0, frame, 0, 0, 0, frame, frame])
    }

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
