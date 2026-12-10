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
internal import LiveKitWebRTC
import Foundation

actor SignalClient: Loggable, TelemetryScoped {
    private nonisolated let scope: WeakScope
    nonisolated var telemetryScope: TelemetryScope? { scope.scope }

    // MARK: - Types

    typealias AddTrackRequestPopulator = @Sendable (inout Livekit_AddTrackRequest.Builder) throws -> Void

    enum ConnectResponse {
        case join(Livekit_JoinResponse)
        case reconnect(Livekit_ReconnectResponse)

        var rtcIceServers: [LKRTCIceServer] {
            switch self {
            case let .join(response): response.iceServers.map { $0.toRTCType() }
            case let .reconnect(response): response.iceServers.map { $0.toRTCType() }
            }
        }

        var clientConfiguration: Livekit_ClientConfiguration {
            switch self {
            case let .join(response): response.clientConfiguration
            case let .reconnect(response): response.clientConfiguration
            }
        }
    }

    /// Original wire bytes for consumers that decode them themselves, excluding stale participant updates.
    ///
    /// Delivered after the decoded form of the same message, so the room has already applied it.
    enum EncodedResponse {
        case join(Data)
        case participantUpdate(Data)
    }

    // MARK: - Public

    var connectionState: ConnectionState { _state.connectionState }

    var disconnectError: LiveKitError? { _state.disconnectError }

    var useV0SignalPath: Bool { _state.useV0SignalPath }

    /// Forgets a `/rtc` fallback negotiated earlier, so the next connect probes v1 again.
    ///
    /// The flag is per session, not per endpoint: `cleanUp()` keeps it so a reconnect honours it,
    /// and only a new ``Room/connect(url:token:connectOptions:roomOptions:)`` clears it. Scoping
    /// it per host looks more precise but is worse — ``connect(_:_:connectOptions:reconnectMode:participantSid:adaptiveStream:singlePeerConnection:publisherOffer:connectSpan:)``
    /// records the path before the socket opens, so a *failed* probe of another region would erase
    /// the record of the one that works. client-sdk-android and client-sdk-flutter keep the same
    /// single per-session flag.
    func resetSignalPathPreference() {
        _state.mutate { $0.useV0SignalPath = false }
    }

    // MARK: - Private

    let _delegate = AsyncSerialDelegate<SignalClientDelegate>()
    private let _queue = DispatchQueue(label: "LiveKitSDK.signalClient", qos: .default)

    /// Read on the actor, as the queued send always did.
    private var socketForQueuedSend: WebSocket? { _state.socket }

    // Queue to store requests while reconnecting
    private lazy var _requestQueue = QueueActor<Livekit_SignalRequest>(onProcess: { [weak self] request in
        guard let self else { return }

        guard let data = try? request.serializedData() else {
            // Logged here, not thrown into the catch below: one report per request.
            log("Could not serialize request data: request=\(request.messageName)", .error)
            return
        }

        let webSocket = await socketForQueuedSend
        do {
            guard let webSocket else {
                throw LiveKitError(reported: .invalidState, message: "WebSocket is nil")
            }
            try await webSocket.send(data: data)
        } catch {
            // A socket error can name the server's URL.
            let isExpected = _state.isAwaitingConnectResponse || _state.socket !== webSocket || webSocket?.isClosedByPeer == true
            if case let .trickle(trickle) = request.message {
                // The candidate's sender never sees this failure: it is the one report of a lost candidate.
                // Expected, at warning as every failed queued send: the session is ending (`cleanUp()` clears
                // the socket and sets this flag in one step), a reconnect replaced the socket, or the server
                // closed it and the read loop reports that. A failed socket, or a send that fails on an open
                // one, loses it unexpectedly.
                log("Failed to send iceCandidate: target=\(trickle.target.logName), error: \(error)", isExpected && webSocket != nil ? .warning : .error,
                    exported: "Failed to send iceCandidate: target=\(trickle.target.logName) \(error.logCategory)", toTelemetry: !isExpected && !Task.isCancelled)
            } else {
                log("failed to send queued signal request: request=\(request.messageName): \(error)", webSocket == nil ? .error : .warning,
                    exported: "failed to send queued signal request: request=\(request.messageName): \(error.logCategory)", toTelemetry: !isExpected && !Task.isCancelled)
            }
        }
    })

    // Queued with the bytes it arrived as, not just the decoded form: consumers that parse the
    // wire format themselves (the data track managers) need the original encoding, and
    // re-encoding our decoded copy would drop every field this client's protocol pin doesn't
    // know — nanopb discards unknown fields on decode.
    private lazy var _responseQueue = QueueActor<(response: Livekit_SignalResponse, encoded: Data)>(onProcess: { [weak self] element in
        guard let self else { return }

        await _process(element.response, encoded: element.encoded)
    })

    private let _connectResponseCompleter = AsyncCompleter<ConnectResponse>(label: "Join response", defaultTimeout: .defaultJoinResponse)
    private let _addTrackCompleters = CompleterMapActor<Livekit_TrackInfo>(label: "Completers for add track", defaultTimeout: .defaultPublish)
    private let _pingIntervalTimer = AsyncTimer(interval: 1)
    private let _pingTimeoutTimer = AsyncTimer(interval: 1)
    /// Counts candidates the server sent that do not decode, so a flood logs once per window.
    private let _diagnostics: MediaLogSummary

    struct State {
        var connectionState: ConnectionState = .disconnected
        var disconnectError: LiveKitError?
        var socket: WebSocket?
        var messageLoopTask: AnyTaskCancellable?
        var lastJoinResponse: Livekit_JoinResponse?
        var rtt: Int64 = 0
        // Set by cleanUp() until the next Join/ReconnectResponse; other messages in that window are dropped.
        var isAwaitingConnectResponse: Bool = false
        // Tracks whether the v0 signal path (/rtc) is in use, set during connect.
        // Reused by reconnect to avoid re-attempting the unsupported v1 path.
        var useV0SignalPath: Bool = false
    }

    let _state = StateSync(State())

    // The data-track managers parse signal responses themselves, so the ones they consume are
    // forwarded as raw protobuf bytes. They drain through a single consumer task per connection,
    // so the managers see them in wire order — a detached task per message could reorder e.g. a
    // publish/unpublish response pair. The path deliberately bypasses `_responseQueue`: the
    // managers own their reconnect semantics (republish, subscription re-requests, sync state)
    // and consume wire order directly. Connection-scoped — started in `connect`, stopped in
    // `cleanUp` — so messages still buffered from a dead connection are dropped, not applied to
    // the next.
    private var _dataTrackResponses: AsyncStream<Data>.Continuation?
    private var _dataTrackResponsesConsumer: AnyTaskCancellable?

    // Requests the SFU answers by echoing an id, keyed by it. The counter is shared so ids stay
    // unique per connection; data blobs are the only user today. (Data track publishes also
    // report failures through `RequestResponse`, but correlate on the echoed request instead.)
    private var _nextRequestId: UInt32 = 0
    private var _dataBlobCompleters: [UInt32: AsyncCompleter<Data>] = [:]

    init(scope: TelemetryScope? = nil, diagnostics: MediaLogSummary = MediaLogSummary(type: SignalClient.self)) {
        self.scope = WeakScope(scope: scope)
        _diagnostics = diagnostics
        log()
        _state.onDidMutate = { [weak self] newState, oldState in
            guard let self else { return }
            // ConnectionState
            if oldState.connectionState != newState.connectionState {
                log("\(oldState.connectionState) -> \(newState.connectionState)")
                _delegate.notifyDetached { await $0.signalClient(self, didUpdateConnectionState: newState.connectionState, oldState: oldState.connectionState, disconnectError: self.disconnectError) }
            }
        }
    }

    /// Creates a signaling client with injected request capture and response synchronization for tests.
    init(testingResponse: Livekit_SignalResponse,
         diagnostics: MediaLogSummary = MediaLogSummary(type: SignalClient.self),
         requestProcessor: @escaping QueueActor<Livekit_SignalRequest>.OnProcess,
         responseProcessed: @escaping @Sendable () async -> Void) async throws
    {
        self.init(diagnostics: diagnostics)
        _requestQueue = QueueActor(onProcess: requestProcessor)
        _responseQueue = QueueActor { [weak self] element in
            guard let self else { return }
            await _process(element.response, encoded: element.encoded)
            await responseProcessed()
        }
        let encoded = try testingResponse.serializedData()
        await _responseQueue.processIfResumed((response: testingResponse, encoded: encoded))
    }

    @discardableResult
    // swiftlint:disable:next function_body_length
    func connect(_ url: URL,
                 _ token: String,
                 connectOptions: ConnectOptions? = nil,
                 reconnectMode: ReconnectMode? = nil,
                 participantSid: Participant.Sid? = nil,
                 adaptiveStream: Bool,
                 singlePeerConnection: Bool,
                 publisherOffer: Livekit_SessionDescription? = nil,
                 connectSpan: Span? = nil) async throws -> ConnectResponse
    {
        await cleanUp()

        if let reconnectMode {
            log("[Connect] mode: \(String(describing: reconnectMode))")
        }

        let url: URL = if singlePeerConnection {
            try Utils.buildJoinRequestUrl(url,
                                          connectOptions: connectOptions,
                                          reconnectMode: reconnectMode,
                                          participantSid: participantSid,
                                          adaptiveStream: adaptiveStream,
                                          publisherOffer: publisherOffer)
        } else {
            try Utils.buildUrl(url,
                               connectOptions: connectOptions,
                               reconnectMode: reconnectMode,
                               participantSid: participantSid,
                               adaptiveStream: adaptiveStream)
        }

        _state.mutate { $0.useV0SignalPath = !singlePeerConnection }

        let isReconnect = reconnectMode != nil

        // The query carries the join request (its offer SDP), so only the host is logged.
        log("\(isReconnect ? "reconnecting" : "connecting"): host=\(url.host ?? "unknown")")

        _state.mutate { $0.connectionState = (isReconnect ? .reconnecting : .connecting) }

        do {
            let socket = try await WebSocket(url: url,
                                             headers: [(name: "Authorization", value: "Bearer \(token)")],
                                             timeoutInterval: connectOptions?.socketConnectTimeoutInterval ?? .defaultSocketConnect)
            try Task.checkCancellation()
            connectSpan?.record("ws_open")

            _state.mutate { $0.socket = socket }
            startDataTrackResponses()

            let messageLoopTask = socket.subscribe(self) { observer, message in
                await observer.onWebSocketMessage(message, from: socket)
            } onFailure: { observer, error in
                await observer.onWebSocketFailure(error, from: socket)
            }
            _state.mutate { $0.messageLoopTask = messageLoopTask }

            let connectResponse = try await _connectResponseCompleter.wait()
            // Check cancellation after received join response
            try Task.checkCancellation()

            // Successfully connected
            _state.mutate { $0.connectionState = .connected }

            return connectResponse
        } catch let connectionError {
            // Skip validation if user cancelled
            if connectionError is CancellationError {
                await cleanUp(withError: connectionError)
                throw connectionError
            }

            // Skip validation if reconnect mode
            if let reconnectMode {
                await cleanUp(withError: connectionError)
                throw Self.reconnectError(connectionError, mode: reconnectMode, singlePeerConnection: singlePeerConnection)
            }

            await cleanUp(withError: connectionError)

            // Attempt to validate with server, deriving validate URL from the actual WS URL
            let validateUrl = try Utils.toValidateUrl(url)
            log("validating connection: host=\(validateUrl.host ?? "unknown")")
            do {
                try await HTTP.requestValidation(from: validateUrl, token: token)
                // Re-throw original error since validation passed
                throw LiveKitError(.network, internalError: connectionError)
            } catch let error as LiveKitError where error.type == .serviceNotFound {
                throw error
            } catch let validationError as LiveKitError where validationError.type == .validation {
                // Re-throw validation error
                throw validationError
            } catch {
                let validationMessage = if let liveKitError = error as? LiveKitError {
                    liveKitError.message ?? liveKitError.localizedDescription
                } else {
                    error.localizedDescription
                }

                // Preserve validation request failure details while keeping the original connection error.
                throw LiveKitError(.network,
                                   message: "Validation request failed: \(validationMessage)",
                                   internalError: connectionError)
            }
        }
    }

    // Tears down connection state: closes socket, cancels timers, resets completers.
    //
    // Non-throwing: timer.cancel(), _state.mutate, completer.reset(),
    // queue.clear() are all `async` but never `try`. CancellationError
    // cannot interrupt the sequence.
    //
    // Idempotent: closing a nil socket, cancelling a stopped timer, or
    // resetting an empty completer are all safe no-ops.
    //
    // Must never be guarded by Task.isCancelled — see Room.cleanUp()
    // for the full cancellation contract.
    //
    // Only called from:
    //   Room.cleanUp()           ──► forwards disconnectError
    //   onWebSocketFailure()     ──► WebSocket error (guarded by cancellation
    //                                and socket identity)
    func cleanUp(withError disconnectError: Error? = nil) async {
        log("withError: \(String(describing: disconnectError))")

        // Cancel ping/pong timers immediately to prevent stale timers from affecting future connections
        _pingIntervalTimer.cancel()
        _pingTimeoutTimer.cancel()

        _state.mutate {
            $0.messageLoopTask = nil
            $0.socket?.close()
            $0.socket = nil
            $0.lastJoinResponse = nil
            $0.isAwaitingConnectResponse = true
        }

        _connectResponseCompleter.reset(throwing: disconnectError)

        await _addTrackCompleters.reset(throwing: disconnectError)
        for completer in _dataBlobCompleters.values {
            completer.reset(throwing: disconnectError)
        }
        _dataBlobCompleters.removeAll()
        await _requestQueue.clear()
        await _responseQueue.clear()
        stopDataTrackResponses()

        _state.mutate {
            $0.disconnectError = LiveKitError.from(error: disconnectError)
            $0.connectionState = .disconnected
        }
    }
}

// MARK: - Private

private extension SignalClient {
    /// A reconnect skips the validation request, so on a full reconnect the v1 upgrade's 404 itself reports a server
    /// without `/rtc/v1`, which lets `Room` fall back to `/rtc`. Every other failure stays `.network`.
    static func reconnectError(_ error: Error, mode: ReconnectMode, singlePeerConnection: Bool) -> LiveKitError {
        let upgradeStatus = ((error as? LiveKitError)?.internalError as? WebSocketUpgradeFailure)?.statusCode
        if mode == .full, singlePeerConnection, upgradeStatus == 404 {
            return LiveKitError(.serviceNotFound, internalError: error)
        }
        return LiveKitError(.network, internalError: error)
    }

    // Send request or enqueue while reconnecting
    func _sendRequest(_ request: Livekit_SignalRequest) async throws {
        guard connectionState != .disconnected else {
            if case let .trickle(trickle) = request.message {
                log("Failed to send iceCandidate: target=\(trickle.target.logName), connectionState is .disconnected", .error, toTelemetry: false)
            } else {
                log("connectionState is .disconnected", .error)
            }
            throw LiveKitError(reported: .invalidState, message: "connectionState is .disconnected")
        }

        await _requestQueue.processIfResumed(request, elseEnqueue: request.canBeQueued())
    }

    /// Starts delivering data-track responses for a new connection; see the property note.
    func startDataTrackResponses() {
        let (responses, continuation) = AsyncStream.makeStream(of: Data.self)
        _dataTrackResponses = continuation
        _dataTrackResponsesConsumer = Task { [weak self] in
            for await data in responses {
                guard let self else { break }
                try? await _delegate.notifyAsync { await $0.signalClient(self, didReceiveDataTrackResponse: data) }
            }
        }.cancellable()
    }

    /// Stops delivery and drops anything still buffered from the connection being torn down
    /// (releasing the consumer cancels it; finishing alone would let it drain the backlog).
    func stopDataTrackResponses() {
        _dataTrackResponses?.finish()
        _dataTrackResponses = nil
        _dataTrackResponsesConsumer = nil
    }
}

extension SignalClient {
    func onWebSocketFailure(_ error: Error, from socket: WebSocket) async {
        guard !Task.isCancelled, _state.socket === socket else { return }
        await cleanUp(withError: error)
    }

    func onWebSocketMessage(_ message: URLSessionWebSocketTask.Message, from socket: WebSocket) async {
        guard !Task.isCancelled, _state.socket === socket else { return }

        // The server mirrors the client's encoding and this SDK has sent
        // binary protobuf since 2021, so text (JSON) frames cannot occur
        // against livekit-server; they are unsupported here (as on Android).
        if case .string = message {
            log("Received JSON signal message, unsupported in this version.", .warning)
            return
        }

        guard case let .data(rawData) = message,
              let response = try? Livekit_SignalResponse(serializedBytes: rawData)
        else {
            log("Failed to decode SignalResponse", .warning)
            return
        }

        guard passesConnectResponseGate(response) else { return }

        // Forward only what the data-track managers consume; every other message would cross the
        // FFI boundary just to be rejected as an unsupported type. `requestResponse` carries
        // publish request errors, so it belongs here even though it isn't data-track-specific.
        switch response.message {
        case .requestResponse, .publishDataTrackResponse, .dataTrackSubscriberHandles:
            _dataTrackResponses?.yield(rawData)
        default: break
        }

        // Handled before the next message is read: the server's close frame follows its leave, and that failure must
        // not reconnect a participant the server removed.
        // In its own task: the delegate's cleanup cancels this message loop, which must not cancel the cleanup.
        // Awaiting `.value` keeps the ordering and does not forward that cancellation.
        if case .leave = response.message {
            await Task { await self._process(response, encoded: rawData) }.value
            return
        }

        Task.detached {
            let alwaysProcess = switch response.message {
            case .join, .reconnect: true
            default: false
            }
            // Always process join or reconnect messages even if suspended...
            await self._responseQueue.processIfResumed((response: response, encoded: rawData), or: alwaysProcess)
        }
    }
}

private extension SignalClient {
    func completeJoinResponse(_ response: Livekit_JoinResponse, from socket: WebSocket?) {
        // A delayed callback from a retired connection must not complete a new connect().
        guard _state.socket === socket else { return }
        _connectResponseCompleter.resume(returning: .join(response))
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func _process(_ signalResponse: Livekit_SignalResponse, encoded: Data) async {
        guard connectionState != .disconnected else {
            log("connectionState is .disconnected", .error, toTelemetry: false)
            return
        }

        guard let message = signalResponse.message else {
            log("Failed to decode SignalResponse", .warning)
            return
        }

        switch message {
        case let .join(joinResponse):
            // owned: the oneof getter hands out a view into the decoded
            // `SignalResponse`, and this is kept for the whole session
            _state.mutate { $0.lastJoinResponse = joinResponse.owned() }
            // Apply the snapshot as one delegate operation before connect() can resume
            // response queues. Later updates must not overtake its encoded data-track view.
            Task.detachedDiscarding { [delegate = _delegate, socket = _state.socket] in
                try await delegate.notifyAsync { delegate in
                    await delegate.signalClient(self, didReceiveConnectResponse: .join(joinResponse))
                    await delegate.signalClient(self, didReceiveEncodedResponse: .join(encoded))
                }
                await self.completeJoinResponse(joinResponse, from: socket)
            }
            await _restartPingTimer()

        case let .reconnect(response):
            _delegate.notifyDetached { await $0.signalClient(self, didReceiveConnectResponse: .reconnect(response)) }
            _connectResponseCompleter.resume(returning: .reconnect(response))
            await _restartPingTimer()

        case let .answer(sd):
            let (rtcDescription, offerId) = sd.toRTCType()
            _delegate.notifyDetached { await $0.signalClient(self, didReceiveAnswer: rtcDescription, offerId: offerId) }

        case let .offer(sd):
            let (rtcDescription, offerId) = sd.toRTCType()
            _delegate.notifyDetached { await $0.signalClient(self, didReceiveOffer: rtcDescription, offerId: offerId) }

        case let .trickle(trickle):
            let rtcCandidate: LKRTCIceCandidate
            do {
                rtcCandidate = try RTC.createIceCandidate(fromJsonString: trickle.candidateInit)
            } catch {
                // The candidate text stays out: it names the peer's addresses.
                _diagnostics.record(.malformedIceCandidate,
                                    "dropping malformed ICE candidate from server: target=\(trickle.target.logName) \(error.logCategory)")
                return
            }

            let iceCandidate = rtcCandidate.toLKType()
            _delegate.notifyDetached { await $0.signalClient(self, didReceiveIceCandidate: iceCandidate, target: trickle.target) }

        case let .update(update):
            _delegate.notifyDetached { delegate in
                let ignored = await delegate.signalClient(self, didUpdateParticipants: update.participants)
                do {
                    let filtered = try Self.filterParticipantUpdate(encoded, removing: ignored)
                    await delegate.signalClient(self, didReceiveEncodedResponse: .participantUpdate(filtered))
                } catch {
                    self.log("Failed to filter participant update: \(error)", .error)
                }
            }

        case let .roomUpdate(update):
            _delegate.notifyDetached { await $0.signalClient(self, didUpdateRoom: update.room) }

        case let .roomMoved(response):
            _delegate.notifyDetached { await $0.signalClient(self, didReceiveRoomMoved: response) }

        case let .trackPublished(trackPublished):
            log("[publish] resolving completer for cid: \(trackPublished.cid)")
            // Complete
            await _addTrackCompleters.resume(returning: trackPublished.track, for: trackPublished.cid)

        case let .trackUnpublished(trackUnpublished):
            _delegate.notifyDetached { await $0.signalClient(self, didUnpublishLocalTrack: trackUnpublished) }

        case let .speakersChanged(speakers):
            _delegate.notifyDetached { await $0.signalClient(self, didUpdateSpeakers: speakers.speakers) }

        case let .connectionQuality(quality):
            _delegate.notifyDetached { await $0.signalClient(self, didUpdateConnectionQuality: quality.updates) }

        case let .mute(mute):
            _delegate.notifyDetached { await $0.signalClient(self, didUpdateRemoteMute: Track.Sid(from: mute.sid), muted: mute.muted) }

        case let .leave(leave):
            // A delegate callback ahead of the leave can still hold or register a publication: it fails too, until `cleanUp()`.
            if [.disconnect, .resume, .reconnect].contains(leave.action) {
                await _addTrackCompleters.reset(throwing: LiveKitError.from(reason: leave.reason), rejectingNew: true)
            }
            try? await _delegate.notifyAsync {
                await $0.signalClient(self,
                                      didReceiveLeave: leave.action,
                                      reason: leave.reason,
                                      regions: leave.hasRegions ? leave.regions : nil)
            }

        case let .streamStateUpdate(states):
            _delegate.notifyDetached { await $0.signalClient(self, didUpdateTrackStreamStates: states.streamStates) }

        case let .subscribedQualityUpdate(update):
            _delegate.notifyDetached { await $0.signalClient(self, didUpdateSubscribedCodecs: update.subscribedCodecs,
                                                             qualities: update.subscribedQualities,
                                                             forTrackSid: update.trackSid) }

        case let .subscriptionPermissionUpdate(permissionUpdate):
            _delegate.notifyDetached { await $0.signalClient(self, didUpdateSubscriptionPermission: permissionUpdate) }

        case let .refreshToken(token):
            _delegate.notifyDetached { await $0.signalClient(self, didUpdateToken: token) }

        case let .pong(r):
            await _onReceivedPong(r)

        case let .pongResp(pongResp):
            await _onReceivedPongResp(pongResp)

        case let .trackSubscribed(trackSubscribed):
            _delegate.notifyDetached { await $0.signalClient(self, didSubscribeTrack: Track.Sid(from: trackSubscribed.trackSid)) }

        case let .mediaSectionsRequirement(requirement):
            _delegate.notifyDetached { await $0.signalClient(self, didReceiveMediaSectionsRequirement: requirement) }

        case let .storeDataBlobResponse(response):
            _dataBlobCompleters[response.requestID]?.resume(returning: Data())

        case let .getDataBlobResponse(response):
            _dataBlobCompleters[response.requestID]?.resume(returning: response.blob.contents)

        case let .requestResponse(response):
            // The failure half of the id-correlated requests above; success arrives as the typed
            // response, so an acknowledgement (`ok`) or a progress report (`queued`) leaves the
            // request waiting. Anything else arriving here is for a request that reports its own
            // errors (data track publishes) or none.
            let isFailure = response.reason != .ok && response.reason != .queued
            if isFailure, let completer = _dataBlobCompleters[response.requestID] {
                let message = response.message.isEmpty ? "Request rejected (reason \(response.reason.rawValue))" : response.message
                completer.resume(throwing: LiveKitError(.invalidState, message: message))
            }

        case .publishDataTrackResponse, .dataTrackSubscriberHandles:
            // Handled by the data-track subsystem via didReceiveDataTrackResponse.
            break

        case .unpublishDataTrackResponse:
            // No data-track manager consumes this yet; unpublishes are tracked locally and, for
            // remote tracks, through participant updates.
            break

        default:
            log("ignoring unhandled signal message: message=\(signalResponse.messageName)", .warning)
        }
    }
}

// MARK: - Internal

extension SignalClient {
    func resumeQueues() async {
        await _requestQueue.resume()
        await _responseQueue.resume()
    }

    /// Whether `response` passes the gate armed by `cleanUp()`; a Join/ReconnectResponse opens it.
    func passesConnectResponseGate(_ response: Livekit_SignalResponse) -> Bool {
        switch response.message {
        case .join, .reconnect:
            _state.mutate { $0.isAwaitingConnectResponse = false }
        case .leave:
            break
        default:
            if _state.isAwaitingConnectResponse {
                log("Dropping signal message received before connect response: \(response.messageName)", .warning)
                return false
            }
        }
        return true
    }
}

// MARK: - Send methods

extension SignalClient {
    func sendRequest(_ request: Livekit_SignalRequest) async throws {
        try await _sendRequest(request)
    }

    /// Stores a blob on the server under `key`, replacing nothing — a key can only be written once.
    func sendStoreDataBlob(key: Livekit_DataBlobKey, contents: Data) async throws {
        _ = try await _sendIdCorrelatedRequest { requestId in
            Livekit_SignalRequest.with {
                $0.storeDataBlobRequest = Livekit_StoreDataBlobRequest.with {
                    $0.requestID = requestId
                    $0.blob = Livekit_DataBlob.with {
                        $0.key = key
                        $0.contents = contents
                    }
                }
            }
        }
    }

    /// Reads back a blob `participantIdentity` stored under `key`.
    func sendGetDataBlob(key: Livekit_DataBlobKey, participantIdentity: String) async throws -> Data {
        try await _sendIdCorrelatedRequest { requestId in
            Livekit_SignalRequest.with {
                $0.getDataBlobRequest = Livekit_GetDataBlobRequest.with {
                    $0.requestID = requestId
                    $0.participantIdentity = participantIdentity
                    $0.key = key
                }
            }
        }
    }

    /// Sends a request the SFU answers by echoing its id, and waits for that answer.
    private func _sendIdCorrelatedRequest(_ build: (UInt32) -> Livekit_SignalRequest) async throws -> Data {
        _nextRequestId += 1
        let requestId = _nextRequestId
        let completer = AsyncCompleter<Data>(label: "Signal request \(requestId)", defaultTimeout: .defaultDataBlobRequest)
        _dataBlobCompleters[requestId] = completer
        defer { _dataBlobCompleters[requestId] = nil }
        try await _sendRequest(build(requestId))
        return try await completer.wait()
    }

    func send(offer: LKRTCSessionDescription, offerId: UInt32) async throws {
        let r = Livekit_SignalRequest.with {
            $0.offer = offer.toPBType(offerId: offerId)
        }

        try await _sendRequest(r)
    }

    func send(answer: LKRTCSessionDescription, offerId: UInt32) async throws {
        let r = Livekit_SignalRequest.with {
            $0.answer = answer.toPBType(offerId: offerId)
        }

        try await _sendRequest(r)
    }

    func sendCandidate(candidate: IceCandidate, target: Livekit_SignalTarget) async throws {
        let r = try Livekit_SignalRequest.with {
            $0.trickle = try Livekit_TrickleRequest.with {
                $0.target = target
                $0.candidateInit = try candidate.toJsonString()
            }
        }

        try await _sendRequest(r)
    }

    func sendMuteTrack(trackSid: Track.Sid, muted: Bool) async throws {
        let r = Livekit_SignalRequest.with {
            $0.mute = Livekit_MuteTrackRequest.with {
                $0.sid = trackSid.stringValue
                $0.muted = muted
            }
        }

        try await _sendRequest(r)
    }

    func sendAddTrack(cid: String,
                      name: String,
                      type: Livekit_TrackType,
                      source: Livekit_TrackSource = .unknown,
                      encryption: Livekit_Encryption.TypeEnum = .none,
                      _ populator: AddTrackRequestPopulator) async throws -> Livekit_TrackInfo
    {
        let addTrackRequest = try Livekit_AddTrackRequest.with {
            $0.cid = cid
            $0.name = name
            $0.type = type
            $0.source = source
            $0.encryption = encryption
            try populator(&$0)
        }

        let request = Livekit_SignalRequest.with {
            $0.addTrack = addTrackRequest
        }

        // Get completer for this add track request...
        let completer = await _addTrackCompleters.completer(for: cid)

        // Send the request to server...
        try await _sendRequest(request)

        // Wait for the trackInfo...
        return try await completer.wait()
    }

    func sendUpdateTrackSettings(trackSid: Track.Sid, settings: TrackSettings) async throws {
        let r = Livekit_SignalRequest.with {
            $0.trackSetting = Livekit_UpdateTrackSettings.with {
                $0.trackSids = [trackSid.stringValue]
                $0.disabled = !settings.isEnabled
                $0.width = UInt32(settings.dimensions.width)
                $0.height = UInt32(settings.dimensions.height)
                $0.quality = settings.videoQuality.toPBType()
                $0.fps = UInt32(settings.preferredFPS)
            }
        }

        try await _sendRequest(r)
    }

    func sendUpdateVideoLayers(trackSid: Track.Sid, layers: [Livekit_VideoLayer]) async throws {
        let r = Livekit_SignalRequest.with {
            $0.updateLayers = Livekit_UpdateVideoLayers.with {
                $0.trackSid = trackSid.stringValue
                $0.layers = layers
            }
        }

        try await _sendRequest(r)
    }

    func sendUpdateSubscription(participantSid: Participant.Sid,
                                trackSid: Track.Sid,
                                isSubscribed: Bool) async throws
    {
        let p = Livekit_ParticipantTracks.with {
            $0.participantSid = participantSid.stringValue
            $0.trackSids = [trackSid.stringValue]
        }

        let r = Livekit_SignalRequest.with {
            $0.subscription = Livekit_UpdateSubscription.with {
                $0.trackSids = [trackSid.stringValue]
                $0.participantTracks = [p]
                $0.subscribe = isSubscribed
            }
        }

        try await _sendRequest(r)
    }

    func sendUpdateSubscriptionPermission(allParticipants: Bool,
                                          trackPermissions: [ParticipantTrackPermission]) async throws
    {
        let r = Livekit_SignalRequest.with {
            $0.subscriptionPermission = Livekit_SubscriptionPermission.with {
                $0.allParticipants = allParticipants
                $0.trackPermissions = trackPermissions.map { $0.toPBType() }
            }
        }

        try await _sendRequest(r)
    }

    func sendUpdateParticipant(name: String? = nil,
                               metadata: String? = nil,
                               attributes: [String: String]? = nil) async throws
    {
        let r = Livekit_SignalRequest.with {
            $0.updateMetadata = Livekit_UpdateParticipantMetadata.with {
                $0.name = name ?? ""
                $0.metadata = metadata ?? ""
                $0.attributes = attributes ?? [:]
            }
        }

        try await _sendRequest(r)
    }

    func sendUpdateLocalAudioTrack(trackSid: Track.Sid, features: Set<Livekit_AudioTrackFeature>) async throws {
        let r = Livekit_SignalRequest.with {
            $0.updateAudioTrack = Livekit_UpdateLocalAudioTrack.with {
                $0.trackSid = trackSid.stringValue
                $0.features = Array(features)
            }
        }

        try await _sendRequest(r)
    }

    func sendSyncState(answer: Livekit_SessionDescription?,
                       offer: Livekit_SessionDescription?,
                       subscription: Livekit_UpdateSubscription,
                       publishTracks: [Livekit_TrackPublishedResponse]? = nil,
                       publishDataTracks: [Livekit_PublishDataTrackResponse]? = nil,
                       dataChannels: [Livekit_DataChannelInfo]? = nil,
                       dataChannelReceiveStates: [Livekit_DataChannelReceiveState]? = nil) async throws
    {
        let r = Livekit_SignalRequest.with {
            $0.syncState = Livekit_SyncState.with {
                if let answer {
                    $0.answer = answer
                }
                if let offer {
                    $0.offer = offer
                }
                $0.subscription = subscription
                $0.publishTracks = publishTracks ?? []
                $0.publishDataTracks = publishDataTracks ?? []
                $0.dataChannels = dataChannels ?? []
                $0.datachannelReceiveStates = dataChannelReceiveStates ?? []
            }
        }

        try await _sendRequest(r)
    }

    func sendLeave() async throws {
        let r = Livekit_SignalRequest.with {
            $0.leave = Livekit_LeaveRequest.with {
                $0.canReconnect = false
                $0.reason = .clientInitiated
            }
        }

        try await _sendRequest(r)
    }

    func sendSimulate(scenario: SimulateScenario) async throws {
        var shouldDisconnect = false

        let r = Livekit_SignalRequest.with {
            $0.simulate = Livekit_SimulateScenario.with {
                switch scenario {
                case .nodeFailure: $0.nodeFailure = true
                case .migration: $0.migration = true
                case .serverLeave: $0.serverLeave = true
                case let .speakerUpdate(secs): $0.speakerUpdate = Int32(secs)
                case .forceTCP:
                    $0.switchCandidateProtocol = Livekit_CandidateProtocol.tcp
                    shouldDisconnect = true
                case .forceTLS:
                    $0.switchCandidateProtocol = Livekit_CandidateProtocol.tls
                    shouldDisconnect = true
                default: break
                }
            }
        }

        defer {
            if shouldDisconnect {
                Task.detached {
                    await self.cleanUp()
                }
            }
        }

        try await _sendRequest(r)
    }

    private func _sendPing() async throws {
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000) // Convert to milliseconds
        let rtt = _state.read { $0.rtt }

        // Send both ping and pingReq for compatibility with older and newer servers
        let pingRequest = Livekit_SignalRequest.with {
            $0.ping = timestamp
        }

        // Include the current RTT value in pingReq to report back to server
        let pingReqRequest = Livekit_SignalRequest.with {
            $0.pingReq = Livekit_Ping.with {
                $0.timestamp = timestamp
                $0.rtt = rtt // Send current RTT back to server
            }
        }

        // Send both requests
        try await _sendRequest(pingRequest)
        try await _sendRequest(pingReqRequest)
    }
}

// MARK: - Server ping/pong logic

private extension SignalClient {
    func _onPingIntervalTimer() async throws {
        guard let jr = _state.lastJoinResponse else { return }
        try await _sendPing()

        _pingTimeoutTimer.setTimerInterval(TimeInterval(jr.pingTimeout))
        _pingTimeoutTimer.setTimerBlock { [weak self] in
            guard let self else { return }
            log("signal ping timed out; reconnecting", .error)
            await cleanUp(withError: LiveKitError(reported: .serverPingTimedOut))
        }

        // Arm without resetting a running countdown, else every ping pushes the deadline out and it never fires.
        _pingTimeoutTimer.startIfStopped()
    }

    func _onReceivedPong(_: Int64) async {
        // Clear timeout timer
        _pingTimeoutTimer.cancel()
    }

    func _onReceivedPongResp(_ pongResp: Livekit_Pong) async {
        let currentTimeMs = Int64(Date().timeIntervalSince1970 * 1000)
        let rtt = currentTimeMs - pongResp.lastPingTimestamp
        _state.mutate { $0.rtt = rtt }
        // Clear timeout timer
        _pingTimeoutTimer.cancel()
    }

    func _restartPingTimer() async {
        // Always cancel first...
        _pingIntervalTimer.cancel()
        _pingTimeoutTimer.cancel()

        // Check previously received joinResponse
        guard let jr = _state.lastJoinResponse,
              // Check if server supports ping/pong
              jr.pingTimeout > 0,
              jr.pingInterval > 0 else { return }

        log("ping/pong starting with interval: \(jr.pingInterval), timeout: \(jr.pingTimeout)")

        // Update interval...
        _pingIntervalTimer.setTimerInterval(TimeInterval(jr.pingInterval))
        _pingIntervalTimer.setTimerBlock { [weak self] in
            guard let self else { return }
            try await _onPingIntervalTimer()
        }
        _pingIntervalTimer.restart()
    }
}

extension Livekit_SignalResponse {
    /// The oneof case name only; payloads can carry credentials (`refreshToken`).
    var messageName: String {
        message.flatMap { Mirror(reflecting: $0).children.first?.label } ?? "unknown"
    }
}

extension Livekit_SignalRequest {
    /// The oneof case name only; payloads can carry SDP, candidates and participant metadata.
    var messageName: String {
        message.flatMap { Mirror(reflecting: $0).children.first?.label } ?? "unknown"
    }

    func canBeQueued() -> Bool {
        switch message {
        case .syncState, .trickle, .offer, .answer, .simulate, .leave: false
        default: true
        }
    }
}

extension Livekit_SignalTarget {
    /// The peer connection's role, for logs.
    var logName: String { self == .publisher ? "publisher" : "subscriber" }
}
