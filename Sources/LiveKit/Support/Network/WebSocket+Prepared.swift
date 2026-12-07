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
    let endpoint: String
    let connection: NWConnection
}

// ponytail: one slot for the whole process, the latest prepare wins; key it by endpoint if apps prepare several hosts at once.
let preparedConnection = StateSync<PreparedConnection?>(nil)

extension WebSocket {
    /// How long a prepared connection waits for a socket. LiveKit Cloud and `livekit-server` keep an idle connection
    /// open for longer.
    static let preparedLifetime: TimeInterval = 30

    /// Opens the TCP (and TLS) connection that the next socket to `url`'s scheme, host and port takes, so that its
    /// open skips those handshakes. Replaces, and cancels, an earlier one. Cancelled when it fails, or after
    /// `lifetime` if no socket takes it. Does not block.
    @discardableResult
    static func prepare(url: URL, lifetime: TimeInterval = preparedLifetime) -> NWConnection? {
        guard let endpoint = endpoint(of: url) else { return nil }
        let connection = NWConnection(to: .url(url), using: makeParameters(url: url, timeoutInterval: .defaultSocketConnect))
        let replaced = preparedConnection.mutate { prepared in
            defer { prepared = PreparedConnection(endpoint: endpoint, connection: connection) }
            return prepared?.connection
        }
        if let replaced { cancel(replaced) }
        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .failed, .waiting: connection.map(discardPrepared)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + lifetime) { [weak connection] in
            connection.map(discardPrepared)
        }
        return connection
    }

    /// Takes the prepared connection when it goes where `url` does: a ready one is the caller's to use and cancel,
    /// one still opening is cancelled.
    static func takePrepared(for url: URL) -> NWConnection? {
        guard let endpoint = endpoint(of: url),
              let connection = preparedConnection.mutate({ prepared -> NWConnection? in
                  guard let taken = prepared, taken.endpoint == endpoint else { return nil }
                  prepared = nil
                  return taken.connection
              })
        else { return nil }
        guard connection.state == .ready else {
            cancel(connection)
            return nil
        }
        return connection
    }

    private static func discardPrepared(_ connection: NWConnection) {
        let isPrepared = preparedConnection.mutate { prepared in
            guard prepared?.connection === connection else { return false }
            prepared = nil
            return true
        }
        if isPrepared { cancel(connection) }
    }

    private static func endpoint(of url: URL) -> String? {
        guard let host = url.host?.lowercased(), let scheme = url.scheme?.lowercased() else { return nil }
        let isSecure = ["wss", "https"].contains(scheme)
        return "\(isSecure ? "tls" : "tcp")://\(host):\(url.port ?? (isSecure ? 443 : 80))"
    }
}
