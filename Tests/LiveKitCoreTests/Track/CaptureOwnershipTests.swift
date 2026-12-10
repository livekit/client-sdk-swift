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
@preconcurrency import LiveKitWebRTC
import Testing
#if canImport(ScreenCaptureKit)
import ScreenCaptureKit
#endif
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

/// A capture lifetime owns its native resource from its start to its stop: a stop releases only
/// what its own lifetime installed. Starts that need hardware (a camera, screen recording permission) cannot succeed here, so a
/// running lifetime is staged by hand where a test needs one; every start and stop goes through
/// the capturer's own entry points.
struct CaptureOwnershipTests {
    private final class Frames: NSObject, LKRTCVideoCapturerDelegate {
        func capturer(_: LKRTCVideoCapturer, didCapture _: LKRTCVideoFrame) {}
    }

    private final class Camera: LKRTCCameraVideoCapturer, @unchecked Sendable {
        let stops = StateSync(0)
        /// Holds the next stop until signaled (at most 10 s), setting ``holding`` meanwhile.
        let holdStop = StateSync<DispatchSemaphore?>(nil)
        let holding = StateSync(false)

        override func stopCapture(completionHandler: (() -> Void)?) {
            if let hold = holdStop.mutate({ hold in defer { hold = nil }; return hold }) {
                holding.mutate { $0 = true }
                _ = hold.wait(timeout: .now() + 10)
            }
            stops.mutate { $0 += 1 }
            completionHandler?()
        }
    }

    #if !os(visionOS) // no device type option there
    /// No camera the SDK discovers is a microphone: a start with these options fails while it looks
    /// for a device, before any camera is acquired.
    @available(iOS 17.0, macOS 14.0, tvOS 17.0, *)
    private func camera() throws -> (CameraCapturer, Camera) {
        let native = StateSync<Camera?>(nil)
        let capturer = CameraCapturer(delegate: Frames(), options: CameraCaptureOptions(deviceType: .microphone)) { delegate in
            let camera = Camera(delegate: delegate)
            native.mutate { $0 = camera }
            return camera
        }
        return try (capturer, #require(native.copy()))
    }

    /// The stop of a running camera is held in its native stop when a replacement start arrives:
    /// the start waits for that stop, so it takes no count while the old camera still runs.
    @available(iOS 17.0, macOS 14.0, tvOS 17.0, *)
    @Test func aReplacementStartWaitsForTheCameraStop() async throws {
        let (capturer, native) = try camera()
        capturer._state.mutate { $0.startStopCounter = 1 }

        let release = DispatchSemaphore(value: 0)
        native.holdStop.mutate { $0 = release }
        let stop = Task { try await capturer.stopCapture() }
        try await poll(for: "the stop reached the camera") { native.holding.copy() }
        let start = Task { try await capturer.startCapture() }
        // Up to 1 s for a start that does not wait for the stop to take the count.
        for _ in 0 ..< 20 where capturer.captureState == .stopped {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(capturer.captureState == .stopped, "the replacement started before the old camera stopped")
        release.signal()

        #expect(try await stop.value)
        #expect(native.stops.copy() == 1, "the stop skipped the camera, which kept running")
        _ = try? await start.value // no camera is a microphone: it fails once it looks
        _ = try? await capturer.stopCapture()
    }

    /// The camera delivers a frame while its native stop runs: the stopped camera still has no
    /// dimensions once its stop returns.
    @available(iOS 17.0, macOS 14.0, tvOS 17.0, *)
    @Test func aFrameDuringTheCameraStopLeavesNoDimensions() async throws {
        let (capturer, native) = try camera()
        capturer._state.mutate { $0.startStopCounter = 1 }

        let release = DispatchSemaphore(value: 0)
        native.holdStop.mutate { $0 = release }
        let stop = Task { try await capturer.stopCapture() }
        try await poll(for: "the stop reached the camera") { native.holding.copy() }
        var buffer: CVPixelBuffer?
        #expect(CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        let frame = try LKRTCVideoFrame(buffer: LKRTCCVPixelBuffer(pixelBuffer: #require(buffer)), rotation: ._0, timeStampNs: 1)
        try #require(native.delegate).capturer(native, didCapture: frame)
        capturer.processingQueue.sync {}
        #expect(capturer.dimensions != nil, "the frame never reached the capturer")
        release.signal()

        #expect(try await stop.value)
        #expect(capturer.dimensions == nil, "the stopped camera kept the frame's dimensions")
    }
    #endif

    #if os(macOS)
    private final class Source: MacOSScreenCaptureSource {}

    private static func stream() -> SCStream {
        SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
    }

    /// The end of a stream that a stop already released reaches the capturer after a new stream
    /// was installed: the new capture keeps running. The end of the new stream stops it.
    @available(macOS 12.3, *)
    @Test func aStaleStreamEndLeavesTheReplacementRunning() async throws {
        let capturer = MacOSScreenCapturer(delegate: Frames(), captureSource: Source(), options: ScreenShareCaptureOptions())
        let old = Self.stream()
        let new = Self.stream()
        capturer._state.mutate { $0.startStopCounter = 1 }
        capturer._screenCapturerState.mutate { $0.scStream = new }

        #expect(try await !capturer.stopCapture(endedStream: old))
        #expect(capturer.captureState == .started)
        #expect(capturer.scStream === new, "a stale end released the replacement's stream")

        capturer.stream(new, didStopWithError: SCStreamError(.userStopped))
        try await poll(for: "the current stream's end stopped capture") { capturer.captureState == .stopped && capturer.scStream == nil }
        #expect(capturer.scStream == nil)
    }

    /// Stops as `IOSScreenCapturer` does: the count first, then, after its awaits, a teardown of
    /// whichever stream is current by then. ``holdTeardown`` holds the next teardown until signaled
    /// (at most 10 s), setting ``holding`` meanwhile. ``endedReleases`` lists the streams whose end
    /// took the last stop, where `IOSScreenCapturer` also releases the picker of that stream's start.
    @available(macOS 12.3, *)
    private final class PickingCapturer: ScreenCapturer, @unchecked Sendable {
        let holdTeardown = StateSync<DispatchSemaphore?>(nil)
        let holding = StateSync(false)
        let endedReleases = StateSync<[ObjectIdentifier]>([])

        override func teardown(endedStream stream: SCStream) async {
            endedReleases.mutate { $0.append(ObjectIdentifier(stream)) }
            await super.teardown(endedStream: stream)
        }

        override func teardownStream(_ stream: SCStream?) async {
            if let hold = holdTeardown.mutate({ hold in defer { hold = nil }; return hold }) {
                holding.mutate { $0 = true }
                await withCheckedContinuation { waiter in
                    DispatchQueue.global().async {
                        _ = hold.wait(timeout: .now() + 10)
                        waiter.resume()
                    }
                }
            }
            await super.teardownStream(stream)
        }

        override func stopCapture() async throws -> Bool {
            guard try await super.stopCapture() else { return false }
            await teardownStream()
            return true
        }
    }

    /// The iOS path, unserialized because a start waits on the user's pick. The end of the current
    /// stream stops capture; a new pick installs its stream while that stop still waits in its
    /// teardown. Only the ended stream is released.
    @available(macOS 12.3, *)
    @Test func anEndedStreamReleasesOnlyItself() async throws {
        let capturer = PickingCapturer(delegate: Frames(), options: ScreenShareCaptureOptions())
        nonisolated(unsafe) let ended = Self.stream()
        let new = Self.stream()
        capturer._state.mutate { $0.startStopCounter = 1 }
        capturer._screenCapturerState.mutate { $0.scStream = ended }

        let gate = DispatchSemaphore(value: 0)
        capturer.holdTeardown.mutate { $0 = gate }
        let stop = Task { try await capturer.stopCapture(endedStream: ended) }
        try await poll(for: "the stop took the count") { capturer.holding.copy() && capturer.captureState == .stopped }
        capturer._screenCapturerState.mutate { $0.scStream = new }
        gate.signal()

        #expect(try await stop.value)
        #expect(capturer.scStream === new, "the end of the old stream released the new pick's stream")
        #expect(capturer.endedReleases.copy() == [ObjectIdentifier(ended)], "the final end skipped the platform release")
        #expect(try await !capturer.stopCapture(endedStream: ended), "a stale end stopped capture")
        #expect(capturer.endedReleases.copy().count == 1, "a stale end released the platform's state")
    }

    /// Two balanced starts, then the current stream ends: the end is the current capture's, though
    /// it takes only one of the two stops and the stream stays until the second stop releases it.
    /// With one start, the end takes the last stop and releases the stream; a second end of the same
    /// stream takes nothing.
    @available(macOS 12.3, *)
    @Test func theCurrentStreamEndIsOwnedWhileAnotherStartCounts() async throws {
        let capturers: [ScreenCapturer] = [
            MacOSScreenCapturer(delegate: Frames(), captureSource: Source(), options: ScreenShareCaptureOptions()),
            PickingCapturer(delegate: Frames(), options: ScreenShareCaptureOptions()),
        ]
        for capturer in capturers {
            let current = Self.stream()
            capturer._state.mutate { $0.startStopCounter = 2 }
            capturer._screenCapturerState.mutate { $0.scStream = current }

            #expect(try await !capturer.stopCapture(endedStream: Self.stream()), "a stale end counted as the current one")
            #expect(capturer._state.read { $0.startStopCounter } == 2, "a stale end took a stop")
            #expect(try await capturer.stopCapture(endedStream: current), "the current end was not owned: \(type(of: capturer))")
            #expect(capturer._state.read { $0.startStopCounter } == 1)
            #expect(capturer.captureState == .started)
            #expect(capturer.scStream === current, "one of two stops released the stream")
            #expect((capturer as? PickingCapturer)?.endedReleases.copy().isEmpty != false, "one of two stops released the platform's state")

            #expect(try await capturer.stopCapture())
            #expect(capturer.captureState == .stopped)
            #expect(capturer.scStream == nil)

            let single = Self.stream()
            capturer._state.mutate { $0.startStopCounter = 1 }
            capturer._screenCapturerState.mutate { $0.scStream = single }
            #expect(try await capturer.stopCapture(endedStream: single), "a single start's end was not owned: \(type(of: capturer))")
            #expect(capturer.captureState == .stopped && capturer.scStream == nil)
            #expect((capturer as? PickingCapturer)?.endedReleases.copy() != [], "the last stop skipped the platform release")
            #expect(try await !capturer.stopCapture(endedStream: single), "a second end of one stream took a stop")
        }
    }

    /// The iOS path: the app's final stop took the last count and waits in its teardown, its
    /// stream still installed, when that stream ends. The end took no stop, so it is not this
    /// capture's failure, and the stop still releases the stream.
    @available(macOS 12.3, *)
    @Test func aStreamEndingUnderTheFinalStopIsNotOwned() async throws {
        let capturer = PickingCapturer(delegate: Frames(), options: ScreenShareCaptureOptions())
        let current = Self.stream()
        capturer._state.mutate { $0.startStopCounter = 1 }
        capturer._screenCapturerState.mutate { $0.scStream = current }

        let gate = DispatchSemaphore(value: 0)
        capturer.holdTeardown.mutate { $0 = gate }
        let stop = Task { try await capturer.stopCapture() }
        try await poll(for: "the final stop took the last count") { capturer.holding.copy() && capturer.captureState == .stopped }
        #expect(capturer.scStream === current, "the stop released the stream before its teardown")
        #expect(try await !capturer.stopCapture(endedStream: current), "an end under the final stop was owned")
        gate.signal()

        #expect(try await stop.value)
        #expect(capturer.scStream == nil)
        #expect(capturer.endedReleases.copy().isEmpty, "an end under the final stop released the platform's state")
    }
    #endif

    // MARK: - Recorder

    /// Calls `body` off the cooperative pool; the group empties once it returned.
    private static func detached(_ body: @escaping @Sendable () -> Void) -> DispatchGroup {
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            body()
            group.leave()
        }
        return group
    }

    private static func join(_ group: DispatchGroup) {
        group.wait()
    }

    /// The end of one recording held inside its renderer remove while the next one starts: the
    /// start adds after that remove, so the new recording keeps the renderer. Its own stop then
    /// removes it.
    @Test func aLateEndLeavesTheNextRecordingRegistered() async throws {
        let track = GatedAudioTrack()
        let recorder = LocalAudioTrackRecorder(track: track, format: .pcmFormatInt16, sampleRate: 24000)
        let first = try await recorder.start()
        #expect(track.registered.copy())

        track.gate.mutate { $0 = GatedAudioTrack.Gate.remove }
        let end = Self.detached { recorder.stop() }
        try await poll(for: "the end reached its remove") { track.held.copy() }
        let start = Task { try await recorder.start() }
        try await poll(for: "the second recording started") { track.starts.copy() == 2 }
        track.resume.signal()
        Self.join(end)
        let second = try await start.value

        #expect(track.registered.copy(), "the next recording lost its renderer")
        recorder.stop()
        #expect(!track.registered.copy())
        withExtendedLifetime((first, second)) {}
    }
}

/// Records whether its last renderer call was an add, in place of the shared audio manager.
/// Holds the first add or remove that ``gate`` names until ``resume`` is signaled (at most 10 s),
/// and sets ``held`` while it waits.
private final class GatedAudioTrack: LocalAudioTrack, @unchecked Sendable {
    enum Gate { case none, add, remove }
    let gate = StateSync(Gate.none)
    let held = StateSync(false)
    let resume = DispatchSemaphore(value: 0)
    let registered = StateSync(false)

    convenience init() {
        let rtcTrack = RTC.createAudioTrack(source: RTC.createAudioSource(nil))
        self.init(name: Track.microphoneName, source: .microphone, track: RTCMediaTrack(rtcTrack),
                  reportStatistics: false, captureOptions: AudioCaptureOptions())
    }

    let starts = StateSync(0)

    override func startCapture() async throws {
        starts.mutate { $0 += 1 }
    }

    override func add(audioRenderer _: AudioRenderer) {
        wait(at: .add)
        registered.mutate { $0 = true }
    }

    override func remove(audioRenderer _: AudioRenderer) {
        wait(at: .remove)
        registered.mutate { $0 = false }
    }

    private func wait(at point: Gate) {
        let armed = gate.mutate { gate in
            defer { if gate == point { gate = .none } }
            return gate == point
        }
        guard armed else { return }
        held.mutate { $0 = true }
        _ = resume.wait(timeout: .now() + 10)
    }
}
