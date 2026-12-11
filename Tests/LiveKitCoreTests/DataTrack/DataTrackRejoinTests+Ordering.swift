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
    @Test func joinSnapshotPrecedesQueuedNewPublisher() async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        await room.cleanUp(isFullReconnect: true)
        let forwarder = JoinUpdateForwarder(room: room)
        let processed = StateSync(0)
        let client = try await SignalClient(testingResponse: .with { $0.refreshToken = "unused" },
                                            requestProcessor: { _ in }, responseProcessed: { processed.mutate { $0 += 1 } })
        await client.cleanUp() // Discard the initializer's queued response; keep its processing observer.
        let server = try FakeWebSocketServer(.idle)
        defer { server.cancel() }
        let socket = try await LiveKit.WebSocket(url: server.url(), headers: [], timeoutInterval: 2)
        await client._state.mutate { $0.socket = socket; $0.connectionState = .connecting }
        await client._delegate.set(delegate: forwarder)
        let join = Livekit_SignalResponse.with {
            $0.join = .with { $0.participant = .with { $0.identity = "local"; $0.sid = "PA_local" } }
        }
        try await client.onWebSocketMessage(.data(join.serializedData()), from: socket)
        try await forwarder.decodedJoin.wait()
        // Before the fix, connect() can return and the engine resumes queues while
        // the decoded callback is still running. Deliver the next wire message then.
        await client.resumeQueues()
        let update = Livekit_SignalResponse.with {
            $0.update = .with { $0.participants = [info(sid: "PA_new", tracks: [trackInfo("new")])] }
        }
        try await client.onWebSocketMessage(.data(update.serializedData()), from: socket)
        try await poll(for: "join and update dispatched by the real response queue") { processed.copy() == 2 }
        forwarder.releaseJoin.resume(returning: ())
        try await poll(for: "both encoded callbacks") { forwarder.encoded.copy().count == 2 }
        try await barrier(room, events: events)
        #expect(forwarder.encoded.copy() == ["join", "update"])
        #expect(room.remoteParticipants[identity]?.dataTracks["new"]?.isPublished == true)
        #expect(events.unpublished.copy().isEmpty)
        await client.cleanUp()
        await room.cleanUp()
    }

    @Test func disconnectedMetadataCannotKeepPublicationOrPendingCallback() async throws {
        let events = RejoinDataTrackEvents()
        let room = try makeRoom(events)
        let coordinator = try #require(room.dataTracks)
        let publisher = info(sid: "PA_old", tracks: [trackInfo("old")])
        try await update(room, [publisher])
        try await poll(for: "original publication") { events.published.copy().count == 1 }
        let original = try #require(room.remoteParticipants[identity]?.dataTracks["old"])
        try await update(room, [publisher.modifying { $0.state = .disconnected }])
        try await barrier(room, events: events)
        #expect(coordinator._remoteState.copy().sessions[identity] == nil)
        #expect(coordinator._remoteState.copy().tracks.allSatisfy { $0.track.publisherIdentity != identity })
        #expect(!original.isPublished)
        let rejoined = info(sid: "PA_new", tracks: [trackInfo("old").modifying { $0.sid = "DTR_new" }])
        await room.signalClient(room.signalClient, didUpdateParticipants: [rejoined])
        coordinator.reconcileRemoteSessions([rejoined])
        coordinator.remoteTrackPublished(original) // Delayed old callback before the new Rust announcement.
        #expect(room.remoteParticipants[identity]?.dataTracks.isEmpty == true)
        #expect(events.unpublished.copy().map(\.track) == ["DTR_old"])
        try await update(room, [rejoined])
        try await barrier(room, events: events, name: "rejoined")
        let current = try #require(room.remoteParticipants[identity]?.dataTracks["old"])
        #expect(current !== original)
        #expect(current.isPublished)
        await room.cleanUp()
    }
}

private final class JoinUpdateForwarder: SignalClientTestDelegate {
    let room: Room
    let decodedJoin = AsyncCompleter<Void>(label: "decoded join", defaultTimeout: 2)
    let releaseJoin = AsyncCompleter<Void>(label: "release decoded join", defaultTimeout: 2)
    let encoded = StateSync([String]())

    init(room: Room) { self.room = room }

    func signalClient(_ client: SignalClient, didReceiveConnectResponse response: SignalClient.ConnectResponse) async {
        await room.signalClient(client, didReceiveConnectResponse: response)
        decodedJoin.resume(returning: ())
        _ = try? await releaseJoin.wait()
    }

    func signalClient(_ client: SignalClient, didUpdateParticipants participants: [Livekit_ParticipantInfo]) async -> IndexSet {
        await room.signalClient(client, didUpdateParticipants: participants)
    }

    func signalClient(_ client: SignalClient, didReceiveEncodedResponse response: SignalClient.EncodedResponse) async {
        await room.signalClient(client, didReceiveEncodedResponse: response)
        let kind = if case .join = response {
            "join"
        } else {
            "update"
        }
        encoded.mutate { $0.append(kind) }
    }
}
