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

/// Repeated unsubscribe/resubscribe of one track in single peer connection mode.
@Suite(.tags(.e2e), TestLimits.e2e)
struct ResubscribeCycleTests {
    private struct NoFrameDecoded: Error, CustomStringConvertible {
        let label: String
        var description: String { "\(label): no frame decoded on the publication's current track" }
    }

    private static let cycles = 10
    private static let dimensions: Dimensions = .h720_169

    /// Keeps the SFU alternating between two receive sections. A longer interval lets it
    /// settle on one section, so the interval must stay fixed.
    private static let unsubscribeInterval: TimeInterval = 0.2

    /// One m-section's kind and the direction the server answered for it.
    private struct Section {
        let kind: String
        let direction: String
    }

    private static func sections(_ sdp: String) -> [Section] {
        var out: [Section] = []
        var kind: String?
        var direction = "?"
        for raw in sdp.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("m=") {
                if let kind { out.append(Section(kind: kind, direction: direction)) }
                kind = String(line.dropFirst(2).prefix(while: { $0 != " " }))
                direction = "?"
            } else if ["a=inactive", "a=sendonly", "a=recvonly", "a=sendrecv"].contains(line) {
                direction = String(line.dropFirst(2))
            }
        }
        if let kind { out.append(Section(kind: kind, direction: direction)) }
        return out
    }

    private static func describe(_ sdp: String?) -> String {
        sdp.map { sections($0).map { "\($0.kind):\($0.direction)" }.joined(separator: ",") } ?? "-"
    }

    /// Which m-section index is carrying the track, or `nil` if none is.
    private static func sendingVideoIndex(_ sdp: String?) -> Int? {
        guard let sdp else { return nil }
        return sections(sdp).firstIndex { $0.kind == "video" && $0.direction == "sendonly" }
    }

    /// Requires the SFU to move the track between sections to exercise section reuse.
    private static func assertAlternatingRegime(_ indices: [Int?], observed: [String]) {
        let distinct = Set(indices.compactMap(\.self))
        guard distinct.count < 2 else { return }
        Issue.record("""
        the SFU never moved the track between sections, so the reused-section regime was not \
        exercised and a stale-mid regression could not have been caught. Sections carrying the \
        track, per cycle: \(indices.map { $0.map(String.init) ?? "none" }.joined(separator: ","))
        \(observed.joined(separator: "\n"))
        """)
    }

    /// Follows whatever track a publication currently holds, with a fresh counter per attachment.
    private final class FrameFollower {
        private let publication: RemoteTrackPublication
        private let room: Room
        // Retain the track so a replacement cannot reuse its address during identity checks.
        private var attached: VideoTrack?
        private var counter: FrameCounter?

        init(publication: RemoteTrackPublication, room: Room) {
            self.publication = publication
            self.room = room
        }

        private func detach() {
            if let attached, let counter { attached.remove(videoRenderer: counter) }
            attached = nil
            counter = nil
        }

        private func diagnostics() async -> String {
            let sdp = await room._state.transport?.publisher.remoteDescription?.sdp
            return "sameObject=\(attached === (publication.track as? VideoTrack))"
                + " trackAttached=\(publication.track != nil)"
                + " answered=[\(ResubscribeCycleTests.describe(sdp))]"
        }

        /// Returns once a frame has been decoded on the publication's current track, after this
        /// call began. Detaches first so nothing observed earlier can satisfy it.
        func awaitFrame(_ label: String, timeout: TimeInterval = 25) async throws {
            detach()
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let track = publication.track as? VideoTrack {
                    if attached !== track {
                        detach()
                        // A late frame from the previous attachment must not satisfy this wait.
                        let fresh = FrameCounter()
                        track.add(videoRenderer: fresh)
                        attached = track
                        counter = fresh
                    }
                    if counter?.sawFrame == true { return }
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            await Issue.record("\(label): no frame decoded within \(Int(timeout))s — \(diagnostics())")
            throw NoFrameDecoded(label: label)
        }
    }

    /// Disables adaptive stream so renderer visibility cannot affect subscription delivery.
    private final class FrameCounter: VideoRenderer, @unchecked Sendable {
        private let seen = StateSync(false)
        var sawFrame: Bool { seen.copy() }
        var isAdaptiveStreamEnabled: Bool { false }
        var adaptiveStreamSize: CGSize { .init(width: 1920, height: 1080) }
        func set(size _: CGSize) {}
        func render(frame _: LiveKit.VideoFrame) { seen.mutate { $0 = true } }
    }

    /// Publishes a continuously fed video track and returns the publication the subscriber sees.
    private static func publishAndLocate(from publisher: Room,
                                         to subscriber: Room) async throws -> (RemoteTrackPublication, AnyTaskCancellable)
    {
        let track = await LocalVideoTrack.createBufferTrack(options: BufferCaptureOptions(dimensions: dimensions))
        let capturer = try #require(track.capturer as? BufferCapturer)
        let feeder = capturer.startFeedingFrames(dimensions: dimensions).cancellable()
        try await publisher.localParticipant.publish(videoTrack: track)

        try await poll(timeout: 20, for: "subscriber sees the remote video publication") {
            subscriber.remoteParticipants.values
                .flatMap(\.videoTracks)
                .contains { $0 is RemoteTrackPublication }
        }
        let publication = try #require(subscriber.remoteParticipants.values
            .flatMap(\.videoTracks)
            .compactMap { $0 as? RemoteTrackPublication }
            .first)
        return (publication, feeder)
    }

    @Test func framesResumeOnEveryResubscribe() async throws {
        try await TestEnvironment.withRooms([
            RoomTestingOptions(singlePeerConnection: true, canPublish: true),
            RoomTestingOptions(singlePeerConnection: true, canSubscribe: true),
        ]) { rooms in
            let subscriber = rooms[1]
            let (publication, feeder) = try await Self.publishAndLocate(from: rooms[0], to: subscriber)
            defer { feeder.cancel() }

            let frames = FrameFollower(publication: publication, room: subscriber)
            try await frames.awaitFrame("initial subscription")

            var observed: [String] = []
            var carryingSection: [Int?] = []

            for cycle in 1 ... Self.cycles {
                try await publication.set(subscribed: false)

                // Keep the gap independent of track detachment to preserve the SFU section strategy.
                let unsubDeadline = Date().addingTimeInterval(Self.unsubscribeInterval)
                var detached = false
                while Date() < unsubDeadline {
                    if publication.track == nil { detached = true }
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
                let whileUnsubscribed = await subscriber._state.transport?.publisher.remoteDescription?.sdp

                try await publication.set(subscribed: true)
                try await frames.awaitFrame("cycle \(cycle)")

                let resubscribed = await subscriber._state.transport?.publisher.remoteDescription?.sdp
                carryingSection.append(Self.sendingVideoIndex(resubscribed))
                observed.append("cycle \(cycle): detached=\(detached)"
                    + " unsubbed=[\(Self.describe(whileUnsubscribed))]"
                    + " resubbed=[\(Self.describe(resubscribed))]")
            }

            Self.assertAlternatingRegime(carryingSection, observed: observed)
        }
    }
}
