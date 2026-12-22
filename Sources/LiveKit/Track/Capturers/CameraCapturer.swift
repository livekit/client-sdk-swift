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

// swiftlint:disable file_length

internal import LiveKitWebRTC
@preconcurrency import AVFoundation
import Foundation

#if canImport(ReplayKit)
import ReplayKit
#endif

public class CameraCapturer: VideoCapturer, @unchecked Sendable {
    /// Current device used for capturing
    @objc
    public var device: AVCaptureDevice? { _cameraCapturerState.device }

    /// Current position of the device
    public var position: AVCaptureDevice.Position { _cameraCapturerState.device?.position ?? _cameraCapturerState.options.position }

    @objc
    public var options: CameraCaptureOptions { _cameraCapturerState.options }

    @objc
    public static func captureDevices() async throws -> [AVCaptureDevice] {
        try await DeviceManager.shared.devices()
    }

    /// Checks whether both front and back capturing devices exist, and can be switched.
    @objc
    public static func canSwitchPosition() async throws -> Bool {
        let devices = try await captureDevices()
        return devices.contains(where: { $0.position == .front }) &&
            devices.contains(where: { $0.position == .back })
    }

    public var isMultitaskingAccessSupported: Bool {
        #if (os(iOS) || os(tvOS)) && !targetEnvironment(macCatalyst)
        if #available(iOS 16, *, tvOS 17, *) {
            capturer.captureSession.beginConfiguration()
            defer { capturer.captureSession.commitConfiguration() }
            return capturer.captureSession.isMultitaskingCameraAccessSupported
        }
        #endif
        return false
    }

    public var isMultitaskingAccessEnabled: Bool {
        get {
            #if (os(iOS) || os(tvOS)) && !targetEnvironment(macCatalyst)
            if #available(iOS 16, *, tvOS 17, *) {
                return capturer.captureSession.isMultitaskingCameraAccessEnabled
            }
            #endif
            return false
        }
        set {
            #if (os(iOS) || os(tvOS)) && !targetEnvironment(macCatalyst)
            if #available(iOS 16, *, tvOS 17, *) {
                capturer.captureSession.isMultitaskingCameraAccessEnabled = newValue
            }
            #endif
        }
    }

    struct State {
        var options: CameraCaptureOptions
        var device: AVCaptureDevice?
    }

    var _cameraCapturerState: StateSync<State>

    // Used to hide LKRTCVideoCapturerDelegate symbol
    private let adapter: VideoCapturerDelegateAdapter

    public var captureSession: AVCaptureSession {
        capturer.captureSession
    }

    private var isMultiCamSession: Bool {
        #if os(iOS) || os(tvOS)
        captureSession is AVCaptureMultiCamSession
        #else
        false
        #endif
    }

    // RTCCameraVideoCapturer used internally for now
    private let capturer: LKRTCCameraVideoCapturer

    init(delegate: LKRTCVideoCapturerDelegate,
         options: CameraCaptureOptions,
         processor: VideoProcessor? = nil)
    {
        _cameraCapturerState = StateSync(State(options: options))
        let adapter = VideoCapturerDelegateAdapter()
        self.adapter = adapter
        capturer = LKRTCCameraVideoCapturer(delegate: adapter)
        super.init(delegate: delegate, processor: processor)
        adapter.cameraCapturer = self

        log("isMultitaskingAccessSupported: \(isMultitaskingAccessSupported)", .info)
    }

    /// Switches the camera position between `.front` and `.back` if supported by the device.
    ///
    /// - Note: Each queued switch chooses the opposite of the current position when its turn begins.
    ///   Overlapping calls run in order. To get one flip per gesture, disable or debounce the control
    ///   until the call returns.
    ///
    /// ```swift
    /// struct FlipCameraButton: View {
    ///     let capturer: CameraCapturer
    ///     @State private var isFlipping = false
    ///
    ///     var body: some View {
    ///         Button("Flip Camera", action: flip)
    ///             .disabled(isFlipping)
    ///     }
    ///
    ///     private func flip() {
    ///         isFlipping = true
    ///         Task {
    ///             defer { isFlipping = false }
    ///             _ = try? await capturer.switchCameraPosition()
    ///         }
    ///     }
    /// }
    /// ```
    @objc
    @discardableResult
    public func switchCameraPosition() async throws -> Bool {
        try await restart {
            let position = self.position
            // Cannot toggle if current position is unknown
            guard position != .unspecified else {
                self.log("Failed to toggle camera position", .error)
                throw LiveKitError(.invalidState, message: "Failed to toggle camera position")
            }
            return self.options.copyWith(device: .value(nil), position: .value(position == .front ? .back : .front))
        }
    }

    /// Sets the camera's position to `.front` or `.back` when supported.
    @objc
    @discardableResult
    public func set(cameraPosition position: AVCaptureDevice.Position) async throws -> Bool {
        log("set(cameraPosition:) \(position)")
        return try await restart { self.options.copyWith(device: .value(nil), position: .value(position)) }
    }

    /// Sets new options at runtime and resstarts capturing.
    @objc
    @discardableResult
    public func set(options newOptions: CameraCaptureOptions) async throws -> Bool {
        try await restart { newOptions }
    }

    private func restart(with makeOptions: @escaping @Sendable () throws -> CameraCaptureOptions) async throws -> Bool {
        try await restartSerialRunner.run {
            let newOptions = try makeOptions()
            self.log("set(options:) \(newOptions)")
            self._cameraCapturerState.mutate { $0.options = newOptions }
            _ = try await self.stopCapture()
            return try await self.startCapture()
        }
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    override public func startCapture() async throws -> Bool {
        let didStart = try await super.startCapture()

        // Already started
        guard didStart else { return false }

        let preferredPixelFormat = capturer.preferredOutputPixelFormat()
        log("CameraCapturer.preferredPixelFormat: \(preferredPixelFormat.toString())")

        // TODO: FaceTime Camera for macOS uses .unspecified, fall back to first device
        var device: AVCaptureDevice? = options.device

        if device == nil {
            var devices: [AVCaptureDevice]
            if isMultiCamSession {
                // Get the list of devices already on the shared multi-cam session.
                let existingDevices = captureSession.inputs.compactMap { $0 as? AVCaptureDeviceInput }.map(\.device)
                log("Existing multiCam devices: \(existingDevices)")
                // Compute other multi-cam compatible devices.
                devices = try await DeviceManager.shared.multiCamCompatibleDevices(for: Set(existingDevices))
                log("Compatible multiCam devices: \(devices)")
            } else {
                devices = try await CameraCapturer.captureDevices()
            }

            #if !os(visionOS)
            // Filter by deviceType if specified in options.
            if let deviceType = options.deviceType {
                devices = devices.filter { $0.deviceType == deviceType }
            }
            #endif

            device = devices.first { $0.position == self.options.position } ?? devices.sortedByFacingPositionPriority().first
        }

        guard let device else {
            log("No camera video capture devices available", .error)
            throw LiveKitError(.deviceNotFound, message: "No camera video capture devices available")
        }

        // list of all formats in order of dimensions size
        // AVFoundation query (`device.formats`), no libwebrtc proxy: nothing to wait on.
        let formats = LKRTCCameraVideoCapturer.supportedFormats(for: device)
        // create an array of sorted touples by dimensions size
        let sortedFormats = formats.map { (format: $0, dimensions: Dimensions(from: CMVideoFormatDescriptionGetDimensions($0.formatDescription))) }
            .sorted { $0.dimensions.area < $1.dimensions.area }

        log("sortedFormats: \(sortedFormats.map { "(dimensions: \(String(describing: $0.dimensions)), \(String(describing: $0.format.toDebugString()))" }), target dimensions: \(options.dimensions)")

        // default to the largest supported dimensions (backup)
        var selectedFormat = sortedFormats.last
        var selectedPredicateName: String?

        if let preferredFormat = options.preferredFormat,
           let foundFormat = sortedFormats.first(where: { $0.format == preferredFormat })
        {
            // Use the preferred capture format if specified in options
            selectedFormat = foundFormat
            selectedPredicateName = "preferred"
        } else {
            let targetDimensions = options.dimensions
            let targetFps = options.fps

            typealias FormatTuple = (format: AVCaptureDevice.Format, dimensions: Dimensions)

            func manhattanDistance(_ format: FormatTuple) -> Int {
                let widthDiff = abs(format.dimensions.width - targetDimensions.width)
                let heightDiff = abs(format.dimensions.height - targetDimensions.height)
                return Int(widthDiff) + Int(heightDiff)
            }

            let any: (FormatTuple) -> Bool = { _ in true }
            let matchesFps: (FormatTuple) -> Bool = { $0.format.fpsRange().contains(targetFps) }
            let matchesAspectRatio: (FormatTuple) -> Bool = {
                let sourceRatio = Double($0.dimensions.width) / Double($0.dimensions.height)
                let targetRatio = Double(targetDimensions.width) / Double(targetDimensions.height)
                return abs(sourceRatio - targetRatio) / targetRatio < CGFloat.aspectRatioTolerance
            }
            let supportsMultiCam: (FormatTuple) -> Bool = { $0.format.filterForMultiCamSupport }
            let byManhattanDistance: (FormatTuple, FormatTuple) -> Bool = { manhattanDistance($0) < manhattanDistance($1) }

            var criteria: [(name: String, filter: (FormatTuple) -> Bool)] = isMultiCamSession ? [
                (name: "multiCam, aspectRatio, fps", filter: { supportsMultiCam($0) && matchesAspectRatio($0) && matchesFps($0) }),
                (name: "multiCam, aspectRatio", filter: { supportsMultiCam($0) && matchesAspectRatio($0) }),
                (name: "multiCam, fps", filter: { supportsMultiCam($0) && matchesFps($0) }),
                (name: "multiCam", filter: supportsMultiCam),
            ] : []

            criteria.append(contentsOf: [
                (name: "aspectRatio, fps", filter: { matchesAspectRatio($0) && matchesFps($0) }),
                (name: "aspectRatio", filter: matchesAspectRatio),
                (name: "fps", filter: matchesFps),
                (name: "(fallback)", filter: any),
            ])

            for (name, filter) in criteria {
                if let foundFormat = sortedFormats.sorted(by: byManhattanDistance).first(where: filter) {
                    selectedFormat = foundFormat
                    selectedPredicateName = name
                    break
                }
            }
        }

        if let selectedPredicateName {
            log("Format selected using predicate: \(selectedPredicateName)")
        }

        // format should be resolved at this point
        guard let selectedFormat else {
            log("Unable to resolve capture format", .error)
            throw LiveKitError(.captureFormatNotFound, message: "Unable to resolve capture format")
        }

        let fpsRange = selectedFormat.format.fpsRange()

        // this should never happen
        guard fpsRange != 0 ... 0 else {
            log("Unable to determine supported fps range for format: \(selectedFormat)", .error)
            throw LiveKitError(.unableToResolveFPSRange, message: "Unable to determine supported fps range for format: \(selectedFormat)")
        }

        // default to fps in options
        var selectedFps = options.fps

        if !fpsRange.contains(selectedFps) {
            // log a warning, but continue
            log("requested fps: \(options.fps) is out of range: \(fpsRange) and will be clamped", .warning)
            // clamp to supported fps range
            selectedFps = selectedFps.clamped(to: fpsRange)
        }

        log("starting camera capturer device: \(device), format: \(selectedFormat), fps: \(selectedFps)(\(fpsRange))", .info)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            capturer.startCapture(with: device, format: selectedFormat.format, fps: selectedFps) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }

        // Update internal vars
        _cameraCapturerState.mutate {
            $0.device = device
            // Persist the resolved position so reconnects re-select the same camera.
            if device.position != .unspecified, $0.options.position != device.position {
                $0.options = $0.options.copyWith(position: .value(device.position))
            }
        }

        return true
    }

    override public func stopCapture() async throws -> Bool {
        let didStop = try await super.stopCapture()

        // Already stopped
        guard didStop else { return false }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            capturer.stopCapture {
                continuation.resume()
            }
        }

        // Update internal vars
        set(dimensions: nil)
        // Reset state
        _cameraCapturerState.mutate { $0 = State(options: $0.options) }

        return true
    }
}

class VideoCapturerDelegateAdapter: NSObject, LKRTCVideoCapturerDelegate, Loggable {
    weak var cameraCapturer: CameraCapturer?

    func capturer(_ capturer: LKRTCVideoCapturer, didCapture frame: LKRTCVideoFrame) {
        guard let cameraCapturer else { return }

        var frame = frame
        let adaptOutputFormatEnabled = (frame.width != cameraCapturer.options.dimensions.width || frame.height != cameraCapturer.options.dimensions.height)
        if adaptOutputFormatEnabled, let newFrame = frame.cropAndScaleFromCenter(targetWidth: cameraCapturer.options.dimensions.width,
                                                                                 targetHeight: cameraCapturer.options.dimensions.height)
        {
            frame = newFrame
        }

        // Pass frame to video source
        cameraCapturer.capture(frame: frame, capturer: capturer, device: cameraCapturer.device, options: cameraCapturer.options)
    }
}

public extension LocalVideoTrack {
    @available(*, deprecated, message: "Blocks the calling thread until WebRTC's factory responds; use the async variant instead.")
    @objc
    static func createCameraTrack() -> LocalVideoTrack {
        _createCameraTrack(name: nil, options: nil, reportStatistics: false, processor: nil)
    }

    @available(*, deprecated, message: "Blocks the calling thread until WebRTC's factory responds; use the async variant instead.")
    @objc
    static func createCameraTrack(name: String? = nil,
                                  options: CameraCaptureOptions? = nil,
                                  reportStatistics: Bool = false,
                                  processor: VideoProcessor? = nil) -> LocalVideoTrack
    {
        _createCameraTrack(name: name, options: options, reportStatistics: reportStatistics, processor: processor)
    }

    /// Creates a camera track on the RTC executor: the calling task suspends instead of
    /// blocking its thread on WebRTC's factory.
    @objc
    static func createCameraTrack(name: String? = nil,
                                  options: CameraCaptureOptions? = nil,
                                  reportStatistics: Bool = false,
                                  processor: VideoProcessor? = nil) async -> LocalVideoTrack
    {
        // VideoProcessor is not Sendable; the capturer takes sole ownership on the executor.
        nonisolated(unsafe) let processor = processor
        return await RTC.run { _createCameraTrack(name: name, options: options, reportStatistics: reportStatistics, processor: processor) }
    }

    internal static func _createCameraTrack(name: String?,
                                            options: CameraCaptureOptions?,
                                            reportStatistics: Bool,
                                            processor: VideoProcessor?) -> LocalVideoTrack
    {
        let videoSource = RTC.createVideoSource(forScreenShare: false)
        let capturer = CameraCapturer(delegate: videoSource,
                                      options: options ?? CameraCaptureOptions(),
                                      processor: processor)
        return LocalVideoTrack(name: name ?? Track.cameraName,
                               source: .camera,
                               capturer: capturer,
                               videoSource: videoSource,
                               reportStatistics: reportStatistics)
    }
}

extension AVCaptureDevice.Position: Swift.CustomStringConvertible {
    public var description: String {
        switch self {
        case .front: ".front"
        case .back: ".back"
        case .unspecified: ".unspecified"
        default: "unknown"
        }
    }
}

extension AVFrameRateRange {
    // convert to a ClosedRange
    func toRange() -> ClosedRange<Int> {
        Int(minFrameRate) ... Int(maxFrameRate)
    }
}

extension AVCaptureDevice.Format {
    // computes a ClosedRange of supported FPSs for this format
    func fpsRange() -> ClosedRange<Int> {
        videoSupportedFrameRateRanges.map { $0.toRange() }.reduce(into: 0 ... 0) { result, current in
            result = merge(range: result, with: current)
        }
    }

    // Used for filtering.
    // Only include multi-cam supported devices if in multi-cam mode. Otherwise, always include the devices.
    var filterForMultiCamSupport: Bool {
        #if os(iOS) || os(tvOS)
        AVCaptureMultiCamSession.isMultiCamSupported ? isMultiCamSupported : true
        #else
        true
        #endif
    }
}

extension LKRTCVideoFrame {
    func cropAndScaleFromCenter(
        targetWidth: Int32,
        targetHeight: Int32,
    ) -> LKRTCVideoFrame? {
        // Ensure target dimensions don't exceed source dimensions
        let scaleWidth: Int32
        let scaleHeight: Int32

        if targetWidth > width || targetHeight > height {
            // Calculate scale factor to fit within source dimensions
            let widthScale = Double(targetWidth) / Double(width) // Scale down factor
            let heightScale = Double(targetHeight) / Double(height)
            let scale = max(widthScale, heightScale)

            // Apply scale to target dimensions
            scaleWidth = Int32(Double(targetWidth) / scale)
            scaleHeight = Int32(Double(targetHeight) / scale)
        } else {
            scaleWidth = targetWidth
            scaleHeight = targetHeight
        }

        // Calculate aspect ratios
        let sourceRatio = Double(width) / Double(height)
        let targetRatio = Double(scaleWidth) / Double(scaleHeight)

        guard targetRatio.isFinite else { return nil }

        // Calculate crop dimensions
        let (cropWidth, cropHeight): (Int32, Int32)
        if sourceRatio > targetRatio {
            // Source is wider - crop width
            cropHeight = height
            cropWidth = Int32(Double(height) * targetRatio)
        } else {
            // Source is taller - crop height
            cropWidth = width
            cropHeight = Int32(Double(width) / targetRatio)
        }

        // Calculate center offsets
        let offsetX = (width - cropWidth) / 2
        let offsetY = (height - cropHeight) / 2

        guard let newBuffer = buffer.cropAndScale?(
            with: offsetX,
            offsetY: offsetY,
            cropWidth: cropWidth,
            cropHeight: cropHeight,
            scaleWidth: scaleWidth,
            scaleHeight: scaleHeight,
        ) else { return nil }

        return LKRTCVideoFrame(buffer: newBuffer, rotation: rotation, timeStampNs: timeStampNs)
    }
}
