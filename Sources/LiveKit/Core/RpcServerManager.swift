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
import Foundation

/// Handler-side RPC.
///
/// Owns the registered method-handler table and the wire-level handling of incoming
/// RPC requests (both v1 packets and v2 streams). `Room.registerRpcMethod` and
/// `Room.unregisterRpcMethod` are one-line proxies that forward into this actor.
actor RpcServerManager: Loggable { // swiftlint:disable:this type_body_length
    private weak var room: Room?
    /// Files this manager's records under its Room's trace, not the process.
    private let scope = StateSync(WeakScope())

    /// Method-name → handler map. Persists across `Room.cleanUp` and reconnects so callers
    /// don't have to re-register on every transient disconnect; cleared only when this
    /// actor deallocates with its owning `Room`.
    private var handlers: [String: RpcHandler] = [:]

    func attach(to room: Room) {
        self.room = room
        scope.mutate { $0.scope = room.telemetryScope }
    }

    // MARK: - Public handler registration

    func registerHandler(_ method: String, handler: @escaping RpcHandler) throws {
        guard !isRpcMethodRegistered(method) else {
            throw LiveKitError(.invalidState, message: "RPC method '\(method)' already registered")
        }
        handlers[method] = handler
    }

    func unregisterHandler(_ method: String) {
        if handlers.removeValue(forKey: method) == nil {
            log("[Rpc] No handler registered for the RPC method to unregister", .warning)
        }
    }

    func isRpcMethodRegistered(_ method: String) -> Bool {
        handlers[method] != nil
    }

    // MARK: - Incoming dispatch

    // swiftlint:disable function_parameter_count
    /// Handle an RPC request that arrived as a v1 `RpcRequest` packet. Successful
    /// responses follow the caller's advertised `clientProtocol`: v2-capable callers
    /// get a v2 data-stream response (uncapped), legacy callers get a v1 packet.
    /// Errors always use a v1 packet per spec.
    func handleIncomingRequest(callerIdentity: Participant.Identity,
                               requestId: String,
                               method: String,
                               payload: String,
                               responseTimeout: TimeInterval,
                               version: Int) async
    {
        guard let room = try? requireRoom() else { return }

        do {
            try await publishAck(in: room, destinationIdentity: callerIdentity, requestId: requestId)
        } catch {
            log("[Rpc] Failed to publish RPC ack: \(error)", .error)
        }

        guard version == 1 else {
            do {
                try await publishResponse(in: room,
                                          destinationIdentity: callerIdentity,
                                          requestId: requestId,
                                          payload: nil,
                                          error: RpcError.builtIn(.unsupportedVersion))
            } catch {
                log("[Rpc] Failed to publish RPC error response: \(error)", .error)
            }
            return
        }

        let result = await dispatchToHandler(callerIdentity: callerIdentity,
                                             requestId: requestId,
                                             method: method,
                                             payload: payload,
                                             responseTimeout: responseTimeout)
        do {
            try await publishResult(result,
                                    in: room,
                                    destinationIdentity: callerIdentity,
                                    requestId: requestId)
        } catch {
            log("[Rpc] Failed to publish RPC response: \(error)", .error)
        }
    }

    // swiftlint:enable function_parameter_count

    // swiftlint:disable function_body_length
    /// Handle an RPC request that arrived as a v2 data stream on the `lk.rpc_request` topic.
    /// Successful responses are sent back as a data stream on `lk.rpc_response`; errors are
    /// sent as v1 `RpcResponse` packets per the spec.
    func handleIncomingRequestStream(reader: some TextStreamReading,
                                     callerIdentity: Participant.Identity) async
    {
        guard let room = try? requireRoom() else { return }

        let attrs = reader.info.attributes
        // requestId is the correlation key; without it we can't send a typed error back,
        // so log and bail (the caller will hit its own response timeout).
        guard let requestId = attrs[RpcStreamAttribute.requestId] else {
            log("[Rpc] Incoming v2 RPC request stream is missing request id; cannot correlate", .error)
            return
        }
        guard let method = attrs[RpcStreamAttribute.method],
              let timeoutMsString = attrs[RpcStreamAttribute.timeoutMs],
              let timeoutMs = UInt32(timeoutMsString),
              let version = attrs[RpcStreamAttribute.version]
        else {
            log("[Rpc] Incoming v2 RPC request stream is missing required attributes", .error)
            do {
                try await publishResponse(in: room,
                                          destinationIdentity: callerIdentity,
                                          requestId: requestId,
                                          payload: nil,
                                          error: RpcError(code: RpcError.BuiltInError.applicationError.code,
                                                          message: "RPC data stream malformed",
                                                          data: ""))
            } catch {
                log("[Rpc] Failed to publish malformed-attrs error response: \(error)", .error)
            }
            return
        }
        let responseTimeout = TimeInterval(timeoutMs) / 1000

        do {
            try await publishAck(in: room, destinationIdentity: callerIdentity, requestId: requestId)
        } catch {
            log("[Rpc] Failed to publish RPC ack: \(error)", .error)
        }

        guard version == RPC_STREAM_VERSION else {
            do {
                try await publishResponse(in: room,
                                          destinationIdentity: callerIdentity,
                                          requestId: requestId,
                                          payload: nil,
                                          error: RpcError.builtIn(.unsupportedVersion))
            } catch {
                log("[Rpc] Failed to publish RPC error response: \(error)", .error)
            }
            return
        }

        let payload: String
        do {
            payload = try await reader.readAll()
        } catch {
            // A stream's abnormal end carries the peer's reason.
            log("[Rpc] Failed to read v2 RPC request payload: \(error)", .error,
                exported: "[Rpc] Failed to read v2 RPC request payload: \(error.logCategory)")
            do {
                try await publishResponse(in: room,
                                          destinationIdentity: callerIdentity,
                                          requestId: requestId,
                                          payload: nil,
                                          error: RpcError(code: RpcError.BuiltInError.applicationError.code,
                                                          message: "Error reading RPC request payload",
                                                          data: ""))
            } catch {
                log("[Rpc] Failed to publish read-failure error response: \(error)", .error)
            }
            return
        }

        let result = await dispatchToHandler(callerIdentity: callerIdentity,
                                             requestId: requestId,
                                             method: method,
                                             payload: payload,
                                             responseTimeout: responseTimeout)
        do {
            try await publishResult(result,
                                    in: room,
                                    destinationIdentity: callerIdentity,
                                    requestId: requestId)
        } catch {
            log("[Rpc] Failed to publish RPC response: \(error)", .error)
        }
    }

    // swiftlint:enable function_body_length

    // MARK: - Handler dispatch

    private enum DispatchResult {
        case success(String)
        case failure(RpcError)
    }

    /// Look up the handler for `method`, invoke it, and produce a payload-or-error result.
    /// Size-checking the response is the responsibility of the publisher: the v1 wire has
    /// a 15 KB cap (enforced in `publishResponse`), the v2 stream wire is unbounded.
    private func dispatchToHandler(callerIdentity: Participant.Identity,
                                   requestId: String,
                                   method: String,
                                   payload: String,
                                   responseTimeout: TimeInterval) async -> DispatchResult
    {
        guard let handler = handlers[method] else {
            return .failure(RpcError.builtIn(.unsupportedMethod))
        }

        do {
            let response = try await handler(RpcInvocationData(requestId: requestId,
                                                               callerIdentity: callerIdentity,
                                                               payload: payload,
                                                               responseTimeout: responseTimeout))
            return .success(response)
        } catch let error as RpcError {
            return .failure(error)
        } catch {
            // The method and the error are the app's: its logger gets them, telemetry the error's type.
            log("RPC handler for \(method) threw a non-RpcError; returning APPLICATION_ERROR: \(error)", .warning,
                exported: "RPC handler threw a non-RpcError; returning APPLICATION_ERROR: error_type=\(type(of: error))")
            return .failure(RpcError.builtIn(.applicationError))
        }
    }

    /// Publish a handler dispatch outcome. Successful responses follow the caller's
    /// advertised `clientProtocol`: v2-capable peers receive a v2 stream (uncapped),
    /// legacy peers receive a v1 packet (capped at `MAX_RPC_PAYLOAD_BYTES`). Error
    /// responses always use a v1 packet per spec, regardless of caller transport.
    private func publishResult(_ result: DispatchResult,
                               in room: Room,
                               destinationIdentity: Participant.Identity,
                               requestId: String) async throws
    {
        switch result {
        case let .success(payload):
            let callerProtocol = room.remoteParticipants[destinationIdentity]?.clientProtocol ?? .v0
            if callerProtocol >= .v1 {
                try await publishResponseStream(in: room,
                                                destinationIdentity: destinationIdentity,
                                                requestId: requestId,
                                                payload: payload)
            } else {
                try await publishResponse(in: room,
                                          destinationIdentity: destinationIdentity,
                                          requestId: requestId,
                                          payload: payload,
                                          error: nil)
            }
        case let .failure(error):
            try await publishResponse(in: room,
                                      destinationIdentity: destinationIdentity,
                                      requestId: requestId,
                                      payload: nil,
                                      error: error)
        }
    }

    // MARK: - Outgoing wire

    /// Publish a v1 `RpcResponse` packet. The 15 KB cap is a v1 wire-format constraint and
    /// is enforced here: if `payload` exceeds it, the packet is sent as a
    /// `responsePayloadTooLarge` error instead. v2 stream responses go through
    /// `publishResponseStream` and have no size limit.
    private func publishResponse(in room: Room,
                                 destinationIdentity: Participant.Identity,
                                 requestId: String,
                                 payload: String?,
                                 error: RpcError?) async throws
    {
        var outgoingPayload = payload
        var outgoingError = error
        if let p = payload, p.byteLength > MAX_RPC_PAYLOAD_BYTES {
            log("[Rpc] Response payload too large for v1 packet", .warning)
            outgoingPayload = nil
            outgoingError = RpcError.builtIn(.responsePayloadTooLarge)
        }

        let dataPacket = Livekit_DataPacket.with {
            $0.destinationIdentities = [destinationIdentity.stringValue]
            $0.kind = .reliable
            $0.rpcResponse = Livekit_RpcResponse.with {
                $0.requestID = requestId
                if let outgoingError {
                    $0.error = outgoingError.toProto()
                } else {
                    $0.payload = outgoingPayload ?? ""
                }
            }
        }

        try await room.send(dataPacket: dataPacket)
    }

    private func publishResponseStream(in room: Room,
                                       destinationIdentity: Participant.Identity,
                                       requestId: String,
                                       payload: String) async throws
    {
        let options = StreamTextOptions(
            topic: RpcStreamTopic.response,
            attributes: [RpcStreamAttribute.requestId: requestId],
            destinationIdentities: [destinationIdentity],
        )
        let writer = try await room.localParticipant.streamText(options: options)
        try await writer.write(payload)
        try await writer.close()
    }

    private func publishAck(in room: Room,
                            destinationIdentity: Participant.Identity,
                            requestId: String) async throws
    {
        let dataPacket = Livekit_DataPacket.with {
            $0.destinationIdentities = [destinationIdentity.stringValue]
            $0.kind = .reliable
            $0.rpcAck = Livekit_RpcAck.with {
                $0.requestID = requestId
            }
        }

        try await room.send(dataPacket: dataPacket)
    }

    // MARK: - Helpers

    private func requireRoom() throws -> Room {
        guard let room else { throw LiveKitError(.invalidState, message: "Room is nil") }
        return room
    }
}

extension RpcServerManager: TelemetryScoped {
    nonisolated var telemetryScope: TelemetryScope? { scope.read { $0.scope } }
}
