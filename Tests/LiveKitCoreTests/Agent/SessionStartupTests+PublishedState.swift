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

import Combine
import Foundation
@testable import LiveKit
import LiveKitTestSupport
import Testing

@MainActor
extension SessionStartupTests {
    /// Capture can finish first now, and the room is still disconnected at that point.
    @Test func captureBeforeCredentialsKeepsTheSessionConnecting() async throws {
        let room = Room(roomOptions: RoomOptions(singlePeerConnection: true))
        let held = AsyncCompleter<Void>(label: "credentials held open", defaultTimeout: 15)
        let token = try TestEnvironment.liveKitServerToken(for: UUID().uuidString, identity: "slow-credentials",
                                                           canPublish: true, canPublishData: true)
        let url = try #require(URL(string: TestEnvironment.liveKitServerUrl()))
        let session = Session(tokenSource: HeldTokenSource(held: held, response: TokenSourceResponse(serverURL: url, participantToken: token)),
                              options: SessionOptions(room: room, preConnectAudio: true))
        session.startupDependencies.makeTrack = { _ in await RTC.run { TestAudioTrack() } }
        let starting = Task { await session.start() }
        do {
            // Sync on the recorder, not on Session: it is only ever started from inside the
            // attempt, so this also proves start() is past the point where Agent still holds its
            // initial `.disconnected` value. Polling Session state here would race start() and
            // read that initial value as though it were the regression.
            try await poll(timeout: 10, for: "capture to win the race against credentials") {
                room.preConnectBuffer.recorder?.isRecording == true
            }
            try await pollOnMainActor(timeout: 10, for: "the startup recording callback to report state") {
                session.agent.canListen || session.agent.isFinished
            }
            #expect(room.connectionState == .disconnected, "The room must still be joining for this to be the case under test")
            #expect(session.isConnected, "A running startup must not report the session as disconnected")
            #expect(!session.agent.isFinished, "Buffering before JOIN is not a terminal agent state")
            #expect(session.agent.canListen, "Pre-connect buffering means the user is already being heard")
            // start() is a no-op while an attempt owns the session. That is only safe to leave
            // silent because the state above still reads as connecting, rather than inviting a
            // retry that the running attempt would refuse.
            await session.start()
            #expect(session.isConnected)
            #expect(session.agent.canListen)
            held.resume(returning: ())
            await starting.value
            #expect(session.error == nil)
            #expect(room.connectionState == .connected)
        } catch {
            held.resume(throwing: CancellationError())
            await session.end()
            await starting.value
            throw error
        }
        await session.end()
    }
}

/// Holds credentials open so capture wins the race against connection.
private struct HeldTokenSource: TokenSourceFixed {
    let held: AsyncCompleter<Void>
    let response: TokenSourceResponse

    func fetch() async throws -> TokenSourceResponse {
        try await held.wait()
        return response
    }
}
