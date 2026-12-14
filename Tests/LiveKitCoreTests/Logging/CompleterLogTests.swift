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
@testable import LiveKit
import Testing

#if os(macOS) // exit tests run only there
/// A process of its own: the SDK keeps the first logger it uses.
struct CompleterLogTests {
    /// A peer's RPC error reaches the app's logger as its code; an ordinary SDK error keeps its text,
    /// built only when the logger reads the line.
    @Test func aFailedRpcCompleterLogsOnlyTheCode() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            final class Lines: Logger, @unchecked Sendable {
                let lines = StateSync<[String]>([])
                let evaluates = StateSync(true)
                // swiftlint:disable:next function_parameter_count
                func log(_ message: @autoclosure () -> CustomStringConvertible, _ level: LogLevel, source _: @autoclosure () -> String?,
                         file _: StaticString, type _: Any.Type, function _: StaticString, line _: UInt, metaData _: ScopedMetadataContainer)
                {
                    guard evaluates.copy() else { return } // a logger that drops the line unread
                    let text = message().description
                    if text.hasPrefix("completer failed") { lines.mutate { $0.append("\(level) \(text)") } }
                }
            }
            let logger = Lines()
            LiveKitSDK.setLogger(logger)
            LiveKitSDK.disableTelemetry()
            AsyncCompleter<String>(label: "rpc-1", defaultTimeout: 1)
                .resume(throwing: RpcError(code: 1500, message: "peer-message-canary", data: "peer-payload-canary"))
            AsyncCompleter<String>(label: "signal", defaultTimeout: 1)
                .resume(throwing: LiveKitError(.network, message: "sdk-detail"))
            // An ordinary error's text is built only if the logger reads the line.
            final class DescribedError: Error, CustomStringConvertible, @unchecked Sendable {
                let described = StateSync(0)
                var description: String { described.mutate { $0 += 1 }; return "described" }
            }
            let unread = DescribedError()
            logger.evaluates.mutate { $0 = false }
            AsyncCompleter<String>(label: "unread", defaultTimeout: 1).resume(throwing: unread)
            FileHandle.standardError.write(Data("probe described=\(unread.described.copy())\n".utf8))
            FileHandle.standardError.write(Data(logger.lines.copy().map { "probe \($0)\n" }.joined().utf8))
        }
        let output = result.flatMap { String(bytes: $0.standardErrorContent, encoding: .utf8) } ?? ""
        let probes = output.split(separator: "\n").filter { $0.hasPrefix("probe") }
        #expect(probes.count == 3, "\(probes)")
        #expect(probes.first == "probe described=0")
        #expect(probes.dropFirst().first == "probe Error completer failed: label=rpc-1 error=RpcError(code: 1500)")
        #expect(probes.last?.hasPrefix("probe Error completer failed: label=signal error=") == true && probes.last?.contains("sdk-detail") == true)
        #expect(!output.contains("canary"))
    }
}
#endif
