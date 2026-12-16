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
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

extension DataTrackRejoinTests {
    @Test(arguments: ["absent", "unspecified", "unknown"], [false, true])
    func republicationPreservesOriginalSubscription(encoding: String, snapshot: Bool) async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        let coordinator = try #require(room.dataTracks)
        let publication = republicationInfo(encoding: encoding, republished: false)
        try await update(room, [info(sid: "PA_old", tracks: [publication])])
        try await poll(for: "old track publication") { events.published.copy().count == 1 }
        let original = try #require(room.remoteParticipants[identity]?.dataTracks["old"])
        let reader = try await subscribe(original, coordinator: coordinator).reader()
        coordinator.handlePacket(framePacket(handle: 1, frame: 1))
        #expect(await reader.next(within: 2)?.payload == Data([1]))

        if snapshot { await room.cleanUp(isFullReconnect: true) }
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let socket = try await LiveKit.WebSocket(url: server.url(), headers: [], timeoutInterval: 2)
        await room.signalClient._state.mutate { $0.socket = socket; $0.connectionState = .connected }
        await room.signalClient.resumeQueues()
        let republished = info(sid: "PA_new", tracks: [republicationInfo(encoding: encoding, republished: true)])
        if snapshot {
            await room.signalClient(room.signalClient, didReceiveConnectResponse: .join(.with { $0.otherParticipants = [republished] }))
            try coordinator.handleJoinResponse(Livekit_SignalResponse.with {
                $0.join = .with { $0.otherParticipants = [republished] }
            }.serializedData())
        } else {
            try await update(room, [republished])
        }
        try await barrier(room, events: events)
        try await poll(for: "outgoing resubscription for DTR_new before SFU acknowledgement") {
            server.frames.copy().contains { frame in
                guard frame.opcode == 2,
                      let request = try? Livekit_SignalRequest(serializedBytes: frame.payload) else { return false }
                return request.updateDataSubscription.updates.contains { $0.trackSid == "DTR_new" && $0.subscribe }
            }
        }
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

    @Test(arguments: ["handle", "name", "schemaPresence", "frameEncodingPresence"])
    func joinSnapshotRejectsChangedPublication(change: String) async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        try await update(room, [info(sid: "PA_old", tracks: [trackInfo("old")])])
        try await poll(for: "old track publication") { events.published.copy().count == 1 }
        let original = try #require(room.remoteParticipants[identity]?.dataTracks["old"])
        await room.cleanUp(isFullReconnect: true)
        let changed = trackInfo("old").modifying {
            $0.sid = "DTR_new"
            switch change {
            case "handle": $0.pubHandle = 2
            case "schemaPresence": $0.schema = .init()
            case "frameEncodingPresence": $0.frameEncoding = .init()
            default: $0.name = "changed"
            }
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

extension DataTrackRejoinTests {
    @Test func joinSnapshotRetiresAbsentPublisher() async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        let coordinator = try #require(room.dataTracks)
        try await update(room, [info(sid: "PA_old", tracks: [trackInfo("old")])])
        try await poll(for: "old track publication") { events.published.copy().count == 1 }
        let original = try #require(room.remoteParticipants[identity]?.dataTracks["old"])
        let stream = try await subscribe(original, coordinator: coordinator)
        let ended = AsyncCompleter<Void>(label: "departed publisher stream ended", defaultTimeout: 2)
        let consumer = Task {
            #expect(await stream.next() == nil)
            ended.resume(returning: ())
        }.cancellable()
        defer { consumer.cancel() }
        let isReleased: @Sendable () -> Bool = { [weak participant = room.remoteParticipants[identity]] in participant == nil }
        await room.cleanUp(isFullReconnect: true)
        events.published.mutate { $0 = [] }
        try coordinator.handleJoinResponse(Livekit_SignalResponse.with { $0.join = .init() }.serializedData())
        try await barrier(room, events: events)
        #expect(!original.isPublished)
        try await ended.wait()
        #expect(events.unpublished.copy().map(\.track) == ["DTR_old"])
        #expect(coordinator._remoteState.copy().sessions[identity] == nil)
        #expect(!coordinator._remoteState.copy().tracks.contains { $0.track === original })
        events.unpublished.mutate { $0 = [] }
        try await poll(for: "departed publisher owner released", until: isReleased)
        await room.cleanUp()
    }
}

private extension DataTrackRejoinTests {
    func republicationInfo(encoding: String, republished: Bool) -> Livekit_DataTrackInfo {
        trackInfo("old").modifying {
            if republished { $0.sid = "DTR_new" }
            guard encoding != "absent" else { return }
            $0.schema = .with { $0.name = "schema" }
            $0.frameEncoding = .init()
            if republished {
                let rawValue = encoding == "unknown" ? 999 : 0
                $0.schema = .with {
                    $0.name = "schema"
                    $0.encoding = .with { $0.wellKnown = .init(rawValue: rawValue) }
                }
                $0.frameEncoding = .with { $0.wellKnown = .init(rawValue: rawValue) }
            }
        }
    }
}
