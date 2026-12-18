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
internal import LiveKitTransport
import Foundation

/// Removable v2 state/delegate adapter. `LiveKitFFI.Room` is the Rust core room: it owns connection, commands and teardown.
actor NativeRoomDriver {
    private var session: LiveKitFFI.Room?
    private(set) var events: RoomEvents?
    /// The cancel of a connect in progress. No room exists before the connection.
    private var connecting: Cancellation?
    private var connectAbandoned = false
    private var eventLoop: AnyTaskCancellable?
    private var stateLoop: AnyTaskCancellable?
    private var projection: NativeRoomState?
    private struct RpcRegistration {
        let id = UUID()
        let handler: RpcHandler
    }

    private var handlers: [String: RpcRegistration] = [:]
    private var confirmedRpcMethods: Set<String> = []
    private let rpcOperations = SerialRunnerActor<Void>()
    private var closing = false
    private var reportedPacketMetadataGap = false
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private var rpcTasks: [String: AnyTaskCancellable] = [:]

    init() { LiveKitTransport.initialize() }

    deinit {
        let events = events
        let connecting = connecting
        // UniFFI cancellation must not run synchronously on Swift's task cancellation stack.
        // The Rust core closes the room when its last handle is released.
        Task.detached {
            events?.cancel()
            connecting?.cancel()
        }
    }

    func connect(room: Room, url: String, token: String, connectOptions: ConnectOptions?, roomOptions: RoomOptions?) async throws {
        guard session == nil, connecting == nil, !closing else {
            throw LiveKitError(.invalidState, message: "A native session is already active")
        }
        guard let parsed = URL(string: url), parsed.isValidForConnect else {
            throw LiveKitError(.failedToParseUrl)
        }
        let connect = connectOptions ?? room._state.connectOptions
        let options = roomOptions ?? room._state.roomOptions
        try Task.checkCancellation()
        let nativeOptions = try Self.options(connect, options)
        if let encryption = options.encryptionOptions {
            room.nativeE2EE.mutate { $0 = E2EEManager(options: encryption) }
        } else if let encryption = options.e2eeOptions {
            room.nativeE2EE.mutate { $0 = E2EEManager(e2eeOptions: encryption) }
        }
        try Task.checkCancellation()
        let cancel = Cancellation()
        connecting = cancel
        connectAbandoned = false
        reportedPacketMetadataGap = false
        room._state.mutate {
            $0.connectOptions = connect
            $0.roomOptions = options
            $0.providedUrl = parsed
            $0.token = token
            $0.connectionState = .connecting
        }
        let connection: RoomConnection
        do {
            connection = try await cancellingNative({ cancel.cancel() }) {
                try await connectRoom(url: url, token: token, options: nativeOptions, tracks: [], cancel: cancel)
            }
            connecting = nil
        } catch {
            // No room exists. The Rust core closes a connection that completes after the cancel.
            await room.resetNativeState(error: connectAbandoned ? nil : error)
            connecting = nil
            resumeCloseWaiters()
            throw LiveKitError.from(error: error) ?? LiveKitError(.invalidState, message: String(describing: error))
        }
        let native = connection.room
        session = native
        events = connection.events
        room.nativeRoom.mutate { $0 = native }
        do {
            try await adopt(connection, room: room, url: parsed)
        } catch {
            if session === native, !closing { await disconnect(room: room, error: error) }
            throw LiveKitError.from(error: error) ?? LiveKitError(.invalidState, message: String(describing: error))
        }
    }

    /// Applies the state of a new connection to the v2 room and starts the event loops.
    private func adopt(_ connection: RoomConnection, room: Room, url: URL) async throws {
        let native = connection.room
        let snapshot = NativeRoomState(connection)
        try Task.checkCancellation()
        guard session === native, !closing else { throw CancellationError() }
        projection = snapshot
        room.applyNativeRoomValues(snapshot.room, includingOrderedValues: true)
        await room.applyNativeSnapshot(snapshot)
        guard session === native, !closing else { throw CancellationError() }
        try await synchronizeRpcMethods(on: native)
        guard session === native, !closing else { throw CancellationError() }
        room._state.mutate { $0.connectedUrl = url; $0.connectionState = .connected }
        await room.applyNativeMedia(snapshot)
        guard session === native, !closing else { throw CancellationError() }
        startObservation(native, events: connection.events, room: room)
    }

    func disconnect(room: Room, error: Error? = nil) async {
        if closing {
            await withCheckedContinuation { closeWaiters.append($0) }
            return
        }
        if let connecting {
            // Ends connect(), which resets the room state and resumes this call.
            connectAbandoned = true
            await Task.detached { connecting.cancel() }.value
            // connect() can end during the line above. Then nothing remains to wait for.
            if self.connecting != nil { await withCheckedContinuation { closeWaiters.append($0) } }
            return
        }
        guard let native = session else { return }
        closing = true
        room.nativeRoom.mutate { $0 = nil }
        room._state.mutate { if $0.connectionState != .connecting { $0.connectionState = .disconnecting } }
        eventLoop = nil
        stateLoop = nil
        rpcTasks.removeAll()
        let events = events
        await Task.detached { events?.cancel() }.value
        native.shutdown()
        // ponytail: no time limit on this wait. Race it with a timeout if a core close ever hangs.
        await native.closed()
        await room.resetNativeState(error: error)
        session = nil
        self.events = nil
        projection = nil
        confirmedRpcMethods.removeAll()
        closing = false
        resumeCloseWaiters()
    }

    private func resumeCloseWaiters() {
        let waiters = closeWaiters
        closeWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func startObservation(_ native: LiveKitFFI.Room, events: RoomEvents, room: Room) {
        startEvents(events, session: native, room: room)
        stateLoop = native.states.subscribe(self) { [weak room] driver, values in
            guard let room else { return }
            await driver.receiveRoomValues(values, native: native, room: room)
        } onFailure: { [weak room] _, error in
            room?.log("Native state observation ended: \(error)", .warning)
        }
    }

    private func startEvents(_ events: RoomEvents, session native: LiveKitFFI.Room, room: Room) {
        eventLoop = Task { [weak self, weak room] in
            // Pulls on demand, in core order. The stream ends when the room closed.
            while let event = try? await cancellingNative({ events.cancel() }, { await events.next() }) {
                guard let self, let room else { break }
                await receive(event, session: native, room: room)
            }
            // Also close on EOF or early exit. Join outside Swift's cancellation handler lock.
            await Task.detached { events.cancel() }.value
        }.cancellable()
    }

    private func receiveTransient(_ event: RoomEvent, room: Room) -> Bool {
        // Transient packets are not represented by snapshots.
        switch event {
        case let .dataReceived(payload, topic, _, participant):
            #warning("TODO: Preserve per-packet encryption metadata in native data events")
            if !reportedPacketMetadataGap {
                reportedPacketMetadataGap = true
                room.log("Native packets omit encryption metadata; the legacy delegate encryption field is not authoritative", .warning)
            }
            room.didReceive(data: payload, topic: topic ?? "", participantIdentity: participant?.identity() ?? "")
            return true
        case let .byteStreamOpened(reader, identity):
            room.dataStreams.handleByteStreamOpened(reader, identity: identity)
            return true
        case let .textStreamOpened(reader, identity):
            room.dataStreams.handleTextStreamOpened(reader, identity: identity)
            return true
        case let .rpcRequested(invocation):
            handleRpc(invocation)
            return true
        case let .dataTrackPublished(track, identity):
            room.nativeDataTrackPublished(track, identity: identity)
            return true
        case let .dataTrackUnpublished(_, identity, sid):
            room.nativeDataTrackUnpublished(sid: sid, identity: identity)
            return true
        case .dtmfReceived: return true // The public Swift API has no DTMF receive callback.
        default: return false
        }
    }

    // This projection preserves v2 ordered delegate transitions and membership.
    // Coalescing observations cannot replace it: an A→B→A name change must still
    // deliver both event-owned values. Core values come from immutable observations.
    // swiftlint:disable:next cyclomatic_complexity
    private func receive(_ event: RoomEvent, session native: LiveKitFFI.Room, room: Room) async {
        guard session === native, !closing, var snapshot = projection else { return }
        if receiveTransient(event, room: room) { return }
        switch event {
        case let .connectionStateChanged(state): snapshot.connection = state
        case let .disconnected(reason):
            await disconnect(room: room, error: reason == .clientInitiated ? nil : LiveKitError(reason.lkErrorType))
            return
        case let .roomMetadataChanged(info, _): snapshot.room?.metadata = info.metadata
        case let .roomUpdated(info): snapshot.room?.activeRecording = info.activeRecording
        case let .roomMoved(info):
            snapshot.room?.metadata = info.metadata
            snapshot.room?.activeRecording = info.activeRecording
        case let .tokenRefreshed(token): room._state.mutate { $0.token = token }
        case let .participantDisconnected(participant):
            let identity = participant.identity()
            snapshot.remoteParticipants.removeAll { $0.identity == identity }
            snapshot.publications.removeAll { $0.participantIdentity == identity }
        case let .trackPublished(participant, publication), let .trackMuted(participant, publication),
             let .trackUnmuted(participant, publication), let .localTrackPublished(participant, publication, _),
             let .trackSubscribed(participant, publication, _), let .trackUnsubscribed(participant, publication, _):
            snapshot.updatePublication(NativePublicationHandle(participant: participant, publication: publication))
        case let .trackUnpublished(_, publication):
            snapshot.publications.removeAll { $0.sid == publication.sid() }
        case let .localTrackRepublished(previous, participant, publication, _):
            snapshot.updatePublication(NativePublicationHandle(participant: participant, publication: publication), replacing: previous)
        case let .activeSpeakersChanged(speakers):
            updateSpeakers(speakers, in: &snapshot, room: room)
            projection = snapshot
            return
        case let .trackSubscriptionFailed(ffiParticipant, sid, error):
            let identity = ffiParticipant.identity()
            if let participant = room.remoteParticipants[Participant.Identity(from: identity)] {
                room.delegates.notify { $0.room?(room, participant: participant, didFailToSubscribeTrackWithSid: Track.Sid(from: sid), error: LiveKitError(.invalidState, message: String(describing: error))) }
            }
        default: snapshot.applyParticipantEvent(event)
        }
        projection = snapshot
        // Commit ordered fields synchronously on this actor, before any suspension.
        // applyNativeSnapshot deliberately never writes room information.
        if let info = snapshot.room { room.applyNativeRoomEventValues(info) }
        if case let .localTrackRepublished(previous, participant, publication, _) = event {
            let association = NativePublicationHandle(participant: participant, publication: publication)
            await room.localParticipant.replaceNativePublication(previous: previous, association: association, session: native)
        }
        await room.applyNativeSnapshot(snapshot)
        switch event {
        case let .trackSubscribed(participant, publication, track):
            await room.applyNativeSubscription(.init(participant: participant, publication: publication), track: track, session: native)
        case let .trackUnsubscribed(participant, publication, track):
            await room.applyNativeSubscription(.init(participant: participant, publication: publication), track: nil, removing: track, session: native)
        default: break
        }
    }

    private func updateSpeakers(_ speakers: [LiveKitFFI.Participant], in snapshot: inout NativeRoomState, room: Room) {
        let levels = Dictionary(speakers.map { ($0.identity(), $0.audioLevel()) }, uniquingKeysWith: { _, newest in newest })
        let localIdentity = snapshot.localParticipant?.identity ?? ""
        snapshot.localParticipant?.audioLevel = levels[localIdentity] ?? 0
        snapshot.localParticipant?.speaking = levels[localIdentity] != nil
        for index in snapshot.remoteParticipants.indices {
            let identity = snapshot.remoteParticipants[index].identity
            snapshot.remoteParticipants[index].audioLevel = levels[identity] ?? 0
            snapshot.remoteParticipants[index].speaking = levels[identity] != nil
        }
        room.didUpdateSpeakers(speakers.compactMap { speaker in
            let participant: Participant? = room.localParticipant.identity?.stringValue == speaker.identity()
                ? room.localParticipant : room.remoteParticipants[Participant.Identity(from: speaker.identity())]
            return participant.map { ($0, speaker.audioLevel()) }
        })
    }
}

extension NativeRoomDriver {
    private func receiveRoomValues(_ values: NativeRoomInfo, native: LiveKitFFI.Room, room: Room) {
        guard session === native, !closing, projection != nil else { return }
        // Do not copy observed values into the event projection. That older copy
        // can resume after an await; it must never overwrite this authority.
        room.applyNativeRoomValues(values)
    }

    func registerRpcMethod(_ method: String, handler: @escaping RpcHandler) async throws {
        guard handlers[method] == nil else { throw LiveKitError(.invalidState, message: "RPC handler already registered") }
        let registration = RpcRegistration(handler: handler)
        handlers[method] = registration
        guard let session, projection != nil, !closing else { return }
        do {
            try await synchronizeRpcMethods(on: session)
        } catch {
            if handlers[method]?.id == registration.id { handlers[method] = nil }
            throw LiveKitError.mappingNative(error)
        }
    }

    func unregisterRpcMethod(_ method: String) async {
        handlers[method] = nil
        guard let session, projection != nil, !closing else { return }
        try? await synchronizeRpcMethods(on: session)
    }

    private func synchronizeRpcMethods(on native: LiveKitFFI.Room) async throws {
        try await rpcOperations.run { try await self.reconcileRpcMethods(on: native) }
    }

    private func reconcileRpcMethods(on native: LiveKitFFI.Room) async throws {
        while session === native, !closing, projection != nil {
            if let method = confirmedRpcMethods.first(where: { handlers[$0] == nil }) {
                do {
                    try await native.unregisterRpcMethod(method: method)
                } catch {
                    Room.log("Native RPC unregister was not confirmed: \(error)", .warning)
                }
                guard session === native, !closing else { return }
                // Swift rejects residual handlers after failed removal; re-registering replaces the core handler and needs a fresh ack.
                confirmedRpcMethods.remove(method)
            } else if let (method, registration) = handlers.first(where: { !confirmedRpcMethods.contains($0.key) }) {
                do {
                    guard let events else { return }
                    try await native.registerRpcMethod(method: method, events: events)
                } catch {
                    if handlers[method]?.id == registration.id { handlers[method] = nil }
                    throw LiveKitError.mappingNative(error)
                }
                guard session === native, !closing else { return }
                confirmedRpcMethods.insert(method)
            } else { return }
        }
    }

    func isRpcMethodRegistered(_ method: String) -> Bool { handlers[method] != nil }

    func performRpc(destinationIdentity: Participant.Identity, method: String, payload: String,
                    responseTimeout: TimeInterval, maxRoundTripLatency: TimeInterval) async throws -> String
    {
        guard let session, !closing else { throw RpcError.builtIn(.sendFailed) }
        let timeout = max(responseTimeout, maxRoundTripLatency + 1)
        // The binding traps on a negative or infinite duration, so reject them here.
        _ = try Self.milliseconds(maxRoundTripLatency)
        _ = try Self.milliseconds(timeout)
        do {
            return try await abandoningOnCancel {
                try await session.performRpc(data: PerformRpcData(destinationIdentity: destinationIdentity.stringValue,
                                                                  method: method, payload: payload,
                                                                  responseTimeout: timeout, maxRoundTripLatency: maxRoundTripLatency))
            }
        } catch let LiveKitFFI.RpcError.Failed(code, reason, data) {
            throw RpcError(code: Int(code), message: reason, data: data ?? "")
        }
    }

    private func handleRpc(_ invocation: RpcInvocation) {
        let info = invocation.data()
        guard let handler = handlers[invocation.method()]?.handler else {
            _ = invocation.reject(error: .Failed(code: 1400, reason: "Unsupported method", data: nil))
            return
        }
        rpcTasks[info.requestId] = Task { [weak self] in
            do {
                let response = try await handler(.init(requestId: info.requestId, callerIdentity: .init(from: info.callerIdentity),
                                                       payload: info.payload, responseTimeout: info.responseTimeout))
                _ = invocation.respond(payload: response)
            } catch {
                let rpc = error as? RpcError ?? .builtIn(.applicationError)
                _ = invocation.reject(error: .Failed(code: UInt32(clamping: rpc.code), reason: rpc.message, data: rpc.data))
            }
            await self?.finishRpc(info.requestId)
        }.cancellable()
    }

    private func finishRpc(_ id: String) { rpcTasks[id] = nil }
}
