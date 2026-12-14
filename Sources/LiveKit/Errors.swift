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

public enum LiveKitErrorType: Int, Sendable {
    case unknown = 0
    case cancelled = 100
    case timedOut = 101
    case failedToParseUrl = 102
    case failedToConvertData = 103
    case invalidState = 104
    case invalidParameter = 105

    case webRTC = 201

    case network // Network issue
    case validation // Validation issue
    // HTTP 404 from validation endpoint; distinct from .validation so the
    // v1 → v0 RTC path fallback can fire without masking token/permission errors.
    case serviceNotFound

    // Server
    case duplicateIdentity = 500
    case serverShutdown = 501
    case participantRemoved = 502
    case roomDeleted = 503
    case stateMismatch = 504
    case joinFailure = 505
    case insufficientPermissions = 506

    //
    case serverPingTimedOut = 601

    // Device related
    case deviceNotFound = 701
    case captureFormatNotFound = 702
    case unableToResolveFPSRange = 703
    case capturerDimensionsNotResolved = 704
    case deviceAccessDenied = 705

    // Audio
    case audioEngine = 801
    case audioSession = 802
    case soundPlayer = 803

    case codecNotSupported = 901

    // Encryption
    case encryptionFailed = 1001
    case decryptionFailed = 1002

    // LiveKit Cloud
    case onlyForCloud = 1101
    case regionManager = 1102
}

extension LiveKitErrorType: CustomStringConvertible {
    public var description: String {
        switch self {
        case .unknown:
            "Unknown"
        case .cancelled:
            "Cancelled"
        case .timedOut:
            "Timed out"
        case .failedToParseUrl:
            "Failed to parse URL"
        case .failedToConvertData:
            "Failed to convert data"
        case .invalidState:
            "Invalid state"
        case .invalidParameter:
            "Invalid parameter"
        case .webRTC:
            "WebRTC error"
        case .network:
            "Network error"
        case .validation:
            "Validation error"
        case .serviceNotFound:
            "Service not found"
        case .duplicateIdentity:
            "Duplicate Participant identity"
        case .serverShutdown:
            "Server shutdown"
        case .participantRemoved:
            "Participant removed"
        case .roomDeleted:
            "Room deleted"
        case .stateMismatch:
            "Server state mismatch"
        case .joinFailure:
            "Server join failure"
        case .insufficientPermissions:
            "Insufficient permissions"
        case .serverPingTimedOut:
            "Server ping timed out"
        case .deviceNotFound:
            "Device not found"
        case .captureFormatNotFound:
            "Capture format not found"
        case .unableToResolveFPSRange:
            "Unable to resolve FPS range"
        case .capturerDimensionsNotResolved:
            "Capturer dimensions not resolved"
        case .deviceAccessDenied:
            "Device access denied"
        case .audioEngine:
            "Audio Engine Error"
        case .audioSession:
            "Audio Session Error"
        case .soundPlayer:
            "Sound Player Error"
        case .codecNotSupported:
            "Codec not supported"
        case .encryptionFailed:
            "Encryption failed"
        case .decryptionFailed:
            "Decryption failed"
        case .onlyForCloud:
            "Only for LiveKit Cloud"
        case .regionManager:
            "Region manager error"
        }
    }
}

@objcMembers
public class LiveKitError: NSError, @unchecked Sendable, Loggable {
    public let type: LiveKitErrorType
    public let message: String?
    public let internalError: Error?

    /// HTTP status this error was derived from, when it came from an HTTP response.
    /// Internal consumers branch on this rather than parsing `message`, which is a
    /// human-readable string with no stability guarantees.
    let statusCode: Int?

    @available(*, deprecated, renamed: "internalError")
    public var underlyingError: Error? { internalError }

    override public var underlyingErrors: [Error] {
        [internalError].compactMap(\.self)
    }

    /// The emitting guard already described this failure at its operational severity.
    @nonobjc let reported: Bool

    private static func _userInfo(type: LiveKitErrorType,
                                  message: String?,
                                  internalError: Error?) -> [String: Any]
    {
        var suffix = ""
        if let message {
            suffix = "(\(message))"
        } else if let internalError {
            suffix = "(\(internalError.localizedDescription))"
        }

        var userInfo: [String: Any] = [NSLocalizedDescriptionKey: String(describing: type) + suffix]
        if let internalError {
            userInfo[NSUnderlyingErrorKey] = internalError as NSError
        }
        return userInfo
    }

    public init(_ type: LiveKitErrorType,
                message: String? = nil,
                internalError: Error? = nil)
    {
        self.type = type
        self.message = message
        self.internalError = internalError
        statusCode = nil
        reported = false

        super.init(domain: "io.livekit.swift-sdk",
                   code: type.rawValue,
                   userInfo: Self._userInfo(type: type, message: message, internalError: internalError))
        logCreation()
    }

    /// Records the HTTP status alongside the error. Kept separate from the public initializer so
    /// that one's signature — and the public API surface — stays unchanged.
    init(_ type: LiveKitErrorType,
         message: String? = nil,
         internalError: Error? = nil,
         statusCode: Int?, reported: Bool = false)
    {
        self.type = type
        self.message = message
        self.internalError = internalError
        self.statusCode = statusCode
        self.reported = reported

        super.init(domain: "io.livekit.swift-sdk",
                   code: type.rawValue,
                   userInfo: Self._userInfo(type: type, message: message, internalError: internalError))
        if !reported { logCreation() }
    }

    /// The caller reports this failure with its own severity and Room context.
    @nonobjc convenience init(reported type: LiveKitErrorType, message: String? = nil, internalError: Error? = nil) {
        self.init(type, message: message, internalError: internalError, statusCode: nil, reported: true)
    }

    @TaskLocal private static var reportingCreation = false

    /// Logs the new error to the app's logger at debug level, never to telemetry: an initializer
    /// cannot tell whether the error will be thrown, logged where it is thrown, or dropped, nor
    /// which Room it belongs to. Expected cancellation logs nothing, and a wrapped `LiveKitError`
    /// is named by its type only, because its own creation logged its detail.
    @nonobjc private func logCreation() {
        guard !isCancellation, !Self.reportingCreation else { return }
        // Construction can occur under an SDK or caller lock. Invoke arbitrary app code after
        // leaving that stack. A logger that itself constructs an error must not feed back here.
        Self.creationLog.submit { [self] skipped in
            Self.$reportingCreation.withValue(true) {
                log("Created \(type)\(message.map { ": \($0)" } ?? "")\(Self.cause(internalError))", .debug)
                if skipped > 0 {
                    log("Skipped \(skipped) error creation records: the logger fell behind", .debug)
                }
            }
        }
    }

    /// Bounds the creation records waiting for the app's logger, whatever the error rate or logger
    /// speed. When 64 records wait, a new error's record is dropped: the app's logger then gets a
    /// debug line with the number dropped, after the next record that runs. Only these debug
    /// records can drop. Warnings, errors and telemetry never pass through this queue.
    private static let creationLog = BoundedLogQueue(label: "io.livekit.error-creation", limit: 64)

    @nonobjc private static func cause(_ error: Error?) -> String {
        switch error {
        case let error as LiveKitError: ", wrapping \(error.type)"
        case let error?: ", caused by \(error)"
        case nil: ""
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

extension LiveKitError {
    static func from(error: Error?) -> LiveKitError? {
        guard let error else { return nil }
        if let error = error as? LiveKitError {
            return error
        }

        if error is CancellationError {
            return LiveKitError(.cancelled)
        }

        if error.isNetworkError {
            return LiveKitError(.network, internalError: error)
        }

        log("Uncategorized error for: \(String(describing: error))")
        return LiveKitError(.unknown)
    }

    static func from(reason: Livekit_DisconnectReason) -> LiveKitError {
        LiveKitError(reason.toLKType())
    }
}

extension Error {
    /// Returns `true` for a task's cancellation, in its Swift or SDK form, also when wrapped in a ``LiveKitError``.
    var isCancellation: Bool {
        guard let error = self as? LiveKitError else { return self is CancellationError }
        return error.type == .cancelled || error.internalError?.isCancellation == true
    }

    /// An expected end of a task or an orderly peer WebSocket close.
    var isExpectedLogEnd: Bool {
        if isCancellation || (self as? URLError)?.code == .cancelled { return true }
        if let close = self as? WebSocketClosedByPeer { return close.code == 1000 || close.code == 1001 }
        return (self as? LiveKitError)?.internalError?.isExpectedLogEnd == true
    }

    /// Returns `true` for URLError, CFNetwork, and POSIX socket errors.
    var isNetworkError: Bool {
        if self is URLError { return true }
        let nsError = self as NSError
        switch nsError.domain {
        case NSURLErrorDomain,
             // CFNetwork errors (SSL/TLS failures, proxy issues, etc.)
             "kCFErrorDomainCFNetwork":
            return true
        case NSPOSIXErrorDomain:
            // Only whitelist known socket-related POSIX codes; non-network
            // errors (ENOMEM, EACCES, …) should not be classified as network errors.
            let socketCodes: Set<Int32> = [
                ECONNREFUSED, ECONNRESET, ECONNABORTED,
                ETIMEDOUT, ENETUNREACH, ENETDOWN,
                EHOSTUNREACH, EPIPE, ENOTCONN,
            ]
            return socketCodes.contains(Int32(nsError.code))
        default:
            return false
        }
    }

    /// Returns `true` for errors that should trigger region failover: network issues, timeouts,
    /// and the 403 LiveKit Cloud uses to signal project-level region pinning.
    ///
    /// Cloud returns 403 on the RTC paths when the project is not allowed in the region the client
    /// geo-routed to, leaving `/settings/regions` reachable so the client can discover its allowed
    /// regions and connect there. That arrives here as `.validation`, which is otherwise terminal,
    /// so it has to be admitted on the status.
    ///
    /// We key on the status rather than the server's message because that message is an unversioned
    /// human-readable string; matching it would let a copy edit break already-shipped clients. A 401
    /// stays terminal — no other region will accept a token this one rejected — as does the 404 that
    /// surfaces as `.serviceNotFound`. If a 403 really was a permissions failure rather than region
    /// pinning, every region attempt fails the same way and the original error still surfaces.
    var isRetryableForRegionFailover: Bool {
        if let liveKitError = self as? LiveKitError {
            switch liveKitError.type {
            case .network, .timedOut:
                return true
            case .validation:
                return liveKitError.statusCode == 403
            default:
                return false
            }
        }

        return isNetworkError
    }
}

extension Livekit_DisconnectReason {
    func toLKType() -> LiveKitErrorType {
        switch self {
        case .clientInitiated: .cancelled
        case .duplicateIdentity: .duplicateIdentity
        case .serverShutdown: .serverShutdown
        case .participantRemoved: .participantRemoved
        case .roomDeleted: .roomDeleted
        case .stateMismatch: .stateMismatch
        case .joinFailure: .joinFailure
        default: .unknown
        }
    }
}

// MARK: - LocalizedError

// Conform to LocalizedError for convenience with SwiftUI etc.
extension LiveKitError: LocalizedError {
    public var errorDescription: String? {
        // Simply return description for now
        description
    }
}
