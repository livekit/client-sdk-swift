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
import Combine
import Foundation

#if canImport(Network)
import Network
#endif

@objcMembers
// swiftlint:disable:next type_body_length
public class Room: NSObject, @unchecked Sendable, ObservableObject, Loggable {
    // MARK: - MulticastDelegate

    public let delegates = MulticastDelegate<RoomDelegate>(label: "RoomDelegate")

    // MARK: - Metrics

    let metricsManager: MetricsManager

    // MARK: - Public

    /// Server assigned id of the Room.
    public var sid: Sid? { _state.sid }

    /// Server assigned id of the Room. *async* version of ``Room/sid``.
    public func sid() async throws -> Sid {
        try await _sidCompleter.wait()
    }

    public var name: String? { _state.name }

    /// Room's metadata.
    public var metadata: String? { _state.metadata }

    public var serverVersion: String? { _state.serverInfo?.version.nilIfEmpty }

    /// Region code the client is currently connected to.
    public var serverRegion: String? { _state.serverInfo?.region.nilIfEmpty }

    /// Region code the client is currently connected to.
    public var serverNodeId: String? { _state.serverInfo?.nodeID.nilIfEmpty }

    public var remoteParticipants: [Participant.Identity: RemoteParticipant] { _state.remoteParticipants }

    public var activeSpeakers: [Participant] { _state.activeSpeakers }

    public var creationTime: Date? { _state.creationTime }

    /// If the current room has a participant with `recorder:true` in its JWT grant.
    public var isRecording: Bool { _state.isRecording }

    public var maxParticipants: Int { _state.maxParticipants }

    public var participantCount: Int { _state.numParticipants }

    public var publishersCount: Int { _state.numPublishers }

    /// User-provided URL.
    public var url: String? { _state.providedUrl?.absoluteString }

    /// Actual server URL used for the current connection (may include a regional URL).
    public var connectedUrl: String? { _state.connectedUrl?.absoluteString }

    public var token: String? { _state.token }

    /// Current ``ConnectionState`` of the ``Room``.
    public var connectionState: ConnectionState { _state.connectionState }

    public var disconnectError: LiveKitError? { _state.disconnectError }

    /// Timing data for the most recent connection attempt.
    public var connectSpan: Span? { _state.connectSpan }

    // MARK: - Internal

    /// The E2EE manager for the current connection.
    ///
    /// Derived from ``RoomOptions/e2eeOptions`` or ``RoomOptions/encryptionOptions`` during
    /// ``connect(url:token:connectOptions:roomOptions:)``, carried across reconnects, and
    /// released when the connection ends. Setting it takes effect only while a connection
    /// exists, and lasts until that connection ends.
    public var e2eeManager: E2EEManager? {
        get { _state.stage.connection?.e2ee.copy() }
        set { _state.stage.connection?.e2ee.mutate { $0 = newValue } }
    }

    /// Enables or disables end-to-end encryption on this Room.
    ///
    /// Requires the Room to have been constructed with ``EncryptionOptions``
    /// (via ``RoomOptions/encryptionOptions``) and to be connected.
    /// Otherwise this is a no-op.
    ///
    /// - Note: Data tracks advertise whether they are encrypted as part of the publication, so
    ///   the setting is captured when this participant publishes its first data track of the
    ///   session and applies to all of them. Toggling after that point affects media and data
    ///   channel payloads only.
    ///
    /// - Parameter enabled: Whether to enable encryption.
    public func setE2EEEnabled(_ enabled: Bool) {
        e2eeManager?.enableE2EE(enabled: enabled)
    }

    public lazy var localParticipant: LocalParticipant = .init(room: self)

    let primaryTransportConnectedCompleter = AsyncCompleter<Void>(label: "Primary transport connect", defaultTimeout: .defaultTransportState)
    let publisherTransportConnectedCompleter = AsyncCompleter<Void>(label: "Publisher transport connect", defaultTimeout: .defaultTransportState)

    let activeParticipantCompleters = CompleterMapActor<Void>(label: "Participant active", defaultTimeout: .defaultParticipantActiveTimeout)

    let signalClient: SignalClient

    // MARK: - DataChannels

    lazy var subscriberDataChannel = DataChannelPair(delegate: self, scope: telemetryScope)
    lazy var publisherDataChannel = DataChannelPair(delegate: self, scope: telemetryScope, onBufferStatusChange: { [weak self] isLow, kind in
        self?.notify(bufferStatus: isLow, of: kind)
    })

    // The data stream subsystem (the topic→handler registry, the outgoing manager, and packet
    // routing) behind one reference. Staged as the room-scoped dependency tier, so it is present
    // whatever the stage: stream handlers survive reconnects and can be registered before connect.
    var dataStreams: DataStreams { _state.stage.dataStreams }

    // MARK: - Data Tracks

    var dataTracks: DataTracks? { _state.stage.connection?.dataTracks }

    // MARK: - Telemetry

    /// This Room's session in the telemetry pipeline, one trace for the Room's lifetime; `nil`
    /// after ``LiveKitSDK/disableTelemetry()``.
    let telemetryScope: TelemetryScope?
    private(set) var rtcTelemetry: RTCTelemetry?

    /// Records an app event in this Room's telemetry, exported as `custom.<name>` next to the
    /// SDK's own records, with this Room's correlation attributes.
    ///
    /// ```swift
    /// room.emitTelemetryEvent("checkout.started", attributes: ["cart.items": "3"])
    /// ```
    ///
    /// - Note: Names and keys up to 128 bytes, values up to 1024 bytes, at most 64 attributes and
    ///   no `lk.` keys; anything else is dropped, never truncated.
    public func emitTelemetryEvent(_ name: String, attributes: [String: String] = [:]) {
        telemetryScope?.emitCustom(name: name, attributes: attributes)
    }

    /// Sets a correlation attribute on every telemetry record this Room captures from now on, to
    /// match them with your own data (an order id, a tenant); `nil` removes it.
    ///
    /// ```swift
    /// room.setTelemetryAttribute("app.order_id", value: order.id)
    /// ```
    ///
    /// - Note: Same limits as ``emitTelemetryEvent(_:attributes:)``, at most 64 per Room.
    public func setTelemetryAttribute(_ key: String, value: String?) {
        telemetryScope?.setAttribute(key: key, value: value)
    }

    /// The Room and local participant on every record from now on: at join, full reconnect, move
    /// and room update. Takes the Room's state explicitly so `onDidMutate` can call it.
    func updateTelemetryRoom(_ state: State? = nil) {
        let state = state ?? _state.copy()
        telemetryScope?.setRoom(room: RoomIdentity(sid: state.sid?.stringValue,
                                                   name: state.name,
                                                   participantSid: localParticipant.sid?.stringValue,
                                                   participantIdentity: localParticipant.identity?.stringValue))
    }

    // MARK: - PreConnect

    lazy var preConnectBuffer = PreConnectAudioBuffer(room: self)

    // MARK: - Queue

    var _blockProcessQueue = DispatchQueue(label: "LiveKitSDK.engine.pendingBlocks",
                                           qos: .default)

    var _queuedBlocks = [ConditionalExecutionEntry]()

    // MARK: - RPC

    let rpcClient = RpcClientManager()
    let rpcServer = RpcServerManager()

    // MARK: - State

    /// A connect's telemetry attempt, compared by identity.
    struct ConnectAttempt: Equatable {
        let span: TelemetrySpan
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.span === rhs.span }
    }

    struct State: Equatable {
        // Options
        var connectOptions: ConnectOptions
        var roomOptions: RoomOptions

        var sid: Sid?
        var name: String?
        var metadata: String?

        var remoteParticipants = [Participant.Identity: RemoteParticipant]()
        var activeSpeakers = [Participant]()

        var creationTime: Date?
        var isRecording: Bool = false

        var maxParticipants: Int = 0
        var numParticipants: Int = 0
        var numPublishers: Int = 0

        var serverInfo: Livekit_ServerInfo?

        // Engine
        var providedUrl: URL?
        var connectedUrl: URL?
        var token: String?
        var preparedRegion: RegionInfo?

        // preferred reconnect mode which will be used only for next attempt
        var nextReconnectMode: ReconnectMode?
        var isReconnectingWithMode: ReconnectMode?
        var connectionState: ConnectionState = .disconnected
        var reconnectTask: AnyTaskCancellable?
        var disconnectError: LiveKitError?
        var hasPublished: Bool = false
        // Reset by `cleanUp`: a loss from before a new connection must not resume it
        var hasLostConnectivity: Bool = false

        // Dependency plane: which per-connection / per-join subsystems exist. Payloads are staged
        // and retired only through its transitions (connect / configureTransports / cleanUp).
        // No default: the room-scoped tier every stage carries has to be supplied by `Room.init`.
        var stage: DependencyStage

        var transport: TransportMode? { stage.join?.transport }

        // Timing
        var connectSpan: Span?
        /// The staged connect's telemetry attempt, from the mutation that stages it: the app's
        /// `connectSpan` joins it only after the lock is released.
        var connectAttempt: ConnectAttempt?

        // Agents
        var transcriptionReceivedTimes: [String: Date] = [:]

        // Server can deliver `sid` / `name` in a later `RoomUpdate` (e.g. when the
        // initial `JoinResponse.room.sid` is empty). Don't overwrite a known value
        // with an empty one, otherwise `Room.sid()` resolves with an empty SID and
        // never updates.
        mutating func apply(roomInfo: Livekit_Room) {
            if !roomInfo.sid.isEmpty {
                sid = Room.Sid(from: roomInfo.sid)
            }
            if !roomInfo.name.isEmpty {
                name = roomInfo.name
            }

            metadata = roomInfo.metadata
            isRecording = roomInfo.activeRecording
            numParticipants = Int(roomInfo.numParticipants)
            numPublishers = Int(roomInfo.numPublishers)

            if roomInfo.maxParticipants != 0 {
                maxParticipants = Int(roomInfo.maxParticipants)
            }

            // Attempt to get millisecond precision.
            if roomInfo.creationTimeMs != 0 {
                creationTime = Date(timeIntervalSince1970: TimeInterval(Double(roomInfo.creationTimeMs) / 1000))
            } else if roomInfo.creationTime != 0 {
                creationTime = Date(timeIntervalSince1970: TimeInterval(roomInfo.creationTime))
            }
        }

        @discardableResult
        mutating func updateRemoteParticipant(info: Livekit_ParticipantInfo, room: Room) -> RemoteParticipant {
            let identity = Participant.Identity(from: info.identity)
            // Check if RemoteParticipant with same identity exists...
            if let participant = remoteParticipants[identity] { return participant }
            // Create new RemoteParticipant...
            let participant = RemoteParticipant(info: info, room: room, connectionState: connectionState)
            remoteParticipants[identity] = participant
            return participant
        }

        // Find RemoteParticipant by Sid
        func remoteParticipant(forSid sid: Participant.Sid) -> RemoteParticipant? {
            remoteParticipants.values.first(where: { $0.sid == sid })
        }
    }

    let _state: StateSync<State>

    private let _sidCompleter = AsyncCompleter<Sid>(label: "sid", defaultTimeout: .resolveSid)

    // MARK: - Region

    let _regionManager = StateSync<RegionManager?>(nil)

    // MARK: Objective-C Support

    override public convenience init() {
        self.init(delegate: nil,
                  connectOptions: ConnectOptions(),
                  roomOptions: RoomOptions())
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    public init(delegate: RoomDelegate? = nil,
                connectOptions: ConnectOptions? = nil,
                roomOptions: RoomOptions? = nil)
    {
        // Ensure manager shared objects are instantiated
        #if !LK_BENCHMARK
        DeviceManager.prepare()
        AudioManager.prepare()
        #endif

        // Built before `super.init()`, so without the back-reference it needs; `attach` supplies
        // that below, while the room is still unreachable to anything else.
        let dataStreams = DataStreams()
        _state = StateSync(State(connectOptions: connectOptions ?? ConnectOptions(),
                                 roomOptions: roomOptions ?? RoomOptions(),
                                 stage: .idle(IdleDependencies(dataStreams: dataStreams))))

        telemetryScope = Telemetry.scope()
        signalClient = SignalClient(scope: telemetryScope)
        metricsManager = MetricsManager(scope: telemetryScope)
        super.init()

        dataStreams.attach(room: self)
        rtcTelemetry = telemetryScope.map { RTCTelemetry(room: self, scope: $0) }

        // log sdk & os versions
        log("sdk: \(LiveKitSDK.version), ffi: \(LiveKitSDK.ffiVersion), os: \(String(describing: Utils.os()))(\(Utils.osVersionString())), modelId: \(String(describing: Utils.modelIdentifier() ?? "unknown"))")

        // Lazy initialization is not atomic: force these while `self` is still owned by this initializer.
        _ = localParticipant
        _ = subscriberDataChannel
        _ = publisherDataChannel
        _ = preConnectBuffer

        signalClient._delegate.set(delegate: self)

        log()

        if let delegate {
            log("delegate: \(String(describing: delegate))")
            delegates.add(delegate: delegate)
        }

        // listen to app states
        Task { @MainActor in
            AppStateListener.shared.delegates.add(delegate: self)
        }

        ConnectivityListener.shared.add(delegate: self)

        Task {
            await metricsManager.register(room: self)
        }

        // trigger events when state mutates
        _state.onDidMutate = { [weak self] newState, oldState in
            guard let self else { return }

            if newState.sid != oldState.sid || newState.name != oldState.name {
                updateTelemetryRoom(newState)
            }

            // Telemetry uploads with this Room's latest token: at connect and on every refresh.
            if let url = newState.providedUrl, let token = newState.token, token != oldState.token || url != oldState.providedUrl {
                telemetryScope?.setServer(url: url.absoluteString, token: token)
            }

            // sid updated
            if let sid = newState.sid, sid != oldState.sid {
                // Resolve sid
                _sidCompleter.resume(returning: sid)
            }

            if case .connected = newState.connectionState {
                // metadata updated
                if let metadata = newState.metadata, metadata != oldState.metadata,
                   // don't notify if empty string (first time only)
                   oldState.metadata == nil ? !metadata.isEmpty : true
                {
                    delegates.notify(label: { "room.didUpdate metadata: \(metadata)" }) {
                        $0.room?(self, didUpdateMetadata: metadata)
                    }
                }

                // isRecording updated
                if newState.isRecording != oldState.isRecording {
                    delegates.notify(label: { "room.didUpdate isRecording: \(newState.isRecording)" }) {
                        $0.room?(self, didUpdateIsRecording: newState.isRecording)
                    }
                }
            }

            if newState.connectionState == .reconnecting, newState.isReconnectingWithMode == nil {
                log("reconnectMode should not be .none", .error)
            }

            if (newState.connectionState != oldState.connectionState) || (newState.isReconnectingWithMode != oldState.isReconnectingWithMode) {
                log("connectionState: \(oldState.connectionState) -> \(newState.connectionState), reconnectMode: \(String(describing: newState.isReconnectingWithMode))")
            }

            engine(self, didMutateState: newState, oldState: oldState)

            // execution control
            _blockProcessQueue.async { [weak self] in
                guard let self, !self._queuedBlocks.isEmpty else { return }

                log("[execution control] processing pending entries (\(_queuedBlocks.count))...")

                _queuedBlocks.removeAll { entry in
                    // return and remove this entry if matches remove condition
                    guard !entry.removeCondition(newState, oldState) else { return true }
                    // return but don't remove this entry if doesn't match execute condition
                    guard entry.executeCondition(newState, oldState) else { return false }

                    self.log("[execution control] condition matching block...")
                    entry.block()
                    // remove this entry
                    return true
                }
            }

            // Notify Room when state mutates
            Task { @MainActor in
                self.objectWillChange.send()
            }
        }
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    public func connect(url urlString: String,
                        token: String,
                        connectOptions: ConnectOptions? = nil,
                        roomOptions: RoomOptions? = nil) async throws
    {
        guard let providedUrl = URL(string: urlString), providedUrl.isValidForConnect else {
            log("URL parse failed", .error)
            throw LiveKitError(reported: .failedToParseUrl)
        }

        log("Connecting to room...", .info)

        var state = _state.copy()

        // update options if specified
        if let roomOptions, roomOptions != state.roomOptions {
            state = _state.mutate {
                $0.roomOptions = roomOptions
                return $0
            }
        }

        // update options if specified
        if let connectOptions, connectOptions != _state.connectOptions {
            _state.mutate { $0.connectOptions = connectOptions }
        }

        let preparedRegion = consumePreparedRegion(for: providedUrl)

        await cleanUp()

        // A new session, not a recovery of one: the endpoint may differ from the last connect on
        // this `Room`, or may have gained `/rtc/v1` since. `cleanUp()` deliberately keeps the
        // negotiated path so a reconnect can honour it, so clearing it is this call's job.
        await signalClient.resetSignalPathPreference()

        try Task.checkCancellation()

        // Wire RPC internals before any engine activity so incoming v2 streams aren't
        // dropped in the gap between init and connect. Idempotent across reconnects.
        await setupRpc()

        // Connection-scoped subsystems (data tracks, the E2EE manager derived from the room
        // options): carried across full reconnects, released on disconnect.
        let dependencies = ConnectionDependencies(idle: state.stage.idle, room: self, roomOptions: state.roomOptions)

        // One connect() = one attempt; reconnect cycles get their own spans.
        let (span, attempt) = try beginConnectAttempt(dependencies, url: providedUrl, token: token)

        // E2EE wiring: delegate registration and cryptors, then the pairs' manager — installed
        // for every options branch: sending consults the manager's data-channel toggle, but
        // receiving needs the manager regardless — a frame-only (legacy e2eeOptions) room must
        // still decrypt packets from participants publishing with data-channel encryption enabled.
        e2eeManager?.setup(room: self)
        subscriberDataChannel.set(e2eeManager: e2eeManager)
        publisherDataChannel.set(e2eeManager: e2eeManager)

        // Everything below runs inside the connect span: child spans nest under it and
        // warn/error records emitted meanwhile point at it.
        try await TelemetrySpan.$current.withValue(attempt) {
            var nextUrl = providedUrl
            var nextRegion: RegionInfo?
            let regionManager = await regionManager(for: providedUrl)

            if providedUrl.isCloud, let regionManager {
                await regionManager.resetAttempts(onlyIfExhausted: true)

                if let preparedRegion {
                    nextUrl = preparedRegion.url
                    nextRegion = preparedRegion
                } else if await regionManager.shouldRequestSettings() {
                    await regionManager.prepareSettingsFetch(token: token)
                }
            }

            // Concurrent mic publish mode
            let enableMicrophone = _state.connectOptions.enableMicrophone
            log("Concurrent enable microphone mode: \(enableMicrophone)")

            let createMicrophoneTrackTask: Task<LocalTrack, any Error>? = if let recorder = preConnectBuffer.recorder, recorder.isRecording {
                Task {
                    recorder.track
                }
            } else if enableMicrophone {
                Task {
                    let localTrack = await LocalAudioTrack.createTrack(options: _state.roomOptions.defaultAudioCaptureOptions,
                                                                       reportStatistics: _state.roomOptions.reportRemoteTrackStatistics)
                    // Initializes AudioDeviceModule's recording
                    try await localTrack.start()
                    return localTrack
                }
            } else {
                nil
            }

            do {
                let finalUrl: URL
                if providedUrl.isCloud {
                    guard let regionManager else {
                        throw LiveKitError(.onlyForCloud)
                    }

                    finalUrl = try await connectWithCloudRegionFailover(regionManager: regionManager,
                                                                        initialUrl: nextUrl,
                                                                        initialRegion: nextRegion,
                                                                        token: token)
                } else {
                    try await fullConnectSequence(nextUrl, token)
                    finalUrl = nextUrl
                }

                // Connect sequence successful
                log("Connect sequence completed")
                // Final check if cancelled, don't fire connected events
                try Task.checkCancellation()

                span.record("room_connected")

                _state.mutate {
                    $0.connectedUrl = finalUrl
                    $0.connectionState = .connected
                }

                span.end()

                // Publish mic if mic task was created (its own span: `lk.connect` has ended)
                if let createMicrophoneTrackTask, !createMicrophoneTrackTask.isCancelled {
                    let track = try await createMicrophoneTrackTask.value
                    try await TelemetrySpan.$current.withValue(nil) {
                        try await localParticipant._publish(track: track, options: _state.roomOptions.defaultAudioPublishOptions.withPreconnect(preConnectBuffer.recorder?.isRecording ?? false))
                    }
                }
            } catch {
                log("Failed to resolve a region or connect: \(error)")
                // The telemetry attempt with the error, then the app's span: each begun span ends once.
                span.end(with: error)
                // Stop the track if it was created but not published
                if let createMicrophoneTrackTask, !createMicrophoneTrackTask.isCancelled,
                   case let .success(track) = await createMicrophoneTrackTask.result
                {
                    try? await track.stop()
                }

                await cleanUp(withError: error)
                throw error // Re-throw the original error
            }
        }

        log("Connected to \(String(describing: self))", .info)
    }

    /// Admits one `connect()`: stages its dependencies and starts the telemetry attempt, then opens the
    /// app's span. A refused connect (another one is staged) throws before the tracer is called.
    ///
    /// The attempt starts in the staging mutation, before the observer hands the URL and token to
    /// `setServer`: an open `lk.connect` holds cached uploads. `start` is a core call made under this
    /// Room's state lock, as the observer's `setServer` and `setRoom` already are. The tracer is app
    /// code that can read this Room, so it runs after the lock is released. Its span becomes the
    /// Room's `connectSpan` only while this attempt is still the staged one. If a concurrent connect
    /// took over meanwhile (its `cleanUp()` retired this stage), this attempt ends its span and
    /// throws a cancellation before it can reach E2EE, the shared signal client or `cleanUp()`,
    /// which now belong to the other connect. The caller ends the returned span, outside the lock.
    func beginConnectAttempt(_ dependencies: ConnectionDependencies,
                             url: URL,
                             token: String,
                             tracing: any Tracing = sharedTracing) throws -> (span: Span, attempt: TelemetrySpan?)
    {
        let attempt = try _state.mutate {
            try $0.stage.begin(dependencies)
            let attempt = telemetryScope?.start(name: .connect, parent: nil)
            $0.connectAttempt = attempt.map(ConnectAttempt.init)
            $0.providedUrl = url
            $0.token = token
            $0.connectionState = .connecting
            return attempt
        }
        let span = tracing.beginSpan("connect")
        span.telemetry = attempt
        let owned = _state.mutate {
            guard $0.stage.connection === dependencies else { return false }
            $0.connectSpan = span
            return true
        }
        guard owned else {
            let error = LiveKitError(.cancelled, message: "Another connect took over this Room")
            span.end(with: error)
            throw error
        }
        return (span, attempt)
    }

    public func disconnect() async {
        let shouldDisconnect = _state.mutate {
            switch $0.connectionState {
            case .disconnecting, .disconnected:
                return false
            default:
                $0.connectionState = .disconnecting
                return true
            }
        }
        guard shouldDisconnect else { return }

        cancelReconnect()

        do {
            try await signalClient.sendLeave()
        } catch {
            log("Failed to send leave with error: \(error)")
        }

        cancelReconnect()

        await cleanUp()

        cancelReconnect()
    }

    private func cancelReconnect() {
        _state.mutate {
            $0.reconnectTask = nil
        }
    }
}

// MARK: - Internal

extension Room {
    // Resets state of Room.
    //
    // Safety properties:
    //
    //   Non-throwing: Every operation is either synchronous or `async` (no `try`).
    //   CancellationError cannot interrupt the sequence mid-execution because
    //   there are no throwing suspension points (`try await`).
    //
    //   Idempotent: Socket close, timer cancel, completer reset, and state
    //   mutation to .disconnected are all safe to call multiple times. A second
    //   cleanUp() on an already-disconnected Room is a no-op in effect.
    //
    //   No re-entrancy risk: The subscribe() helper suppresses onFailure
    //   callbacks when Task.isCancelled is true (AsyncSequence+Subscribe:47),
    //   so cancelling the messageLoopTask inside cleanUp cannot trigger a
    //   recursive cleanUp call through the onFailure path.
    //
    // Cancellation contract — cleanUp() must NEVER be guarded by Task.isCancelled:
    // A Leave handler continues cleanup after SignalClient.cleanUp cancels its message loop.
    //
    //   disconnect()
    //       cancelReconnect() ──► reconnectTask cancelled
    //       await cleanUp()   ──► runs in disconnect's own (non-cancelled) Task
    //
    //   startReconnect() catch
    //       if !Task.isCancelled ──► skips when reconnect was cancelled;
    //       await cleanUp()         caller (disconnect/new reconnect) owns cleanup
    //
    //   connect() catch
    //       await cleanUp()   ──► connect failed, clean up and re-throw
    //
    // @nonobjc is required: Room is @objcMembers, which causes async method
    // calls to create a new task context — silently breaking Task.isCancelled
    // propagation. This method is internal and never called from ObjC.
    // swiftlint:disable:next function_body_length
    @nonobjc func cleanUp(withError disconnectError: Error? = nil,
                          isFullReconnect: Bool = false) async
    {
        log("withError: \(String(describing: disconnectError)), isFullReconnect: \(isFullReconnect)")
        // connect() cleans up first too; only a session that existed has ended.
        if !isFullReconnect, _state.connectionState != .disconnected {
            telemetryScope?.disconnected(reason: DisconnectReason(disconnectError)) // a no-op after a more specific report
        }

        // Reap all in-flight RPCs with `recipientDisconnected` (1503). Runs before the
        // participant-state wipe so callers don't hang on the response timeout during
        // disconnect / full reconnect.
        await rpcClient.handleAllPendingDisconnected()

        // Reset completers
        _sidCompleter.reset(throwing: disconnectError)
        primaryTransportConnectedCompleter.reset(throwing: disconnectError)
        publisherTransportConnectedCompleter.reset(throwing: disconnectError)
        await activeParticipantCompleters.reset(throwing: disconnectError)
        await signalClient.cleanUp(withError: disconnectError)
        // Cancel all track stats timers before closing transports to prevent
        // stats collection from accessing destroyed WebRTC channels.
        cancelTimers()
        await cleanUpRTC(withError: disconnectError)
        // Both branches fail open data streams (`dataStreams.reset()`) so their handlers return; a
        // handler blocked on a reader that will never finish would stall its topic's ordered queue.
        // After the transports are down, so no late packet can open a reader that outlives the abort.
        var retiredConnection: ConnectionDependencies?
        if isFullReconnect {
            // Data tracks are connection-scoped: across a full reconnect only their transport
            // channels are swapped so published tracks can be republished. First after
            // `cleanUpRTC`: until this re-arms the publish gates, the stale ones let a publish through.
            dataTracks?.handleTransportsTeardown(reconnecting: _state.isReconnectingWithMode != nil)
            // Remote data tracks outlive the reconnect — the subsystem re-attaches them to the
            // recreated participants. Detach them here, before `cleanUpParticipants` reports an
            // unpublish for tracks that were never unpublished.
            for participant in _state.remoteParticipants.values {
                participant.detachDataTracks()
            }
            dataStreams.reset()
            _state.stage.connection?.renewOutgoingDataStreams(room: self)
        } else {
            dataStreams.reset()
            retiredConnection = _state.mutate { $0.stage.end() }.connection
        }
        await cleanUpParticipants(isFullReconnect: isFullReconnect)

        // E2EE: a full reconnect keeps the manager and releases only the frame cryptors (they
        // rebuild through the publish/subscribe delegate hooks as tracks return); connection
        // teardown releases the retired manager and detaches the pairs' reference.
        if isFullReconnect {
            e2eeManager?.cleanUp(isFullReconnect: true)
        } else {
            retiredConnection?.tearDown()
            subscriberDataChannel.set(e2eeManager: nil)
            publisherDataChannel.set(e2eeManager: nil)
        }

        // Reset state
        _state.mutate {
            // if isFullReconnect, keep connection related states
            $0 = isFullReconnect ? State(
                connectOptions: $0.connectOptions,
                roomOptions: $0.roomOptions,
                providedUrl: $0.providedUrl,
                connectedUrl: $0.connectedUrl,
                token: $0.token,
                nextReconnectMode: $0.nextReconnectMode,
                isReconnectingWithMode: $0.isReconnectingWithMode,
                connectionState: $0.connectionState,
                reconnectTask: $0.reconnectTask,
                stage: $0.stage,
            ) : State(
                connectOptions: $0.connectOptions,
                roomOptions: $0.roomOptions,
                connectionState: .disconnected,
                reconnectTask: $0.reconnectTask,
                disconnectError: LiveKitError.from(error: disconnectError),
                stage: $0.stage,
            )
        }
    }

    private func cancelTimers() {
        for (_, participant) in allParticipants {
            for (_, publication) in participant._state.trackPublications {
                publication.track?.cancelStatisticsTimer()
            }
        }
    }

    private func setupRpc() async {
        await rpcClient.attach(to: self)
        await rpcServer.attach(to: self)
        dataStreams.registerTextStreamHandlerIfNeeded(for: RpcStreamTopic.request) { [weak rpcServer] reader, identity in
            await rpcServer?.handleIncomingRequestStream(reader: reader, callerIdentity: identity)
        }
        dataStreams.registerTextStreamHandlerIfNeeded(for: RpcStreamTopic.response) { [weak rpcClient] reader, identity in
            await rpcClient?.handleIncomingResponseStream(reader: reader, senderIdentity: identity)
        }
    }
}

// MARK: - Internal

extension Room {
    func cleanUpParticipants(isFullReconnect: Bool = false, notify _notify: Bool = true) async {
        log("notify: \(_notify)")

        // Stop all local & remote tracks
        var allParticipants: [Participant] = Array(_state.remoteParticipants.values)
        if !isFullReconnect {
            allParticipants.append(localParticipant)
        }

        // Clean up Participants concurrently
        await withTaskGroup { group in
            for participant in allParticipants {
                group.addTask {
                    await participant.cleanUp(notify: _notify)
                }
            }

            await group.waitForAll()
        }

        _state.mutate {
            $0.remoteParticipants = [:]
        }
    }

    func _onParticipantDidDisconnect(identity: Participant.Identity) async {
        let participant = _state.mutate { $0.remoteParticipants.removeValue(forKey: identity) }
        await _onParticipantDidDisconnect(identity: identity, removed: participant)
    }

    func _onParticipantDidDisconnect(identity: Participant.Identity, removed participant: RemoteParticipant?) async {
        // Reap any in-flight RPCs targeting this participant before tearing them down,
        // so the caller sees `recipientDisconnected` (1503) immediately instead of
        // hanging until the user-supplied `responseTimeout`.
        await rpcClient.handleParticipantDisconnected(identity)
        dataStreams.closeStreams(from: identity)

        guard let participant else {
            // Another clean-up already removed it. The identity stays out of the log.
            log("skipping participant disconnect: already removed", .error, toTelemetry: !_state.connectionState.isTearingDown)
            return
        }

        await participant.cleanUp(notify: true)
    }
}

// MARK: - Session Migration

extension Room {
    func resetTrackSettings() {
        log("resetting track settings...")

        // create an array of RemoteTrackPublication
        let remoteTrackPublications = _state.remoteParticipants.values.map {
            $0._state.trackPublications.values.compactMap { $0 as? RemoteTrackPublication }
        }.joined()

        // reset track settings for all RemoteTrackPublication
        for publication in remoteTrackPublications {
            publication.resetTrackSettings()
        }
    }
}

// MARK: - ConnectivityListenerDelegate

extension Room: ConnectivityListenerDelegate {
    func connectivityListener(_: ConnectivityListener, didUpdate hasConnectivity: Bool) {
        guard shouldResume(onConnectivity: hasConnectivity) else { return }

        Task {
            try? await startReconnect(reason: .networkSwitch)
        }
    }

    /// Records a loss. Returns `true` when connectivity returns after a loss and the room is connected with no reconnect in progress.
    func shouldResume(onConnectivity hasConnectivity: Bool) -> Bool {
        _state.mutate {
            let hadLostConnectivity = $0.hasLostConnectivity
            $0.hasLostConnectivity = !hasConnectivity
            // A connection from before the loss can stay silent for a long time before it fails
            return hasConnectivity && hadLostConnectivity && $0.connectionState == .connected && $0.isReconnectingWithMode == nil
        }
    }
}

// MARK: - AppStateDelegate

extension Room: AppStateDelegate {
    func appDidEnterBackground() {
        guard _state.roomOptions.suspendLocalVideoTracksInBackground else { return }

        let cameraVideoTracks = localParticipant.localVideoTracks.filter { $0.source == .camera }

        guard !cameraVideoTracks.isEmpty else { return }

        Task.detached {
            for cameraVideoTrack in cameraVideoTracks {
                do {
                    try await cameraVideoTrack.suspend()
                } catch {
                    self.log("Failed to suspend video track with error: \(error)")
                }
            }
        }
    }

    func appWillEnterForeground() {
        let cameraVideoTracks = localParticipant.localVideoTracks.filter { $0.source == .camera }

        guard !cameraVideoTracks.isEmpty else { return }

        Task.detached {
            for cameraVideoTrack in cameraVideoTracks {
                do {
                    try await cameraVideoTrack.resume()
                } catch {
                    self.log("Failed to resumed video track with error: \(error)")
                }
            }
        }
    }

    func appWillTerminate() {
        // attempt to disconnect if already connected.
        // this is not guranteed since there is no reliable way to detect app termination.
        Task.detached {
            await self.disconnect()
        }
    }

    func appWillSleep() {
        Task.detached {
            await self.disconnect()
        }
    }

    func appDidWake() {}
}

// MARK: - Devices

// swiftformat:disable:next extensionAttributes
public extension Room {
    /// Set this to true to bypass initialization of voice processing.
    @available(*, deprecated, renamed: "AudioManager.shared.isVoiceProcessingBypassed")
    @objc
    static var bypassVoiceProcessing: Bool {
        get { AudioManager.shared.isVoiceProcessingBypassed }
        set { AudioManager.shared.isVoiceProcessingBypassed = newValue }
    }
}

// MARK: - DataChannelDelegate

extension Room: DataChannelDelegate {
    func dataChannel(_: DataChannelPair, didReceiveDataPacket dataPacket: Livekit_DataPacket, serialized: Data?, encryptionType: EncryptionType) {
        switch dataPacket.value {
        case let .speaker(update): engine(self, didUpdateSpeakers: update.speakers)
        case let .user(userPacket): engine(self, didReceiveUserPacket: userPacket, participantIdentity: dataPacket.participantIdentity, encryptionType: encryptionType)
        case let .transcription(packet): room(didReceiveTranscriptionPacket: packet)
        case let .rpcResponse(response): room(didReceiveRpcResponse: response)
        case let .rpcAck(ack): room(didReceiveRpcAck: ack)
        case let .rpcRequest(request): room(didReceiveRpcRequest: request, from: dataPacket.participantIdentity)
        case .streamHeader, .streamChunk, .streamTrailer:
            // Forward the whole (already-decrypted, deduped) packet; the UniFFI incoming manager
            // decodes the stream header/chunk/trailer itself. The encryption type travels beside it
            // because decryption consumed the packet field that carried it.
            dataStreams.handleIncoming(dataPacket, serialized: serialized, encryptionType: encryptionType)
        default: return
        }
    }

    func dataChannel(_: DataChannelPair, didFailToDecryptDataPacket _: Livekit_DataPacket, error: LiveKitError) {
        delegates.notify {
            $0.room?(self, didFailToDecryptDataWithEror: error)
        }
    }

    /// The single funnel for buffer-status reports: the publisher pair's drains and the data-track
    /// drain all arrive here by closure, so there is exactly one route to the public delegate.
    func notify(bufferStatus isLow: Bool, of kind: DataChannelKind) {
        delegates.notify {
            $0.room?(self, didUpdateBufferStatus: isLow, of: kind)
        }
    }
}
