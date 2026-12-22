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
    /// The host, as ``TLSOptions/key(_:)`` gives it.
    let hostKey: String
    let connection: NWConnection
    /// The host's ``TLSOptions`` when it was prepared, which its handshake ran under.
    let tlsOptions: TLSOptions?
    /// When it was prepared, in `CLOCK_MONOTONIC` nanoseconds, which count while the device sleeps.
    let created = clock_gettime_nsec_np(CLOCK_MONOTONIC)
    /// When no socket takes it any more, on the same clock.
    var expiry: UInt64
    let read: StateSync<ParkedRead>
}

/// The read that a prepared connection keeps pending from `.ready` on. Anything it reads before a socket takes the
/// connection, a close or an error included, discards the connection. After the take it is the socket's first read of
/// the upgrade response.
enum ParkedRead {
    typealias Completion = @Sendable (Data?, Bool, NWError?) -> Void
    /// Not takeable: not ready yet, or discarded.
    case idle
    case armed
    /// Taken by the socket for this URL, before it continued the read: replays what arrived meanwhile.
    case taken(by: URL, replay: (@Sendable (Completion) -> Void)?)
    case continued(by: URL, Completion)
    /// The first read is delivered: nothing but the URL stays, as the client certificate block holds this state.
    case consumed(by: URL)

    var takenBy: URL? {
        switch self {
        case let .taken(url, _), let .continued(url, _), let .consumed(url): url
        case .idle, .armed: nil
        }
    }
}

// ponytail: one slot for the whole process, the latest prepare wins; key it by endpoint if apps prepare several hosts at once.
let preparedConnection = StateSync<PreparedConnection?>(nil)

extension WebSocket {
    /// Opens the TCP (and TLS) connection that the next socket to `url`'s scheme, host and port takes, so that its
    /// open skips those handshakes. Replaces, and cancels, an earlier one. Cancelled when it fails, when the server
    /// closes it, sends on it or asks for a client certificate before a socket takes it, or after `lifetime` if no
    /// socket takes it. Does not block.
    ///
    /// - Parameters:
    ///   - url: The URL the socket opens, its scheme included: `ws` or `wss`.
    ///   - lifetime: Shorter than the idle time LiveKit Cloud and `livekit-server` allow.
    @discardableResult
    static func prepare(url: URL, lifetime: TimeInterval = 30) -> NWConnection? {
        guard let endpoint = endpoint(of: url) else { return nil }
        let id = UUID()
        let read = StateSync(ParkedRead.idle)
        let tlsOptions = Self.tlsOptions(for: url)
        // The client identity depends on the socket's whole URL: untaken, there is none to pick by.
        let parameters = makeParameters(url: url, timeoutInterval: .defaultSocketConnect, tlsOptions: tlsOptions,
                                        clientIdentityURL: { discardPrepared(id) ? nil : read.copy().takenBy })
        let connection = NWConnection(to: .url(url), using: parameters)
        let entry = PreparedConnection(id: id, endpoint: endpoint, hostKey: TLSOptions.key(url.host ?? ""), connection: connection,
                                       tlsOptions: tlsOptions, expiry: clock_gettime_nsec_np(CLOCK_MONOTONIC) + UInt64(lifetime * 1_000_000_000), read: read)
        let replaced = preparedConnection.mutate { prepared in
            defer { prepared = entry }
            connection.stateUpdateHandler = { [weak connection] state in
                switch state {
                case .ready:
                    read.mutate { state in
                        guard case .idle = state, let connection else { return }
                        connection.receive(minimumIncompleteLength: 1, maximumLength: upgradeResponseLimit) { content, _, isComplete, error in
                            let next: @Sendable () -> Void = read.mutate { state in
                                switch state {
                                case .idle, .armed:
                                    state = .idle
                                    return { discardPrepared(id) }
                                case let .taken(url, _):
                                    state = .taken(by: url, replay: { $0(content, isComplete, error) })
                                    return {}
                                case let .continued(url, completion):
                                    state = .consumed(by: url)
                                    return { completion(content, isComplete, error) }
                                case .consumed:
                                    return {}
                                }
                            }
                            next()
                        }
                        state = .armed
                    }
                case .failed, .waiting: discardPrepared(id)
                default: break
                }
            }
            connection.start(queue: queue)
            return prepared?.connection
        }
        if let replaced { cancel(replaced) }
        // Dispatch has no timer on a clock that counts sleep: the wall clock does, and uptime bounds a clock set back.
        queue.asyncAfter(deadline: .now() + lifetime) { discardPrepared(id) }
        queue.asyncAfter(wallDeadline: .now() + lifetime) { discardPrepared(id) }
        return connection
    }

    /// Takes the prepared connection when it goes where `url` does and is of use: ready, with nothing read, unexpired,
    /// on a usable path, and made under the host's ``TLSOptions`` as registered now (a registration since cancels it).
    /// The caller sends the upgrade request on it, reads the response with ``receive(_:_:)``, and cancels it. One that
    /// goes where `url` does but is of no use is cancelled.
    static func takePrepared(for url: URL) -> PreparedConnection? {
        guard let endpoint = endpoint(of: url) else { return nil }
        let (taken, rejected) = preparedConnection.mutate { prepared -> (PreparedConnection?, NWConnection?) in
            guard let entry = prepared, entry.endpoint == endpoint else { return (nil, nil) }
            prepared = nil
            // ponytail: a close still in flight passes these checks; the request then fails as on a fresh connection.
            // `.armed` stands for `.ready`: under load `state` reads `.preparing` after the handler saw `.ready`.
            let usable = clock_gettime_nsec_np(CLOCK_MONOTONIC) < entry.expiry && entry.connection.currentPath?.status == .satisfied
                && entry.tlsOptions === Self.tlsOptions(for: url)
                && entry.read.mutate { state in
                    guard case .armed = state else { return false }
                    state = .taken(by: url, replay: nil)
                    return true
                }
            return usable ? (entry, nil) : (nil, entry.connection)
        }
        if let rejected { cancel(rejected) }
        return taken
    }

    /// Continues the read of a taken connection: `completion` gets what it reads, once.
    static func receive(_ taken: PreparedConnection, _ completion: @escaping ParkedRead.Completion) {
        let replay = taken.read.mutate { state -> (@Sendable (ParkedRead.Completion) -> Void)? in
            guard case let .taken(url, replay) = state else { return nil }
            state = replay == nil ? .continued(by: url, completion) : .consumed(by: url)
            return replay
        }
        replay?(completion)
    }

    /// Logs the age of a taken connection whose upgrade failed, what the client received on it, and the error.
    static func logFailure(_ taken: PreparedConnection?, _ error: Error) {
        guard let taken else { return }
        let age = (clock_gettime_nsec_np(CLOCK_MONOTONIC) - taken.created) / 1_000_000
        let failure = error as? LiveKitError
        let received = switch (failure?.type, (failure?.internalError as? URLError)?.code) {
        case (.timedOut, _),
             (nil, _) where error as? NWError == .posix(.ETIMEDOUT): "no whole response before the timeout"
        case (_, .networkConnectionLost): "an end before any byte of the response"
        case (_, .badServerResponse): "a partial or malformed response"
        default: failure?.internalError is WebSocketUpgradeFailure ? "an HTTP answer" : "an error"
        }
        log("Prepared connection, \(age) ms old, got \(received) to the upgrade request: \(error)")
    }

    /// Cancels the prepared connection to `key`'s host, as ``TLSOptions/key(_:)`` gives it: its handshake ran under the
    /// options registered before.
    static func discardPrepared(forHostKey key: String) {
        let discarded = preparedConnection.mutate { prepared -> NWConnection? in
            guard let entry = prepared, entry.hostKey == key else { return nil }
            prepared = nil
            return entry.connection
        }
        if let discarded { cancel(discarded) }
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

    /// The scheme as the socket uses it, the host, and the port the scheme implies when the URL names none.
    private static func endpoint(of url: URL) -> String? {
        guard let host = url.host?.lowercased(), let scheme = url.scheme?.lowercased() else { return nil }
        let port = url.port ?? (["wss", "https"].contains(scheme) ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }
}
