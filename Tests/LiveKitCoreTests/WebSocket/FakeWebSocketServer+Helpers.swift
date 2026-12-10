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
import Network
import Testing

extension FakeWebSocketServer {
    /// A ready server, replacing listeners that lose their port to a transient collision.
    static func started(_ behavior: Behavior) async throws -> (server: FakeWebSocketServer, url: URL) {
        var retries = 3
        while true {
            let server = try FakeWebSocketServer(behavior)
            do {
                return try await (server, server.url())
            } catch {
                server.cancel()
                guard case .posix(.EADDRINUSE) = error as? NWError, retries > 0 else { throw error }
                retries -= 1
            }
        }
    }

    /// A server frame with an unmasked payload and the shortest length encoding.
    static func frame(_ opcode: UInt8, _ payload: Data, final: Bool = true) -> Data {
        let length: [UInt8] = switch payload.count {
        case ..<126:
            [UInt8(payload.count)]
        case ...0xFFFF:
            [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
        default:
            [127] + (0 ..< 8).reversed().map { UInt8(truncatingIfNeeded: payload.count >> ($0 * 8)) }
        }
        let fin: UInt8 = final ? 0x80 : 0
        return Data([fin | opcode] + length) + payload
    }

    /// Binary messages, one per payload.
    static func binary(_ payloads: [Data]) -> Data {
        payloads.reduce(into: Data()) { $0 += frame(0x2, $1) }
    }

    static func close(_ code: UInt16, reason: String = "") -> Data {
        frame(0x8, Data([UInt8(code >> 8), UInt8(code & 0xFF)]) + Data(reason.utf8))
    }

    // ponytail: passes the request on as written, loopback Host included; rewrite Host and target for a server that routes by host.
    /// Opens the outbound leg only while the listener is open, and pumps bytes both ways once it is ready.
    func forward(_ inbound: NWConnection, to host: String, port: UInt16, tls: Bool) {
        let outbound = NWConnection(host: .init(host), port: .init(rawValue: port) ?? .any, using: tls ? .tls : .tcp)
        let started = activeConnections.mutate { connections in
            guard connections != nil else { return false }
            connections?.append(outbound)
            outbound.stateUpdateHandler = { [weak outbound] state in
                guard case .ready = state, let outbound else { return }
                Self.pump(inbound, to: outbound)
                Self.pump(outbound, to: inbound)
            }
            outbound.start(queue: Self.queue)
            return true
        }
        if !started { inbound.cancel() }
    }

    private static func pump(_ source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, isComplete, error in
            if let data, !data.isEmpty { destination.send(content: data, completion: .contentProcessed { _ in }) }
            guard !isComplete, error == nil else {
                return destination.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            }
            pump(source, to: destination)
        }
    }

    static func unusedTCPPort() throws -> UInt16 {
        let automaticStart = try #require(try ["first", "last", "hifirst", "hilast"].map { name in
            var value: Int32 = 0
            var size = MemoryLayout.size(ofValue: value)
            try #require(sysctlbyname("net.inet.ip.portrange.\(name)", &value, &size, nil, 0) == 0)
            return value
        }.min())
        try #require(automaticStart > 1024 && automaticStart <= UInt16.max)
        let descriptor = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        try #require(descriptor >= 0)
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        for port in (UInt16(1024) ..< UInt16(automaticStart)).shuffled() {
            address.sin_port = port.bigEndian
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bound == 0 { return port }
            try #require(errno == EADDRINUSE)
        }
        return try #require(nil as UInt16?, "No unused destination outside automatic source-port ranges")
    }
}
