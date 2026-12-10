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
import LiveKitWebRTC
import Testing

/// A resume restarts ICE with an offer. If the previous offer's answer was lost with the link,
/// the transport is still in `have-local-offer` and must get back to `stable` before it can offer
/// again, without assuming the last answer it holds fits the offer it is waiting on.
@Suite(.tags(.networking)) struct IceRestartWithPendingOfferTests {
    private actor SentOffers {
        private(set) var all: [(offer: LKRTCSessionDescription, offerId: UInt32)] = []
        var last: (offer: LKRTCSessionDescription, offerId: UInt32)? { all.last }
        func append(_ offer: LKRTCSessionDescription, _ offerId: UInt32) { all.append((offer, offerId)) }
    }

    private static func mediaSections(_ sdp: String) -> Int {
        sdp.components(separatedBy: .newlines).count(where: { $0.hasPrefix("m=") })
    }

    private static func iceUfrag(_ sdp: String) -> String? {
        sdp.components(separatedBy: .newlines).first { $0.hasPrefix("a=ice-ufrag:") }
    }

    /// Answers `offer` from `sfu`, a peer connection that stands in for the server for the whole test.
    private static func answer(_ offer: LKRTCSessionDescription, offerId: UInt32,
                               from sfu: Transport, into transport: Transport) async throws
    {
        try await sfu.set(remoteDescription: offer)
        let answer = try await sfu.createAnswer()
        try await sfu.set(localDescription: answer)
        try await transport.set(remoteDescription: answer, offerId: offerId)
    }

    /// The offer waiting on the lost answer added a section (a publish), so the answer the transport
    /// holds has fewer sections than that offer. Re-applying it is rejected by WebRTC ("The order of
    /// m-lines in answer doesn't match order in offer"), which fails every resume attempt.
    @Test(arguments: [false, true])
    func iceRestartReplacesAnOfferWhoseAnswerWasLost(singlePCMode: Bool) async throws {
        try await withLiveTransport(singlePCMode: singlePCMode) { transport in
            try await withLiveTransport(target: .subscriber, primary: false) { sfu in
                let sent = SentOffers()
                await transport.set { offer, offerId in await sent.append(offer, offerId) }

                let sendOnly = LKRTCRtpTransceiverInit()
                sendOnly.direction = .sendOnly

                try await RTC.run { _ = try transport.addTransceiver(ofType: .audio, transceiverInit: sendOnly) }
                try await transport.negotiate(force: true)
                let first = try #require(await sent.last)
                try await Self.answer(first.offer, offerId: first.offerId, from: sfu, into: transport)
                #expect(await transport.signalingState == .stable)

                // A publish adds a section; its offer goes out and the answer never comes back.
                try await RTC.run { _ = try transport.addTransceiver(ofType: .video, transceiverInit: sendOnly) }
                try await transport.negotiate(force: true)
                let lost = try #require(await sent.last)
                #expect(await transport.signalingState == .haveLocalOffer)
                #expect(Self.mediaSections(lost.offer.sdp) > Self.mediaSections(first.offer.sdp))

                // The resume.
                try await transport.createAndSendOffer(iceRestart: true)

                let restart = try #require(await sent.last)
                #expect(await sent.all.count == 3, "The ICE restart must send an offer")
                #expect(restart.offerId > lost.offerId)
                #expect(Self.mediaSections(restart.offer.sdp) == Self.mediaSections(lost.offer.sdp),
                        "The restart offer must keep the section the lost offer added")
                #expect(Self.iceUfrag(restart.offer.sdp) != Self.iceUfrag(lost.offer.sdp), "ICE must restart")

                try await Self.answer(restart.offer, offerId: restart.offerId, from: sfu, into: transport)
                #expect(await transport.signalingState == .stable)
            }
        }
    }

    /// Rolling back discards the send channel of a sender the lost offer added. The settings a
    /// publish puts on that sender before its first offer must reach the channel the restart
    /// offer creates.
    @Test(arguments: [false, true])
    func senderSettingsSurviveTheRollback(singlePCMode: Bool) async throws {
        try await withLiveTransport(singlePCMode: singlePCMode) { transport in
            try await withLiveTransport(target: .subscriber, primary: false) { sfu in
                let sent = SentOffers()
                await transport.set { offer, offerId in await sent.append(offer, offerId) }

                let sendOnly = LKRTCRtpTransceiverInit()
                sendOnly.direction = .sendOnly

                try await RTC.run { _ = try transport.addTransceiver(ofType: .audio, transceiverInit: sendOnly) }
                try await transport.negotiate(force: true)
                let first = try #require(await sent.last)
                try await Self.answer(first.offer, offerId: first.offerId, from: sfu, into: transport)

                let sender = try await RTC.run {
                    let factory = RTC.peerConnectionFactory
                    let track = factory.videoTrack(with: factory.videoSource(forScreenCast: false), trackId: "video")
                    let transceiver = try transport.addTransceiver(with: track, transceiverInit: sendOnly)
                    transceiver.sender.set(degradationPreference: .maintainResolution, fecProtection: .fixed(.high))
                    return RTCSender(transceiver.sender)
                }
                try await transport.negotiate(force: true)
                try await transport.createAndSendOffer(iceRestart: true)
                let restart = try #require(await sent.last)
                try await Self.answer(restart.offer, offerId: restart.offerId, from: sfu, into: transport)

                let (degradationPreference, fecMode) = await RTC.run {
                    let parameters = sender.raw.parameters
                    return (parameters.degradationPreference?.intValue, parameters.fecProtection?.mode)
                }
                #expect(degradationPreference == LKRTCDegradationPreference.maintainResolution.rawValue)
                #expect(fecMode == .fixed)
            }
        }
    }
}
