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

/// Installs what a sender or receiver needs in one call: a frame cryptor, a frame metadata
/// transformer, or both as a chain. Installing both at once leaves no window where frames pass
/// through only one, which under E2EE would put unencrypted frames on the wire. A second install
/// replaces the first, so each sender or receiver should get one.
@RTC enum FrameTransformerInstaller: Loggable {
    /// Encrypts, then adds the trailer, which stays outside the encrypted payload.
    static func install(on sender: LKRTCRtpSender,
                        cryptor: LKRTCFrameCryptor?,
                        metadata: LKRTCFrameMetadataTransformer?)
    {
        guard let transformer = chain(cryptor, metadata) else { return }
        if !sender.setFrameTransformer(transformer) { reportFailure() }
    }

    /// Strips the trailer, then decrypts.
    static func install(on receiver: LKRTCRtpReceiver,
                        cryptor: LKRTCFrameCryptor?,
                        metadata: LKRTCFrameMetadataTransformer?)
    {
        guard let transformer = chain(metadata, cryptor) else { return }
        if !receiver.setFrameTransformer(transformer) { reportFailure() }
    }

    private static func chain(_ first: (any LKRTCFrameTransformer)?,
                              _ second: (any LKRTCFrameTransformer)?) -> (any LKRTCFrameTransformer)?
    {
        guard let first else { return second }
        guard let second else { return first }
        guard let chain = LKRTCFrameTransformerChain(first: first, second: second) else {
            reportFailure()
            return nil
        }
        return chain
    }

    /// Unreachable while every stage is one of the framework's own types. If it ever happens under
    /// E2EE, frames go out unencrypted, so it must not pass silently.
    private static func reportFailure() {
        log("Failed to install frame transformers", .error)
        assertionFailure("Failed to install frame transformers")
    }
}
