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

import AVFAudio
import Foundation
@testable import LiveKit
import LiveKitTestSupport
import Testing

/// Opt-in startup timing for `Room.connect` with the microphone, `withPreConnectAudio` and `Session.start()`.
///
/// `measureStartup` uses only API that exists on `main`, so the same test measures both sides of an
/// A/B. Its capture delay is injected in `engineWillStart`, where a slow audio engine blocks WebRTC's
/// worker thread. `measurePreConnectOrdering` injects the delay before the engine starts instead, as a
/// permission prompt does, and compares the earlier record-then-connect order on the same build.
@Suite(.serialized, .tags(.e2e))
@MainActor
struct RoomStartupLatencyTests {
    struct Sample: Codable {
        let mode: String
        let captureDelayMs: Int
        let repetition: Int
        let earlyPCMs: Double?
        let wsOpenMs: Double?
        let joinMs: Double?
        let connectedMs: Double
        let publishedMs: Double
        let returnedMs: Double
        let firstAudioMs: Double
    }

    nonisolated static let isEnabled = ProcessInfo.processInfo.environment["LIVEKIT_ROOM_STARTUP_BENCHMARK"] == "1"
    nonisolated static let repetitions = Int(ProcessInfo.processInfo.environment["LIVEKIT_ROOM_STARTUP_REPETITIONS"] ?? "5") ?? 5

    @Test(.enabled(if: isEnabled))
    func measureStartup() async throws {
        let tracer = ConnectSpanRecorder()
        LiveKitSDK.setTracing(tracer)
        let delay = EngineStartDelay()
        var samples: [Sample] = []
        try await StartupAudioSource.withAudio(delay: delay) {
            for captureDelayMs in [0, 1000] {
                for mode in ["microphone", "preconnect", "session", "session-preconnect"] {
                    // The first run of each condition is a warmup and is not kept.
                    for repetition in -1 ..< Self.repetitions {
                        let sample = try await Self.measure(mode: mode, captureDelayMs: captureDelayMs, repetition: repetition, tracer: tracer) {
                            delay.arm(milliseconds: captureDelayMs)
                        }
                        delay.arm(milliseconds: 0)
                        if repetition >= 0 { samples.append(sample) }
                    }
                }
            }
        }
        try Self.write(samples)
    }

    @Test(.enabled(if: isEnabled))
    func measurePreConnectOrdering() async throws {
        let tracer = ConnectSpanRecorder()
        LiveKitSDK.setTracing(tracer)
        var samples: [Sample] = []
        try await StartupAudioSource.withAudio(delay: EngineStartDelay()) {
            for captureDelayMs in [0, 1000] {
                // One excluded warmup pair, then alternating order.
                for repetition in -1 ..< Self.repetitions {
                    for concurrent in repetition.isMultiple(of: 2) ? [false, true] : [true, false] {
                        let track = await RTC.run { PermissionDelayedAudioTrack(delayMilliseconds: captureDelayMs) }
                        let recorder = LocalAudioTrackRecorder(track: track, format: .pcmFormatInt16,
                                                               sampleRate: PreConnectAudioBuffer.Constants.sampleRate,
                                                               maxSize: PreConnectAudioBuffer.Constants.maxSize)
                        let sample = try await Self.measure(mode: concurrent ? "preconnect-concurrent" : "preconnect-sequential",
                                                            captureDelayMs: captureDelayMs, repetition: repetition, tracer: tracer,
                                                            recorder: recorder, arm: {})
                        { room, url, token in
                            if concurrent {
                                try await room.withPreConnectAudio(timeout: 20, recorder: recorder, onRecording: {}, {
                                    try await room.connect(url: url, token: token)
                                }, onError: nil)
                            } else {
                                try await room.preConnectBuffer.startRecording(timeout: 20, recorder: recorder)
                                try await room.connect(url: url, token: token)
                            }
                        }
                        try? await track.stop()
                        if repetition >= 0 { samples.append(sample) }
                    }
                }
            }
        }
        try Self.write(samples)
    }

    static func measure(mode: String, captureDelayMs: Int, repetition: Int, tracer: ConnectSpanRecorder,
                        recorder _: LocalAudioTrackRecorder? = nil, arm: () -> Void,
                        run: ((Room, String, String) async throws -> Void)? = nil) async throws -> Sample
    {
        let name = "room-startup-\(UUID().uuidString)", url = TestEnvironment.liveKitServerUrl()
        let token = try TestEnvironment.liveKitServerToken(for: name, identity: "user", canPublish: true, canPublishData: true)
        let peerToken = try TestEnvironment.liveKitServerToken(for: name, identity: "peer", canSubscribe: true)
        let observer = StartupObserver()
        let room = Room(connectOptions: ConnectOptions(enableMicrophone: mode == "microphone"),
                        roomOptions: RoomOptions(singlePeerConnection: true))
        let peer = Room(roomOptions: RoomOptions(singlePeerConnection: true))
        room.add(delegate: observer)
        peer.add(delegate: observer)
        let session = Session(tokenSource: DelayedTokenSource(response: TokenSourceResponse(serverURL: URL(string: url)!, participantToken: token)),
                              options: SessionOptions(room: room, preConnectAudio: mode == "session-preconnect"))
        do {
            try await peer.connect(url: url, token: peerToken)
            // Let the peer's playout settle so the injected delay hits only the publisher's capture start.
            try await Task.sleep(nanoseconds: 300_000_000)
            arm()
            let start = ProcessInfo.processInfo.systemUptime
            switch mode {
            case _ where run != nil:
                try await run?(room, url, token)
            case "preconnect":
                try await room.withPreConnectAudio(timeout: 20) {
                    try await room.connect(url: url, token: token)
                }
            case "session", "session-preconnect":
                await session.start()
                if let error = session.error { throw error }
            default:
                try await room.connect(url: url, token: token)
            }
            let returned = ProcessInfo.processInfo.systemUptime
            let firstAudio = try await observer.audio.wait()
            let connected = try await observer.connected.wait()
            let published = try await observer.published.wait()
            let marks = tracer.lastMarks()
            func mark(_ label: String) -> Double? {
                marks.first { $0.label == label }.map { ($0.time - start) * 1000 }
            }
            let sample = Sample(mode: mode, captureDelayMs: captureDelayMs, repetition: repetition,
                                earlyPCMs: mark("early_pc_created"), wsOpenMs: mark("ws_open"), joinMs: mark("join_recv"),
                                connectedMs: (connected - start) * 1000, publishedMs: (published - start) * 1000,
                                returnedMs: (returned - start) * 1000, firstAudioMs: (firstAudio - start) * 1000)
            print("Room startup sample: \(sample)")
            await session.end()
            await peer.disconnect()
            return sample
        } catch {
            await session.end()
            await peer.disconnect()
            throw error
        }
    }

    static func write(_ samples: [Sample]) throws {
        let output = ProcessInfo.processInfo.environment["LIVEKIT_ROOM_STARTUP_OUTPUT"] ?? "/tmp/room-startup-latency.json"
        try JSONEncoder().encode(samples).write(to: URL(fileURLWithPath: output))
        print("Room startup samples: \(output), count: \(samples.count)")
    }
}

/// Waits once before the audio engine starts, off WebRTC's threads, as a microphone permission prompt does.
private final class PermissionDelayedAudioTrack: LocalAudioTrack, @unchecked Sendable {
    private let pendingDelay: StateSync<Int>

    @RTC init(delayMilliseconds: Int) {
        pendingDelay = StateSync(delayMilliseconds)
        let native = RTC.createAudioTrack(source: RTC.createAudioSource(nil))
        native.isEnabled = true
        super.init(name: Track.microphoneName, source: .microphone, track: RTCMediaTrack(native),
                   reportStatistics: false, captureOptions: AudioCaptureOptions())
    }

    override func startCapture() async throws {
        // Like a permission prompt, the wait happens once; publishing starts capture again.
        let delayMilliseconds = pendingDelay.mutate { value in
            defer { value = 0 }
            return value
        }
        try await Task.sleep(nanoseconds: UInt64(delayMilliseconds) * 1_000_000)
        try await super.startCapture()
    }
}

private struct DelayedTokenSource: TokenSourceFixed {
    let response: TokenSourceResponse
    func fetch() async throws -> TokenSourceResponse {
        try await Task.sleep(nanoseconds: 350_000_000)
        return response
    }
}

/// Blocks the next recording engine start, where WebRTC holds its worker thread.
final class EngineStartDelay: AudioEngineObserver, @unchecked Sendable {
    var next: (any AudioEngineObserver)?
    private let pending = StateSync(0)

    func arm(milliseconds: Int) {
        pending.mutate { $0 = milliseconds }
    }

    func engineWillStart(_ engine: AVAudioEngine, isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int {
        let milliseconds = isRecordingEnabled ? pending.mutate { value in
            defer { value = 0 }
            return value
        } : 0
        if milliseconds > 0 { Thread.sleep(forTimeInterval: Double(milliseconds) / 1000) }
        return next?.engineWillStart(engine, isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled) ?? 0
    }
}

/// Exercises the real audio pipeline without microphone or speaker hardware.
@MainActor
enum StartupAudioSource {
    static func withAudio(delay: EngineStartDelay, _ body: () async throws -> Void) async throws {
        delay.next = AudioManager.shared.mixer
        AudioManager.shared.set(engineObservers: [delay, AudioManager.shared.mixer])
        try await RTC.run { try AudioManager.shared.setManualRenderingMode(true) }
        let feeding = Task {
            let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
            buffer.frameLength = 480
            let channel = buffer.floatChannelData![0]
            for index in 0 ..< 480 {
                channel[index] = 0.4 * sin(Float(index) * 2 * .pi * 400 / 48000)
            }
            while !Task.isCancelled {
                AudioManager.shared.mixer.capture(appAudio: buffer)
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        defer { feeding.cancel() }
        try await body()
        feeding.cancel()
        await feeding.value
        try await RTC.run { try AudioManager.shared.setManualRenderingMode(false) }
        AudioManager.shared.set(engineObservers: [AudioManager.shared.mixer])
    }
}

final class ConnectSpanRecorder: Tracing, @unchecked Sendable {
    private let last = StateSync<Span?>(nil)

    func beginSpan(_ name: String) -> Span {
        let span = Span(label: name)
        if name == "connect" { last.mutate { $0 = span } }
        return span
    }

    func lastMarks() -> [Span.Entry] {
        last.copy()?.entries ?? []
    }
}

private final class StartupObserver: RoomDelegate, AudioRenderer, @unchecked Sendable {
    let connected = AsyncCompleter<Double>(label: "room connected", defaultTimeout: 15)
    let published = AsyncCompleter<Double>(label: "microphone published", defaultTimeout: 15)
    let audio = AsyncCompleter<Double>(label: "first remote decoded audio", defaultTimeout: 15)
    private let rendered = StateSync(false)

    func room(_ room: Room, didUpdateConnectionState state: ConnectionState, from _: ConnectionState) {
        if state == .connected, room.localParticipant.identity?.stringValue == "user" {
            connected.resume(returning: ProcessInfo.processInfo.systemUptime)
        }
    }

    func room(_: Room, participant _: LocalParticipant, didPublishTrack _: LocalTrackPublication) {
        published.resume(returning: ProcessInfo.processInfo.systemUptime)
    }

    func room(_: Room, participant _: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        (publication.track as? RemoteAudioTrack)?.add(audioRenderer: self)
    }

    func render(pcmBuffer: AVAudioPCMBuffer) {
        guard pcmBuffer.frameLength > 0 else { return }
        let first = rendered.mutate {
            let first = !$0
            $0 = true
            return first
        }
        if first { audio.resume(returning: ProcessInfo.processInfo.systemUptime) }
    }
}
