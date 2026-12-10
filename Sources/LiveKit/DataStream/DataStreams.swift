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

internal import LiveKitFFI
import Foundation

// MARK: - DataStreams

/// Owns the topic→handler registry and routes Room/participant calls to the connection's UniFFI
/// data stream managers. Staged as ``IdleDependencies``, the room-scoped dependency tier, keeping
/// the subsystem off the Room's surface.
///
/// Unlike ``DataTracks``, this subsystem is **Room-scoped, not session-scoped**: stream handlers
/// (registered by the app, and by internal RPC/transcription wiring) must survive reconnects and be
/// registrable before connect, so the registry lives here for the Room's lifetime. The FFI managers
/// do not: see ``incoming``.
///
/// `@unchecked Sendable`: the only mutable state is the StateSync-guarded registry and the
/// back-references ``attach(room:)`` fills in before the room can be shared; the managers and
/// delegates are immutable after init. Not an actor — the UniFFI delegate callbacks are synchronous
/// and can't `await`.
final class DataStreams: NSObject, @unchecked Sendable, Loggable, TelemetryScoped {
    // Neither FFI manager is held here: both are owned by ``ConnectionDependencies`` and live
    // exactly as long as one connection. The incoming one because its payload cap is fixed at
    // construction (the FFI exposes no setter) from the options passed to `connect`; the outgoing
    // one so that dropping it closes the writers opened on that session — their next chunk would
    // otherwise reach the *next* session, whose receivers never saw the header. A full reconnect
    // keeps the connection, so it swaps the outgoing manager explicitly.
    //
    // Before connect and after disconnect there is neither, which is what a stream needs anyway:
    // a transport to travel on.
    private var incoming: LiveKitFFI.IncomingDataStreamManager? {
        room?._state.stage.connection?.incomingDataStreams
    }

    private func outgoing() throws -> LiveKitFFI.OutgoingDataStreamManager {
        guard let outgoing = room?._state.stage.connection?.outgoingDataStreams.copy().manager else {
            throw LiveKitError(.invalidState, message: "Room is not connected")
        }
        return outgoing
    }

    // Held weakly: the Room owns this coordinator, so the back-reference must not retain it. Used
    // for the room-level encryption type stamped onto stream info, and for logging: handlers run
    // detached, with no span to inherit, so their records go to the Room's trace.
    private weak var room: Room?
    var telemetryScope: TelemetryScope? { room?.telemetryScope }

    // The Swift-side handler registry. The FFI reports every opened stream regardless of topic
    // (`onByteStreamOpened`/`onTextStreamOpened`); we route by `info.topic` to these handlers.
    private let byteStreamHandlers = StateSync<[String: ByteStreamHandler]>([:])
    // Handler and ordering policy in one entry: dispatch resolves both from a single read, so a
    // stream can't open between them and take the unordered path on an ordered topic.
    private struct TextEntry {
        let handler: TextStreamHandler
        let isOrdered: Bool
    }

    private let textStreamHandlers = StateSync<[String: TextEntry]>([:])

    // Ordering is a wire *happens-before* relation: a stream that opened after another one closed
    // must have its handler run after that one's. Streams that overlap on the wire are concurrent
    // and must not delay each other — a live transcript arriving while an earlier message stream is
    // still open has to be delivered immediately.
    //
    // So a newly opened stream waits on `finishing` — handlers whose stream has already closed but
    // which haven't returned yet — and *not* on handlers of streams that are still open. `running`
    // holds the latter until the FFI reports the close, at which point the entry moves across.
    // Entries are removed when the handler returns, so neither map grows without bound.
    //
    // One lock for all of it: an open reads `finishing` and writes `running` + `openStreams`, a
    // close moves an entry between the first two, and a completion clears all three — they have to
    // agree.
    private struct OrderedHandlers {
        /// Which entry a close event should move, by the stream id the sender chose.
        struct OpenStream {
            let topic: String
            let token: UInt64
        }

        // Keyed by a token unique to the handler, not by stream id: nothing stops a sender from
        // reusing an id, and a successor must neither evict its predecessor's entry nor be evicted
        // by the predecessor's completion.
        var running: [String: [UInt64: Task<Void, Never>]] = [:]
        var finishing: [String: [UInt64: Task<Void, Never>]] = [:]
        var openStreams: [String: OpenStream] = [:]
        private var nextToken: UInt64 = 0

        mutating func makeToken() -> UInt64 {
            defer { nextToken &+= 1 }
            return nextToken
        }

        mutating func removeTopic(_ topic: String) {
            running[topic] = nil
            finishing[topic] = nil
            openStreams = openStreams.filter { $0.value.topic != topic }
        }
    }

    private let ordered = StateSync(OrderedHandlers())

    /// Supplies the back-reference, in `Room.init`'s second phase.
    ///
    /// Split from `init` because this subsystem is staged inside `Room.State` — built in the first
    /// phase, where `self` isn't available yet. Nothing can reach the room, and so nothing can reach
    /// this reference, until its initializer returns.
    func attach(room: Room) {
        self.room = room
    }

    /// Builds the connection-scoped incoming manager, wired back to this coordinator for stream
    /// dispatch. Called by ``ConnectionDependencies`` — topic routing (incl. the `lk.rpc` guard) is
    /// handled Swift-side here, so the manager itself carries no handler state.
    ///
    /// - Parameter maxPayloadByteLength: `nil` → the core's default cap. `DataStreamOptions`
    ///   normalizes negative values to `nil`, so the conversion below can't trap.
    static func makeIncomingManager(coordinator: DataStreams, maxPayloadByteLength: Int?) -> LiveKitFFI.IncomingDataStreamManager {
        let delegate = IncomingDelegate()
        delegate.coordinator = coordinator
        return LiveKitFFI.IncomingDataStreamManager(
            delegate: delegate,
            maxPayloadByteLength: maxPayloadByteLength.map { UInt64($0) },
        )
    }

    /// A connection's outgoing manager and the delegate it delivers through. Kept together so a full
    /// reconnect can retire the delegate of the manager it replaces.
    struct Outgoing: Sendable {
        let manager: LiveKitFFI.OutgoingDataStreamManager
        let delegate: OutgoingDelegate
    }

    /// Builds the connection-scoped outgoing manager. Called by ``ConnectionDependencies``; when it
    /// is released the FFI cancels the task draining its packets, so writers left open on the
    /// retired session fail their next write instead of emitting into the next one.
    static func makeOutgoing(room: Room) -> Outgoing {
        let delegate = OutgoingDelegate(room: room)
        let manager = LiveKitFFI.OutgoingDataStreamManager(delegate: delegate, registry: Registry(room: room))
        return Outgoing(manager: manager, delegate: delegate)
    }

    // Encryption type for *outgoing* stream info. Inbound infos carry the real per-packet value
    // reported by the FFI, which `handleIncoming` now supplies; there is no equivalent signal for a
    // stream we're sending, so the room's data-channel setting is the accurate answer there.
    private var currentEncryptionType: EncryptionType {
        room?.e2eeManager?.dataChannelEncryptionType ?? .none
    }

    // MARK: - Handler registration

    func registerByteStreamHandler(for topic: String, _ onNewStream: @escaping ByteStreamHandler) throws {
        try byteStreamHandlers.mutate {
            guard $0[topic] == nil else { throw StreamError.handlerAlreadyRegistered }
            $0[topic] = onNewStream
        }
    }

    /// When `ordered` is true, successive streams on `topic` have their handlers run in wire order:
    /// a handler for a stream that opened after another finishes only once the earlier handler
    /// returns. Off by default — it would serialize consumers that want strict concurrency (e.g. RPC).
    func registerTextStreamHandler(for topic: String, ordered: Bool = false, _ onNewStream: @escaping TextStreamHandler) throws {
        try textStreamHandlers.mutate {
            guard $0[topic] == nil else { throw StreamError.handlerAlreadyRegistered }
            $0[topic] = TextEntry(handler: onNewStream, isOrdered: ordered)
        }
    }

    /// SDK-internal: register `onNewStream` for `topic` if no handler is registered yet, otherwise
    /// no-op. Used by idempotent wiring paths (e.g. RPC v2 setup runs on every connect) that don't
    /// want the duplicate-registration throw from the public API.
    @discardableResult
    func registerTextStreamHandlerIfNeeded(for topic: String, _ onNewStream: @escaping TextStreamHandler) -> Bool {
        textStreamHandlers.mutate {
            guard $0[topic] == nil else { return false }
            $0[topic] = TextEntry(handler: onNewStream, isOrdered: false)
            return true
        }
    }

    func unregisterByteStreamHandler(for topic: String) {
        byteStreamHandlers.mutate { $0[topic] = nil }
    }

    func unregisterTextStreamHandler(for topic: String) {
        textStreamHandlers.mutate { $0[topic] = nil }
        ordered.mutate { $0.removeTopic(topic) }
    }

    // MARK: - Sending

    func sendText(_ text: String, options: StreamTextOptions, onProgress: (@Sendable (StreamProgress) -> Void)? = nil) async throws -> TextStreamInfo {
        var options = options.ffi
        options.progress = onProgress.map(ProgressDelegate.init)
        return try await TextStreamInfo(calling { [options] in try await $0.sendText(text: text, options: options) }, encryptionType: currentEncryptionType)
    }

    /// Sends `text`, then each file in `attachments` as its own byte stream, the files at the same
    /// time, as JS does. The text lists the files' stream IDs in its attached stream IDs; each file
    /// goes on the text's topic, to its recipients, with its compression and sender. The first file
    /// that fails ends the call and cancels the others.
    func sendText(_ text: String, options: StreamTextOptions, attachments: [URL]) async throws -> TextStreamInfo {
        let ids = attachments.map { _ in UUID().uuidString }
        let info = try await sendText(text, options: options.attaching(ids))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (fileURL, id) in zip(attachments, ids) {
                let fileOptions = StreamByteOptions(
                    topic: options.topic,
                    destinationIdentities: options.destinationIdentities,
                    id: id,
                    compress: options.compress,
                    senderIdentity: options.senderIdentity,
                )
                group.addTask { _ = try await self.sendFile(fileURL, options: fileOptions) }
            }
            // Not `waitForAll()`, which waits for every file even after one has failed: the first
            // error leaves the group, which cancels the other sends.
            for try await _ in group {}
        }
        return info
    }

    func sendBytes(_ data: Data, options: StreamByteOptions, onProgress: (@Sendable (StreamProgress) -> Void)? = nil) async throws -> ByteStreamInfo {
        var options = options.ffi
        options.progress = onProgress.map(ProgressDelegate.init)
        return try await ByteStreamInfo(calling { [options] in try await $0.sendBytes(data: data, options: options) }, encryptionType: currentEncryptionType)
    }

    func sendFile(_ fileURL: URL, options: StreamByteOptions, onProgress: (@Sendable (StreamProgress) -> Void)? = nil) async throws -> ByteStreamInfo {
        // Supply the name/MIME defaults from disk unless the caller set them. The core derives
        // the file's size itself.
        guard let fileInfo = FileInfo(for: fileURL) else {
            throw StreamError.fileInfoUnavailable
        }
        var ffiOptions = options.ffi
        ffiOptions.mimeType = options.mimeType ?? fileInfo.mimeType
        ffiOptions.name = options.name ?? fileInfo.name
        ffiOptions.progress = onProgress.map(ProgressDelegate.init)
        return try await ByteStreamInfo(calling { [ffiOptions] in try await $0.sendFile(path: fileURL.path, options: ffiOptions) }, encryptionType: currentEncryptionType)
    }

    func streamText(options: StreamTextOptions) async throws -> TextStreamWriter {
        let options = options.ffi
        return try await TextStreamWriter(calling { try await $0.streamText(options: options) }, encryptionType: currentEncryptionType)
    }

    func streamBytes(options: StreamByteOptions) async throws -> ByteStreamWriter {
        let options = options.ffi
        return try await ByteStreamWriter(calling { try await $0.streamBytes(options: options) }, encryptionType: currentEncryptionType)
    }

    // MARK: - Incoming packets

    /// Feeds a received data-stream packet (already decrypted and deduped by `DataChannelPair`) to
    /// the incoming manager. The core takes the wire form and decodes the header/chunk/trailer
    /// itself, so `serialized` — the bytes the packet was decoded from — is reused when it still
    /// describes the packet, and re-encoded only when decryption has rebuilt it.
    ///
    /// `encryptionType` is passed separately because decryption consumes the packet field that
    /// carried it; the core compares it against the stream's header to reject a sender that mixes
    /// encrypted and plaintext frames within one stream.
    func handleIncoming(_ dataPacket: Livekit_DataPacket, serialized: Data?, encryptionType: EncryptionType) {
        guard let incoming, let data = try? serialized ?? dataPacket.serializedData() else { return }
        incoming.handlePacketReceived(packet: data, encryptionType: encryptionType.ffiValue)
    }

    /// Number of incoming streams currently open. Restores the introspection v1 exposed on its
    /// manager: it lets a caller wait for a stream's descriptor to actually register before driving
    /// the abort paths, rather than inferring it from a handler having been dispatched.
    func openStreamCount() async -> UInt64 {
        guard let incoming else { return 0 }
        return await incoming.openStreamCount()
    }

    // MARK: - Stream lifecycle

    /// Fails all open incoming streams so their handlers return (e.g. on cleanup). A handler blocked
    /// on a reader that will never finish would otherwise stall its topic's ordered queue. Handler
    /// registrations survive, so streams arriving after a reconnect are still handled.
    ///
    /// The incoming manager survives: a full reconnect keeps the connection it belongs to, and a
    /// disconnect releases it along with that connection — so the next connect always gets one
    /// built from that connection's `maxPayloadByteLength`.
    func reset() {
        incoming?.abortAllStreams()
    }

    /// Fails open incoming streams sent by `identity` (they disconnected mid-send), so their readers
    /// throw and their handlers return instead of hanging.
    func closeStreams(from identity: Participant.Identity) {
        incoming?.abortStreamsFrom(identity: identity.stringValue)
    }

    // MARK: - Stream open dispatch (called from the incoming delegate)

    func handleByteStreamOpened(_ ffiReader: LiveKitFFI.ByteStreamReader, identity: String) {
        let reader = ByteStreamReader(ffiReader)
        let info = reader.info
        guard let handler = byteStreamHandlers.copy()[info.topic] else {
            logMissingHandler()
            return
        }
        let participantIdentity = Participant.Identity(from: identity)
        let origin = HandlerOrigin(self)
        Task.detached {
            do { try await handler(reader, participantIdentity) } catch { origin.log(error, stream: "byte", .error) }
        }
    }

    func handleTextStreamOpened(_ ffiReader: LiveKitFFI.TextStreamReader, identity: String) {
        let reader = TextStreamReader(ffiReader)
        let info = reader.info
        guard let entry = textStreamHandlers.copy()[info.topic] else {
            logMissingHandler()
            return
        }
        let handler = entry.handler
        let participantIdentity = Participant.Identity(from: identity)
        let topic = info.topic
        let origin = HandlerOrigin(self)
        guard entry.isOrdered else {
            Task.detached {
                do { try await handler(reader, participantIdentity) } catch { origin.log(error, stream: "text", .error) }
            }
            return
        }
        // Ordered topic. Wait only on handlers whose streams have already closed: this stream opened
        // after they ended, so it comes after them on the wire. Streams still open right now overlap
        // with this one and must not gate it.
        let streamID = info.id
        ordered.mutate { state in
            let token = state.makeToken()
            let predecessors = Array(state.finishing[topic]?.values ?? [:].values)
            state.openStreams[streamID] = .init(topic: topic, token: token)
            state.running[topic, default: [:]][token] = Task.detached { [weak self] in
                for predecessor in predecessors {
                    await predecessor.value
                }
                do {
                    try await handler(reader, participantIdentity)
                } catch {
                    origin.log(error, stream: "ordered_text", .warning, topic: topic)
                }
                self?.handlerCompleted(topic: topic, streamID: streamID, token: token)
            }
        }
    }

    /// The stream closed on the wire. Its handler may still be running, and until it returns it gates
    /// streams that open from now on — so move it out of `runningHandlers` and into the set later
    /// streams wait for.
    func handleStreamClosed(streamID: String, identity _: String) {
        ordered.mutate { state in
            // Dropped here rather than on completion: the id is free again the moment the stream
            // ends, and a sender that reuses it must register a fresh entry.
            guard let entry = state.openStreams.removeValue(forKey: streamID), let task = state.running[entry.topic]?.removeValue(forKey: entry.token) else { return }
            state.finishing[entry.topic, default: [:]][entry.token] = task
        }
    }

    /// Handler returned: it no longer gates anything, so drop it and stop tracking its stream.
    private func handlerCompleted(topic: String, streamID: String, token: UInt64) {
        ordered.mutate { state in
            state.running[topic]?.removeValue(forKey: token)
            state.finishing[topic]?.removeValue(forKey: token)
            // Only if this handler is still the one that id maps to: a successor that reused the
            // id owns the entry now.
            if state.openStreams[streamID]?.token == token { state.openStreams[streamID] = nil }
        }
    }

    private func logMissingHandler() {
        log("no handler for incoming stream; dropping it")
    }

    /// Runs `call` on the connection's outgoing manager. A cancel ends the wait at once, since the
    /// UniFFI call ignores it, and an FFI error becomes a ``StreamError``.
    private func calling<T: Sendable>(_ call: @escaping @Sendable (LiveKitFFI.OutgoingDataStreamManager) async throws -> T) async throws -> T {
        let outgoing = try outgoing()
        do {
            return try await abandoningOnCancel { try await call(outgoing) }
        } catch let error as LiveKitFFI.DataStreamError {
            throw StreamError(error)
        }
    }
}

private extension DataStreams {
    /// The connection and Room identity at stream-open time. The app handler can outlive either.
    struct HandlerOrigin: Sendable {
        weak var owner: DataStreams?
        weak var connection: ConnectionDependencies?
        let hadConnection: Bool
        let sid: Room.Sid?
        let roomName: String?

        init(_ owner: DataStreams) {
            self.owner = owner
            let session = owner.room?._state.read { ($0.sid, $0.stage.connection, $0.name) }
            sid = session?.0
            roomName = session?.2
            connection = session?.1
            hadConnection = session?.1 != nil
        }

        func log(_ error: Error, stream: String, _ level: LogLevel, topic: String? = nil,
                 file: StaticString = #fileID, function: StaticString = #function, line: UInt = #line)
        {
            DataStreams.log("stream handler threw: stream=\(stream)\(topic.map { " topic=\($0)" } ?? ""): \(error)", level,
                            toTelemetry: false, file: file, function: function, line: line)
            guard !error.isExpectedLogEnd else { return }
            let body = "stream handler threw: stream=\(stream) error_type=\(type(of: error))"
            func export(_ scope: TelemetryScope?) {
                LKLog.export(body, level, type: DataStreams.self, file: file, function: function, line: line, scope: scope)
            }
            // setRoom runs under this same lock. Only submit the preformatted record here;
            // the app logger and the error's description can call arbitrary code.
            if let room = owner?.room, let scope = room.telemetryScope, room._state.read({ state in
                guard state.sid == sid, state.name == roomName, state.stage.connection === connection,
                      !hadConnection || connection != nil else { return false }
                export(scope)
                return true
            }) { return }
            export(nil)
        }
    }
}
