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

struct TrackAcknowledgementTests {
    @Test func republishConsumesANewAcknowledgement() async throws {
        let map = CompleterMapActor<String>(label: "Track acknowledgement", defaultTimeout: 1)
        try await map.register(for: "cid")
        await map.resumeIfPresent(returning: "TR_first", for: "cid")
        #expect(try await map.wait(for: "cid") == "TR_first")
        try await map.register(for: "cid")
        await map.resumeIfPresent(returning: "TR_second", for: "cid")
        #expect(try await map.wait(for: "cid") == "TR_second")
    }

    @Test func unsolicitedAcknowledgementIsNotCached() async throws {
        let map = CompleterMapActor<String>(label: "Track acknowledgement", defaultTimeout: 1)
        await map.resumeIfPresent(returning: "TR_stale", for: "cid")
        try await map.register(for: "cid")
        await map.resumeIfPresent(returning: "TR_current", for: "cid")
        #expect(try await map.wait(for: "cid") == "TR_current")
    }

    @Test func failedNegotiationReleasesRegistration() async throws {
        let map = CompleterMapActor<String>(label: "Track acknowledgement", defaultTimeout: 1)
        try await map.register(for: "cid")
        await map.discard(for: "cid")
        try await map.register(for: "cid")
        await map.resumeIfPresent(returning: "TR_retry", for: "cid")
        #expect(try await map.wait(for: "cid") == "TR_retry")
    }
}
