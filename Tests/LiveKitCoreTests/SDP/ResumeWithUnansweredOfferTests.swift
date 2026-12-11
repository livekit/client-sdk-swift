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

/// A publish offer is unanswered when the link drops, and the resume's ICE restart has to offer
/// over it. Either the offer never reached the server, or the server applied it and only the
/// answer was lost. In the second case the server has bound the new track to the section that
/// offer added, under the MID it gave it, so the restart offer has to keep that MID: the server
/// accepts an offer that numbers the section anew, but unpublishes the track bound to the old
/// one and publishes nothing on the new one.
@Suite(.serialized, .tags(.e2e, .media), TestLimits.e2e)
struct ResumeWithUnansweredOfferTests {
    enum Lost: String, Sendable, CaseIterable, CustomTestStringConvertible {
        /// The offer is never sent.
        case offer
        /// The offer goes out under an offer id the client is not waiting for: the server
        /// applies it and answers, and the client discards the answer as a mismatch.
        case answer

        var testDescription: String { rawValue }
    }

    private static let dimensions: Dimensions = .h180_169

    private static func waitForStable(_ transport: Transport, timeout: TimeInterval = 30) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await transport.signalingState == .stable { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    /// A buffer-fed video track, and the task feeding it.
    private static func feedingTrack(_ name: String, source: Track.Source) async throws -> (LocalVideoTrack, Task<Void, Never>) {
        let track = await LocalVideoTrack.createBufferTrack(name: name, source: source,
                                                            options: BufferCaptureOptions(dimensions: dimensions))
        let feeder = try #require(track.capturer as? BufferCapturer).startFeedingFrames(dimensions: dimensions)
        return (track, feeder)
    }

    /// Loses the publisher's next offer, or the answer to it, and passes later offers on. Returns
    /// a flag that turns true once that offer has been made.
    private static func lose(_ lost: Lost, nextOfferOf publisher: Transport, in room: Room) async -> StateSync<Bool> {
        let lostOfferMade = StateSync(false)
        let loseNext = StateSync(true)
        await publisher.set { [weak room] offer, offerId in
            guard let room else { return }
            let lose = loseNext.mutate { lose in defer { lose = false }; return lose }
            switch (lose, lost) {
            case (false, _): try await room.signalClient.send(offer: offer, offerId: offerId)
            case (true, .offer): break
            case (true, .answer): try await room.signalClient.send(offer: offer, offerId: offerId &+ 1000)
            }
            if lose { lostOfferMade.mutate { $0 = true } }
        }
        return lostOfferMade
    }

    /// Both of `room`'s publications decode at `watcherRoom`, read from the participant `room` is now.
    private static func expectBothDecode(from room: Room, at watcherRoom: Room, identity: Participant.Identity) async throws {
        let currentSid = room.localParticipant.sid
        try await poll(timeout: 30, for: "the watcher has both publications subscribed") {
            guard let participant = watcherRoom.remoteParticipants[identity],
                  participant.sid == currentSid else { return false }
            let tracks = participant.videoTracks
            return tracks.count == 2 && tracks.allSatisfy { $0.track is RemoteVideoTrack }
        }
        for publication in watcherRoom.remoteParticipants[identity]?.videoTracks ?? [] {
            let track = try #require(publication.track as? RemoteVideoTrack)
            let watcher = VideoTrackWatcher(id: publication.name)
            track.add(videoRenderer: watcher)
            defer { track.remove(videoRenderer: watcher) }
            try await poll(timeout: 30, for: "\(publication.name) decodes after the resume") {
                watcher.didRenderFirstFrame
            }
        }
    }

    @Test(arguments: [false, true], Lost.allCases)
    func resumeKeepsBothPublications(singlePeerConnection: Bool, lost: Lost) async throws {
        try await TestEnvironment.withRooms([
            RoomTestingOptions(singlePeerConnection: singlePeerConnection, canPublish: true, canSubscribe: true),
            RoomTestingOptions(singlePeerConnection: singlePeerConnection, canPublish: true, canSubscribe: true),
        ]) { rooms in
            let room = rooms[0]
            let watcherRoom = rooms[1]
            let identity = try #require(room.localParticipant.identity)

            // A first publication, answered normally, so the publisher connection is up.
            let (first, firstFeeder) = try await Self.feedingTrack("first", source: .camera)
            defer { firstFeeder.cancel() }
            try await room.localParticipant.publish(videoTrack: first)
            try await poll(timeout: 30, for: "the watcher sees the first publication") {
                (watcherRoom.remoteParticipants[identity]?.videoTracks.count ?? 0) == 1
            }
            let publisher = try #require(room._state.transport?.publisher)
            #expect(await Self.waitForStable(publisher), "the first publish was never answered")

            // A second publication adds a section, and its offer or its answer is lost.
            let lostOfferMade = await Self.lose(lost, nextOfferOf: publisher, in: room)
            let (second, secondFeeder) = try await Self.feedingTrack("second", source: .screenShareVideo)
            defer { secondFeeder.cancel() }
            // The publish completes without its offer being answered. Resuming while it is still
            // in flight would cancel it and stop its sender, which is a different case.
            try await room.localParticipant.publish(videoTrack: second)
            try await poll(timeout: 30, for: "the second publish makes its offer") { lostOfferMade.copy() }
            if lost == .answer {
                // The server announces a track once it has applied the offer that carries it.
                try await poll(timeout: 30, for: "the server applies the second offer") {
                    (watcherRoom.remoteParticipants[identity]?.videoTracks.count ?? 0) == 2
                }
            }
            #expect(await publisher.signalingState == .haveLocalOffer)

            // The resume.
            let sid = room.localParticipant.sid
            try await room.startReconnect(reason: .debug)

            #expect(room.connectionState == .connected)
            #expect(room.localParticipant.sid == sid, "the resume failed and the room rejoined from scratch")
            let resumedPublisher = try #require(room._state.transport?.publisher)
            #expect(resumedPublisher === publisher, "a resume keeps the publisher connection")
            #expect(await Self.waitForStable(resumedPublisher), "the restart offer was never answered")

            try await Self.expectBothDecode(from: room, at: watcherRoom, identity: identity)

            // Still the resumed session: no further reconnect happened during the waits.
            #expect(room.localParticipant.sid == sid, "the room rejoined from scratch after the resume")
            #expect(room._state.transport?.publisher === publisher, "the publisher connection was replaced after the resume")
        }
    }
}
