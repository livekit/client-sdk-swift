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

import Darwin
import Foundation
@testable import LiveKit
import LiveKitFFI
import Testing

@Suite(.serialized)
struct NativeStateStorageBenchmarks {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LIVEKIT_STATE_BENCHMARK"] == "1"))
    func ownedUpdatesAndRealGetters() {
        let room = Room()
        let fixture = fixtures(room: room)
        var values = fixture.values
        let participants = fixture.participants
        let publications = fixture.publications
        var checksum = 0
        for sample in 0 ..< 6 {
            measure("owned-update", sample: sample) {
                for iteration in 0 ..< 200 {
                    for index in participants.indices {
                        values[index].name = "Participant \(index)-\(iteration % 2)"
                        participants[index].set(info: values[index])
                        participants[index].trackPublications[Track.Sid(from: publications[index].sid)]?.updateFromInfo(info: publications[index])
                    }
                }
            }
            measure("ui-getters", sample: sample) {
                for _ in 0 ..< 200 {
                    for participant in participants {
                        checksum &+= participant.name?.count ?? 0
                        checksum &+= participant.identity?.stringValue.count ?? 0
                        checksum &+= participant.sid?.stringValue.count ?? 0
                        checksum &+= participant.metadata?.count ?? 0
                        checksum &+= participant.attributes.count
                        checksum &+= participant.capabilities.count
                        checksum &+= participant.clientProtocol.rawValue
                        checksum &+= participant.agentState.rawValue.count
                        checksum &+= participant.getTrackPublication(source: .camera)?.name.count ?? 0
                        checksum &+= participant.videoTracks.count
                    }
                    let sorted = participants.sorted { ($0.joinedAt ?? .distantPast) < ($1.joinedAt ?? .distantPast) }
                    checksum &+= sorted.first?.identity?.stringValue.count ?? 0
                }
            }
        }
        #expect(checksum > 0)
        print("STATE_BENCH_CHECKSUM \(checksum)")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LIVEKIT_STATE_BENCHMARK"] == "1"))
    func changedManyFields() {
        let room = Room()
        let fixture = fixtures(room: room)
        let first = fixture.values
        let second = first.map { value in
            var next = value
            next.name += " changed"
            next.metadata = String(repeating: "m", count: 128)
            next.attributes = ["lk.agent.state": "thinking", "custom": String(repeating: "y", count: 128)]
            next.joinedAt += 1000
            next.clientProtocol = 1
            next.capabilities = [.packetTrailer]
            next.kind = .standard
            return next
        }
        let changedPublications = fixture.publications.map { info in
            LiveKitFFI.PublicationValues(sid: info.sid, name: "changed camera",
                                         kind: .video, source: .camera, isMuted: true, simulcasted: false,
                                         width: 1920, height: 1080, mimeType: "video/VP9", encryptionType: .none)
        }
        for sample in 0 ..< 6 {
            measure("many-fields-update", sample: sample) {
                for iteration in 0 ..< 200 {
                    let values = iteration.isMultiple(of: 2) ? first : second
                    let publications = iteration.isMultiple(of: 2) ? fixture.publications : changedPublications
                    for index in fixture.participants.indices {
                        fixture.participants[index].set(info: values[index])
                        fixture.participants[index].trackPublications[Track.Sid(from: publications[index].sid)]?.updateFromInfo(info: publications[index])
                    }
                }
            }
        }
        #expect(fixture.participants.allSatisfy { $0.agentState == .thinking && $0.capabilities.count == 1 })
        let checksum = fixture.participants.reduce(0) { $0 + ($1.metadata?.count ?? 0) + $1.capabilities.count + $1.videoTracks.count }
        print("STATE_BENCH_MANY_CHECKSUM \(checksum)")
    }

    private struct Fixtures {
        let values: [LiveKitFFI.ParticipantInfo]
        let participants: [RemoteParticipant]
        let publications: [LiveKitFFI.PublicationValues]
    }

    private func fixtures(room: Room) -> Fixtures {
        var values: [LiveKitFFI.ParticipantInfo] = []
        var participants: [RemoteParticipant] = []
        var publications: [LiveKitFFI.PublicationValues] = []
        for index in 0 ..< 64 {
            let identity = "participant-\(index)"
            let value = LiveKitFFI.ParticipantInfo(isEncrypted: false, sid: "PA_\(index)", identity: identity, name: "Participant \(index)",
                                                   state: .active, metadata: "metadata", attributes: ["lk.agent.state": "listening", "custom": String(repeating: "x", count: 128)],
                                                   speaking: false, audioLevel: 0, connectionQuality: .excellent, kind: .agent,
                                                   kindDetails: [], disconnectReason: .unknownReason, joinedAt: Int64(1_700_000_000_000 + index),
                                                   permission: nil, clientProtocol: 2, capabilities: [.packetTrailer, .compressionDeflateRaw])
            let publication = LiveKitFFI.PublicationValues(sid: "TR_\(index)", name: "camera", kind: .video,
                                                           source: .camera, isMuted: false, simulcasted: true, width: 1280, height: 720,
                                                           mimeType: "video/VP8", encryptionType: .none)
            let participant = RemoteParticipant(info: value, room: room)
            participant.add(publication: RemoteTrackPublication(info: publication, participant: participant))
            participant._state.onDidMutate = nil
            for track in participant.trackPublications.values {
                track._state.onDidMutate = nil
            }
            values.append(value)
            publications.append(publication)
            participants.append(participant)
        }
        return Fixtures(values: values, participants: participants, publications: publications)
    }

    private func measure(_ workload: String, sample: Int, body: () -> Void) {
        let wall = DispatchTime.now().uptimeNanoseconds
        let cpu = clock()
        body()
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - wall) / 1_000_000
        let cpuMilliseconds = Double(clock() - cpu) * 1000 / Double(CLOCKS_PER_SEC)
        print("STATE_BENCH \(workload) sample=\(sample) wall_ms=\(elapsed) cpu_ms=\(cpuMilliseconds)")
    }
}
