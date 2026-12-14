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

import AVFoundation
import Foundation
@testable import LiveKit
@preconcurrency import LiveKitWebRTC
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

struct MediaProducerTests {
    private final class Output: Sendable {
        let records = StateSync<[(MediaLogSummary.Entry, String)]>([])
        let scheduled = StateSync<[@Sendable () -> Void]>([])

        /// A summary whose window closes only when the test fires it.
        func logs() -> MediaLogSummary {
            MediaLogSummary(type: Output.self,
                            schedule: { [scheduled] _, close in scheduled.mutate { $0.append(close) } },
                            emit: { [records] entry, body in records.mutate { $0.append((entry, body)) } })
        }

        func fireScheduled() {
            let closes = scheduled.mutate { closes in
                defer { closes.removeAll() }
                return closes
            }
            for close in closes { close() }
        }
    }

    private final class Frames: NSObject, LKRTCVideoCapturerDelegate {
        let count = StateSync(0)
        func capturer(_: LKRTCVideoCapturer, didCapture _: LKRTCVideoFrame) {
            count.mutate { $0 += 1 }
        }
    }

    private final class UnknownBuffer: NSObject, LKRTCVideoFrameBuffer {
        let width: Int32 = 16
        let height: Int32 = 16
        override var description: String { "token=synthetic-fixture-secret\nraw_buffer_payload" }
        func toI420() -> any LKRTCI420BufferProtocol { LKRTCI420Buffer(width: width, height: height) }
    }

    @Test func captureConversionFailureHasOnlyOneCountedDiagnostic() throws {
        let output = Output()
        let frames = Frames()
        var owner: VideoCapturer? = VideoCapturer(delegate: frames, mediaLogs: output.logs())
        weak var weakOwner: VideoCapturer?
        weakOwner = owner
        try runCapture(#require(owner), frames: frames, output: output)
        owner = nil
        #expect(weakOwner == nil)
        #expect(output.records.copy().count == 2)
        #expect(output.records.copy().last?.0.repeats == 19)
    }

    @Test func mixerSummarizesAtEngineStopAndReleasesOwner() throws {
        let output = Output()
        var owner: MixerEngineObserver? = MixerEngineObserver(mediaLogs: output.logs())
        weak var weakOwner: MixerEngineObserver?
        weakOwner = owner
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        let engine = AVAudioEngine()
        _ = owner?.engineDidStop(engine, isPlayoutEnabled: false, isRecordingEnabled: false)
        for _ in 0 ..< 20 {
            owner?.capture(appAudio: buffer)
        }
        #expect(output.records.copy().count == 1)
        #expect(output.records.copy().first?.0.event == .converterUnavailable)
        #expect(output.records.copy().first?.1 == "dropping audio buffer: reason=converter_unavailable sample_rate_hz=48000.0 channel_count=1")
        #expect(output.records.copy().first?.0.event.level == .warning)
        owner?._state.mutate { $0.playerNodeFormat = format }
        for _ in 0 ..< 20 {
            owner?.capture(appAudio: buffer)
        }
        #expect(output.records.copy().count == 2)
        #expect(output.records.copy().last?.0.event.level == .warning)
        #expect(output.records.copy().last?.1 == "dropping audio buffer: reason=input_disconnected")
        #expect(owner?.appAudioNode.isPlaying == false)
        _ = owner?.engineDidStop(engine, isPlayoutEnabled: false, isRecordingEnabled: false)
        #expect(output.records.copy().count == 4)
        #expect(output.records.copy().suffix(2).allSatisfy { $0.0.repeats == 19 })
        // Drops after the last engine stop are summarized when their window closes, owner still retained.
        for _ in 0 ..< 20 {
            owner?.capture(appAudio: buffer)
        }
        #expect(output.records.copy().count == 5)
        output.fireScheduled()
        #expect(output.records.copy().count == 6)
        #expect(output.records.copy().last?.0.repeats == 19)
        owner = nil
        #expect(weakOwner == nil)
        #expect(output.records.copy().count == 6)
    }

    @Test func invalidPixelInputsUseOnlyScalarDetails() throws {
        let output = Output()
        let frames = Frames()
        let native = LKRTCVideoCapturer(delegate: frames)
        let capturer = VideoCapturer(delegate: frames, mediaLogs: output.logs())
        var unsafeBuffer: CVPixelBuffer?
        var unsupportedBuffer: CVPixelBuffer?
        #expect(CVPixelBufferCreate(nil, 1, 1, kCVPixelFormatType_32BGRA, nil, &unsafeBuffer) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_OneComponent8, nil, &unsupportedBuffer) == kCVReturnSuccess)
        let unsafeInput = try #require(unsafeBuffer)
        let unsupportedInput = try #require(unsupportedBuffer)
        for _ in 0 ..< 20 {
            capturer.capture(pixelBuffer: unsafeInput, capturer: native, options: BufferCaptureOptions())
            capturer.capture(pixelBuffer: unsupportedInput, capturer: native, options: BufferCaptureOptions())
        }
        let records = output.records.copy()
        #expect(records.map(\.1) == [
            "dropping video frame: reason=unsafe_dimensions width_px=1 height_px=1",
            "dropping video frame: reason=unsupported_pixel_format pixel_format=\(kCVPixelFormatType_OneComponent8)",
        ])
        #expect(records.allSatisfy { $0.0.event.level == .warning })
        #expect(frames.count.copy() == 0)
    }

    /// Stop summarizes the ended episode; a later failure logs in full again.
    @Test func stopSummarizesAndRestartsTheEpisode() async throws {
        let output = Output()
        let capturer = VideoCapturer(delegate: Frames(), mediaLogs: output.logs())
        _ = try await capturer.startCapture()
        recordBusyFrames(capturer, count: 3)
        _ = try await capturer.stopCapture()
        #expect(output.records.copy().map { $0.0.repeats } == [0, 2])
        _ = try await capturer.stopCapture() // unbalanced: no lifetime ended, nothing to summarize
        _ = try await capturer.startCapture()
        recordBusyFrames(capturer, count: 2)
        _ = try await capturer.restartCapture()
        recordBusyFrames(capturer, count: 1)
        _ = try await capturer.stopCapture()
        #expect(output.records.copy().map { $0.0.repeats } == [0, 2, 0, 1, 0])
        #expect(output.records.copy().allSatisfy { $0.0.event == .processingBusy && $0.0.event.level == .warning })
    }

    /// Every renderer failure reason goes through one counted diagnostic; healthy frames add nothing.
    @MainActor @Test func rendererFailuresLogOncePerEpisode() {
        let output = Output()
        let renderer = SampleBufferVideoRenderer(frame: .zero, mediaLogs: output.logs())
        let unsupported = LKRTCVideoFrame(buffer: UnknownBuffer(), rotation: ._0, timeStampNs: 1)
        let healthy = LKRTCVideoFrame(buffer: LKRTCI420Buffer(width: 16, height: 16), rotation: ._0, timeStampNs: 2)
        for _ in 0 ..< 20 {
            renderer.renderFrame(unsupported)
            renderer.renderFrame(healthy)
        }
        #expect(output.records.copy().map(\.1) == ["skipping video frame render: reason=unsupported_buffer_type buffer_type=UnknownBuffer"])
        output.fireScheduled()
        #expect(output.records.copy().map(\.0.repeats) == [0, 19])
        #expect(output.records.copy().allSatisfy { $0.0.event == .renderFailed })
    }

    /// The encoder keeps asking for the software fallback on every unsupported frame, logging it once.
    @Test func encoderFallbackLogsOncePerEpisode() {
        let output = Output()
        let encoder = VideoEncoderFactoryTests.FakeEncoder()
        let adapter = VideoEncoderAdapter(encoder: encoder, codec: VideoCodecInfo(name: "H264", parameters: [:]), mediaLogs: output.logs())
        let unsupported = LKRTCVideoFrame(buffer: UnknownBuffer(), rotation: ._0, timeStampNs: 1)
        let healthy = LKRTCVideoFrame(buffer: LKRTCI420Buffer(width: 16, height: 16), rotation: ._0, timeStampNs: 2)
        for _ in 0 ..< 20 {
            #expect(adapter.encode(unsupported, codecSpecificInfo: nil, frameTypes: []) == VideoEncoderStatus.fallbackSoftware.rawValue)
            #expect(adapter.encode(healthy, codecSpecificInfo: nil, frameTypes: []) == VideoEncoderStatus.ok.rawValue)
        }
        #expect(output.records.copy().map(\.1) == ["unsupported video buffer; falling back to software encoder: buffer_type=UnknownBuffer"])
        output.fireScheduled()
        #expect(output.records.copy().map(\.0.repeats) == [0, 19])
        #expect(output.records.copy().allSatisfy { $0.0.event == .encoderFallback && $0.0.event.level == .error })
    }

    /// A start that lands while the previous stop is still running keeps its own timer and
    /// dimensions. The stop's summary is held in the app's logger, outside the capturer's lock:
    /// the start would otherwise wait on that lock forever.
    @Test func anOverlappingStopLeavesTheNewLifetimeAlone() async throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let logs = MediaLogSummary(type: Output.self, schedule: { _, _ in }, emit: { _, body in
            guard body.hasPrefix("media diagnostic repeated") else { return }
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
        })
        let capturer = VideoCapturer(delegate: Frames(), mediaLogs: logs)
        capturer.set(repeatsLastFrameWhileIdle: true)
        let native = LKRTCVideoCapturer(delegate: Frames())
        _ = try await capturer.startCapture()
        recordBusyFrames(capturer, count: 2)

        let stop = Task { try await capturer.stopCapture() }
        let stopIsEmitting = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: entered.wait(timeout: .now() + 10) == .success) }
        }
        #expect(stopIsEmitting)
        _ = try await capturer.startCapture()
        var buffer: CVPixelBuffer?
        #expect(CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        try capturer.capture(pixelBuffer: #require(buffer), capturer: native, options: BufferCaptureOptions())
        capturer.processingQueue.sync {}
        release.signal()
        #expect(try await stop.value)

        #expect(capturer.captureState == .started)
        #expect(capturer.dimensions?.width == 64 && capturer.dimensions?.height == 48)
        #expect(try await capturer.dimensionsCompleter.wait(timeout: 1).width == 64)
        #expect(capturer.idleRepeatTimer._state.read { $0.task != nil })

        _ = try await capturer.stopCapture()
        #expect(capturer.dimensions == nil)
        #expect(capturer.idleRepeatTimer._state.read { $0.task == nil })
    }

    /// One 48 kHz frame resampled to 24 kHz fits no output frame, so the converter itself fails
    /// (OSStatus -50). The app's logger gets the converter's text; telemetry gets its code only.
    @Test func aConverterErrorExportsOnlyItsCode() async throws {
        let output = Output()
        let recorder = LocalAudioTrackRecorder(track: TestAudioTrack(), format: .pcmFormatFloat32, sampleRate: 24000, mediaLogs: output.logs())
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1))
        buffer.frameLength = 1

        let stream = try await recorder.start()
        recorder.render(pcmBuffer: buffer)
        recorder.stop()
        withExtendedLifetime(stream) {}

        let (entry, body) = try #require(output.records.copy().first)
        let prefix = "dropping recorded audio buffer: reason=pcm_conversion_failed detail="
        #expect(entry.event == .recordConversionFailed && entry.event.level == .error)
        #expect(body.hasPrefix(prefix + "Conversion failed: ") && body.contains("-50"), "the app lost the converter's text: \(body)")
        #expect(entry.exported == prefix + "converter_error error_type=NSError code=-50")
    }

    /// The first recording's end arriving after a second one started, as a consumer's cancel can:
    /// the second keeps its stream and its own repeats.
    @Test func aLateEndOfTheOldRecordingLeavesTheNewOneAlone() async throws {
        let output = Output()
        let recorder = LocalAudioTrackRecorder(track: TestAudioTrack(), format: .pcmFormatInt16, sampleRate: 24000, mediaLogs: output.logs())
        // Float32 in, Int16 out: a conversion the recorder does not do.
        let failingFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
        let failing = try #require(AVAudioPCMBuffer(pcmFormat: failingFormat, frameCapacity: 240))
        failing.frameLength = 240
        let healthyFormat = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: false))
        let healthy = try #require(AVAudioPCMBuffer(pcmFormat: healthyFormat, frameCapacity: 240))
        healthy.frameLength = 240

        let first = try await recorder.start()
        for _ in 0 ..< 3 { recorder.render(pcmBuffer: failing) }
        let second = try await recorder.start()
        #expect(output.records.copy().map(\.0.repeats) == [0, 2], "the first recording's repeats end with it")

        for _ in 0 ..< 2 { recorder.render(pcmBuffer: failing) }
        recorder.ended(1)
        #expect(recorder.isRecording)
        recorder.render(pcmBuffer: healthy)
        #expect(output.records.copy().map(\.0.repeats) == [0, 2, 0], "the late end drained nothing")

        recorder.stop()
        #expect(!recorder.isRecording)
        #expect(output.records.copy().map(\.0.repeats) == [0, 2, 0, 1])
        #expect(output.records.copy().allSatisfy { $0.0.event == .recordConversionFailed })
        var delivered = 0
        for await _ in second { delivered += 1 }
        #expect(delivered == 1)
        for await _ in first { Issue.record("the first recording delivered after its end") }
    }

    /// Drives the real busy-frame diagnostic without enqueueing media work.
    private func recordBusyFrames(_ capturer: VideoCapturer, count: Int) {
        let native = LKRTCVideoCapturer(delegate: Frames())
        let frame = LKRTCVideoFrame(buffer: LKRTCI420Buffer(width: 16, height: 16), rotation: ._0, timeStampNs: 1)
        capturer._state.mutate { $0.isFrameProcessingBusy = true }
        for _ in 0 ..< count {
            capturer.capture(frame: frame, capturer: native, options: BufferCaptureOptions())
        }
        capturer._state.mutate { $0.isFrameProcessingBusy = false }
    }

    private func runCapture(_ capturer: VideoCapturer, frames: Frames, output: Output) {
        let native = LKRTCVideoCapturer(delegate: frames)
        let frame = LKRTCVideoFrame(buffer: UnknownBuffer(), rotation: ._0, timeStampNs: 1)
        for _ in 0 ..< 20 {
            capturer.capture(frame: frame, capturer: native, options: BufferCaptureOptions())
            // The frame's work is already enqueued: joining the serial queue finishes it, with no deadline.
            capturer.processingQueue.sync {}
        }
        #expect(frames.count.copy() == 0)
        #expect(output.records.copy().count == 1)
        #expect(output.records.copy().first?.0.event.level == .error)
        #expect(output.records.copy().first?.1 == "dropping video frame: reason=unsupported_buffer_type buffer_type=UnknownBuffer")
    }
}

extension MediaProducerTests {
    @Test func mixerKeepsEachDropCauseInItsOwnEpisode() throws {
        let output = Output()
        let owner = MixerEngineObserver(mediaLogs: output.logs())
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        owner._state.mutate { $0.playerNodeFormat = format }
        owner.capture(appAudio: buffer)
        // Attached to an engine that never starts: the input is connected, the engine stopped.
        let engine = AVAudioEngine()
        engine.attach(owner.appAudioNode)
        owner._state.mutate { $0.isInputConnected = true }
        owner.capture(appAudio: buffer)
        let records = output.records.copy()
        #expect(records.map(\.0.event) == [.inputDisconnected, .engineStopped])
        #expect(records.map(\.1) == ["dropping audio buffer: reason=input_disconnected", "dropping audio buffer: reason=engine_stopped"])
        #expect(records.allSatisfy { $0.0.event.level == .warning })
        withExtendedLifetime(engine) {}
    }
}

#if os(macOS) // exit tests run only there
extension MediaProducerTests {
    /// The same overlap with the stop held in the app's logger at its counter line: the new
    /// lifetime still keeps its dimensions. A process of its own, since the SDK keeps the first
    /// logger it logs with.
    @Test func aStopHeldInTheAppLoggerLeavesTheNewLifetimeAlone() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            final class HeldLogger: Logger, @unchecked Sendable {
                let entered = DispatchSemaphore(value: 0)
                let release = DispatchSemaphore(value: 0)
                let armed = StateSync(false)

                // swiftlint:disable:next function_parameter_count
                func log(_ message: @autoclosure () -> CustomStringConvertible, _: LogLevel, source _: @autoclosure () -> String?,
                         file _: StaticString, type _: Any.Type, function _: StaticString, line _: UInt, metaData _: ScopedMetadataContainer)
                {
                    guard message().description == "startStopCounter -> 0", armed.mutate({ armed in defer { armed = false }; return armed }) else { return }
                    entered.signal()
                    _ = release.wait(timeout: .now() + 10)
                }
            }
            let logger = HeldLogger()
            LiveKitSDK.setLogger(logger)
            let capturer = VideoCapturer(delegate: Frames())
            let native = LKRTCVideoCapturer(delegate: Frames())
            _ = try await capturer.startCapture()

            logger.armed.mutate { $0 = true }
            let stop = Task.detached { try await capturer.stopCapture() }
            let held = await withCheckedContinuation { continuation in
                DispatchQueue.global().async { continuation.resume(returning: logger.entered.wait(timeout: .now() + 10) == .success) }
            }
            _ = try await capturer.startCapture()
            var buffer: CVPixelBuffer?
            _ = CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer)
            capturer.capture(pixelBuffer: buffer!, capturer: native, options: BufferCaptureOptions())
            capturer.processingQueue.sync {}
            logger.release.signal()
            let stopped = try await stop.value

            // Reported, not exited on: a failed exit condition would discard the child's output.
            let report = "held=\(held) stopped=\(stopped) started=\(capturer.captureState == .started) width=\(capturer.dimensions?.width ?? 0)"
            FileHandle.standardError.write(Data("probe \(report)\n".utf8))
        }
        let output = result.flatMap { String(bytes: $0.standardErrorContent, encoding: .utf8) } ?? ""
        #expect(output.contains("probe held=true stopped=true started=true width=64"), "\(output.split(separator: "\n").filter { $0.hasPrefix("probe") })")
    }
}
#endif
