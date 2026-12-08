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

import AVFoundation
import Foundation
@testable import LiveKit
import LiveKitFFI
import Testing

extension NativeRoomTests {
    @Test func encryptedSyntheticAudioPublication() async throws {
        try await encryptedNativeAudioPublication(microphone: false)
    }

    @Test func encryptedMicrophonePublication() async throws {
        try await encryptedNativeAudioPublication(microphone: true)
    }

    private func encryptedNativeAudioPublication(microphone: Bool) async throws {
        let name = "swift-media-\(UUID().uuidString)"
        let encryption = EncryptionOptions(keyProvider: BaseKeyProvider(isSharedKey: true, sharedKey: "native-swift-media-test-key"))
        let options = RoomOptions(encryptionOptions: encryption, reportRemoteTrackStatistics: true)
        let sender = Room(roomOptions: options)
        let subscriptionOrder = InitialSubscriptionWatcher()
        let receiver = Room(delegate: subscriptionOrder, roomOptions: options)
        do {
            try await sender.connect(url: url, token: token("sender", room: name))
            let (local, source) = try await publishAudio(sender, microphone: microphone)
            let track = try #require(local.track as? LocalAudioTrack)
            #expect(local.encryptionType == .gcm)
            try await receiver.connect(url: url, token: token("receiver", room: name))
            try await eventually { receiver.remoteParticipants.values.first?.audioTracks.first?.track != nil }
            let remote = try #require(receiver.remoteParticipants.values.first?.audioTracks.first)
            let remoteTrack = try #require(remote.track as? RemoteAudioTrack)
            try await eventually { subscriptionOrder.events.copy().contains("subscribed") }
            #expect(subscriptionOrder.events.copy().prefix(2) == ["connected", "subscribed"])
            let rendered = PCMWatcher()
            remoteTrack.add(audioRenderer: rendered)
            let samples = (0 ..< 480).map { Int16(sin(Double($0) * 2 * .pi * 440 / 48000) * 12000) }
            for _ in 0 ..< 100 {
                try await source?.captureFrame(frame: .init(samples: samples, sampleRate: 48000, numChannels: 1, samplesPerChannel: 480))
                if rendered.peak.copy() > 0 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try await eventually { rendered.peak.copy() > 0 }
            try await checkNativeStatistics(local: track, remote: remoteTrack)
            #expect(remote.encryptionType == .gcm)
            try await checkStreams(sender: sender, receiver: receiver, encryption: .gcm)
            try await receiver.registerRpcMethod("encrypted-echo") { $0.payload }
            #expect(try await sender.localParticipant.performRpc(destinationIdentity: .init(from: "receiver"), method: "encrypted-echo", payload: "encrypted") == "encrypted")
            try await local.mute()
            try await eventually { remote.isMuted }
            #expect(receiver.remoteParticipants.values.first?.audioTracks.first === remote)
            #expect(remote.track === remoteTrack)
            try await local.unmute()
            try await eventually { !remote.isMuted }
            let subscription = try #require(remote as? RemoteTrackPublication)
            try await subscription.set(subscribed: false)
            try await eventually { remote.track == nil }
            try await sender.localParticipant.unpublish(publication: local)
            try await eventually { receiver.remoteParticipants.values.first?.audioTracks.isEmpty == true }
            #expect(track.publishState == .unpublished)
            await sender.disconnect()
            await receiver.disconnect()
        } catch {
            await sender.disconnect()
            await receiver.disconnect()
            throw error
        }
    }

    private func publishAudio(_ sender: Room, microphone: Bool) async throws -> (LocalTrackPublication, NativeLocalAudioTrack?) {
        if microphone { return try (#require(try await sender.localParticipant.setMicrophone(enabled: true)), nil) }
        let track = await LocalAudioTrack.createTrack(reportStatistics: true)
        let source = try await sender.requireNativeRoom().createAudioTrack(name: track.name, channels: 1)
        track.nativeAudio.mutate { $0 = source }
        let publication = try await sender.localParticipant.publish(audioTrack: track)
        #expect(publication.track === track)
        return (publication, source)
    }

    @Test func invalidDecodedFrameDoesNotStopDelivery() {
        let track = RemoteVideoTrack(name: "decode", source: .camera, track: nil, reportStatistics: false)
        let valid = NativeVideoFrame(format: .bgra, data: Data(repeating: 128, count: 16), width: 2, height: 2, stride: 8, timestampUs: 1, rotation: 0)
        var malformed = valid
        malformed.data = Data([0])
        track.receiveNativeFrame(malformed)
        #expect(track.videoFrame == nil)
        track.receiveNativeFrame(valid)
        #expect(track.videoFrame?.timeStampNs == 1000)
    }

    @Test func unpublishCommitsEvenWhenSourceCleanupThrows() async throws {
        let room = Room(roomOptions: RoomOptions(stopLocalTrackOnUnpublish: true))
        let closing = FfiRoom()
        do {
            try await room.connect(url: url, token: token("sender", room: "cleanup-\(UUID())"))
            let (publication, source) = try await publishAudio(room, microphone: false)
            let owned = try #require(source)
            let audio = try #require(publication.track as? LocalAudioTrack)
            // Deterministically present the cleanup path with a closed source after a real core unpublish.
            let closed = try await closing.createAudioTrack(name: "closed", channels: 1)
            try await closing.disconnect()
            audio.nativeAudio.mutate { $0 = closed }
            await #expect(throws: LiveKitError.self) { try await room.localParticipant.unpublish(publication: publication) }
            #expect(room.localParticipant.trackPublications[publication.sid] == nil)
            #expect(publication.track == nil && audio.publishState == .unpublished && audio.nativePublication.copy() == nil)
            try await owned.release()
            await room.disconnect()
        } catch {
            try? await closing.disconnect()
            await room.disconnect()
            throw error
        }
    }

    @Test func delayedUnsubscribeUsesTheEventTrack() async throws {
        let sender = Room()
        let core = FfiRoom()
        let projection = Room()
        let name = "queued-subscription-\(UUID())"
        do {
            try await sender.connect(url: url, token: token("sender", room: name))
            _ = try await publishAudio(sender, microphone: false)
            let snapshot = try await core.connect(url: url, token: token("receiver", room: name), options: defaultRoomOptions())
            projection.nativeRoom.mutate { $0 = core }
            let initial = NativeRoomState(snapshot)
            await projection.applyNativeSnapshot(initial)
            let publication = try #require(projection.remoteParticipants.values.first?.audioTracks.first as? RemoteTrackPublication)
            let handle = try #require(publication.nativeAssociation)
            try await eventually { handle.publication.observation().track != nil }
            let old = try #require(handle.publication.observation().track)
            await projection.applyNativeSubscription(handle, track: old, session: core)
            let oldWrapper = try #require(publication.track)

            try await core.setPublicationSubscribed(publication: handle, subscribed: false)
            try await Task.sleep(nanoseconds: 500_000_000) // The SFU negotiates removal asynchronously.
            try await core.setPublicationSubscribed(publication: handle, subscribed: true)
            try await eventually { handle.publication.observation().track?.sameInstance(other: old) == false }
            let current = try #require(handle.publication.observation().track)
            // Core has advanced. The projection still holds the old wrapper and its cancelled sink.
            await projection.applyNativeSubscription(handle, track: nil, removing: old, session: core)
            #expect(publication.track == nil)
            await projection.applyNativeSubscription(handle, track: current, session: core)
            let replacement = try #require(publication.track)
            #expect(replacement !== oldWrapper)
            await projection.applyNativeSubscription(handle, track: nil, removing: old, session: core)
            #expect(publication.track === replacement)
            try await core.disconnect()
            await sender.disconnect()
        } catch {
            try? await core.disconnect()
            await sender.disconnect()
            throw error
        }
    }

    @Test func sameSidPublicationOrdersRetirementBeforeReplacement() async throws {
        let sender = Room()
        do {
            try await sender.connect(url: url, token: token("sender", room: "callback-order-\(UUID())"))
            let (first, _) = try await publishAudio(sender, microphone: false)
            let (second, _) = try await publishAudio(sender, microphone: false)
            let info = try #require(sender.localParticipant._state.copy())
            let firstInfo = try NativeTrackPublication(#require(first.nativeAssociation))
            var secondInfo = try NativeTrackPublication(#require(second.nativeAssociation))
            // The server normally assigns distinct SIDs. Replay the two real core instances under a reused SID.
            secondInfo.values.sid = firstInfo.sid
            let watcher = ReplacementWatcher()
            let projection = Room(delegate: watcher)
            let remote = RemoteParticipant(info: info, publications: [firstInfo], room: projection, connectionState: .connecting)
            let original = try #require(remote.audioTracks.first as? RemoteTrackPublication)
            original.set(track: RemoteAudioTrack(name: "old", source: .microphone, track: nil, reportStatistics: false))
            await remote.retirePublications(absentFrom: [secondInfo], identity: info.identity)
            remote.set(info: info, publications: [secondInfo], connectionState: .connected)
            try await eventually { watcher.events.copy().count == 3 }
            #expect(watcher.events.copy() == ["unsubscribe", "unpublish", "publish"])
            #expect(remote.trackPublications[original.sid] !== original)
            #expect(original.track == nil)
            try await sender.localParticipant.unpublish(publication: second)
            try await sender.localParticipant.unpublish(publication: first)
            await sender.disconnect()
        } catch {
            await sender.disconnect()
            throw error
        }
    }

    private final class ReplacementWatcher: NSObject, RoomDelegate, Sendable {
        let events = StateSync<[String]>([])
        func room(_: Room, participant _: RemoteParticipant, didUnsubscribeTrack _: RemoteTrackPublication) { events.mutate { $0.append("unsubscribe") } }
        func room(_: Room, participant _: RemoteParticipant, didUnpublishTrack _: RemoteTrackPublication) { events.mutate { $0.append("unpublish") } }
        func room(_: Room, participant _: RemoteParticipant, didPublishTrack _: RemoteTrackPublication) { events.mutate { $0.append("publish") } }
    }

    @Test func replaceRetiredPublicationKeepsReusableSource() async throws {
        let room = Room()
        do {
            try await room.connect(url: url, token: token("publisher", room: "replacement-\(UUID())"))
            let (old, audio) = try await publishAudio(room, microphone: false)
            let source = try #require(audio)
            let track = try #require(old.track)
            let session = try room.requireNativeRoom()
            let retired = try #require(old.nativeAssociation)
            try await session.unpublish(publication: retired)
            var options = defaultTrackPublishOptions()
            options.source = .microphone
            let current = try await source.publish(options: options)
            await room.localParticipant.replaceNativePublication(previous: old.sid.stringValue, association: current, session: FfiRoom())
            #expect(old.track === track && room.localParticipant.trackPublications[old.sid] === old)
            await room.localParticipant.replaceNativePublication(previous: old.sid.stringValue, association: current, session: session)
            let replacement = try #require(room.localParticipant.audioTracks.first as? LocalTrackPublication)
            #expect(replacement !== old)
            #expect(replacement.track === track)
            #expect(old.track == nil)
            await #expect(throws: LiveKitError.self) { try await room.localParticipant.unpublish(publication: old) }
            try await replacement.mute()
            #expect(current.publication.isMuted())
            try await room.localParticipant.unpublish(publication: replacement)
            await room.disconnect()
        } catch {
            await room.disconnect()
            throw error
        }
    }

    @Test @MainActor
    func encryptedBufferVideoRenders() async throws {
        let name = "swift-video-\(UUID().uuidString)"
        let encryption = EncryptionOptions(keyProvider: BaseKeyProvider(isSharedKey: true, sharedKey: "native-swift-video-test-key"))
        let options = RoomOptions(encryptionOptions: encryption, reportRemoteTrackStatistics: true)
        let sender = Room(roomOptions: options)
        let receiver = Room(roomOptions: options)
        let track = await LocalVideoTrack.createBufferTrack(options: .init(dimensions: Dimensions(width: 320, height: 240)), reportStatistics: true)
        let capturer = try #require(track.capturer as? BufferCapturer)
        var pixelBuffer: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 320, 240, kCVPixelFormatType_32BGRA, nil, &pixelBuffer) == kCVReturnSuccess)
        let pixels = try #require(pixelBuffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        if let base = CVPixelBufferGetBaseAddress(pixels) { memset(base, 127, CVPixelBufferGetBytesPerRow(pixels) * 240) }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        let producer = Task { @MainActor in
            while !Task.isCancelled {
                capturer.capture(pixels)
                try? await Task.sleep(nanoseconds: 33_000_000)
            }
        }
        defer { producer.cancel() }
        do {
            try await sender.connect(url: url, token: token("sender", room: name))
            try await receiver.connect(url: url, token: token("receiver", room: name))
            let publication = try await sender.localParticipant.publish(videoTrack: track, options: .init(simulcast: false))
            #expect(publication.encryptionType == .gcm)
            try await eventually { receiver.remoteParticipants.values.first?.videoTracks.first?.track != nil }
            let remote = try #require(receiver.remoteParticipants.values.first?.videoTracks.first?.track as? RemoteVideoTrack)
            let view = VideoView()
            view.track = remote
            try await eventually { remote.videoFrame != nil && view.isRendering }
            try await checkNativeStatistics(local: track, remote: remote)
            #expect(remote.dimensions == Dimensions(width: 320, height: 240))
            producer.cancel()
            await producer.value
            await sender.disconnect()
            #expect(track.nativeVideo.copy() == nil)
            #expect(track.nativeCapture.copy() == nil)
            #expect(track.capturer.captureState == .stopped)
            try await eventually { receiver.remoteParticipants.isEmpty }
            view.track = nil
            await receiver.disconnect()
        } catch {
            await sender.disconnect()
            await receiver.disconnect()
            throw error
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LIVEKIT_TESTING_CAMERA"] == "1")) @MainActor
    func encryptedCameraRenders() async throws {
        let name = "swift-camera-\(UUID().uuidString)"
        let encryption = EncryptionOptions(keyProvider: BaseKeyProvider(isSharedKey: true, sharedKey: "native-swift-camera-test-key"))
        let options = RoomOptions(encryptionOptions: encryption, reportRemoteTrackStatistics: true)
        let sender = Room(roomOptions: options)
        let receiver = Room(roomOptions: options)
        do {
            try await sender.connect(url: url, token: token("sender", room: name))
            try await receiver.connect(url: url, token: token("receiver", room: name))
            let publication = try #require(try await sender.localParticipant.setCamera(enabled: true, captureOptions: .init(deviceType: .builtInWideAngleCamera)))
            #expect(publication.encryptionType == .gcm)
            try await eventually { receiver.remoteParticipants.values.first?.videoTracks.first?.track != nil }
            let remote = try #require(receiver.remoteParticipants.values.first?.videoTracks.first?.track as? RemoteVideoTrack)
            let view = VideoView()
            view.track = remote
            try await eventually { view.isRendering }
            #expect(remote.videoFrame != nil)
            try await sender.localParticipant.unpublish(publication: publication)
            view.track = nil
            await sender.disconnect()
            await receiver.disconnect()
        } catch {
            await sender.disconnect()
            await receiver.disconnect()
            throw error
        }
    }

    private func checkNativeStatistics(local: LiveKit.Track, remote: LiveKit.Track) async throws {
        try await eventually {
            (local.statistics?.outboundRtpStream.first?.bytesSent ?? 0) > 0 &&
                (remote.statistics?.inboundRtpStream.first?.bytesReceived ?? 0) > 0
        }
        let native = try #require(local.nativePublication.copy())
        let session = try #require(local._state.nativeRoom)
        let records = try await session.publicationStatistics(publication: native)
        guard let value = records.compactMap({ record in
            if case let .outboundRtp(value)? = record.stats { return value }
            return nil
        }).first else { Issue.record("Native outbound statistics missing"); return }
        var large = value
        large.sent.bytesSent = 9_007_199_254_740_993
        let mapped = TrackStatistics(native: [.init(stats: .outboundRtp(large))], previous: nil)
        #expect(mapped.outboundRtpStream.first?.bytesSent == 9_007_199_254_740_993)
        #expect(mapped.outboundRtpStream.first?.id == value.rtc.id)
        #expect(mapped.outboundRtpStream.first?.codecId == value.stream.codecId)
        #expect(mapped.outboundRtpStream.first?.ssrc == UInt(value.stream.ssrc))
    }

    private final class InitialSubscriptionWatcher: NSObject, RoomDelegate, Sendable {
        let events = StateSync<[String]>([])
        func room(_: Room, didUpdateConnectionState state: LiveKit.ConnectionState, from _: LiveKit.ConnectionState) {
            if state == .connected { events.mutate { $0.append("connected") } }
        }

        func room(_ room: Room, participant _: RemoteParticipant, didSubscribeTrack _: RemoteTrackPublication) {
            #expect(room.connectionState == .connected)
            events.mutate { $0.append("subscribed") }
        }
    }

    private final class PCMWatcher: AudioRenderer {
        let peak = StateSync<Int>(0)
        func render(pcmBuffer: AVAudioPCMBuffer) {
            guard let samples = pcmBuffer.int16ChannelData?[0] else { return }
            let value = (0 ..< Int(pcmBuffer.frameLength)).map { abs(Int(samples[$0])) }.max() ?? 0
            peak.mutate { $0 = max($0, value) }
        }
    }
}
