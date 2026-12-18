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

@preconcurrency import AVFoundation
import Dispatch
@testable import LiveKit
import Testing

struct MixerEngineObserverTests {
    private func makeFormat(sampleRate: Double = 48000, channels: AVAudioChannelCount = 2) throws -> AVAudioFormat {
        try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels))
    }

    private func makeToneBuffer(format: AVAudioFormat, frameCount: AVAudioFrameCount = 480, amplitude: Float = 0.25) throws -> AVAudioPCMBuffer {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        if let channelData = buffer.floatChannelData {
            for channel in 0 ..< Int(format.channelCount) {
                for frame in 0 ..< Int(frameCount) {
                    channelData[channel][frame] = amplitude
                }
            }
        }
        return buffer
    }

    private func hasNonZeroSamples(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard let channelData = buffer.floatChannelData else { return false }
        let frameCount = Int(buffer.frameLength)
        for channel in 0 ..< Int(buffer.format.channelCount) {
            for frame in 0 ..< frameCount where abs(channelData[channel][frame]) > 0.001 {
                return true
            }
        }
        return false
    }

    @Test func captureAppAudioDropsBufferAfterEngineReleaseBeforeReconnect() throws {
        let observer = MixerEngineObserver()
        let format = try makeFormat()
        let buffer = try makeToneBuffer(format: format)

        // Engine 1: create, connect, start, and capture normally.
        let engine1 = AVAudioEngine()
        try engine1.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        #expect(observer.engineDidCreate(engine1) == 0)
        #expect(observer.engineWillConnectInput(engine1, src: nil, dst: engine1.outputNode, format: format, context: [:]) == 0)
        #expect(observer.engineWillStart(engine1, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        try engine1.start()

        observer.capture(appAudio: buffer)
        #expect(observer.appAudioNode.isPlaying)

        // Release Engine 1.
        engine1.stop()
        #expect(observer.engineDidStop(engine1, isPlayoutEnabled: false, isRecordingEnabled: false) == 0)
        #expect(observer.engineWillRelease(engine1) == 0)

        // Engine 2: attached and running, but input not yet reconnected.
        let engine2 = AVAudioEngine()
        try engine2.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        #expect(observer.engineDidCreate(engine2) == 0)
        _ = engine2.mainMixerNode
        try engine2.start()

        // Must drop safely instead of throwing 'player started when in a disconnected state'.
        observer.capture(appAudio: buffer)
        #expect(!observer.appAudioNode.isPlaying)

        // Connect and start Engine 2, then verify capture resumes and renders audio.
        engine2.stop()
        #expect(observer.engineWillConnectInput(engine2, src: nil, dst: engine2.outputNode, format: format, context: [:]) == 0)
        #expect(observer.engineWillStart(engine2, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        try engine2.start()

        observer.capture(appAudio: buffer)
        #expect(observer.appAudioNode.isPlaying)

        let renderBuffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        let status = try engine2.renderOffline(480, to: renderBuffer)
        #expect(status == .success)
        #expect(hasNonZeroSamples(renderBuffer))
    }

    @Test func playSoundReturnsNilAfterEngineReleaseBeforeReconnect() throws {
        let observer = MixerEngineObserver()
        let format = try makeFormat()
        let buffer = try makeToneBuffer(format: format)

        let engine1 = AVAudioEngine()
        try engine1.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        #expect(observer.engineDidCreate(engine1) == 0)
        #expect(observer.engineWillConnectInput(engine1, src: nil, dst: engine1.outputNode, format: format, context: [:]) == 0)
        #expect(observer.engineWillStart(engine1, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        try engine1.start()

        let playback1 = observer.playSound(buffer)
        #expect(playback1 != nil)
        #expect(playback1?.isPlaying == true)

        engine1.stop()
        #expect(observer.engineDidStop(engine1, isPlayoutEnabled: false, isRecordingEnabled: false) == 0)
        #expect(observer.engineWillRelease(engine1) == 0)

        let engine2 = AVAudioEngine()
        try engine2.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        #expect(observer.engineDidCreate(engine2) == 0)
        _ = engine2.mainMixerNode
        try engine2.start()

        #expect(observer.playSound(buffer) == nil)

        engine2.stop()
        #expect(observer.engineWillConnectInput(engine2, src: nil, dst: engine2.outputNode, format: format, context: [:]) == 0)
        #expect(observer.engineWillStart(engine2, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        try engine2.start()

        let playback2 = observer.playSound(buffer)
        #expect(playback2 != nil)
        #expect(playback2?.isPlaying == true)
    }

    @Test func captureAppAudioDropsBufferWhenNodeDisconnectedOnRunningEngine() throws {
        let observer = MixerEngineObserver()
        let format = try makeFormat()
        let buffer = try makeToneBuffer(format: format)

        // Disconnecting appNode while engine is running and isInputConnected == true.
        let engine1 = AVAudioEngine()
        try engine1.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        #expect(observer.engineDidCreate(engine1) == 0)
        #expect(observer.engineWillConnectInput(engine1, src: nil, dst: engine1.outputNode, format: format, context: [:]) == 0)
        #expect(observer.engineWillStart(engine1, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        try engine1.start()

        engine1.disconnectNodeOutput(observer.appAudioNode)
        observer.capture(appAudio: buffer)
        #expect(!observer.appAudioNode.isPlaying)

        engine1.stop()
        #expect(observer.engineWillRelease(engine1) == 0)

        // Disconnecting appMixerNode while appNode -> appMixerNode remains connected.
        let engine2 = AVAudioEngine()
        try engine2.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        #expect(observer.engineDidCreate(engine2) == 0)
        #expect(observer.engineWillConnectInput(engine2, src: nil, dst: engine2.outputNode, format: format, context: [:]) == 0)
        #expect(observer.engineWillStart(engine2, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        try engine2.start()

        let appMixerNode = observer._state.read(\.appMixerNode)
        engine2.disconnectNodeOutput(appMixerNode)
        observer.capture(appAudio: buffer)
        #expect(!observer.appAudioNode.isPlaying)
    }

    @Test func captureAppAudioHandlesFormatChangeAcrossEngineRecreation() throws {
        let observer = MixerEngineObserver()
        let format48kStereo = try makeFormat(sampleRate: 48000, channels: 2)
        let stereoBuffer = try makeToneBuffer(format: format48kStereo)

        let engine1 = AVAudioEngine()
        try engine1.enableManualRenderingMode(.offline, format: format48kStereo, maximumFrameCount: 4096)
        #expect(observer.engineDidCreate(engine1) == 0)
        #expect(observer.engineWillConnectInput(engine1, src: nil, dst: engine1.outputNode, format: format48kStereo, context: [:]) == 0)
        #expect(observer.engineWillStart(engine1, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        try engine1.start()

        observer.capture(appAudio: stereoBuffer)
        #expect(observer.appAudioNode.isPlaying)

        engine1.stop()
        #expect(observer.engineDidStop(engine1, isPlayoutEnabled: false, isRecordingEnabled: false) == 0)
        #expect(observer.engineWillRelease(engine1) == 0)

        let format16kMono = try makeFormat(sampleRate: 16000, channels: 1)
        let engine2 = AVAudioEngine()
        try engine2.enableManualRenderingMode(.offline, format: format16kMono, maximumFrameCount: 4096)
        #expect(observer.engineDidCreate(engine2) == 0)
        #expect(observer.engineWillConnectInput(engine2, src: nil, dst: engine2.outputNode, format: format16kMono, context: [:]) == 0)
        #expect(observer.engineWillStart(engine2, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
        try engine2.start()

        observer.capture(appAudio: stereoBuffer)
        #expect(observer.appAudioNode.isPlaying)
    }

    @Test func playerNodePoolPlayThrowsWhenDisconnectedWithoutLeakingSlots() throws {
        let format = try makeFormat()
        let buffer = try makeToneBuffer(format: format)
        let pool = AVAudioPlayerNodePool(poolSize: 2)

        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        engine.attach(pool)
        _ = engine.mainMixerNode
        try engine.start()

        #expect(throws: LiveKitError.self) {
            try pool.play(buffer)
        }
        #expect(throws: LiveKitError.self) {
            try pool.play(buffer)
        }

        engine.stop()
        engine.connect(pool, to: engine.mainMixerNode, format: format, playerNodeFormat: format)
        try engine.start()

        let playback1 = try pool.play(buffer)
        let playback2 = try pool.play(buffer)
        #expect(playback1.isPlaying)
        #expect(playback2.isPlaying)
    }

    @Test func concurrentCaptureAndEngineLifecycleDoesNotCrash() throws {
        let observer = MixerEngineObserver()
        let format = try makeFormat()
        let buffer = try makeToneBuffer(format: format)
        let isFinished = StateSync(false)

        let captureQueue = DispatchQueue(label: "test.mixer.capture", qos: .userInitiated)
        let soundQueue = DispatchQueue(label: "test.mixer.sound", qos: .utility)
        let group = DispatchGroup()

        group.enter()
        captureQueue.async {
            while !isFinished.copy() {
                observer.capture(appAudio: buffer)
            }
            group.leave()
        }

        group.enter()
        soundQueue.async {
            while !isFinished.copy() {
                _ = observer.playSound(buffer)
            }
            group.leave()
        }

        for _ in 0 ..< 15 {
            let engine = AVAudioEngine()
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
            #expect(observer.engineDidCreate(engine) == 0)
            #expect(observer.engineWillConnectInput(engine, src: nil, dst: engine.outputNode, format: format, context: [:]) == 0)
            #expect(observer.engineWillStart(engine, isPlayoutEnabled: true, isRecordingEnabled: true) == 0)
            try engine.start()
            Thread.sleep(forTimeInterval: 0.005)
            engine.stop()
            #expect(observer.engineDidStop(engine, isPlayoutEnabled: false, isRecordingEnabled: false) == 0)
            #expect(observer.engineWillRelease(engine) == 0)
        }

        isFinished.mutate { $0 = true }
        group.wait()
    }
}
