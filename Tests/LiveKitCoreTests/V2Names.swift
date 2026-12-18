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

// LiveKitFFI exports the Rust core types under their plain names. A file that imports both
// modules sees two types for each name below. A declaration of this module wins over both
// imports, so a plain name means the v2 type. Write `LiveKitFFI.Room` for the Rust type.
typealias KeyDerivationAlgorithm = LiveKit.KeyDerivationAlgorithm
typealias LocalAudioTrack = LiveKit.LocalAudioTrack
typealias LocalVideoTrack = LiveKit.LocalVideoTrack
typealias Participant = LiveKit.Participant
typealias Room = LiveKit.Room
typealias RoomOptions = LiveKit.RoomOptions
typealias RpcError = LiveKit.RpcError
typealias Track = LiveKit.Track
typealias TrackPublication = LiveKit.TrackPublication
typealias VideoFrame = LiveKit.VideoFrame
