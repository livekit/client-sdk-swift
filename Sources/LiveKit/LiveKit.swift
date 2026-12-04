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

internal import LiveKitFFI
internal import LiveKitWebRTC
import Foundation

/// The open source platform for real-time communication.
///
/// See [LiveKit's Online Docs](https://docs.livekit.io/) for more information.
///
/// Comments are written in [DocC](https://developer.apple.com/documentation/docc) compatible format.
/// With Xcode 13 and above you can build documentation right into your Xcode documentation viewer by chosing
/// **Product** >  **Build Documentation** from Xcode's menu.
///
/// Download the [Multiplatform SwiftUI Example](https://github.com/livekit/multiplatform-swiftui-example)
/// to try out the features.
@objcMembers
public class LiveKitSDK: NSObject, Loggable {
    override private init() {}

    @objc(sdkVersion)
    public static let version = "2.20.1"
    static let ffiVersion = buildVersion()

    fileprivate struct State {
        var logger: any Logger = OSLogger()
        var tracing: any Tracing = LoggingTracer()
    }

    fileprivate static let state = StateSync(State())

    /// Set a custom ``Tracing`` implementation to capture operation timing.
    ///
    /// The default ``LoggingTracer`` logs completed spans at debug level.
    /// Provide a custom implementation to capture timing data
    /// programmatically (e.g., for benchmarks).
    ///
    /// - Note: This method must be called before any Room operations
    /// e.g. in the `App.init()` or `AppDelegate/SceneDelegate`
    public static func setTracing(_ tracing: any Tracing) {
        state.mutate { $0.tracing = tracing }
    }

    /// Opts this process out of client telemetry, for the rest of the process.
    ///
    /// Collection stops when this returns, in existing Rooms too, and Rooms created afterwards
    /// collect nothing. Telemetry cannot be turned on again in this process.
    ///
    /// Deleting everything not yet sent (queued, open, or cached on disk by this launch or an
    /// earlier one) then starts in the background. The deletion is best effort: this call does
    /// not wait for it or report its result, and it can fail, leaving files behind. An upload
    /// already in progress can still reach the server, and data already sent cannot be recalled.
    ///
    /// This call can wait for telemetry work that another thread already started, for example
    /// the first Room's telemetry setup, or a statistics request or sample that is starting.
    /// That wait has no time limit of its own.
    ///
    /// The choice is not remembered across launches.
    ///
    /// - Note: Call this at every launch, before creating any Room,
    /// e.g. in the `App.init()` or `AppDelegate/SceneDelegate`.
    /// A later call still stops collection in the Rooms that exist.
    /// Creating a Room never waits for the deletion.
    public static func disableTelemetry() {
        Telemetry.disable()
    }

    /// Set a custom logger for the SDK
    /// - Note: This method must be called before any other logging is done
    /// e.g. in the `App.init()` or `AppDelegate/SceneDelegate`
    public static func setLogger(_ logger: any Logger) {
        state.mutate { $0.logger = logger }
    }

    /// Adjust the minimum log level for the default `OSLogger`
    /// - Note: This method must be called before any other logging is done
    /// e.g. in the `App.init()` or `AppDelegate/SceneDelegate`
    public static func setLogLevel(_ level: LogLevel) {
        setLogger(OSLogger(minLevel: level))
    }

    /// Disable logging for the SDK
    /// - Note: This method must be called before any other logging is done
    /// e.g. in the `App.init()` or `AppDelegate/SceneDelegate`
    public static func disableLogging() {
        setLogger(DisabledLogger())
    }

    @available(*, deprecated, renamed: "setLogLevel")
    public static func setLoggerStandardOutput() {
        setLogLevel(.debug)
    }

    /// Notify the SDK to start initializing for faster connection/publishing later on. This is non-blocking.
    public static func prepare() {
        // TODO: Add RTC related initializations
        DeviceManager.prepare()
    }
}

// Lazily initialized to the first logger
let sharedLogger = LiveKitSDK.state.logger

// Lazily initialized to the first tracing
let sharedTracing = LiveKitSDK.state.tracing
