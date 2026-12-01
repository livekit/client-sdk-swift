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

import Foundation
@testable import LiveKit
import Testing

struct ParticipantUpdateEncodingTests {
    @Test(arguments: [false, true])
    func filteringPreservesUnknownFields(staleFirst: Bool) throws {
        // Field 100 is unknown at each level. The retained participant has a 200-byte
        // payload, so both enclosing lengths require more than one varint byte.
        let participantUnknown = Data([0xA2, 0x06, 0xC8, 0x01]) + Data(repeating: 0x61, count: 200)
        let retained = Data([0x0A, 0xD1, 0x01, 0x0A, 0x03, 0x6E, 0x65, 0x77]) + participantUnknown
        let stale = Data([0x0A, 0x05, 0x0A, 0x03, 0x6F, 0x6C, 0x64])
        let updateUnknown = Data([0xA0, 0x06, 0x07])
        let responseUnknown = Data([0xA5, 0x06, 1, 2, 3, 4])
        let encoded = Data([0x2A, 0xDE, 0x01]) + (staleFirst ? stale + retained : retained + stale)
            + updateUnknown + responseUnknown

        let filtered = try SignalClient.filterParticipantUpdate(encoded, removing: IndexSet(integer: staleFirst ? 0 : 1))

        #expect(filtered == Data([0x2A, 0xD7, 0x01]) + retained + updateUnknown + responseUnknown)
        #expect(try Livekit_SignalResponse(serializedBytes: filtered).update.participants.map(\.sid) == ["new"])
        #expect(try SignalClient.filterParticipantUpdate(encoded, removing: []) == encoded)
        #expect(try SignalClient.filterParticipantUpdate(encoded, removing: IndexSet(integersIn: 0 ..< 2))
            == Data([0x2A, 0x03]) + updateUnknown + responseUnknown)
    }

    @Test func disconnectedMetadataIsRemovedWithoutLosingUnknownFields() throws {
        let participant = Livekit_ParticipantInfo.with {
            $0.sid = "PA_old"
            $0.state = .disconnected
            $0.dataTracks = [.with { $0.sid = "DTR_old"; $0.name = "old"; $0.pubHandle = 1 }]
        }
        let unknown = Data([0xA0, 0x06, 0x07])
        let payload = try participant.serializedData() + unknown
        let expected = try participant.modifying { $0.dataTracks = [] }.serializedData() + unknown
        let encoded = Data([0x2A, UInt8(payload.count + 2), 0x0A, UInt8(payload.count)]) + payload + unknown
        let filtered = try SignalClient.filterParticipantUpdate(encoded, removing: [])
        #expect(filtered == Data([0x2A, UInt8(expected.count + 2), 0x0A, UInt8(expected.count)]) + expected + unknown)
    }

    @Test(arguments: [Data([0x2A, 0x80]), Data([0x2A, 0x02, 0x0A, 0x07]), Data([0x28, 0x01])])
    func malformedUpdateFails(encoded: Data) {
        #expect(throws: LiveKitError.self) {
            try SignalClient.filterParticipantUpdate(encoded, removing: IndexSet(integer: 0))
        }
    }
}
