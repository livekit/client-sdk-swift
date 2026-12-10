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

import AVFAudio
import Foundation
@testable import LiveKit
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

#if os(macOS) // exit tests run only there
/// A failed write of the audio mix whose error names the file: the app's logger keeps the error,
/// the export gets only its type and code. One process of its own: the SDK keeps the first logger
/// it logs with, and the write failure is injected process-wide.
@Suite(.serialized, .tags(.e2e), TestLimits.e2e)
struct TelemetryRecorderPrivacyTests {
    @Test(.enabled(if: TelemetryTests.collectorAvailable, "no LK_TELEMETRY_ENDPOINT and no collector on 127.0.0.1:4319"))
    func aFailedMixWriteExportsOnlyItsCategory() async {
        // The child reports through its standard error, which a failed exit condition would discard.
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            do {
                try await RecorderWriteProbe.run()
                FileHandle.standardError.write(Data("probe passed\n".utf8))
            } catch {
                FileHandle.standardError.write(Data("probe failed: \(error)\n".utf8))
            }
        }
        let output = result.flatMap { String(bytes: $0.standardErrorContent, encoding: .utf8) } ?? ""
        #expect(output.contains("probe passed"), "\(output.split(separator: "\n").filter { $0.contains("probe") }.joined(separator: "\n"))")
    }
}

private enum RecorderWriteProbe {
    struct Failure: Error, CustomStringConvertible { let description: String }

    final class Lines: Logger, @unchecked Sendable {
        let lines = StateSync<[String]>([])

        // swiftlint:disable:next function_parameter_count
        func log(_ message: @autoclosure () -> CustomStringConvertible, _: LogLevel, source _: @autoclosure () -> String?,
                 file _: StaticString, type: Any.Type, function _: StaticString, line _: UInt, metaData _: ScopedMetadataContainer)
        {
            guard type == AudioMixRecorder.self else { return }
            let line = message().description
            lines.mutate { $0.append(line) }
        }
    }

    static func run() async throws {
        let logger = Lines()
        LiveKitSDK.setLogger(logger)
        setenv("LK_TELEMETRY_ENDPOINT", TelemetryTests.fileCollector, 1)
        Telemetry.configure()
        let start = UInt64(Date().timeIntervalSince1970 * 1e9)
        let offset = (try? FileManager.default.attributesOfItem(atPath: TelemetryTests.collectorOutput.path)[.size] as? NSNumber)?.uint64Value ?? 0

        // Every write fails as a full disk would, with the file's path in the error: synthetic, so no disk fills.
        let canary = "lkfile\(UUID().uuidString.prefix(8))"
        let writeError = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                                 userInfo: [NSFilePathErrorKey: "/private/tmp/\(canary).wav"])
        let write = NSSelectorFromString("writeFromBuffer:error:")
        guard let method = class_getInstanceMethod(AVAudioFile.self, write) else { throw Failure(description: "no AVAudioFile write") }
        let failing: @convention(block) (AVAudioFile, AVAudioPCMBuffer, NSErrorPointer) -> ObjCBool = { _, _, error in
            error?.pointee = writeError
            return false
        }
        method_setImplementation(method, imp_implementationWithBlock(failing))

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        let recorder = try AudioMixRecorder(filePath: file, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        ])
        try recorder.start() // manual rendering: no audio device
        for _ in 0 ..< 50 where !logger.lines.copy().contains(where: { $0.contains(canary) }) {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        recorder.stop()

        guard logger.lines.copy().contains(where: { $0.contains(canary) }) else {
            throw Failure(description: "the app's logger never got the write error: \(logger.lines.copy().suffix(5))")
        }
        let otlp = try await TelemetryTests.flushedRecords(since: start) { otlp in
            otlp.logs.contains { $0.attributes["lk.log.logger"] == "AudioMixRecorder" && $0.body?.contains("error_type=NSError code=512") == true }
        }
        // The write failures, not a summary of their repeats, which is fixed text.
        let exported = otlp.logs.filter { $0.attributes["lk.log.logger"] == "AudioMixRecorder" && $0.body?.localizedCaseInsensitiveContains("failed to write") == true }
        guard !exported.isEmpty, exported.allSatisfy({ $0.severity == 17 && $0.body?.hasSuffix("error_type=NSError code=512") == true }) else {
            throw Failure(description: "the export did not get the write error's category: \(exported.map(\.body))")
        }
        let handle = try FileHandle(forReadingFrom: TelemetryTests.collectorOutput)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        let raw = try String(bytes: handle.readToEnd() ?? Data(), encoding: .utf8) ?? ""
        guard !raw.contains(canary) else { throw Failure(description: "the file name reached the export") }
    }
}
#endif
