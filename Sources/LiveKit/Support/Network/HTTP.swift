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

class HTTP: NSObject {
    private static let operationQueue = OperationQueue()

    private static let _session = StateSync(makeSession(protocolClasses: []))

    private static func makeSession(protocolClasses: [AnyClass]) -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.protocolClasses = protocolClasses + (configuration.protocolClasses ?? [])
        return URLSession(configuration: configuration,
                          delegate: TLSOptionsSessionDelegate(),
                          delegateQueue: operationQueue)
    }

    /// Tries `protocolClasses` before the system's on the SDK's session, for tests that stub its
    /// requests: `URLProtocol.registerClass(_:)` reaches only `URLSession.shared`.
    static func useProtocolClasses(_ protocolClasses: [AnyClass]) {
        _session.mutate { session in
            session.finishTasksAndInvalidate()
            session = makeSession(protocolClasses: protocolClasses)
        }
    }

    /// Replaces the session, whose open connections finish their requests and close: the next request makes a new
    /// connection, so its handshake runs under the ``TLSOptions`` registered now.
    static func closeConnections() {
        _session.mutate { session in
            session.finishTasksAndInvalidate()
            session = URLSession(configuration: session.configuration,
                                 delegate: TLSOptionsSessionDelegate(),
                                 delegateQueue: operationQueue)
        }
    }

    /// Perform one request on the shared session.
    ///
    /// Both parameters are applied to `request`, overriding whatever it carries, so the
    /// transport owns them rather than each call site.
    ///
    /// - Parameter cachePolicy: Defaults to bypassing the cache: the shared session uses
    ///   `URLCache.shared`, and a cached validation or region response is a stale one.
    /// - Parameter timeoutInterval: Defaults to ``TimeInterval/defaultHTTPConnect``.
    static func request(_ request: URLRequest,
                        cachePolicy: URLRequest.CachePolicy = .reloadIgnoringLocalAndRemoteCacheData,
                        timeoutInterval: TimeInterval = .defaultHTTPConnect) async throws -> (Data, HTTPURLResponse)
    {
        var request = request
        request.cachePolicy = cachePolicy
        request.timeoutInterval = timeoutInterval
        let (data, response) = try await Self.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, httpResponse)
    }

    /// `URLSession.data(for:)` on the current session, with the task created under the session's lock: a session
    /// replaced by ``closeConnections()`` is invalidated, and creating a task on it raises an exception.
    private static func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let task = StateSync<URLSessionDataTask?>(nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let created = _session.mutate { session in
                    session.dataTask(with: request) { data, response, error in
                        if let error {
                            continuation.resume(throwing: Self.refusal(of: task.copy(), error) ?? error)
                        } else if let data, let response {
                            continuation.resume(returning: (data, response))
                        } else {
                            continuation.resume(throwing: URLError(.badServerResponse))
                        }
                    }
                }
                task.mutate { $0 = created }
                created.resume()
                if Task.isCancelled { created.cancel() }
            }
        } onCancel: {
            task.copy()?.cancel()
        }
    }

    /// The error to report for a task that failed with `error` because a host's ``TLSOptions`` refused its server, at
    /// the URL requested or at a redirect target: the session reports the refusal as a cancelled request.
    private static func refusal(of task: URLSessionTask?, _ error: Error) -> LiveKitError? {
        guard let task, TLSOptionsSessionDelegate.takeRefusal(of: task) else { return nil }
        return LiveKitError(.network, message: "The host's TLS options refused the server",
                            internalError: URLError(.serverCertificateUntrusted, userInfo: (error as NSError).userInfo))
    }

    static func requestValidation(from url: URL, token: String) async throws {
        var request = URLRequest(url: url)
        // Attach token to header
        request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, httpResponse) = try await Self.request(request,
                                                          cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                                          timeoutInterval: .defaultHTTPConnect)

        guard (200 ..< 300).contains(httpResponse.statusCode) else {
            let statusCode = httpResponse.statusCode
            let details = "HTTP \(statusCode): \(Self.describeErrorBody(data))"

            // Treat request/token/permissions issues as validation errors.
            // 404 is reported separately so the v1 → v0 RTC path fallback can
            // distinguish "endpoint doesn't exist" from other client errors.
            // The status is carried on the error so callers can tell the Cloud
            // region-pinning 403 from a terminal 401 without parsing `details`.
            if (400 ..< 500).contains(statusCode), statusCode != 429 {
                throw LiveKitError(statusCode == 404 ? .serviceNotFound : .validation,
                                   message: details,
                                   statusCode: statusCode)
            }

            // Treat server/rate-limit issues as network errors.
            throw LiveKitError(.network, message: "Validation endpoint error: \(details)")
        }
    }

    /// The server's message from an error response body, truncated for logging.
    static func describeErrorBody(_ data: Data) -> String {
        let rawBody = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rawBody, !rawBody.isEmpty else { return "(No server message)" }
        return rawBody.count > 1024 ? String(rawBody.prefix(1024)) + "..." : rawBody
    }
}
