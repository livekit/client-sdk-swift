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

/// Repeated unsubscribe/resubscribe of one track in single peer connection mode.
///
/// The SFU reuses its receive sections instead of allocating one per subscription, which is the
/// shape of CLT-3632: rust-sdks caches the `(mid, stream_id)` pairs it has dispatched and skips a
/// reused section after a few cycles, so `TrackSubscribed` never arrives again.
///
/// Three things this test has to get right. Each of them, when wrong, produced a confident-looking
/// but false answer about whether the SDK was broken.
///
/// 1. **Assert on a decoded frame, not on `publication.track != nil`.** A non-nil track only means
///    an object is attached. Any change that leaves the previous track in place satisfies a nil
///    check while no media flows at all.
///
/// 2. **Measure frames per attachment.** The renderer has to follow track replacements, held by a
///    strong reference compared with `===`: the publication frees its old track on each
///    unsubscribe and the replacement is routinely allocated at the freed address, so an
///    `ObjectIdentifier` comparison reports "already attached" for a track the renderer never saw.
///    A single counter reset at the start of a wait is not enough either — a late frame from the
///    track still attached at that moment can satisfy the wait for its successor. Each attachment
///    therefore gets its own counter, so "a frame arrived" can only mean "on this track, after
///    this wait began".
///
/// 3. **Keep frames coming for the whole run, and hold the interval fixed.** The interval is not a
///    free parameter: it changes what the *server* does. Resubscribing quickly keeps the SFU
///    alternating between two receive sections; leaving a gap lets it settle on reusing one. Only
///    the alternating regime exposes a client that resolves a section by a stale `mid`, which is
///    why ``assertAlternatingRegime(_:)`` fails the test if the run never got there instead of
///    passing on the easy path.
@Suite(.serialized, .tags(.e2e), TestLimits.e2e)
struct ResubscribeCycleTests {
    private struct NoFrameDecoded: Error, CustomStringConvertible {
        let label: String
        var description: String { "\(label): no frame decoded on the publication's current track" }
    }

    private static let cycles = 10
    private static let dimensions: Dimensions = .h720_169

    /// Fast enough to keep the SFU alternating between two receive sections, which is the regime
    /// that discriminates: a client resolving a section by a stale `mid` fails here on the first
    /// cycle, while the same client passes once the server settles on reusing a single section.
    /// Observed against `livekit-server --dev` 1.13.10.
    private static let unsubscribeInterval: TimeInterval = 0.2

    /// One m-section's kind and the direction the server answered for it.
    private struct Section: Equatable {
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

    /// Fails unless the run actually exercised section reuse.
    ///
    /// Without this the test is silently conditional on the server's mood: if the SFU answers every
    /// resubscribe on the same section, the regression this guards against cannot reproduce and the
    /// test passes having proved nothing.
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
        private var attached: VideoTrack?
        private var counter: FrameCounter?

        init(publication: RemoteTrackPublication, room: Room) {
            self.publication = publication
            self.room = room
        }

        private func detach() async {
            if let attached, let counter { await attached.remove(videoRenderer: counter) }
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
            await detach()
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let track = publication.track as? VideoTrack {
                    if attached !== track {
                        await detach()
                        let fresh = FrameCounter()
                        await track.add(videoRenderer: fresh)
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

    /// Counts decoded frames and opts out of adaptive stream.
    ///
    /// With adaptive stream on, whether the server keeps sending depends on how the SDK judges
    /// this renderer's visibility — a second mechanism layered over the subscription itself, and
    /// not the one under test.
    private final class FrameCounter: VideoRenderer, @unchecked Sendable {
        private let seen = StateSync(false)
        var sawFrame: Bool { seen.copy() }
        var isAdaptiveStreamEnabled: Bool { false }
        var adaptiveStreamSize: CGSize { .init(width: 1920, height: 1080) }
        func set(size _: CGSize) {}
        func render(frame _: LiveKit.VideoFrame) { seen.mutate { $0 = true } }
    }

    /// Publishes a continuously fed video track and returns the publication the subscriber sees.
    ///
    /// The frames come from ``BufferCapturer/startFeedingFrames(dimensions:)`` rather than the
    /// sample asset: the asset is played once and runs out after a few hundred frames, which a
    /// multi-cycle test outlives. The feeder is cancelled here if anything after it throws, since
    /// the caller never gets a handle to cancel in that case.
    private static func publishAndLocate(from publisher: Room,
                                         to subscriber: Room) async throws -> (RemoteTrackPublication, Task<Void, Never>)
    {
        let track = await LocalVideoTrack.createBufferTrack(options: BufferCaptureOptions(dimensions: dimensions))
        let capturer = try #require(track.capturer as? BufferCapturer)
        let feeder = capturer.startFeedingFrames(dimensions: dimensions)
        do {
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
        } catch {
            feeder.cancel()
            throw error
        }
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

                // Fixed, and never awaited on a detach: whether the track clears here depends on
                // the SDK build, and making the gap depend on that would change the server's
                // section strategy along with it. See note 3.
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
