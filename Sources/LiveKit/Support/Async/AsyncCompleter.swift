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

/// Manages a map of AsyncCompleters
actor CompleterMapActor<T: Sendable> {
    // MARK: - Public

    nonisolated let label: String

    // MARK: - Private

    private let _defaultTimeout: TimeInterval
    private var _completerMap = [String: AsyncCompleter<T>]()
    private var _rejection: Error?

    init(label: String, defaultTimeout: TimeInterval) {
        self.label = label
        _defaultTimeout = defaultTimeout
    }

    func completer(for key: String) -> AsyncCompleter<T> {
        // Return completer if already exists...
        if let element = _completerMap[key] {
            return element
        }

        let newCompleter = AsyncCompleter<T>(label: label, defaultTimeout: _defaultTimeout)
        if let _rejection {
            newCompleter.resume(throwing: _rejection)
            return newCompleter
        }
        _completerMap[key] = newCompleter
        return newCompleter
    }

    func resume(returning value: T, for key: String) {
        let completer = completer(for: key)
        completer.resume(returning: value)
    }

    func resume(throwing error: any Error, for key: String) {
        guard let completer = _completerMap[key] else { return }
        completer.resume(throwing: error)
    }

    /// Fails the waits on every completer with `error`. With `rejectingNew`, every completer fails with it for good: those
    /// already handed out, whose waits may come later, and those made until the next reset.
    func reset(throwing error: Error? = nil, rejectingNew: Bool = false) {
        let rejection = rejectingNew ? error ?? LiveKitError(.cancelled) : nil
        // Reset call completers...
        for (_, value) in _completerMap {
            if let rejection {
                value.resume(with: .failure(rejection))
            } else {
                value.reset(throwing: error)
            }
        }
        // Clear all completers...
        _completerMap.removeAll()
        _rejection = rejection
    }
}

/// Waiters are always resumed outside `_lock`: the runtime resumes a continuation under the task's
/// status-record lock, and a cancellation handler runs under that same lock while taking `_lock`.
final class AsyncCompleter<T: Sendable>: @unchecked Sendable, Loggable {
    //
    struct WaitEntry {
        let continuation: CheckedContinuation<T, Error>
        let timeoutBlock: DispatchWorkItem

        func cancel(throwing error: LiveKitError? = nil) {
            continuation.resume(throwing: error ?? LiveKitError(.cancelled))
            timeoutBlock.cancel()
        }

        func timeout() {
            continuation.resume(throwing: LiveKitError(.timedOut))
            timeoutBlock.cancel()
        }

        func resume(with result: Result<T, Error>) {
            continuation.resume(with: result)
            timeoutBlock.cancel()
        }
    }

    let label: String

    private let _timerQueue = DispatchQueue(label: "LiveKitSDK.AsyncCompleter", qos: .utility)

    // Internal states
    private var _defaultTimeout: DispatchTimeInterval
    private var _entries: [UUID: WaitEntry] = [:]
    private var _result: Result<T, Error>?

    private let _lock: some Lock = createLock()

    var waiterCount: Int {
        _lock.sync { _entries.count }
    }

    init(label: String, defaultTimeout: TimeInterval) {
        self.label = label
        _defaultTimeout = defaultTimeout.toDispatchTimeInterval
    }

    deinit {
        reset()
    }

    func set(defaultTimeout: TimeInterval) {
        _lock.sync {
            _defaultTimeout = defaultTimeout.toDispatchTimeInterval
        }
    }

    func reset(throwing error: Error? = nil) {
        let entries = _lock.sync {
            let entries = Array(_entries.values)
            _entries.removeAll()
            _result = nil
            return entries
        }
        for entry in entries {
            entry.cancel(throwing: LiveKitError.from(error: error))
        }
    }

    /// Clears a cached result so future `wait()` calls block again, without cancelling in-flight
    /// waiters — they keep waiting for the next `resume`.
    func rearm() {
        _lock.sync {
            _result = nil
        }
    }

    func resume(with result: Result<T, Error>) {
        let entries = _lock.sync {
            if let _result {
                log("\(label) already resolved \(_entries) with \(_result)", .debug)
            }

            let entries = Array(_entries.values)
            _entries.removeAll()
            _result = result
            return entries
        }
        for entry in entries {
            entry.resume(with: result)
        }
    }

    func resume(returning value: T) {
        resume(with: .success(value))
    }

    func resume(throwing error: Error) {
        // Only the kind: an error's text can carry a participant identity.
        let kind = (error as? LiveKitError).map { "\($0.type)" } ?? "\(type(of: error))"
        // An RPC error's message and payload come from the peer's app; its caller receives them in
        // the thrown error, so the logger gets the code only.
        let detail = (error as? RpcError).map { "RpcError(code: \($0.code))" } ?? "\(error)"
        log("completer failed: label=\(label) error=\(detail)", .error, exported: "completer failed: error=\(kind)", toTelemetry: !error.isExpectedLogEnd)
        resume(with: .failure(error))
    }

    func wait(timeout: TimeInterval? = nil) async throws -> T {
        // Read value
        if let result = _lock.sync({ _result }) {
            // Already resolved...
            if case let .success(value) = result {
                // resume(returning:) already called
                return value
            } else if case let .failure(error) = result {
                // resume(throwing:) already called
                log("\(label) throwing existing error")
                throw error
            }
        }

        // Create ids for continuation & timeoutBlock
        let entryId = UUID()

        // Create a cancel-aware timed continuation
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Create time-out block
                let timeoutBlock = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    log("\(label) id: \(entryId) timed out")
                    _lock.sync { self._entries.removeValue(forKey: entryId) }?.timeout()
                }

                // Two things are decided under the lock that registers the waiter, because both
                // are races against that registration:
                //
                // `_result` — the read above is only a fast path, and a `resume` landing between
                // the two caches its result and finds no waiter to hand it to, stranding this
                // continuation on an already-resolved completer until its timeout.
                //
                // `Task.isCancelled` — `withTaskCancellationHandler` runs `onCancel` immediately
                // for a task that is already cancelled, so it looks for an entry that does not
                // exist yet and never runs again. Checking here closes both orderings: either this
                // sees the cancellation, or `onCancel` runs after registration and finds the entry.
                //
                // Both outcomes are carried out of the lock and resumed after it. Resuming takes
                // the task's status-record lock, and cancellation takes that lock before running
                // `onCancel`, which takes `_lock` — resuming under `_lock` is the inversion that
                // deadlocked this type on CI. Every other resume here settles outside the lock; so
                // does this.
                let settled: Result<T, Error>? = _lock.sync {
                    if let _result { return _result }
                    if Task.isCancelled { return .failure(LiveKitError(.cancelled)) }

                    // Schedule time-out block
                    let computedTimeout = (timeout?.toDispatchTimeInterval ?? _defaultTimeout)
                    _timerQueue.asyncAfter(deadline: .now() + computedTimeout, execute: timeoutBlock)
                    // Store entry
                    _entries[entryId] = WaitEntry(continuation: continuation, timeoutBlock: timeoutBlock)

                    log("\(label) id: \(entryId) waiting for \(computedTimeout)")
                    return nil
                }
                // No entry was stored and the timer was never scheduled on this path, so nothing
                // else can reach this continuation.
                if let settled { continuation.resume(with: settled) }
            }
        } onCancel: {
            // Cancel only this completer when Task gets cancelled
            _lock.sync { _entries.removeValue(forKey: entryId) }?.cancel()
        }
    }
}
