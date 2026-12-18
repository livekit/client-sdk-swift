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

/// A closed transport must refuse new transceivers instead of handing them to its closed
/// peer connection.
@Suite(.tags(.media))
struct TransportCloseTests {
    @Test(arguments: [false, true])
    func localDescriptionCompletingAfterCloseIsNotSignaled(closeBeforeCompletion: Bool) async throws {
        let applied = AsyncCompleter<Void>(label: "Local description applied", defaultTimeout: 5)
        let completion = StateSync<CheckedContinuation<Void, Never>?>(nil)
        let offers = StateSync(0)
        let transport = try await Transport(config: .liveKitDefault(),
                                            target: .publisher,
                                            primary: true,
                                            singlePCMode: true,
                                            delegate: StubTransportDelegate(),
                                            setLocalDescription: { pc, sd in
                                                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                                                    pc.setLocalDescription(sd) { @Sendable error in
                                                        if let error {
                                                            continuation.resume(throwing: error)
                                                        } else {
                                                            continuation.resume()
                                                        }
                                                    }
                                                }
                                                // Model a successful native callback delivered after close. This
                                                // continuation deliberately ignores task cancellation, like the bridge.
                                                await withCheckedContinuation { continuation in
                                                    completion.mutate { $0 = continuation }
                                                    applied.resume(returning: ())
                                                }
                                            })
        await transport.set { _, _ in offers.mutate { $0 += 1 } }
        try await RTC.run {
            let config = LKRTCRtpTransceiverInit()
            config.direction = .recvOnly
            _ = try transport.addTransceiver(ofType: .audio, transceiverInit: config)
        }

        async let negotiation: Void = transport.createAndSendOffer()
        do {
            try await applied.wait()
        } catch {
            completion.mutate { continuation in
                let pending = continuation
                continuation = nil
                return pending
            }?.resume()
            await transport.close()
            throw error
        }
        if closeBeforeCompletion { await transport.close() }
        completion.mutate { continuation in
            let pending = continuation
            continuation = nil
            return pending
        }?.resume()
        try await negotiation
        #expect(offers.copy() == (closeBeforeCompletion ? 0 : 1))
        if !closeBeforeCompletion { await transport.close() }
    }

    @Test func negotiateAfterCloseDoesNotCreateAnOffer() async throws {
        try await withLiveTransport(singlePCMode: true) { transport in
            await transport.set { _, _ in Issue.record("Signaled an offer after close") }
            await transport.close()
            try await transport.createAndSendOffer()
        }
    }

    private final class StubTransportDelegate: TransportDelegate {
        func transport(_: Transport, didUpdateState _: LKRTCPeerConnectionState) {}
        func transport(_: Transport, didGenerateIceCandidate _: IceCandidate) {}
        func transport(_: Transport, didOpenDataChannel _: LKRTCDataChannel) {}
        func transport(_: Transport, didAddTrack _: RTCMediaTrack, rtpReceiver _: RTCReceiver, streamIds _: [String]) {}
        func transport(_: Transport, didRemoveTrackWithId _: String) {}
        func transportShouldNegotiate(_: Transport) {}
    }

    @Test(arguments: [LKRTCRtpMediaType.audio, .video])
    func addTransceiverAfterCloseThrows(mediaType: LKRTCRtpMediaType) async throws {
        let transport = try await Transport(config: .liveKitDefault(),
                                            target: .publisher,
                                            primary: true,
                                            delegate: StubTransportDelegate())
        await transport.close()

        let trackError = await #expect(throws: LiveKitError.self) {
            try await RTC.run {
                let factory = RTC.peerConnectionFactory
                let track: LKRTCMediaStreamTrack = mediaType == .audio
                    ? factory.audioTrack(with: factory.audioSource(with: nil), trackId: "audio")
                    : factory.videoTrack(with: factory.videoSource(forScreenCast: false), trackId: "video")
                _ = try transport.addTransceiver(with: track, transceiverInit: LKRTCRtpTransceiverInit())
            }
        }
        #expect(trackError?.type == .invalidState)

        let typeError = await #expect(throws: LiveKitError.self) {
            try await RTC.run { _ = try transport.addTransceiver(ofType: mediaType, transceiverInit: LKRTCRtpTransceiverInit()) }
        }
        #expect(typeError?.type == .invalidState)
    }
}
