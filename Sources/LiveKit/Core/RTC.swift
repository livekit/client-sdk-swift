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

private final class DefaultVideoEncoderFactory: LKRTCDefaultVideoEncoderFactory, @unchecked Sendable {}

private final class DefaultVideoDecoderFactory: LKRTCDefaultVideoDecoderFactory, @unchecked Sendable {}

private final class VideoEncoderFactorySimulcast: LKRTCVideoEncoderFactorySimulcast, @unchecked Sendable {}

/// Advertises only the custom factory's codecs. The simulcast factory adds VP9 and
/// H265 to its list on its own, and with no built in fallback nothing could encode
/// them, so a session negotiating one would publish no video.
final class ExclusiveVideoEncoderFactory: LKRTCVideoEncoderFactorySimulcast, @unchecked Sendable {
    private let adapter: VideoEncoderFactoryAdapter

    init(adapter: VideoEncoderFactoryAdapter) {
        self.adapter = adapter
        super.init(primary: adapter, fallback: adapter)
    }

    override func supportedCodecs() -> [LKRTCVideoCodecInfo] {
        adapter.supportedCodecs()
    }
}

/// The SDK's WebRTC isolation domain, executed on its own dispatch queue.
///
/// libwebrtc's API objects are proxies: every call, and the release of the last reference, is a
/// `BlockingCall` that waits on WebRTC's signaling or worker thread. Those threads can stall, and
/// Swift Concurrency's cooperative pool does not grow when a thread blocks, so such calls never run
/// on it. Code isolated to `@RTC` runs on a dispatch thread that is allowed to block; async callers
/// hop in with ``run(_:)``.
///
/// The data-channel send path (`sendData`, `readyState`, `LKRTCDataBuffer`) stays `nonisolated` on
/// purpose: it is per-packet and latency-sensitive, and `sendData` blocks only on the network thread.
@globalActor
actor RTC {
    static let shared = RTC()

    // MARK: - Executor plumbing

    fileprivate static let queue: DispatchQueue = {
        let queue = DispatchQueue(label: "LiveKitSDK.webRTC", qos: .default)
        queue.setSpecific(key: queueKey, value: true)
        return queue
    }()

    private static let queueKey = DispatchSpecificKey<Bool>()
    private static let executor = DispatchQueueExecutor(queue: queue)

    static var isOnQueue: Bool {
        DispatchQueue.getSpecific(key: queueKey) == true
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        Self.executor.asUnownedSerialExecutor()
    }

    /// A concurrent queue whose workers may block on WebRTC's teardown threads. Fire-and-forget
    /// proxy releases run here — NOT on the serial ``RTC`` executor: dropping the last reference to
    /// a proxy is a blocking destructor call, and routing the release flood (every track and data
    /// channel deinit) through the single serial executor head-of-lines all other RTC work and can
    /// wedge it. A concurrent queue drains them in parallel and lets libdispatch grow workers when
    /// they block.
    fileprivate static let releaseQueue = DispatchQueue(label: "LiveKitSDK.webRTC.release", attributes: .concurrent)
}

// MARK: - Hop primitive

extension RTC {
    /// Runs `body` on the RTC executor; the calling task suspends instead of blocking a
    /// cooperative-pool thread while the WebRTC calls inside wait on libwebrtc. Nonisolated on
    /// purpose: the hop is the `await` on the `@RTC` closure itself.
    ///
    /// `sending` rather than `@Sendable`: the closure's captures are transferred into the
    /// executor's region, so a non-`Sendable` WebRTC object can be fed to a hop without anyone
    /// having to declare it `Sendable`. The result stays `Sendable`, which is what keeps raw
    /// proxies from being transferred back out.
    static func run<T: Sendable>(_ body: sending @RTC () throws -> T) async rethrows -> T {
        try await body()
    }
}

// MARK: - Isolated members

// Isolated by default — new helpers that touch WebRTC belong here; a caller that forgets to hop
// gets a compile error, not a blocked thread. Statics in a `@RTC`-annotated extension, not
// instance members: the compiler treats instance isolation as a separate domain from `@RTC` in
// both directions (synchronous `@RTC` code cannot call an instance member, and an instance member
// cannot synchronously call an `@RTC` closure), so instance members do not compose.
@RTC extension RTC {
    static func createPeerConnection(_ configuration: LKRTCConfiguration,
                                     constraints: LKRTCMediaConstraints) -> LKRTCPeerConnection?
    {
        peerConnectionFactory.peerConnection(with: configuration,
                                             constraints: constraints,
                                             delegate: nil)
    }
}

// MARK: - Parking

// Nonisolated by design: releases and teardown arrive from `deinit`s and synchronous code that
// cannot hop, and they must not queue behind the serial executor.
extension RTC {
    /// Releases `object` off the cooperative pool. Dropping the last reference to a libwebrtc proxy
    /// runs its destructor on the signaling thread — a blocking call — so holders hand their WebRTC
    /// objects here from `deinit` instead of releasing them in place.
    static func park(_ object: AnyObject) {
        nonisolated(unsafe) let object = object
        releaseQueue.async { _ = object }
    }

    /// Runs teardown work that blocks on a WebRTC thread (a close, a renderer detach) off both the
    /// cooperative pool and the serial executor. Whatever the closure captures is released here
    /// too, when the closure itself is destroyed.
    static func park(_ teardown: @escaping @Sendable () -> Void) {
        releaseQueue.async(execute: teardown)
    }
}

// MARK: - Shared factory state

// Static and nonisolated by design: read by synchronous public APIs (`AudioManager`, the deprecated
// creators), which block their caller by documented contract.
extension RTC {
    struct PeerConnectionFactoryState {
        var isInitialized: Bool = false
        // Set once `encoderFactory` has resolved and captured the custom factory.
        // Kept separate from `isInitialized`, which audio configuration guards read
        // to mean the peer connection factory and its audio module exist.
        var isEncoderFactoryInitialized: Bool = false
        var isDecoderFactoryInitialized: Bool = false
        var customVideoDecoderFactory: (any VideoDecoderFactory)?
        var customVideoDecoderCodecs: [VideoCodecInfo] = []
        var admType: AudioDeviceModuleType = .audioEngine
        var bypassVoiceProcessing: Bool = false
        var customVideoEncoderFactory: (any VideoEncoderFactory)?
        // Snapshot of the factory's supported codecs taken when it was set, so the
        // validated list is the one advertised and enforced.
        var customVideoEncoderCodecs: [VideoCodecInfo] = []
        var customVideoEncoderIsExclusive: Bool = false
        var isFlexFECEnabled: Bool = true
    }

    static let pcFactoryState = StateSync(PeerConnectionFactoryState())

    // global properties are already lazy

    // Must not be forced from inside a `pcFactoryState` read or mutate block, since
    // its initializer mutates that state and `StateSync` is not reentrant.
    static let encoderFactory: LKRTCVideoEncoderFactory & Sendable = {
        // Resolving this captures the custom factory for the life of the process,
        // so it records that itself. Otherwise a set() after this point but before
        // the peer connection factory would succeed and do nothing.
        let (customFactory, customCodecs, isExclusive) = pcFactoryState.mutate {
            $0.isEncoderFactoryInitialized = true
            return ($0.customVideoEncoderFactory, $0.customVideoEncoderCodecs, $0.customVideoEncoderIsExclusive)
        }

        guard let customFactory else {
            let defaultFactory = DefaultVideoEncoderFactory()
            return VideoEncoderFactorySimulcast(primary: defaultFactory,
                                                fallback: defaultFactory)
        }
        let adapter = VideoEncoderFactoryAdapter(factory: customFactory, supportedCodecs: customCodecs)
        guard !isExclusive else { return ExclusiveVideoEncoderFactory(adapter: adapter) }
        // A custom encoder reporting `.fallbackSoftware` falls back to the built in
        // VideoToolbox encoders instead of failing the stream.
        return VideoEncoderFactorySimulcast(primary: adapter, fallback: DefaultVideoEncoderFactory())
    }()

    static let decoderFactory: LKRTCVideoDecoderFactory & Sendable = {
        let (customFactory, customCodecs) = pcFactoryState.mutate {
            $0.isDecoderFactoryInitialized = true
            return ($0.customVideoDecoderFactory, $0.customVideoDecoderCodecs)
        }
        let defaultFactory = DefaultVideoDecoderFactory()
        guard let customFactory else { return defaultFactory }
        return VideoDecoderFactoryAdapter(factory: customFactory,
                                          supportedCodecs: customCodecs,
                                          fallback: defaultFactory)
    }()

    static let audioProcessingModule: LKRTCDefaultAudioProcessingModule = .init()

    static let videoSenderCapabilities = peerConnectionFactory.rtpSenderCapabilities(forKind: kLKRTCMediaStreamTrackKindVideo)
    static let videoReceiverCapabilities = peerConnectionFactory.rtpReceiverCapabilities(forKind: kLKRTCMediaStreamTrackKindVideo)
    static let audioSenderCapabilities = peerConnectionFactory.rtpSenderCapabilities(forKind: kLKRTCMediaStreamTrackKindAudio)

    static let peerConnectionFactory: LKRTCPeerConnectionFactory = {
        // Update pc init lock
        let (admType, bypassVoiceProcessing, isFlexFECEnabled) = pcFactoryState.mutate {
            $0.isInitialized = true
            return ($0.admType, $0.bypassVoiceProcessing, $0.isFlexFECEnabled)
        }

        Room.log("Initializing SSL...")

        LKRTCInitializeSSL()

        // WARP SPED (DTLS in STUN); SNAP is on `LKRTCConfiguration.liveKitDefault()`.
        // Both engage only when the server negotiates them.
        var fieldTrials = "\(kLKRTCFieldTrialIceHandshakeDtlsKey)/\(kLKRTCFieldTrialEnabledValue)/"
        if isFlexFECEnabled {
            fieldTrials += "\(kLKRTCFieldTrialFlexFec03AdvertisedKey)/\(kLKRTCFieldTrialEnabledValue)/"
            fieldTrials += "\(kLKRTCFieldTrialFlexFec03Key)/\(kLKRTCFieldTrialEnabledValue)/"
        }
        LKRTCPeerConnectionFactory.configureFieldTrials(fieldTrials)

        Room.log("Initializing PeerConnectionFactory...")

        return LKRTCPeerConnectionFactory(audioDeviceModuleType: admType.toRTCType(),
                                          bypassVoiceProcessing: bypassVoiceProcessing,
                                          encoderFactory: encoderFactory,
                                          decoderFactory: decoderFactory,
                                          audioProcessingModule: audioProcessingModule)
    }()

    // forbid direct access

    static var audioDeviceModule: LKRTCAudioDeviceModule {
        peerConnectionFactory.audioDeviceModule
    }

    // Marshalled to the worker thread inside webrtc-sdk, safe to call directly.
    static func audioProcessingState() -> LKRTCAudioProcessingState {
        peerConnectionFactory.audioProcessingState
    }

    /// Runs `body` on the RTC executor from synchronous code, blocking the caller until it
    /// completes. The opt-in hop for public synchronous APIs that block their caller by documented
    /// contract — the deprecated creators below, and the facades' `blocking(_:)`. Async code uses
    /// ``run(_:)``; every use of this is a blocking public API and should read like one.
    static func blocking<T>(_ body: () throws -> T) rethrows -> T {
        if isOnQueue { return try body() }
        return try queue.sync(execute: body)
    }

    // MARK: - Factory (blocking; serves the deprecated synchronous creators only)

    // Each helper is a signaling-thread BlockingCall. Its only remaining callers are the
    // deprecated synchronous `create*Track` creators, which block their caller by documented
    // contract; the async creators run the same bodies via ``run(_:)``. Delete these together
    // with the deprecated creators.

    static func createVideoSource(forScreenShare: Bool) -> LKRTCVideoSource {
        blocking { peerConnectionFactory.videoSource(forScreenCast: forScreenShare) }
    }

    static func createVideoTrack(source: LKRTCVideoSource) -> LKRTCVideoTrack {
        blocking { peerConnectionFactory.videoTrack(with: source, trackId: UUID().uuidString) }
    }

    static func createAudioSource(_ constraints: LKRTCMediaConstraints?) -> LKRTCAudioSource {
        blocking { peerConnectionFactory.audioSource(with: constraints) }
    }

    static func createAudioTrack(source: LKRTCAudioSource) -> LKRTCAudioTrack {
        blocking { peerConnectionFactory.audioTrack(with: source, trackId: UUID().uuidString) }
    }

    // MARK: - Value objects

    // Plain Objective-C objects with no libwebrtc proxy behind them: nothing to wait on, so they
    // are built directly wherever they are needed.

    static func createDataChannelConfiguration(ordered: Bool = true,
                                               maxRetransmits: Int32 = -1) -> LKRTCDataChannelConfiguration
    {
        let result = LKRTCDataChannelConfiguration()
        result.isOrdered = ordered
        result.maxRetransmits = maxRetransmits
        return result
    }

    static func createDataBuffer(data: Data) -> LKRTCDataBuffer {
        LKRTCDataBuffer(data: data, isBinary: true)
    }

    static func createIceCandidate(fromJsonString: String) throws -> LKRTCIceCandidate {
        try LKRTCIceCandidate(fromJsonString: fromJsonString)
    }

    static func createSessionDescription(type: LKRTCSdpType, sdp: String) -> LKRTCSessionDescription {
        LKRTCSessionDescription(type: type, sdp: sdp)
    }

    static func createVideoCapturer() -> LKRTCVideoCapturer {
        LKRTCVideoCapturer()
    }

    static func createRtpEncodingParameters(rid: String? = nil,
                                            encoding: MediaEncoding? = nil,
                                            scaleDownBy: Double? = nil,
                                            active: Bool = true,
                                            scalabilityMode: ScalabilityMode? = nil) -> LKRTCRtpEncodingParameters
    {
        let result = LKRTCRtpEncodingParameters()

        result.isActive = active
        result.rid = rid

        if let scaleDownBy {
            result.scaleResolutionDownBy = NSNumber(value: scaleDownBy)
        }

        if let encoding {
            result.maxBitrateBps = NSNumber(value: encoding.maxBitrate)

            // VideoEncoding specific
            if let videoEncoding = encoding as? VideoEncoding {
                result.maxFramerate = NSNumber(value: videoEncoding.maxFps)
            }
        }

        if let scalabilityMode {
            result.scalabilityMode = scalabilityMode.rawStringValue
        }

        if let bitratePriority = encoding?.bitratePriority {
            result.bitratePriority = bitratePriority.toBitratePriority()
        }

        if let networkPriority = encoding?.networkPriority {
            result.networkPriority = networkPriority.toRTCPriority()
        }

        return result
    }
}

@available(*, deprecated, message: "The SDK isolates its WebRTC calls to the RTC executor; this queue is no longer part of its public contract.")
public extension DispatchQueue {
    static let liveKitWebRTC: DispatchQueue = RTC.queue
}
