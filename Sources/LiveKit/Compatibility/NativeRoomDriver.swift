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
    // The driver is the only writer. Synchronous v2 commands read this same handle.
    nonisolated let nativeRoom = StateSync<LiveKitFFI.Room?>(nil)
    private var session: LiveKitFFI.Room? { nativeRoom.copy() }

    private(set) var events: RoomEvents?
    /// The cancel of a connect in progress. No room exists before the connection.
    private var connecting: Cancellation?
    private var eventLoop: AnyTaskCancellable?
    private var stateLoop: AnyTaskCancellable?
    private struct RpcRegistration {
        let id = UUID()
        let handler: RpcHandler
    }

    private var handlers: [String: RpcRegistration] = [:]
    private var confirmedRpcMethods: Set<String> = []
    private let rpcOperations = SerialRunnerActor<Void>()
    private var closing = false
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
        try Task.checkCancellation()
        let cancel = Cancellation()
        connecting = cancel
        room.beginNativeConnect(url: parsed, token: token, connect: connect, options: options)
        let connection: RoomConnection
        do {
            connection = try await cancellingNative({ cancel.cancel() }) {
                try await connectRoom(url: url, token: token, options: nativeOptions, tracks: [], cancel: cancel)
            }
            // Disconnect may have won after Rust returned but before this actor resumed.
            guard !closing else {
                connection.room.shutdown()
                await connection.room.closed()
                throw CancellationError()
            }
            connecting = nil
        } catch {
            await room.resetNativeState(error: closing ? nil : error)
            connecting = nil
            closing = false
            resumeCloseWaiters()
            throw LiveKitError.from(error: error) ?? LiveKitError(.invalidState, message: String(describing: error))
        }
        let native = connection.room
        events = connection.events
        nativeRoom.mutate { $0 = native }
        do {
            try await adopt(connection, room: room, url: parsed)
        } catch {
            if session === native { await disconnect(room: room, error: error) }
            throw LiveKitError.from(error: error) ?? LiveKitError(.invalidState, message: String(describing: error))
        }
    }

    /// Applies the state of a new connection to the v2 room and starts the event loops.
    private func adopt(_ connection: RoomConnection, room: Room, url: URL) async throws {
        let native = connection.room
        try Task.checkCancellation()
        room.applyNativeRoomValues(native.info(), includingOrderedValues: true)
        room.applyNativeJoin(connection)
        try await synchronizeRpcMethods(on: native)
        guard session === native else { throw CancellationError() }
        room._state.mutate { $0.connectedUrl = url; $0.connectionState = .connected }
        await room.applyNativeMedia(connection)
        guard session === native else { throw CancellationError() }
        startObservation(native, events: connection.events, room: room)
    }

    func disconnect(room: Room, error: Error? = nil) async {
        if closing {
            await withCheckedContinuation { closeWaiters.append($0) }
            return
        }
        if let connecting {
            // Ends connect(), which resets the room state and resumes this call.
            closing = true
            await Task.detached { connecting.cancel() }.value
            // connect() can end during the line above. Then nothing remains to wait for.
            if self.connecting === connecting { await withCheckedContinuation { closeWaiters.append($0) } }
            return
        }
        guard let native = session else { return }
        closing = true
        nativeRoom.mutate { $0 = nil }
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
        self.events = nil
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

    // A delegate can see A → B → A even when observe() coalesces the two writes.
    // swiftlint:disable:next cyclomatic_complexity
    private func receive(_ event: RoomEvent, session native: LiveKitFFI.Room, room: Room) async {
        guard session === native else { return }
        switch event {
        case let .dataReceived(payload, topic, _, participant, encryption):
            room.didReceive(data: payload, topic: topic ?? "", participantIdentity: participant?.identity() ?? "", encryptionType: encryption.lkType)
        case let .byteStreamOpened(reader, identity):
            room.dataStreams.handleByteStreamOpened(reader, identity: identity)
        case let .textStreamOpened(reader, identity):
            room.dataStreams.handleTextStreamOpened(reader, identity: identity)
        case let .rpcRequested(method, data, reply):
            handleRpc(method, data: data, reply: reply)
        case let .dataTrackPublished(track, identity):
            room.nativeDataTrackPublished(track, identity: identity)
        case let .dataTrackUnpublished(_, identity, sid):
            room.nativeDataTrackUnpublished(sid: sid, identity: identity)
        case .dtmfReceived: break // The public Swift API has no DTMF receive callback.
        case let .disconnected(reason):
            await disconnect(room: room, error: reason == .clientInitiated ? nil : LiveKitError(reason.lkErrorType))
        case let .participantDisconnected(handle):
            let info = handle.info()
            let identity = Participant.Identity(from: info.identity)
            guard room.remoteParticipants[identity]?.sid?.stringValue == info.sid else { return }
            await room.removeParticipant(identity)
        case let .trackPublished(handle, publication):
            let participant = room.remoteParticipants[Participant.Identity(from: handle.identity())]
            await participant?.publish(publication, values: publication.values(), session: native)
        case let .trackUnpublished(handle, publication):
            if let remote = room.publication(publication, of: handle) as? RemoteTrackPublication,
               let participant = remote.participant as? RemoteParticipant
            {
                try? await participant.unpublish(publication: remote)
            }
        case let .localTrackRepublished(previous, _, publication, _):
            await room.localParticipant.replaceNativePublication(previous: previous, publication: publication, session: native)
        case let .trackSubscribed(participant, publication, track):
            await room.applyNativeSubscription(publication, identity: participant.identity(), track: track, session: native)
        case let .trackUnsubscribed(participant, publication, track):
            await room.applyNativeSubscription(publication, identity: participant.identity(), track: nil, removing: track, session: native)
        case let .trackSubscriptionFailed(ffiParticipant, sid, error):
            let identity = ffiParticipant.identity()
            if let participant = room.remoteParticipants[Participant.Identity(from: identity)] {
                room.delegates.notify { $0.room?(room, participant: participant, didFailToSubscribeTrackWithSid: Track.Sid(from: sid), error: LiveKitError(.invalidState, message: String(describing: error))) }
            }
        case .localTrackPublished:
            break // The v2 publish command installs the caller's existing local track.
        case .participantEncryptionStatusChanged, .encryptionStateChanged:
            break // The v2 adapter has no per-participant encryption state.
        default: _ = room.applyNativeRoomEvent(event)
        }
    }

    private func receiveRoomValues(_ values: LiveKitFFI.RoomInfo, native: LiveKitFFI.Room, room: Room) {
        guard session === native else { return }
        room.applyNativeRoomValues(values)
    }
}

extension NativeRoomDriver {
    func registerRpcMethod(_ method: String, handler: @escaping RpcHandler) async throws {
        guard handlers[method] == nil else { throw LiveKitError(.invalidState, message: "RPC handler already registered") }
        let registration = RpcRegistration(handler: handler)
        handlers[method] = registration
        guard let session else { return }
        do {
            try await synchronizeRpcMethods(on: session)
        } catch {
            if handlers[method]?.id == registration.id { handlers[method] = nil }
            throw LiveKitError.mappingNative(error)
        }
    }

    func unregisterRpcMethod(_ method: String) async {
        handlers[method] = nil
        guard let session else { return }
        try? await synchronizeRpcMethods(on: session)
    }

    private func synchronizeRpcMethods(on native: LiveKitFFI.Room) async throws {
        try await rpcOperations.run { try await self.reconcileRpcMethods(on: native) }
    }

    private func reconcileRpcMethods(on native: LiveKitFFI.Room) async throws {
        while session === native {
            if let method = confirmedRpcMethods.first(where: { handlers[$0] == nil }) {
                do {
                    try await native.unregisterRpcMethod(method: method)
                } catch {
                    Room.log("Native RPC unregister was not confirmed: \(error)", .warning)
                }
                guard session === native else { return }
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
                guard session === native else { return }
                confirmedRpcMethods.insert(method)
            } else { return }
        }
    }

    func isRpcMethodRegistered(_ method: String) -> Bool { handlers[method] != nil }

    func performRpc(destinationIdentity: Participant.Identity, method: String, payload: String,
                    responseTimeout: TimeInterval, maxRoundTripLatency: TimeInterval) async throws -> String
    {
        guard let session else { throw RpcError.builtIn(.sendFailed) }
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

    private func handleRpc(_ method: String, data: LiveKitFFI.RpcInvocationData, reply: RpcReply) {
        guard let handler = handlers[method]?.handler else {
            _ = reply.reject(error: .Failed(code: 1400, reason: "Unsupported method", data: nil))
            return
        }
        rpcTasks[data.requestId] = Task { [weak self] in
            do {
                let response = try await handler(.init(requestId: data.requestId, callerIdentity: .init(from: data.callerIdentity),
                                                       payload: data.payload, responseTimeout: data.responseTimeout))
                _ = reply.respond(payload: response)
            } catch {
                let rpc = error as? RpcError ?? .builtIn(.applicationError)
                _ = reply.reject(error: .Failed(code: UInt32(clamping: rpc.code), reason: rpc.message, data: rpc.data))
            }
            await self?.finishRpc(data.requestId)
        }.cancellable()
    }

    private func finishRpc(_ id: String) { rpcTasks[id] = nil }
}
