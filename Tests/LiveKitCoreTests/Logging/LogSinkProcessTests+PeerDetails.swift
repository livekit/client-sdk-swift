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
@preconcurrency import LiveKitWebRTC
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

extension LogSinkProcessTests {
    /// Each retry reports its private SID list locally. The terminal catch sees the same error.
    @Test func missingPublicationKeepsItsListInTheApp() async throws {
        try await TestEnvironment.withRoom { room in
            let missing = "TR_missing_\(UUID().uuidString)"
            let existing = "TR_existing_\(UUID().uuidString)"
            let info = Livekit_ParticipantInfo.with {
                $0.identity = "fixture"
                $0.sid = "PA_fixture"
                $0.tracks = [Livekit_TrackInfo.with { $0.sid = existing; $0.type = .video }]
            }
            let participant = RemoteParticipant(info: info, room: room, connectionState: .connected)
            room._state.mutate { $0.remoteParticipants[Participant.Identity(from: info.identity)] = participant }
            let window = Window()
            try await withLiveTransport { transport in
                let (track, receiver) = try await RTC.run {
                    let receiver = try transport.addTransceiver(ofType: .video, transceiverInit: LKRTCRtpTransceiverInit()).receiver
                    return try (RTCMediaTrack(#require(receiver.track)), RTCReceiver(receiver))
                }
                await room.engine(room, didAddTrack: track, rtpReceiver: receiver, streamId: "\(info.sid)|\(missing)")
            }
            let prefix = "track publication not found; retrying"
            let app = try await window.app(prefix, count: 3)
            #expect(app.count == 3 && app.allSatisfy { $0.level == .error && $0.message.contains(missing) && $0.message.contains(existing) })
            #expect(try await window.app("addSubscribedMediaTrack failed", count: 0).isEmpty)
            let trace = try #require(room.telemetryScope?.traceId())
            let logs = try await window.exported([prefix], count: 3)
            #expect(logs.filter { $0.body == prefix && $0.severity == 17 }.map(\.traceId) == Array(repeating: trace, count: 3))
            #expect(!logs.contains { $0.body?.contains("addSubscribedMediaTrack failed") == true })
            let wire = try window.raw()
            #expect(!wire.contains(missing) && !wire.contains(existing))
        }
    }

    /// The app can identify a mismatched response while the collector receives only the reason.
    @Test func wrongRpcSenderDetailsStayInTheApp() async throws {
        try await TestEnvironment.withRoom { room in
            let destination = Participant.Identity(from: "expected-\(UUID().uuidString)")
            let imposter = Participant.Identity(from: "actual-\(UUID().uuidString)")
            room.publisherDataChannel = MockDataChannelPair { _ in }
            let request = StateSync<String?>(nil)
            await room.rpcClient.setAfterPublish { [weak room] id in
                guard let room else { return }
                request.mutate { $0 = id }
                await room.rpcClient.handleIncomingAck(requestId: id)
                let reader = StubTextStreamReader(topic: RpcStreamTopic.response, attributes: [RpcStreamAttribute.requestId: id], result: .success(""))
                await room.rpcClient.handleIncomingResponseStream(reader: reader, senderIdentity: imposter)
                await room.rpcClient.handleIncomingResponse(requestId: id, payload: "legitimate", error: nil)
            }
            let window = Window()
            let result = try await room.localParticipant.performRpc(destinationIdentity: destination, method: "test", payload: "")
            #expect(result == "legitimate")
            let id = try #require(request.copy())
            let app = try await window.app("[Rpc] Response stream for \(id)")
            #expect(app.count == 1 && app[0].level == .error && app[0].message.contains("expected \(destination), got \(imposter)"))
            let safe = "ignoring RPC response stream from an unexpected sender"
            let trace = try #require(room.telemetryScope?.traceId())
            #expect(try await window.exported([safe]).filter { $0.body == safe && $0.severity == 17 }.map(\.traceId) == [trace])
            let wire = try window.raw()
            #expect(![id, destination.stringValue, imposter.stringValue].contains(where: wire.contains))
        }
    }
}
