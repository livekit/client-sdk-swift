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
@testable import LiveKit
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

/// Holds its first real stop open, as `CameraCapturer` does while the capture session tears down.
private final class GatedStopCapturer: VideoCapturer, @unchecked Sendable {
    let stopEntered = AsyncCompleter<Void>(label: "stopEntered", defaultTimeout: 5)
    let releaseStop = AsyncCompleter<Void>(label: "releaseStop", defaultTimeout: 5)

    override func stopCapture() async throws -> Bool {
        guard try await super.stopCapture() else { return false }
        stopEntered.resume(returning: ())
        try await releaseStop.wait()
        return true
    }
}

/// Starts and stops no device, records the position of each start, and holds its first stop open.
private final class FakeCameraCapturer: CameraCapturer, @unchecked Sendable {
    let stopEntered = AsyncCompleter<Void>(label: "stopEntered", defaultTimeout: 5)
    let releaseStop = AsyncCompleter<Void>(label: "releaseStop", defaultTimeout: 5)
    let startedPositions = StateSync<[AVCaptureDevice.Position]>([])

    override func startCapture() async throws -> Bool {
        startedPositions.mutate { $0.append(options.position) }
        return true
    }

    override func stopCapture() async throws -> Bool {
        stopEntered.resume(returning: ())
        try await releaseStop.wait()
        return true
    }
}

@Suite(.tags(.media), TestLimits.unit)
struct VideoCapturerTests {
    @Test(.bug("https://github.com/livekit/client-sdk-swift/issues/1277"))
    func overlappingSwitchesFlipOncePerCall() async throws {
        let capturer = await RTC.run {
            FakeCameraCapturer(delegate: RTC.createVideoSource(forScreenShare: false), options: CameraCaptureOptions(position: .front))
        }

        let restart = Task { try await capturer.restartCapture() }
        try await capturer.stopEntered.wait()

        let firstCalling = AsyncCompleter<Void>(label: "firstCalling", defaultTimeout: 5)
        let secondCalling = AsyncCompleter<Void>(label: "secondCalling", defaultTimeout: 5)
        let first = Task {
            firstCalling.resume(returning: ())
            return try await capturer.switchCameraPosition()
        }
        let second = Task {
            secondCalling.resume(returning: ())
            return try await capturer.switchCameraPosition()
        }
        try await firstCalling.wait()
        try await secondCalling.wait()
        // Lets both switches read the position they start from while the restart still holds the capturer.
        try await Task.sleep(nanoseconds: 100_000_000)
        capturer.releaseStop.resume(returning: ())

        #expect(try await restart.value)
        #expect(try await first.value)
        #expect(try await second.value)
        #expect(capturer.startedPositions.copy() == [.front, .back, .front])
        #expect(capturer.position == .front)
    }

    @Test(.bug("https://github.com/livekit/client-sdk-swift/issues/1277"))
    func overlappingRestartsLeaveCapturerRestartable() async throws {
        let capturer = await RTC.run { GatedStopCapturer(delegate: RTC.createVideoSource(forScreenShare: false)) }
        #expect(try await capturer.startCapture())

        let first = Task { try await capturer.restartCapture() }
        try await capturer.stopEntered.wait()

        let secondCalling = AsyncCompleter<Void>(label: "secondCalling", defaultTimeout: 5)
        let secondDone = AsyncCompleter<Bool>(label: "secondDone", defaultTimeout: 5)
        let second = Task {
            secondCalling.resume(returning: ())
            let didRestart = try await capturer.restartCapture()
            secondDone.resume(returning: didRestart)
            return didRestart
        }
        try await secondCalling.wait()
        // Lets an unserialized second restart run to completion while the first one is still stopping.
        _ = try? await secondDone.wait(timeout: 0.2)
        capturer.releaseStop.resume(returning: ())

        #expect(try await first.value)
        #expect(try await second.value)
        #expect(capturer._state.startStopCounter == 1)

        #expect(try await capturer.restartCapture())
        #expect(capturer._state.startStopCounter == 1)

        #expect(try await capturer.stopCapture())
        #expect(capturer.captureState == .stopped)
    }
}
