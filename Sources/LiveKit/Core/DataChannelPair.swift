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

// MARK: - Internal delegate

protocol DataChannelDelegate: AnyObject, Sendable {
    /// `encryptionType` is how the packet arrived on the wire. It rides alongside the packet
    /// because decryption rewrites the payload oneof, which *clears* `encryptedPacket` — reading
    /// the type off a decrypted packet reports every encrypted message as unencrypted.
    ///
    /// `serialized` is the bytes `dataPacket` was decoded from, for the consumers that need the
    /// wire form again (the data stream core takes bytes). `nil` once decryption has rebuilt the
    /// packet, since the received bytes no longer describe it — those callers re-encode.
    func dataChannel(_ dataChannelPair: DataChannelPair, didReceiveDataPacket dataPacket: Livekit_DataPacket, serialized: Data?, encryptionType: EncryptionType)
    func dataChannel(_ dataChannelPair: DataChannelPair, didFailToDecryptDataPacket dataPacket: Livekit_DataPacket, error: LiveKitError)
}

/// The lossy and reliable data channels for one peer connection, plus the packet semantics they
/// share: encryption, the receive-side dedup gate, and the pair-level open latch.
///
/// Each channel's queue, buffered-amount gate and per-kind policy belong to its own
/// ``DataChannelDrain``, which is also that channel's `LKRTCDataChannelDelegate` — so nothing here
/// dispatches on channel labels. What a drain cannot answer it hands back: received bytes, and
/// readiness changes that only matter to the pair.
///
/// ## Live readiness vs. the open latch
/// Each drain owns a latch for its own channel (``DataChannelDrain/whenOpen``), surfaced here by
/// ``whenOpen(kind:)``. `room.send(dataPacket:)` awaits the one for the kind it is about to write,
/// so a never-connected transport fails in bounded time instead of hanging forever — and, more to
/// the point, so a burst issued before the channel opens is not silently collapsed by the
/// drop-oldest queue.
///
/// Per channel rather than pair-wide: the two are independent SCTP streams, so a lossy blip must
/// not stall reliable sends, and a lagging reliable channel must not fail a lossy send.
///
/// ## Concurrency model
/// `@unchecked Sendable`. `_state` holds the dedup table and the E2EE manager behind a lock; the
/// drains own everything else and synchronize themselves.
class DataChannelPair: NSObject, @unchecked Sendable, Loggable, TelemetryScoped {
    private let scope: WeakScope
    var telemetryScope: TelemetryScope? { scope.scope }
    private let decryptFailures: MediaLogSummary

    // MARK: - Public

    let delegates = MulticastDelegate<DataChannelDelegate>(label: "DataChannelDelegate")

    /// The open latch for the channel a packet of `kind` will be written to.
    ///
    /// Per kind, not pair-wide: the two are independent SCTP streams that open independently, so
    /// gating a lossy send on the reliable channel would stall — or time out — a send its own
    /// channel was ready to take. rust-sdks resolves the channel per kind on every send
    /// (`ensure_publisher_connected(kind)` → `data_channel(Publisher, kind)`).
    func whenOpen(kind: Livekit_DataPacket_Kind) -> AsyncCompleter<Void> {
        kind == .lossy ? lossy.whenOpen : reliable.whenOpen
    }

    // MARK: - Private

    private struct State {
        var reliableReceivedState: TTLDictionary<String, UInt32> = TTLDictionary(ttl: reliableReceivedStateTTL)
        var e2eeManager: E2EEManager?
    }

    private let _state = StateSync(State())

    // Implicitly unwrapped because their message and state callbacks capture `self`, which is not
    // available until after `super.init()`. Assigned there, never reassigned — and both are set
    // before `self` escapes to any other thread (the first escape is `set(lossy:)`/`set(reliable:)`
    // wiring a channel), which is the ordering that makes the unsynchronized reads from WebRTC's
    // callback threads safe. Keep it that way.
    private var lossy: DataChannelDrain<LossyStage>!
    private var reliable: DataChannelDrain<ReliableStage>!

    // MARK: - Init

    /// `onBufferStatusChange` is wired only for a pair whose channels send — the publisher's. The
    /// subscriber's channels are receive-only, so its pair is constructed without reporting rather
    /// than filtered downstream.
    init(delegate: DataChannelDelegate? = nil, scope: TelemetryScope? = nil,
         lossyChannel: LKRTCDataChannel? = nil,
         reliableChannel: LKRTCDataChannel? = nil,
         onBufferStatusChange: (@Sendable (Bool, DataChannelKind) -> Void)? = nil)
    {
        self.scope = WeakScope(scope: scope)
        decryptFailures = MediaLogSummary(type: DataChannelPair.self, emit: { [weak scope] entry, body in
            LKLog.export(body, entry.event.level, type: DataChannelPair.self, file: entry.file,
                         function: entry.function, line: entry.line, scope: scope)
        })
        super.init()

        if let delegate {
            delegates.add(delegate: delegate)
        }

        lossy = DataChannelDrain(
            label: LKRTCDataChannel.Labels.lossy,
            lowWaterMark: Self.lossyLowThreshold,
            overflow: .dropOldest,
            stage: LossyStage(),
            maxMessageSize: Self.defaultMaxMessageSize,
            onMessage: { [weak self] data in self?.handle(received: data, isReliable: false) },
            onBufferStatusChange: { isLow in onBufferStatusChange?(isLow, .lossy) },
        )
        reliable = DataChannelDrain(
            label: LKRTCDataChannel.Labels.reliable,
            lowWaterMark: Self.reliableLowThreshold,
            overflow: .park,
            stage: ReliableStage(retryFloor: Self.reliableRetryAmount),
            maxMessageSize: Self.defaultMaxMessageSize,
            onMessage: { [weak self] data in self?.handle(received: data, isReliable: true) },
            onBufferStatusChange: { isLow in onBufferStatusChange?(isLow, .reliable) },
        )

        if let lossyChannel { set(lossy: lossyChannel) }
        if let reliableChannel { set(reliable: reliableChannel) }
    }

    // MARK: - Channels

    func set(reliable channel: LKRTCDataChannel?) {
        reliable.setChannel(channel)
    }

    func set(lossy channel: LKRTCDataChannel?) {
        lossy.setChannel(channel)
    }

    /// Update the negotiated SCTP max-message-size cap on both channels. Called by the room after
    /// parsing `a=max-message-size` from the publisher answer SDP. `0` is honored as "no limit".
    func set(maxMessageSize: UInt64) {
        lossy.set(maxMessageSize: maxMessageSize)
        reliable.set(maxMessageSize: maxMessageSize)
    }

    func set(e2eeManager: E2EEManager?) {
        _state.mutate { $0.e2eeManager = e2eeManager }
    }

    func reset(throwing error: Error? = nil) {
        decryptFailures.flush()
        _state.mutate { $0.reliableReceivedState.removeAll() }
        lossy.reset(throwing: error)
        reliable.reset(throwing: error)
        // `reset` only re-arms the drains' latches, because a data track publish is meant to park
        // across a reconnect. This pair is torn down per connection, so a send parked here fails
        // with the disconnect instead of waiting out its 15 s timeout — matching every other
        // completer `Room.cleanUp(withError:)` resets.
        lossy.whenOpen.reset(throwing: error)
        reliable.whenOpen.reset(throwing: error)
        // Negotiated per session (from the SDP answer); the next session must not inherit it.
        set(maxMessageSize: Self.defaultMaxMessageSize)
    }

    // MARK: - Send

    func send(userPacket: Livekit_UserPacket, kind: Livekit_DataPacket_Kind) async throws {
        try await send(dataPacket: .with {
            $0.kind = kind // TODO: field is deprecated
            $0.user = userPacket
        })
    }

    func send(dataPacket packet: consuming Livekit_DataPacket) async throws {
        // Encrypt off the event loop: CPU work that doesn't touch ordering.
        let encryptedPacket = try withEncryption(packet)
        let isLossy = encryptedPacket.kind == .lossy // TODO: field is deprecated

        // Serialization and sequence assignment happen inside the drain, so the sequence on the
        // wire matches the FIFO order in which writes reach `sendData`.
        if isLossy {
            try await lossy.send(encryptedPacket)
        } else {
            try await reliable.send(encryptedPacket)
        }
    }

    private func withEncryption(_ packet: Livekit_DataPacket) throws -> Livekit_DataPacket {
        guard let e2eeManager = _state.e2eeManager, e2eeManager.isDataChannelEncryptionEnabled,
              let payload = Livekit_EncryptedPacketPayload(dataPacket: packet) else { return packet }
        let encrypted: Livekit_EncryptedPacket
        do {
            let payloadData = try payload.serializedData()
            encrypted = try Livekit_EncryptedPacket(rtcPacket: e2eeManager.encrypt(data: payloadData))
        } catch {
            throw LiveKitError(.encryptionFailed, internalError: error)
        }
        return packet.modifying { $0.encryptedPacket = encrypted }
    }

    func retryReliable(lastSequence: UInt32) {
        reliable.submit(command: .replay(after: lastSequence))
    }

    // MARK: - Receive

    func handle(received data: Data, isReliable: Bool) {
        guard let dataPacket = try? Livekit_DataPacket(serializedBytes: data) else {
            log("Could not decode data message", .error)
            return
        }

        if isReliable, dataPacket.sequence > 0, !dataPacket.participantSid.isEmpty {
            // Check and update in one locked step so two concurrent receives for the same sender
            // can't both pass the dedup gate.
            let isDuplicate = _state.mutate { state -> Bool in
                if let lastSeq = state.reliableReceivedState[dataPacket.participantSid], dataPacket.sequence <= lastSeq {
                    return true
                }
                state.reliableReceivedState[dataPacket.participantSid] = dataPacket.sequence
                return false
            }
            if isDuplicate {
                log("Ignoring duplicate/out-of-order reliable data message", .warning)
                return
            }
        }

        guard let encryptedPacket = dataPacket.encryptedPacketOrNil,
              let e2eeManager = _state.e2eeManager
        else {
            delegates.notify {
                $0.dataChannel(self, didReceiveDataPacket: dataPacket, serialized: data, encryptionType: .none)
            }
            return
        }

        // Captured before decryption: applying the decrypted payload rewrites the oneof, which
        // clears `encryptedPacket` and with it the type.
        let encryptionType = encryptedPacket.encryptionType.toLKType()

        do {
            let decryptedData = try e2eeManager.handle(encryptedData: encryptedPacket.toRTCEncryptedPacket(), participantIdentity: dataPacket.participantIdentity) {
                LiveKitError(reported: $0, message: $1)
            }
            let decryptedPayload = try Livekit_EncryptedPacketPayload(serializedBytes: decryptedData)

            decryptFailures.flush()
            let decrypted = dataPacket.modifying { decryptedPayload.applyTo(&$0) }

            delegates.notify { [decrypted] in
                $0.dataChannel(self, didReceiveDataPacket: decrypted, serialized: nil, encryptionType: encryptionType)
            }
        } catch {
            // The delegate reports each failure too. The error can carry the cryptor's text.
            log("failed to decrypt data packet; dropping it: \(error)", .error, toTelemetry: false)
            decryptFailures.record(.packetDecryptionFailed, "failed to decrypt data packet; dropping it: \(error.logCategory)")
            delegates.notify {
                $0.dataChannel(self, didFailToDecryptDataPacket: dataPacket, error: LiveKitError(reported: .decryptionFailed, internalError: error))
            }
        }
    }

    // MARK: - Sync state

    func infos() -> [Livekit_DataChannelInfo] {
        [lossy.info(), reliable.info()].compactMap(\.self)
    }

    func receiveStates() -> [Livekit_DataChannelReceiveState] {
        _state.read { state in
            state.reliableReceivedState.map { sid, seq in
                Livekit_DataChannelReceiveState.with {
                    $0.publisherSid = sid
                    $0.lastSeq = seq
                }
            }
        }
    }

    // MARK: - Constants

    private static let reliableLowThreshold: UInt64 = 2 * 1024 * 1024 // 2 MB

    /// Deliberately the same as the reliable threshold, even though this channel drops rather than
    /// queues. A lower mark would make a burst of small publishes drop packets that the transport
    /// would have flushed in microseconds — and since `DataPublishOptions.reliable` defaults to
    /// `false`, that burst is the SDK's *default* publish path. Dropping stays reserved for genuine
    /// sustained overload.
    private static let lossyLowThreshold: UInt64 = reliableLowThreshold

    // If rtc drains its buffer to 0, keep at least this amount of data for retry.
    // Should be >= the full backpressure amount to avoid losing packets.
    private static let reliableRetryAmount: UInt64 = .init(Double(reliableLowThreshold) * 1.25)
    private static let reliableReceivedStateTTL: TimeInterval = 30

    /// Default max-message-size assumed before SDP negotiation completes, and
    /// the upper bound clamp applied to any value parsed from the SDP answer.
    /// LiveKit/pion advertises ~64 KiB; libwebrtc's internal default is 256 KiB.
    static let defaultMaxMessageSize: UInt64 = 64000
}

// MARK: - SDP parsing

/// Parses the `a=max-message-size` attribute (RFC 8841) from an SDP string,
/// returning the value in bytes. Returns `nil` when the attribute is absent
/// or malformed.
///
/// Per RFC 8841, a value of `0` indicates "no limit"; callers downstream
/// honor that by skipping the send-side size check.
func parseSDPMaxMessageSize(_ sdp: String) -> UInt64? {
    // `components(separatedBy: .newlines)` splits on Unicode scalars, which is
    // what we want here — `String.split` treats CRLF as a single grapheme and
    // would leave a stray `\r` on every line of a typical SDP.
    for line in sdp.components(separatedBy: .newlines) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let prefix = "a=max-message-size:"
        guard trimmed.hasPrefix(prefix) else { continue }
        let value = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        return UInt64(value)
    }
    return nil
}
