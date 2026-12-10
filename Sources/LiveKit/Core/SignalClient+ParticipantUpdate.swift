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

#if LK_XCFRAMEWORK
package import CLiveKitProto
#elseif !COCOAPODS
import CLiveKitProto
#endif
import Foundation

extension SignalClient {
    /// Keep accepted participants' original bytes: re-encoding decoded messages would lose
    /// unknown fields that the data track managers may understand.
    nonisolated static func filterParticipantUpdate(_ encoded: Data, removing ignored: IndexSet) throws -> Data {
        var index = 0
        return try mapMessageFields(encoded, field: UInt32(livekit_SignalResponse_update_tag)) { update in
            try mapMessageFields(update, field: UInt32(livekit_ParticipantUpdate_participants_tag)) { participant in
                defer { index += 1 }
                guard !ignored.contains(index) else { return nil }
                // Rust reads publications without checking participant state. Departures
                // can retain their last metadata, which must not republish those tracks.
                guard try Livekit_ParticipantInfo(serializedBytes: participant).state == .disconnected else { return participant }
                return try mapMessageFields(participant, field: UInt32(livekit_ParticipantInfo_data_tracks_tag)) { _ in nil }
            }
        }
    }

    private nonisolated static func mapMessageFields(_ encoded: Data, field: UInt32,
                                                     transform: (Data) throws -> Data?) throws -> Data
    {
        try encoded.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            // The input stays alive for the entire parse, and nanopb bounds every read.
            var stream = lk_pb_istream_from_buffer(bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count)
            var result = Data()
            // Lazy: only a malformed update uses it, and a new error logs its creation.
            lazy var invalid = LiveKitError(.failedToConvertData, message: "Invalid participant update")
            while stream.bytes_left > 0 {
                let start = bytes.count - stream.bytes_left
                var wireType = LK_PB_WT_VARINT
                var tag: UInt32 = 0
                var eof = false
                guard lk_pb_decode_tag(&stream, &wireType, &tag, &eof) else { throw invalid }
                let tagEnd = bytes.count - stream.bytes_left
                if tag == field {
                    var length: UInt64 = 0
                    guard wireType == LK_PB_WT_STRING,
                          lk_pb_decode_varint(&stream, &length), length <= stream.bytes_left
                    else { throw invalid }
                    let payloadStart = bytes.count - stream.bytes_left
                    guard lk_pb_read(&stream, nil, Int(length)) else { throw invalid }
                    if let replacement = try transform(Data(bytes[payloadStart ..< payloadStart + Int(length)])) {
                        result.append(contentsOf: bytes[start ..< tagEnd])
                        var count = replacement.count
                        repeat {
                            var byte = UInt8(count & 0x7F)
                            count >>= 7
                            if count != 0 { byte |= 0x80 }
                            result.append(byte)
                        } while count != 0
                        result.append(replacement)
                    }
                } else {
                    guard lk_pb_skip_field(&stream, wireType) else { throw invalid }
                    result.append(contentsOf: bytes[start ..< bytes.count - stream.bytes_left])
                }
            }
            return result
        }
    }
}
