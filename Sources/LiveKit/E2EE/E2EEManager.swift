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
import Combine
import Foundation

@objcMembers
public class E2EEManager: NSObject, @unchecked Sendable, ObservableObject, Loggable {
    // Private delegate adapter to hide RTCFrameCryptorDelegate symbol
    private class DelegateAdapter: NSObject, LKRTCFrameCryptorDelegate {
        weak var target: E2EEManager?

        func frameCryptor(_ frameCryptor: LKRTCFrameCryptor,
                          didStateChangeWithParticipantId participantId: String,
                          with stateChanged: LKRTCFrameCryptorState)
        {
            // Redirect
            target?.frameCryptor(frameCryptor, didStateChangeWithParticipantId: participantId, with: stateChanged)
        }
    }

    // MARK: - Public

    public let e2eeOptions: E2EEOptions?
    public let options: EncryptionOptions?

    public var keyProvider: BaseKeyProvider {
        options?.keyProvider ?? e2eeOptions?.keyProvider ?? BaseKeyProvider()
    }

    public var frameEncryptionType: EncryptionType {
        options?.encryptionType ?? e2eeOptions?.encryptionType ?? .none
    }

    public var isDataChannelEncryptionEnabled: Bool {
        _state.enabled && options != nil
    }

    /// Whether data-track frames should be encrypted: the runtime flag plus a configured
    /// encryption type, honoring either options style (unlike the data-channel gate, which
    /// requires the newer ``EncryptionOptions``).
    var isDataTrackEncryptionEnabled: Bool {
        _state.enabled && frameEncryptionType != .none
    }

    public var dataChannelEncryptionType: EncryptionType {
        guard isDataChannelEncryptionEnabled else { return .none }
        return options?.encryptionType ?? .none
    }

    // MARK: - Private

    // Reference to Room
    private weak var _room: Room?

    private let delegateAdapter = DelegateAdapter()

    private var _state = StateSync(State())

    private struct State: Equatable {
        var enabled: Bool = true
        var frameCryptors = [CryptorKey: LKRTCFrameCryptor]()
        var trackPublications = [LKRTCFrameCryptor: TrackPublication]()
        // Send cryptors installed before their publication exists, by sender ID, until bound.
        var unboundCryptors = [String: LKRTCFrameCryptor]()
        // The latest state each unbound cryptor reported, which has no publication to go to yet.
        var unboundCryptorStates = [LKRTCFrameCryptor: LKRTCFrameCryptorState]()
        var dataCryptor: LKRTCDataPacketCryptor?
        var keyIndexGeneration: UInt64 = 0
    }

    typealias CryptorKey = [Participant.Identity: Track.Sid]

    /// Building a frame cryptor has to hop to the RTC executor, so an attach cannot complete
    /// synchronously inside a room delegate callback. Requests are queued here instead and applied
    /// one at a time in the order they arrived, which is what keeps a detach from overtaking the
    /// attach it belongs to.
    private enum Request: Sendable {
        case attach(LocalTrackPublication, Participant.Identity)
        case attachRemote(RemoteTrackPublication, Participant.Identity)
        case detach(CryptorKey)
    }

    private let requestContinuation: AsyncStream<Request>.Continuation
    private var requestLoop: AnyTaskCancellable?

    public init(e2eeOptions: E2EEOptions) {
        self.e2eeOptions = e2eeOptions
        options = nil
        let (requests, continuation) = AsyncStream.makeStream(of: Request.self)
        requestContinuation = continuation
        super.init()
        delegateAdapter.target = self
        observe(requests: requests)
        observeKeyIndex()
    }

    public init(options: EncryptionOptions) {
        e2eeOptions = nil
        self.options = options
        let (requests, continuation) = AsyncStream.makeStream(of: Request.self)
        requestContinuation = continuation
        super.init()
        delegateAdapter.target = self
        observe(requests: requests)
        observeKeyIndex()
    }

    deinit {
        keyProvider.removeKeyIndexObserver(self)
    }

    private func observe(requests: AsyncStream<Request>) {
        requestLoop = requests.subscribe(self) { manager, request in
            await manager.apply(request)
        }
    }

    private func observeKeyIndex() {
        keyProvider.addKeyIndexObserver(self) { [weak self] index, generation in
            self?.setSenderKeyIndex(index, generation: generation)
        }
    }

    /// Re-stamps every local sender with a provider key-index change, unless one at least as new
    /// has been applied already: the provider notifies outside its lock, so two concurrent
    /// rotations can arrive here in the wrong order.
    func setSenderKeyIndex(_ index: Int32, generation: UInt64) {
        _state.mutate { Self.apply(index, generation: generation, to: &$0) }
    }

    private static func apply(_ index: Int32, generation: UInt64, to state: inout State) {
        guard generation > state.keyIndexGeneration else { return }
        state.keyIndexGeneration = generation
        for (frameCryptor, publication) in state.trackPublications where publication is LocalTrackPublication {
            frameCryptor.keyIndex = index
        }
    }

    func install(frameCryptor: LKRTCFrameCryptor, for publication: TrackPublication, participantIdentity: Participant.Identity) {
        frameCryptor.delegate = delegateAdapter
        _state.mutate { register(frameCryptor, for: publication, participantIdentity: participantIdentity, in: &$0) }
    }

    private func register(_ frameCryptor: LKRTCFrameCryptor, for publication: TrackPublication, participantIdentity: Participant.Identity, in state: inout State) {
        state.frameCryptors[[participantIdentity: publication.sid]] = frameCryptor
        state.trackPublications[frameCryptor] = publication
        frameCryptor.enabled = state.enabled
        if publication is LocalTrackPublication {
            let current = keyProvider.currentKeyIndexWithGeneration()
            frameCryptor.keyIndex = current.index
            Self.apply(current.index, generation: current.generation, to: &state)
        }
    }

    private func apply(_ request: Request) async {
        switch request {
        case let .attach(publication, participantIdentity):
            await addRtpSender(publication: publication, participantIdentity: participantIdentity)
        case let .attachRemote(publication, participantIdentity):
            await addRtpReceiver(publication: publication, participantIdentity: participantIdentity)
        case let .detach(key):
            detachCryptor(key)
        }
    }

    private func detachCryptor(_ key: CryptorKey) {
        _state.mutate {
            guard let frameCryptor = $0.frameCryptors.removeValue(forKey: key) else { return }
            frameCryptor.delegate = nil
            frameCryptor.enabled = false
            $0.trackPublications.removeValue(forKey: frameCryptor)
        }
    }

    public func setup(room: Room) {
        if _room != room { cleanUp() }
        _room = room

        room.add(delegate: self)

        let localPublications = room.localParticipant.trackPublications.values.compactMap { $0 as? LocalTrackPublication }

        for publication in localPublications {
            if let participantIdentity = room.localParticipant.identity {
                requestContinuation.yield(.attach(publication, participantIdentity))
            }
        }

        for remoteParticipant in room.remoteParticipants.values {
            let remotePublications = remoteParticipant.trackPublications.values.compactMap { $0 as? RemoteTrackPublication }

            for publication in remotePublications {
                if let participantIdentity = remoteParticipant.identity {
                    requestContinuation.yield(.attachRemote(publication, participantIdentity))
                }
            }
        }

        addDataChannelCryptor()
    }

    public func enableE2EE(enabled: Bool) {
        _state.mutate {
            $0.enabled = enabled
            for (_, frameCryptor) in $0.frameCryptors {
                frameCryptor.enabled = enabled
            }
        }
    }

    // MARK: - Cryptors for the publish and subscribe flows

    // The publish and subscribe flows make cryptors and install them, with any frame metadata
    // transformer, through FrameTransformerInstaller before media flows. Making doesn't install.

    /// Makes a send cryptor for a sender whose publication doesn't exist yet. It's enabled and keyed
    /// straight away, since a disabled cryptor passes frames through unencrypted. Bind it with
    /// ``bindCryptor(senderId:to:participantIdentity:)`` once the publication exists.
    @nonobjc @RTC func makeCryptor(rtpSender: LKRTCRtpSender, participantIdentity: Participant.Identity) -> LKRTCFrameCryptor {
        let frameCryptor = LKRTCFrameCryptor(uninstalledWithFactory: RTC.peerConnectionFactory,
                                             rtpSender: rtpSender,
                                             participantId: participantIdentity.stringValue,
                                             algorithm: .aesGcm,
                                             keyProvider: keyProvider.rtcKeyProvider)
        frameCryptor.delegate = delegateAdapter
        _state.mutate {
            frameCryptor.enabled = $0.enabled
            frameCryptor.keyIndex = keyProvider.currentKeyIndexWithGeneration().index
            $0.unboundCryptors[rtpSender.senderId] = frameCryptor
        }
        return frameCryptor
    }

    /// Binds a cryptor from ``makeCryptor(rtpSender:participantIdentity:)`` to its publication, so
    /// key changes, detach and state events reach it, and sends on the latest state it reported
    /// while unbound. The native cryptor reports each state once, so that one would be lost.
    func bindCryptor(senderId: String, to publication: LocalTrackPublication, participantIdentity: Participant.Identity) {
        // One lock for binding and sending, so a state reported after it can't be delivered first.
        _state.mutate {
            guard let frameCryptor = $0.unboundCryptors.removeValue(forKey: senderId) else { return }
            register(frameCryptor, for: publication, participantIdentity: participantIdentity, in: &$0)
            if let state = $0.unboundCryptorStates.removeValue(forKey: frameCryptor) {
                notify(state, of: publication)
            }
        }
    }

    /// Drops a cryptor from ``makeCryptor(rtpSender:participantIdentity:)`` whose publish failed.
    func discardCryptor(senderId: String) {
        _state.mutate {
            guard let frameCryptor = $0.unboundCryptors.removeValue(forKey: senderId) else { return }
            frameCryptor.delegate = nil
            $0.unboundCryptorStates.removeValue(forKey: frameCryptor)
        }
    }

    /// Makes a receive cryptor and binds it to its publication.
    @nonobjc @RTC func makeCryptor(rtpReceiver: LKRTCRtpReceiver,
                                   publication: RemoteTrackPublication,
                                   participantIdentity: Participant.Identity) -> LKRTCFrameCryptor
    {
        let frameCryptor = LKRTCFrameCryptor(uninstalledWithFactory: RTC.peerConnectionFactory,
                                             rtpReceiver: rtpReceiver,
                                             participantId: participantIdentity.stringValue,
                                             algorithm: .aesGcm,
                                             keyProvider: keyProvider.rtcKeyProvider)
        install(frameCryptor: frameCryptor, for: publication, participantIdentity: participantIdentity)
        return frameCryptor
    }

    func addDataChannelCryptor() {
        _state.mutate {
            $0.dataCryptor = LKRTCDataPacketCryptor(algorithm: .aesGcm, keyProvider: keyProvider.rtcKeyProvider)
        }
    }

    public func cleanUp() {
        cleanUp(isFullReconnect: false)
    }

    func cleanUp(isFullReconnect: Bool) {
        _state.mutate {
            for (_, frameCryptor) in $0.frameCryptors {
                frameCryptor.delegate = nil
            }
            $0.frameCryptors.removeAll()
            $0.trackPublications.removeAll()
            for (_, frameCryptor) in $0.unboundCryptors {
                frameCryptor.delegate = nil
            }
            $0.unboundCryptors.removeAll()
            $0.unboundCryptorStates.removeAll()
            // The data cryptor is key-provider-scoped (not bound to a transport), and its users —
            // encrypted data payloads and the data-track subsystem — survive a full reconnect, so
            // keep it: nothing re-runs setup() until the next explicit connect.
            if !isFullReconnect {
                $0.dataCryptor = nil
            }
        }
    }
}

// MARK: - Frame encryption

extension E2EEManager {
    func frameCryptor(_ frameCryptor: LKRTCFrameCryptor, didStateChangeWithParticipantId participantId: String, with state: LKRTCFrameCryptorState) {
        log("frameCryptor didStateChangeWithParticipantId \(participantId) with state \(state.rawValue)")

        _state.mutate {
            if let publication = $0.trackPublications[frameCryptor] {
                notify(state, of: publication)
            } else if $0.unboundCryptors.values.contains(frameCryptor) {
                // A send cryptor whose publication doesn't exist yet: bindCryptor sends it on.
                $0.unboundCryptorStates[frameCryptor] = state
            } else {
                log("publication is nil", .warning)
            }
        }
    }

    /// Called under `_state`'s lock: `notify` queues in call order, so states arrive in the order
    /// the lock saw them, without running delegates under the lock.
    private func notify(_ state: LKRTCFrameCryptorState, of publication: TrackPublication) {
        guard let room = _room else {
            log("room is nil", .warning)
            return
        }
        room.delegates.notify { delegate in
            delegate.room?(room, trackPublication: publication, didUpdateE2EEState: state.toLKType())
        }
    }
}

extension E2EEManager: RoomDelegate {
    // Kept for API compatibility. Cryptors are now made and bound inside the publish and subscribe
    // flows, before these callbacks run: one installed from here would replace a frame metadata
    // transformer installed with it.
    public func room(_: Room, participant _: LocalParticipant, didPublishTrack _: LocalTrackPublication) {}
    public func room(_: Room, participant _: RemoteParticipant, didSubscribeTrack _: RemoteTrackPublication) {}

    public func room(_: Room, participant: LocalParticipant, didUnpublishTrack publication: LocalTrackPublication) {
        guard let participantIdentity = participant.identity else { return }
        requestContinuation.yield(.detach([participantIdentity: publication.sid]))
    }

    public func room(_: Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        guard let participantIdentity = participant.identity else { return }
        requestContinuation.yield(.detach([participantIdentity: publication.sid]))
    }
}

// MARK: - Data Packet encryption

extension E2EEManager {
    func encrypt(data: Data) throws -> LKRTCEncryptedPacket {
        guard let room = _room,
              let identity = room.localParticipant.identity?.stringValue
        else {
            throw LiveKitError(.invalidState, message: "Room or participant identity is nil")
        }

        guard let cryptor = _state.dataCryptor else {
            throw LiveKitError(.invalidState, message: "Cryptor is nil")
        }

        let keyIndex = UInt32(keyProvider.getCurrentKeyIndex())
        guard let encryptedData = cryptor.encrypt(identity, keyIndex: keyIndex, data: data) else {
            throw LiveKitError(.encryptionFailed, message: "Failed to encrypt data packet")
        }

        return encryptedData
    }

    func handle(encryptedData: LKRTCEncryptedPacket, participantIdentity: String) throws -> Data {
        guard let cryptor = _state.dataCryptor else {
            throw LiveKitError(.invalidState, message: "Cryptor is nil")
        }

        guard let decryptedData = cryptor.decrypt(participantIdentity, encryptedPacket: encryptedData) else {
            throw LiveKitError(.decryptionFailed, message: "Failed to decrypt data packet")
        }

        return decryptedData
    }
}
