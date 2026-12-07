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
import Network

/// A connection opened ahead of a socket, for the next socket to the same endpoint to take.
struct PreparedConnection {
    let id: UUID
    let endpoint: String
    let connection: NWConnection
    /// `CLOCK_MONOTONIC` nanoseconds, which count while the device sleeps, after which no socket takes it.
    var expiry: UInt64
    /// The URL of the socket that took it, set as it leaves the slot.
    let takenBy: StateSync<URL?>
}

// ponytail: one slot for the whole process, the latest prepare wins; key it by endpoint if apps prepare several hosts at once.
let preparedConnection = StateSync<PreparedConnection?>(nil)

extension WebSocket {
    /// How long a prepared connection waits for a socket. LiveKit Cloud and `livekit-server` keep an idle connection
    /// open for longer.
    static let preparedLifetime: TimeInterval = 30

    /// Opens the TCP (and TLS) connection that the next socket to `url`'s scheme, host and port takes, so that its
    /// open skips those handshakes. Replaces, and cancels, an earlier one. Cancelled when it fails, when the server
    /// asks for a client certificate before a socket takes it, or after `lifetime` if no socket takes it. Does not
    /// block.
    ///
    /// - Parameter url: The URL the socket opens, its scheme included: `ws` or `wss`.
    @discardableResult
    static func prepare(url: URL, lifetime: TimeInterval = preparedLifetime) -> NWConnection? {
        guard let endpoint = endpoint(of: url) else { return nil }
        let id = UUID()
        let takenBy = StateSync<URL?>(nil)
        // The client identity depends on the socket's whole URL: untaken, there is none to pick by.
        let parameters = makeParameters(url: url, timeoutInterval: .defaultSocketConnect,
                                        clientIdentityURL: { discardPrepared(id) ? nil : takenBy.copy() })
        let connection = NWConnection(to: .url(url), using: parameters)
        let entry = PreparedConnection(id: id, endpoint: endpoint, connection: connection,
                                       expiry: monotonicNow() + UInt64(lifetime * 1_000_000_000), takenBy: takenBy)
        let replaced = preparedConnection.mutate { prepared in
            defer { prepared = entry }
            connection.stateUpdateHandler = { state in
                switch state {
                case .failed, .waiting: discardPrepared(id)
                default: break
                }
            }
            connection.start(queue: queue)
            return prepared?.connection
        }
        if let replaced { cancel(replaced) }
        queue.asyncAfter(deadline: .now() + lifetime) { discardPrepared(id) }
        return connection
    }

    /// Takes the prepared connection when it goes where `url` does: a ready, unexpired one is the caller's to use and
    /// cancel; one still opening, failed or expired is cancelled.
    static func takePrepared(for url: URL) -> NWConnection? {
        guard let endpoint = endpoint(of: url),
              let taken = preparedConnection.mutate({ prepared -> PreparedConnection? in
                  guard let entry = prepared, entry.endpoint == endpoint else { return nil }
                  entry.takenBy.mutate { $0 = url }
                  prepared = nil
                  return entry
              })
        else { return nil }
        guard monotonicNow() < taken.expiry, taken.connection.state == .ready,
              taken.connection.currentPath?.status == .satisfied
        else {
            cancel(taken.connection)
            return nil
        }
        return taken.connection
    }

    /// Whether the connection was still the prepared one, untaken: it is then cancelled.
    @discardableResult
    private static func discardPrepared(_ id: UUID) -> Bool {
        let discarded = preparedConnection.mutate { prepared -> NWConnection? in
            guard let entry = prepared, entry.id == id else { return nil }
            prepared = nil
            return entry.connection
        }
        if let discarded { cancel(discarded) }
        return discarded != nil
    }

    private static func monotonicNow() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_MONOTONIC)
    }

    /// The scheme as the socket uses it, the host, and the port the scheme implies when the URL names none.
    private static func endpoint(of url: URL) -> String? {
        guard let host = url.host?.lowercased(), let scheme = url.scheme?.lowercased() else { return nil }
        let port = url.port ?? (["wss", "https"].contains(scheme) ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }
}
