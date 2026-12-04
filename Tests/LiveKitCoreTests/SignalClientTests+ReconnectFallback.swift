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
import Testing

extension SignalClientTests {
    struct RejectedReconnect: Sendable, CustomTestStringConvertible {
        let mode: ReconnectMode
        let singlePeerConnection: Bool
        let status: Int
        let expected: LiveKitErrorType

        var testDescription: String {
            "\(mode) reconnect, \(singlePeerConnection ? "v1" : "v0") path, HTTP \(status) -> \(expected)"
        }
    }

    /// A reconnect skips the validation request, so a server without `/rtc/v1` must still be recognized from the
    /// upgrade's 404 on a full reconnect, or `Room` never falls back to `/rtc`. Every other case keeps `.network`.
    @Test(.tags(.networking), arguments: [
        RejectedReconnect(mode: .full, singlePeerConnection: true, status: 404, expected: .serviceNotFound),
        RejectedReconnect(mode: .quick, singlePeerConnection: true, status: 404, expected: .network),
        RejectedReconnect(mode: .full, singlePeerConnection: false, status: 404, expected: .network),
        RejectedReconnect(mode: .full, singlePeerConnection: true, status: 401, expected: .network),
        RejectedReconnect(mode: .full, singlePeerConnection: true, status: 503, expected: .network),
    ])
    func rejectedReconnectUpgrade(_ reconnect: RejectedReconnect) async throws {
        let (server, url) = try await FakeWebSocketServer.started(.reject(status: reconnect.status))
        defer { server.cancel() }
        let client = SignalClient()

        let error = await #expect(throws: LiveKitError.self) {
            try await client.connect(url, "token",
                                     reconnectMode: reconnect.mode,
                                     participantSid: Participant.Sid(from: "PA_test"),
                                     adaptiveStream: false,
                                     singlePeerConnection: reconnect.singlePeerConnection)
        }
        #expect(error?.type == reconnect.expected)
        #expect(server.acceptCount.copy() == 1, "a reconnect must not send a validation request")
    }
}
