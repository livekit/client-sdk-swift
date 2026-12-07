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

@testable import LiveKit
import LiveKitWebRTC
import Testing

/// With two peer connections the server opens the subscriber data channels, and the SDK sets the
/// channel's delegate only after `peerConnection(_:didOpen:)` hands the channel on. LiveKitWebRTC
/// must keep the messages that arrive before the delegate is set, and setting it must not deadlock
/// from the signaling thread or from another queue.
///
/// Two in-process peer connections over loopback, no server: the offerer opens the channel, so the
/// answerer gets it through `didOpen`, as a subscriber does.
@Suite(.tags(.dataChannel), TestLimits.unit,
       .bug("https://github.com/livekit/client-sdk-swift/pull/1253", "Data messages lost at join"),
       .bug("https://github.com/livekit/libwebrtc/pull/356", "Register the data channel observer with the first delegate"))
struct DataChannelLateAttachTests {
    enum AttachMode: CaseIterable, CustomTestStringConvertible {
        /// After the messages reached the answerer, long after `didOpen` returned.
        case late
        /// Synchronously inside `didOpen`, on the signaling thread.
        case inDidOpen
        /// From another queue while `didOpen` keeps the signaling thread busy, as `Transport` does.
        case whileSignalingBusy

        var testDescription: String { "\(self)" }
    }

    static let messageCount = 20
    static let endMessage = "end"

    @Test(arguments: AttachMode.allCases)
    func keepsMessagesSentBeforeAttach(mode: AttachMode) async throws {
        let receiver = Receiver()
        let barrierReceiver = Receiver()
        let offererPeer = Peer { _ in }
        let answererPeer = Peer { receiver.didOpen($0, mode: mode) }

        var peerConnections: [RTCBox<LKRTCPeerConnection>] = []
        var forwarding: [AnyTaskCancellable] = []
        var failure: (any Error)?
        do {
            let offerer = try #require(await Self.bounded("creating the offerer") { await Self.makePeerConnection(delegate: offererPeer) })
            peerConnections.append(offerer)
            let answerer = try #require(await Self.bounded("creating the answerer") { await Self.makePeerConnection(delegate: answererPeer) })
            peerConnections.append(answerer)
            let channels = try await Self.bounded("creating the channels") {
                try await Self.makeChannels(offerer: offerer, answerer: answerer, barrierReceiver: barrierReceiver)
            }

            try await Self.bounded("negotiation") { try await Self.negotiate(offerer: offerer, answerer: answerer) }
            forwarding = [Self.forward(offererPeer.candidates, to: answerer),
                          Self.forward(answererPeer.candidates, to: offerer)]

            try await Self.sendMessages(on: channels, barrierReceiver: barrierReceiver)

            try #require(await receiver.opened.wait(seconds: 20), "the answerer never got didOpen")
            try #require(!receiver.busyWindowMissed.copy(), "the attach worker never started while didOpen held the signaling thread")
            if mode == .late {
                try receiver.attachFromQueue(#require(receiver.channel.copy()))
            }
            try #require(await receiver.attached.wait(seconds: 20), "setting the delegate never returned")

            try await Self.send(Self.endMessage, on: channels.data)
            try #require(await receiver.ended.wait(seconds: 20), "the final message never arrived")
            #expect(receiver.messages.copy() == (0 ..< Self.messageCount).map(String.init) + [Self.endMessage])
        } catch {
            failure = error
        }

        forwarding.forEach { $0.cancel() }
        await Self.close(peerConnections)
        if let failure { throw failure }
    }
}

// MARK: - Loopback

private extension DataChannelLateAttachTests {
    struct Candidate: Sendable {
        let sdp: String
        let sdpMLineIndex: Int32
        let sdpMid: String?
    }

    struct Channels: Sendable {
        /// Opened in-band by the offerer, so the answerer gets it through `didOpen`.
        let data: RTCBox<LKRTCDataChannel>
        /// Negotiated on both sides, with the answerer's receiver set from the start.
        let barrier: RTCBox<LKRTCDataChannel>
        let answererBarrier: RTCBox<LKRTCDataChannel>
    }

    final class Peer: NSObject, LKRTCPeerConnectionDelegate, @unchecked Sendable {
        let candidates: AsyncStream<Candidate>
        private let candidateSink: AsyncStream<Candidate>.Continuation
        private let onDataChannel: @Sendable (LKRTCDataChannel) -> Void

        init(onDataChannel: @escaping @Sendable (LKRTCDataChannel) -> Void) {
            (candidates, candidateSink) = AsyncStream.makeStream()
            self.onDataChannel = onDataChannel
        }

        func peerConnection(_: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {
            candidateSink.yield(Candidate(sdp: candidate.sdp, sdpMLineIndex: candidate.sdpMLineIndex, sdpMid: candidate.sdpMid))
        }

        func peerConnection(_: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {
            onDataChannel(dataChannel)
        }

        func peerConnection(_: LKRTCPeerConnection, didChange _: LKRTCSignalingState) {}
        func peerConnection(_: LKRTCPeerConnection, didAdd _: LKRTCMediaStream) {}
        func peerConnection(_: LKRTCPeerConnection, didRemove _: LKRTCMediaStream) {}
        func peerConnectionShouldNegotiate(_: LKRTCPeerConnection) {}
        func peerConnection(_: LKRTCPeerConnection, didChange _: LKRTCIceConnectionState) {}
        func peerConnection(_: LKRTCPeerConnection, didChange _: LKRTCIceGatheringState) {}
        func peerConnection(_: LKRTCPeerConnection, didRemove _: [LKRTCIceCandidate]) {}
    }

    final class Receiver: NSObject, LKRTCDataChannelDelegate, @unchecked Sendable {
        let messages = StateSync<[String]>([])
        let ended = DispatchSemaphore(value: 0)
        let attached = DispatchSemaphore(value: 0)
        let attachStarted = DispatchSemaphore(value: 0)
        let opened = DispatchSemaphore(value: 0)
        let channel = StateSync<RTCBox<LKRTCDataChannel>?>(nil)
        let busyWindowMissed = StateSync(false)

        /// Runs in the answerer's `peerConnection(_:didOpen:)`, on the signaling thread.
        func didOpen(_ dataChannel: LKRTCDataChannel, mode: AttachMode) {
            let box = RTCBox(dataChannel)
            channel.mutate { $0 = box }
            switch mode {
            case .late:
                break
            case .inDidOpen:
                dataChannel.delegate = self
                attached.signal()
            case .whileSignalingBusy:
                attachFromQueue(box)
                let started = attachStarted.wait(timeout: .now() + .seconds(20)) == .success
                busyWindowMissed.mutate { $0 = !started }
                Thread.sleep(forTimeInterval: 0.2)
            }
            opened.signal()
        }

        /// Sets this receiver as the channel's delegate from a background queue. Signals
        /// ``attachStarted`` right before the setter and ``attached`` after it returns.
        func attachFromQueue(_ channel: RTCBox<LKRTCDataChannel>) {
            DispatchQueue.global().async {
                channel.blocking {
                    self.attachStarted.signal()
                    $0.delegate = self
                }
                self.attached.signal()
            }
        }

        func dataChannelDidChangeState(_: LKRTCDataChannel) {}

        func dataChannel(_: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {
            let message = String(bytes: buffer.data, encoding: .utf8) ?? "<not UTF-8>"
            messages.mutate { $0.append(message) }
            if message == DataChannelLateAttachTests.endMessage { ended.signal() }
        }
    }

    static func makePeerConnection(delegate: Peer) async -> RTCBox<LKRTCPeerConnection>? {
        await RTC.run {
            RTC.peerConnectionFactory.peerConnection(with: .liveKitDefault(),
                                                     constraints: .defaultPCConstraints,
                                                     delegate: delegate).map { RTCBox($0) }
        }
    }

    @RTC static func makeChannels(offerer: RTCBox<LKRTCPeerConnection>,
                                  answerer: RTCBox<LKRTCPeerConnection>,
                                  barrierReceiver: Receiver) throws -> Channels
    {
        let barrierConfiguration = LKRTCDataChannelConfiguration()
        barrierConfiguration.isNegotiated = true
        barrierConfiguration.channelId = 100
        guard let data = offerer.value.dataChannel(forLabel: "_reliable", configuration: LKRTCDataChannelConfiguration()),
              let barrier = offerer.value.dataChannel(forLabel: "barrier", configuration: barrierConfiguration),
              let answererBarrier = answerer.value.dataChannel(forLabel: "barrier", configuration: barrierConfiguration)
        else { throw LiveKitError(.invalidState, message: "could not create the data channels") }
        answererBarrier.delegate = barrierReceiver
        return Channels(data: RTCBox(data), barrier: RTCBox(barrier), answererBarrier: RTCBox(answererBarrier))
    }

    static func forward(_ candidates: AsyncStream<Candidate>, to peerConnection: RTCBox<LKRTCPeerConnection>) -> AnyTaskCancellable {
        Task {
            for await candidate in candidates {
                try? await add(candidate, to: peerConnection)
            }
        }.cancellable()
    }

    /// Sends the numbered messages, then a barrier message on the barrier channel, and waits until
    /// the answerer receives the barrier. One association carries both channels and loopback loses
    /// nothing, so the numbered messages have reached the answerer before the barrier does.
    static func sendMessages(on channels: Channels, barrierReceiver: Receiver) async throws {
        try await poll("the offerer's channels never opened") {
            channels.data.value.readyState == .open && channels.barrier.value.readyState == .open
        }
        for index in 0 ..< messageCount {
            try await send("\(index)", on: channels.data)
        }
        try await poll("the offerer never drained its buffer") { channels.data.value.bufferedAmount == 0 }
        try await send(endMessage, on: channels.barrier)
        try #require(await barrierReceiver.ended.wait(seconds: 20), "the barrier message never arrived")
    }

    /// Closes on the release queue, not the RTC executor, so a deadlocked attach cannot hang cleanup.
    static func close(_ peerConnections: [RTCBox<LKRTCPeerConnection>]) async {
        for peerConnection in peerConnections {
            let closed = DispatchSemaphore(value: 0)
            peerConnection.park { $0.close(); closed.signal() }
            #expect(await closed.wait(seconds: 20), "close() never returned")
        }
    }

    static func send(_ message: String, on channel: RTCBox<LKRTCDataChannel>) async throws {
        try await bounded("sending \(message)") {
            await RTC.run {
                _ = channel.value.sendData(LKRTCDataBuffer(data: Data(message.utf8), isBinary: false))
            }
        }
    }

    /// Polls `condition` on the RTC executor until it holds. The whole poll and each hop are bounded.
    static func poll(_ what: String, _ condition: @escaping @Sendable @RTC () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while try await bounded(what, seconds: deadline.timeIntervalSinceNow, { await RTC.run(condition) }) == false {
            guard Date() < deadline else { throw LiveKitError(.timedOut, message: "timed out: \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Awaits `operation` for at most `seconds`. On timeout it throws and leaves the operation
    /// running, so a blocked RTC executor or a stuck negotiation sends the test to cleanup.
    static func bounded<T: Sendable>(_ what: String,
                                     seconds: TimeInterval = 20,
                                     _ operation: @escaping @Sendable () async throws -> T) async throws -> T
    {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await abandoningOnCancel(operation) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000))
                throw LiveKitError(.timedOut, message: "timed out: \(what)")
            }
            defer { group.cancelAll() }
            for try await value in group {
                return value
            }
            throw LiveKitError(.timedOut, message: "timed out: \(what)")
        }
    }

    @RTC static func negotiate(offerer: RTCBox<LKRTCPeerConnection>, answerer: RTCBox<LKRTCPeerConnection>) async throws {
        let offer = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<LKRTCSessionDescription, Error>) in
            offerer.value.offer(for: .defaultPCConstraints) { @Sendable sd, error in resume(continuation, sd, error) }
        }
        try await setLocal(offer, on: offerer)
        try await setRemote(offer, on: answerer)
        let answer = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<LKRTCSessionDescription, Error>) in
            answerer.value.answer(for: .defaultPCConstraints) { @Sendable sd, error in resume(continuation, sd, error) }
        }
        try await setLocal(answer, on: answerer)
        try await setRemote(answer, on: offerer)
    }

    @RTC static func setLocal(_ sd: LKRTCSessionDescription, on peerConnection: RTCBox<LKRTCPeerConnection>) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peerConnection.value.setLocalDescription(sd) { @Sendable error in resume(continuation, error) }
        }
    }

    @RTC static func setRemote(_ sd: LKRTCSessionDescription, on peerConnection: RTCBox<LKRTCPeerConnection>) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peerConnection.value.setRemoteDescription(sd) { @Sendable error in resume(continuation, error) }
        }
    }

    @RTC static func add(_ candidate: Candidate, to peerConnection: RTCBox<LKRTCPeerConnection>) async throws {
        let rtcCandidate = LKRTCIceCandidate(sdp: candidate.sdp, sdpMLineIndex: candidate.sdpMLineIndex, sdpMid: candidate.sdpMid)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peerConnection.value.add(rtcCandidate) { @Sendable error in resume(continuation, error) }
        }
    }

    static func resume(_ continuation: CheckedContinuation<LKRTCSessionDescription, Error>, _ sd: LKRTCSessionDescription?, _ error: Error?) {
        if let sd { continuation.resume(returning: sd) } else {
            continuation.resume(throwing: error ?? LiveKitError(.invalidState, message: "missing SDP"))
        }
    }

    static func resume(_ continuation: CheckedContinuation<Void, Error>, _ error: Error?) {
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }
}

private extension DispatchSemaphore {
    /// Waits on a libdispatch thread, so the cooperative pool is never blocked.
    func wait(seconds: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: self.wait(timeout: .now() + .seconds(seconds)) == .success)
            }
        }
    }
}
