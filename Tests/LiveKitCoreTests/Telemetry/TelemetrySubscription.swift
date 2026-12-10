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
import LiveKitFFI
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

extension TelemetryTests {
    private final class SubscriptionObserver: NSObject, RoomDelegate {
        let detaches = StateSync(0)
        let attached = AsyncCompleter<RemoteTrackPublication>(label: "attached track", defaultTimeout: 10)
        func room(_: Room, participant _: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
            attached.resume(returning: publication)
        }

        func room(_: Room, participant _: RemoteParticipant, didUnsubscribeTrack _: RemoteTrackPublication) {
            detaches.mutate { $0 += 1 }
        }
    }

    /// Keep first media outstanding while exercising a real attachment and both sources of detachment.
    func attachedSubscriptionEnds(networkDetach: Bool) async throws -> String {
        let observer = SubscriptionObserver()
        var trace = ""
        try await TestEnvironment.withRooms([RoomTestingOptions(canPublish: true), RoomTestingOptions(delegate: observer, canSubscribe: true)]) { rooms in
            let publisher = rooms[0], subscriber = rooms[1]
            let scope = try #require(subscriber.telemetryScope)
            trace = scope.traceId()
            // Only a stats reading can complete this intent with first media. Drive its end explicitly.
            try #require(subscriber.rtcTelemetry).stop()
            try await publisher.localParticipant.publish(audioTrack: TestAudioTrack())
            let publication = try await observer.attached.wait()
            await subscriber.delegates.notifyAsync { _ in } // includes the instrument's subscribed checkpoint
            try #require(publication.track != nil && scope.statsPollIntervalMs() == 1000)

            if networkDetach {
                await subscriber.engine(subscriber, didRemoveTrackWithId: publication.sid.stringValue)
                await subscriber.delegates.notifyAsync { _ in }
                #expect(publication.isDesired && publication.track == nil && observer.detaches.copy() == 1)
            } else {
                let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
                subscriber.delegates.notify { delegate in
                    guard delegate === observer else { return }
                    held.signal()
                    _ = release.wait(timeout: .now() + 30)
                }
                defer { release.signal() }
                try #require(await Self.signalled(held))
                try await publication.set(subscribed: false)
                #expect(observer.detaches.copy() == 0)
                // Sample after the old callback, before any acknowledgement of the new subscribe.
                let afterCallback = AsyncCompleter<(interval: UInt64, detaches: Int)>(label: "old unsubscribe delivered", defaultTimeout: 10)
                subscriber.delegates.notify { delegate in
                    if delegate === observer {
                        afterCallback.resume(returning: (scope.statsPollIntervalMs(), observer.detaches.copy()))
                    }
                }
                try await publication.set(subscribed: true)
                #expect(publication.isDesired && scope.statsPollIntervalMs() == 1000)
                release.signal()
                let delivered = try await afterCallback.wait()
                #expect(delivered.interval == 1000 && delivered.detaches == 1)
                try await publication.set(subscribed: false)
                await subscriber.delegates.notifyAsync { _ in }
            }
            #expect(scope.statsPollIntervalMs() > 1000)
        }
        return trace
    }

    /// Hold the actual track clear across a second subscribe. Its first media must finish the new span.
    func overlappingSubscription() async throws -> String {
        final class Publication: RemoteTrackPublication, @unchecked Sendable {
            let clearing = AsyncCompleter<Void>(label: "clearing old track", defaultTimeout: 5)
            let release = AsyncCompleter<Void>(label: "complete old clear", defaultTimeout: 5)

            override func set(track: Track?) async -> Track? {
                if track == nil {
                    clearing.resume(returning: ())
                    do { try await release.wait() } catch { Issue.record(error) }
                }
                return await super.set(track: track)
            }
        }
        let room = Room()
        let scope = try #require(room.telemetryScope)
        try #require(room.rtcTelemetry).stop()
        // Queue the signaling writes. No server acknowledgement can reopen a lost intent.
        await room.signalClient._state.mutate { $0.connectionState = .reconnecting }
        let participant = RemoteParticipant(info: .with { $0.sid = "PA_remote"; $0.identity = "remote" },
                                            room: room, connectionState: .connected)
        defer { withExtendedLifetime(participant) {} }
        let publication = Publication(info: .with { $0.sid = "TR_overlap"; $0.type = .audio }, participant: participant)
        _ = await publication.set(track: TestAudioTrack())
        try await publication.set(subscribed: true)

        async let unsubscribe: Void = publication.set(subscribed: false)
        defer { publication.release.resume(returning: ()) }
        try await publication.clearing.wait()
        try await publication.set(subscribed: true)
        publication.release.resume(returning: ())
        try await unsubscribe
        await room.delegates.notifyAsync { _ in }
        #expect(publication.isDesired && publication.track == nil && scope.statsPollIntervalMs() == 1000)
        scope.recordPeerStats(report: [RtcStat(kind: "inbound-rtp", id: "in", members: [
            "kind": .str("audio"), "trackIdentifier": .str("audio"), "bytesReceived": .int(1),
        ])], tracks: ["audio": publication.sid.stringValue], timestampNs: nil)
        #expect(scope.statsPollIntervalMs() > 1000)
        return scope.traceId()
    }

    /// The actual exported spans distinguish a cancelled old wait from the next wait for the same SID.
    func expectSubscriptionSpans(_ otlp: OTLPFile, resubscribe: String, networkDetach: String, overlap: String) throws {
        for (trace, count) in [(resubscribe, 2), (networkDetach, 1)] {
            let intents = otlp.spans.filter { $0.traceId == trace && $0.name == "lk.subscribe" }.sorted { $0.start < $1.start }
            try #require(intents.count == count, "subscribe spans for \(trace): \(intents)")
            #expect(intents[0].events.contains("subscribed"))
            #expect(intents.allSatisfy { $0.attributes["lk.outcome"] == "cancelled" && !$0.events.contains("first_media") })
            if count == 2 { #expect(intents[0].end <= intents[1].start) }
        }
        let overlapping = otlp.spans.filter { $0.traceId == overlap && $0.name == "lk.subscribe" }.sorted { $0.start < $1.start }
        #expect(overlapping.map { $0.attributes["lk.outcome"] } == ["cancelled", "ok"])
        #expect(overlapping.last?.events == ["first_media"])
    }
}
