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

internal import LiveKitWebRTC
import Foundation

extension E2EEManager {
    // Cryptors for tracks that already exist, used by setup() when E2EE starts after tracks were
    // published or subscribed. Installing replaces what the sender or receiver has, so the track's
    // frame metadata transformer is installed again with the cryptor.

    func addRtpSender(publication: LocalTrackPublication, participantIdentity: Participant.Identity) async {
        guard publication.encryptionType != .none else {
            log("encryptionType is .none, skipping creating frame cryptor...", .warning)
            return
        }

        guard let track = publication.track, let sender = track._state.rtpSender else {
            log("sender is nil, skipping creating frame cryptor...", .warning)
            return
        }

        // The raw sender is `@RTC`-confined and `LKRTCFrameCryptor` is not `Sendable`, so build
        // and install it entirely on the RTC executor.
        await RTC.run {
            let frameCryptor = LKRTCFrameCryptor(uninstalledWithFactory: RTC.peerConnectionFactory,
                                                 rtpSender: sender.raw,
                                                 participantId: participantIdentity.stringValue,
                                                 algorithm: .aesGcm,
                                                 keyProvider: keyProvider.rtcKeyProvider)
            install(frameCryptor: frameCryptor, for: publication, participantIdentity: participantIdentity)
            let metadata = (track as? LocalVideoTrack)?.frameMetadataTransformer.read { $0 }
            FrameTransformerInstaller.install(on: sender.raw, cryptor: frameCryptor, metadata: metadata)
        }
    }

    func addRtpReceiver(publication: RemoteTrackPublication, participantIdentity: Participant.Identity) async {
        guard publication.encryptionType != .none else {
            log("encryptionType is .none, skipping creating frame cryptor...", .warning)
            return
        }

        guard let track = publication.track, let receiver = track._state.rtpReceiver else {
            log("receiver is nil, skipping creating frame cryptor...", .warning)
            return
        }

        // The raw receiver is `@RTC`-confined and `LKRTCFrameCryptor` is not `Sendable`, so build
        // and install it entirely on the RTC executor.
        await RTC.run {
            let frameCryptor = makeCryptor(rtpReceiver: receiver.raw, publication: publication, participantIdentity: participantIdentity)
            let metadata = (track as? RemoteVideoTrack)?.frameMetadataTransformer.read { $0 }
            FrameTransformerInstaller.install(on: receiver.raw, cryptor: frameCryptor, metadata: metadata)
        }
    }
}
