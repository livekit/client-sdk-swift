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
/// the transport is still in `have-local-offer`. The restart offer must not assume the last
/// answer it holds fits the offer it is waiting on, and must keep the MIDs that offer assigned,
/// whether or not the server applied it.
@Suite(.tags(.networking)) struct IceRestartWithPendingOfferTests {
    private actor SentOffers {
        private(set) var all: [(offer: LKRTCSessionDescription, offerId: UInt32)] = []
        var last: (offer: LKRTCSessionDescription, offerId: UInt32)? { all.last }
        func append(_ offer: LKRTCSessionDescription, _ offerId: UInt32) { all.append((offer, offerId)) }
    }

    private static func mediaSections(_ sdp: String) -> Int {
        sdp.components(separatedBy: .newlines).count(where: { $0.hasPrefix("m=") })
    }

    private static func mids(_ sdp: String) -> [String] {
        sdp.components(separatedBy: .newlines).filter { $0.hasPrefix("a=mid:") }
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
                #expect(Self.mids(restart.offer.sdp) == Self.mids(lost.offer.sdp),
                        "The restart offer must keep the MIDs the lost offer assigned")
                #expect(Self.iceUfrag(restart.offer.sdp) != Self.iceUfrag(lost.offer.sdp), "ICE must restart")

                try await Self.answer(restart.offer, offerId: restart.offerId, from: sfu, into: transport)
                #expect(await transport.signalingState == .stable)
            }
        }
    }

    /// The server applied the offer and answered it, and only the answer was lost. The server now
    /// holds the added section under the MID that offer gave it, so the restart offer has to
    /// carry the section under the same MID or the server rejects it.
    @Test(arguments: [false, true])
    func iceRestartAfterTheServerAppliedTheLostOffer(singlePCMode: Bool) async throws {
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

                try await RTC.run { _ = try transport.addTransceiver(ofType: .video, transceiverInit: sendOnly) }
                try await transport.negotiate(force: true)
                let lost = try #require(await sent.last)
                // The server applies the offer and answers; the answer never arrives.
                try await sfu.set(remoteDescription: lost.offer)
                let lostAnswer = try await sfu.createAnswer()
                try await sfu.set(localDescription: lostAnswer)
                #expect(await transport.signalingState == .haveLocalOffer)

                try await transport.createAndSendOffer(iceRestart: true)
                let restart = try #require(await sent.last)
                #expect(restart.offerId > lost.offerId)
                #expect(Self.mids(restart.offer.sdp) == Self.mids(lost.offer.sdp),
                        "The restart offer must keep the MIDs the server already holds")

                try await Self.answer(restart.offer, offerId: restart.offerId, from: sfu, into: transport)
                #expect(await transport.signalingState == .stable)
            }
        }
    }

    private struct Encoding: Sendable {
        let bitrate: Int?
        let framerate: Int?
        let scale: Double?
    }

    /// What a capture resize does to a sender's encodings.
    private static func updateEncodings(of sender: RTCSender) async {
        await RTC.run {
            let parameters = sender.raw.parameters
            for encoding in parameters.encodings {
                encoding.maxBitrateBps = 123_456
                encoding.maxFramerate = 7
                encoding.scaleResolutionDownBy = 2
            }
            sender.raw.parameters = parameters
        }
    }

    private struct SenderSettings: Sendable {
        let degradationPreference: Int?
        let fecMode: LKRTCRtpFecProtectionMode?
        let fecFactor: Double?
        let encodings: [Encoding]
    }

    private static func settings(of sender: RTCSender) async -> SenderSettings {
        await RTC.run {
            let parameters = sender.raw.parameters
            return SenderSettings(degradationPreference: parameters.degradationPreference?.intValue,
                                  fecMode: parameters.fecProtection?.mode,
                                  fecFactor: parameters.fecProtection?.protectionFactor,
                                  encodings: parameters.encodings.map {
                                      Encoding(bitrate: $0.maxBitrateBps?.intValue, framerate: $0.maxFramerate?.intValue,
                                               scale: $0.scaleResolutionDownBy?.doubleValue)
                                  })
        }
    }

    /// Settings a publish puts on a sender before its first offer, and encoding updates made while
    /// that offer waits on its answer (a capture resize recomputes them), must all still be on
    /// the sender once the restart offer is answered.
    @Test(arguments: [false, true])
    func senderSettingsSurviveTheRestart(singlePCMode: Bool) async throws {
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

                // Updated while the offer is unanswered.
                await Self.updateEncodings(of: sender)

                try await transport.createAndSendOffer(iceRestart: true)
                let restart = try #require(await sent.last)
                try await Self.answer(restart.offer, offerId: restart.offerId, from: sfu, into: transport)

                let settings = await Self.settings(of: sender)
                #expect(settings.degradationPreference == LKRTCDegradationPreference.maintainResolution.rawValue)
                #expect(settings.fecMode == .fixed)
                #expect(settings.fecFactor == FECProtection.fixed(.high).toRTCType().protectionFactor)
                #expect(!settings.encodings.isEmpty)
                for encoding in settings.encodings {
                    #expect(encoding.bitrate == 123_456)
                    #expect(encoding.framerate == 7)
                    #expect(encoding.scale == 2)
                }
            }
        }
    }
}
