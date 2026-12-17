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

public extension Room {
    /// Registers a handler for incoming byte streams matching the given topic.
    ///
    /// ```swift
    /// try await room.registerByteStreamHandler(for: "files") { reader, sender in
    ///     Task {
    ///         for await progress in reader.progress {
    ///             print("Received \(Int((progress.fraction ?? 0) * 100))%")
    ///         }
    ///     }
    ///     let fileURL = try await reader.writeToFile()
    ///     // Once the stream has ended, the info also holds the attributes it closed with.
    ///     print("\(sender) sent \(fileURL.lastPathComponent), \(reader.info.attributes)")
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - topic: Topic identifier that filters which streams will be handled.
    ///     Only streams with a matching topic will trigger the handler.
    ///   - onNewStream: Handler that is invoked whenever a remote participant
    ///     opens a new stream with the matching topic. The handler receives a
    ///     ``ByteStreamReader`` for consuming the stream data and the identity of
    ///     the remote participant who initiated the stream.
    ///
    /// - Note: Each stream gets its own background task, so handlers can run at the same time,
    ///   also for two streams on the same topic. A handler is not on the main actor; hop there for
    ///   UI work.
    ///
    func registerByteStreamHandler(for topic: String, onNewStream: @escaping ByteStreamHandler) async throws {
        guard !topic.hasPrefix(Room.reservedTopicPrefix) else {
            throw LiveKitError(.invalidParameter,
                               message: "Stream topic prefix '\(Room.reservedTopicPrefix)' is reserved for internal SDK use")
        }
        try dataStreams.registerByteStreamHandler(for: topic, onNewStream)
    }

    /// Registers a handler for incoming text streams matching the given topic.
    ///
    /// - Parameters:
    ///   - topic: Topic identifier that filters which streams will be handled.
    ///     Only streams with a matching topic will trigger the handler.
    ///   - onNewStream: Handler that is invoked whenever a remote participant
    ///     opens a new stream with the matching topic. The handler receives a
    ///     ``TextStreamReader`` for consuming the stream data and the identity of
    ///     the remote participant who initiated the stream.
    ///
    /// - Note: Each stream gets its own background task, so handlers can run at the same time,
    ///   also for two streams on the same topic. To process the streams on a topic in arrival order,
    ///   use ``registerTextStreamHandler(for:ordered:onNewStream:)``. A handler is not on the main
    ///   actor; hop there for UI work.
    ///
    func registerTextStreamHandler(for topic: String, onNewStream: @escaping TextStreamHandler) async throws {
        guard !topic.hasPrefix(Room.reservedTopicPrefix) else {
            throw LiveKitError(.invalidParameter,
                               message: "Stream topic prefix '\(Room.reservedTopicPrefix)' is reserved for internal SDK use")
        }
        try dataStreams.registerTextStreamHandler(for: topic, onNewStream)
    }

    /// Registers a handler for incoming text streams matching the given topic, optionally running
    /// handlers in the order the streams arrived.
    ///
    /// Use `ordered: true` when a sender emits a sequence of streams on one topic, for example one
    /// `sendText` call per incremental update, and the receiver must process them in that order:
    ///
    /// ```swift
    /// try await room.registerTextStreamHandler(for: "deltas", ordered: true) { reader, _ in
    ///     let delta = try await reader.readAll()
    ///     await MainActor.run { label.text = (label.text ?? "") + delta }
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - topic: Topic identifier that filters which streams will be handled.
    ///     Only streams with a matching topic will trigger the handler.
    ///   - ordered: When `true`, a stream that opens after an earlier stream on the same topic has
    ///     closed does not start its handler until the earlier handler returns. Streams that overlap
    ///     on the wire still run concurrently, so a long-lived stream does not delay later ones.
    ///     When `false`, this behaves like ``registerTextStreamHandler(for:onNewStream:)``.
    ///   - onNewStream: Handler that is invoked whenever a remote participant
    ///     opens a new stream with the matching topic. The handler receives a
    ///     ``TextStreamReader`` for consuming the stream data and the identity of
    ///     the remote participant who initiated the stream.
    ///
    /// - Note: With `ordered: true`, a handler that does not return holds back every later stream on
    ///   its topic. Return once the stream is consumed, and move long-running work out of the
    ///   handler. A handler is not on the main actor; hop there for UI work.
    ///
    func registerTextStreamHandler(for topic: String, ordered: Bool, onNewStream: @escaping TextStreamHandler) async throws {
        guard !topic.hasPrefix(Room.reservedTopicPrefix) else {
            throw LiveKitError(.invalidParameter,
                               message: "Stream topic prefix '\(Room.reservedTopicPrefix)' is reserved for internal SDK use")
        }
        try dataStreams.registerTextStreamHandler(for: topic, ordered: ordered, onNewStream)
    }

    /// Unregisters a byte stream handler that was previously registered for the given topic.
    ///
    /// Calls on a reserved `lk.rpc*` topic are a silent no-op so user code can't accidentally
    /// disable internal SDK dispatch.
    @objc
    func unregisterByteStreamHandler(for topic: String) async {
        guard !topic.hasPrefix(Room.reservedTopicPrefix) else { return }
        dataStreams.unregisterByteStreamHandler(for: topic)
    }

    /// Unregisters a text stream handler that was previously registered for the given topic.
    ///
    /// Calls on a reserved `lk.rpc*` topic are a silent no-op so user code can't accidentally
    /// disable internal SDK dispatch.
    @objc
    func unregisterTextStreamHandler(for topic: String) async {
        guard !topic.hasPrefix(Room.reservedTopicPrefix) else { return }
        dataStreams.unregisterTextStreamHandler(for: topic)
    }
}

// MARK: - Handler type aliases

/// Handler for incoming byte data streams.
public typealias ByteStreamHandler = @Sendable (ByteStreamReader, Participant.Identity) async throws -> Void

/// Handler for incoming text data streams.
public typealias TextStreamHandler = @Sendable (TextStreamReader, Participant.Identity) async throws -> Void

extension Room {
    /// Reserved data-stream topic prefix for RPC v2 (`lk.rpc_request` / `lk.rpc_response`,
    /// and any future `lk.rpc_*` topics). The broader `lk.*` namespace is convention-only
    /// — other internal features (chat, transcription, etc.) bypass the public API by
    /// going through ``DataStreams`` directly and aren't enforced here.
    static let reservedTopicPrefix = "lk.rpc"
}

// MARK: - Objective-C Compatibility

public extension Room {
    @objc
    @available(*, deprecated, message: "Use async registerByteStreamHandler(for:onNewStream:) method instead.")
    func registerByteStreamHandler(
        for topic: String,
        onNewStream: @Sendable @escaping (ByteStreamReader, Participant.Identity) -> Void,
        onError: (@Sendable (Error) -> Void)?,
    ) {
        Task {
            do { try await registerByteStreamHandler(for: topic, onNewStream: onNewStream) } catch { onError?(error) }
        }
    }

    @objc
    @available(*, deprecated, message: "Use async registerTextStreamHandler(for:onNewStream:) method instead.")
    func registerTextStreamHandler(
        for topic: String,
        onNewStream: @Sendable @escaping (TextStreamReader, Participant.Identity) -> Void,
        onError: (@Sendable (Error) -> Void)?,
    ) {
        Task {
            do { try await registerTextStreamHandler(for: topic, onNewStream: onNewStream) } catch { onError?(error) }
        }
    }
}
