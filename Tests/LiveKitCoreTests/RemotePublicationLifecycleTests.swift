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

@testable import LiveKit
import LiveKitWebRTC
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

@Suite(.serialized, .tags(.media))
struct RemotePublicationLifecycleTests {
    @Test func retiredPublicationIsNotRestoredByInFlightSubscription() async throws {
        try await withLiveTransport { transport in
            let room = Room()
            let info = Livekit_ParticipantInfo.with {
                $0.identity = "remote"
                $0.sid = "PA_remote"
            }
            let remote = RemoteParticipant(info: info, room: room, connectionState: .connected)
            let trackInfo = Livekit_TrackInfo.with {
                $0.sid = "TR_retired"
                $0.type = .audio
                $0.source = .microphone
            }
            let publication = PausedRemotePublication(info: trackInfo, participant: remote)
            remote.add(publication: publication)
            let receiver = try await RTC.run {
                let config = LKRTCRtpTransceiverInit()
                config.direction = .recvOnly
                return try RTCReceiver(transport.addTransceiver(ofType: .audio, transceiverInit: config).receiver)
            }
            let source = TestAudioTrack()
            let attach = Task {
                try await remote.addSubscribedMediaTrack(mediaTrack: source.mediaTrack,
                                                         rtpReceiver: receiver,
                                                         trackSid: publication.sid)
            }
            defer { publication.release.resume(returning: ()) }
            try await publication.entered.wait()
            try await remote.unpublish(publication: publication)
            #expect(remote.audioTracks.isEmpty)
            publication.release.resume(returning: ())
            try await attach.value

            #expect(remote.audioTracks.isEmpty, "An attachment that outlived unpublish must not restore its publication")
            #expect(publication.track?._state.trackState == .stopped)
        }
    }

    @Test func participantUpdateRetiresPublicationBeforeReturning() {
        let room = Room()
        let trackInfo = Livekit_TrackInfo.with {
            $0.sid = "TR_retired"
            $0.type = .audio
        }
        let info = Livekit_ParticipantInfo.with {
            $0.identity = "remote"
            $0.sid = "PA_remote"
            $0.tracks = [trackInfo]
        }
        let remote = RemoteParticipant(info: info, room: room, connectionState: .connected)
        #expect(remote.audioTracks.count == 1)
        remote.set(info: Livekit_ParticipantInfo.with {
            $0.identity = "remote"
            $0.sid = "PA_remote"
        }, connectionState: .connected)
        #expect(remote.audioTracks.isEmpty)
    }
}

private final class PausedRemotePublication: RemoteTrackPublication, @unchecked Sendable {
    let entered = AsyncCompleter<Void>(label: "Subscription attached", defaultTimeout: 5)
    let release = AsyncCompleter<Void>(label: "Resume subscription", defaultTimeout: 5)

    override func set(track newValue: Track?) async -> Track? {
        let oldValue = await super.set(track: newValue)
        entered.resume(returning: ())
        try? await release.wait()
        return oldValue
    }
}
