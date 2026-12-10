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

internal import LiveKitFFI
import Foundation

// MARK: - RegionManager

actor RegionManager: Loggable {
    struct State {
        var lastRequested: Date?
        var all: [RegionInfo] = []
        var remaining: [RegionInfo] = []
    }

    static let cacheInterval: TimeInterval = 30

    nonisolated let providedUrl: URL
    /// The owning Room's scope: a failed settings fetch outside its connect span still lands in its trace.
    private nonisolated let scope: WeakScope
    private var state = State()
    private var settingsFetchTask: Task<[RegionInfo], Error>?
    private var settingsFetchTaskId: UUID?

    init(providedUrl: URL, scope: TelemetryScope? = nil) {
        self.providedUrl = providedUrl
        self.scope = WeakScope(scope: scope)
    }

    func cancel() {
        settingsFetchTask?.cancel()
        settingsFetchTask = nil
        settingsFetchTaskId = nil
    }

    func resetAttempts(onlyIfExhausted: Bool = false) {
        if onlyIfExhausted {
            guard state.remaining.isEmpty else { return }
        }
        guard !state.all.isEmpty else { return }
        state.remaining = state.all
    }

    func resetAll() {
        state = State()
    }

    func markFailed(region: RegionInfo) {
        state.remaining.removeAll { $0 == region }
    }

    func shouldRequestSettings() -> Bool {
        guard providedUrl.isCloud else { return false }
        guard let lastRequested = state.lastRequested else { return true }
        return Date().timeIntervalSince(lastRequested) > Self.cacheInterval
    }

    func prepareSettingsFetch(token: String) {
        guard shouldRequestSettings() else { return }
        _ = startSettingsFetchIfNeeded(token: token)
    }

    /// The best region still worth trying, or `nil` once every region has been marked failed.
    ///
    /// Exhaustion is a `nil` result rather than a thrown error so callers can tell it apart from a
    /// failure to fetch or parse the region settings, which still throws `.regionManager`. The
    /// failover loop needs that distinction: on exhaustion it is holding the connection error that
    /// drove it there, and that error — a 403 the server explained — is what the caller needs, not
    /// "No more remaining regions."
    func resolveBest(token: String) async throws -> RegionInfo? {
        try await requestSettingsIfNeeded(token: token)
        guard let selected = state.remaining.first else {
            log("[Region] No remaining regions to try", .debug)
            return nil
        }

        log("[Region] Resolved region: \(String(describing: selected))", .debug)
        return selected
    }

    func updateFromServerReportedRegions(_ regions: Livekit_RegionSettings) {
        guard providedUrl.isCloud else { return }

        let allRegions = regions.regions.compactMap { $0.toLKType() }
        logRejectedRegions(received: regions.regions.count, accepted: allRegions.count)
        guard !allRegions.isEmpty else { return }

        // Keep previously failed regions excluded when updating the list.
        let allIds = Set(state.all.map(\.regionId))
        let remainingIds = Set(state.remaining.map(\.regionId))
        let failedRegionIds = allIds.subtracting(remainingIds)

        let remainingRegions = allRegions.filter { !failedRegionIds.contains($0.regionId) }
        log("[Region] Updating regions from server-reported settings (\(allRegions.count)), remaining: \(remainingRegions.count)", .info)

        state.all = allRegions
        state.remaining = remainingRegions
        state.lastRequested = Date()
    }

    /// Reports regions dropped by ``RegionInfo``'s trust check, so a discovery response the SDK
    /// refuses to use is visible rather than silently shortening the list.
    private nonisolated func logRejectedRegions(received: Int, accepted: Int) {
        let rejected = received - accepted
        guard rejected > 0 else { return }
        log("[Region] Ignoring \(rejected) of \(received) regions: not an encrypted LiveKit Cloud URL", .warning)
    }

    // MARK: - Testing

    func snapshot() -> State { state }

    func setStateForTesting(_ state: State) {
        self.state = state
    }

    // MARK: - Private

    private func startSettingsFetchIfNeeded(token: String) -> Task<[RegionInfo], Error> {
        if let task = settingsFetchTask { return task }

        let taskId = UUID()
        settingsFetchTaskId = taskId

        let task = Task { [providedUrl, token, taskId] in
            defer { clearSettingsFetchTask(matching: taskId) }
            do {
                let data = try await Self.fetchRegionSettings(providedUrl: providedUrl, token: token)
                let parsed = try Self.parseRegionSettings(data: data)
                // A partly refused response still yields regions, so report the drop here as
                // well as on the server-reported path — otherwise the list just gets shorter.
                logRejectedRegions(received: parsed.received, accepted: parsed.regions.count)
                try Task.checkCancellation()
                applyFetchedRegions(parsed.regions)
                return parsed.regions
            } catch {
                // The error can name the settings host and quote its response body: telemetry gets its category.
                log("[Region] Failed to fetch region settings: \(error)", .error,
                    exported: "[Region] Failed to fetch region settings: \(error.logCategory)", toTelemetry: !Task.isCancelled && !error.isExpectedLogEnd)
                throw error
            }
        }

        settingsFetchTask = task
        return task
    }

    private func requestSettingsIfNeeded(token: String) async throws {
        guard providedUrl.isCloud else {
            throw LiveKitError(.onlyForCloud)
        }

        guard shouldRequestSettings() else { return }
        let task = startSettingsFetchIfNeeded(token: token)
        _ = try await task.value
    }

    private func applyFetchedRegions(_ allRegions: [RegionInfo]) {
        log("[Region] all regions: \(String(describing: allRegions))", .debug)

        // Failed regions stay excluded across a refresh, matching
        // ``updateFromServerReportedRegions``. Resetting `remaining` to every region here would
        // refill the list from inside the failover loop: once per-region failure takes longer than
        // `cacheInterval`, the refresh puts regions back faster than `markFailed` removes them and
        // the loop never exhausts. `resetAttempts()` is what deliberately clears the failed set,
        // at the start of a new connect.
        let failedRegionIds = Set(state.all.map(\.regionId))
            .subtracting(state.remaining.map(\.regionId))

        state.all = allRegions
        state.remaining = allRegions.filter { !failedRegionIds.contains($0.regionId) }
        state.lastRequested = Date()
    }

    private func clearSettingsFetchTask(matching taskId: UUID) {
        guard settingsFetchTaskId == taskId else { return }
        settingsFetchTaskId = nil
        settingsFetchTask = nil
    }

    // MARK: - Static helpers (non-isolated)

    private nonisolated static func fetchRegionSettings(providedUrl: URL, token: String) async throws -> Data {
        var request = URLRequest(url: providedUrl.regionSettingsUrl(),
                                 cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.addValue("Bearer \(token)", forHTTPHeaderField: "authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw LiveKitError(.regionManager, message: "Failed to fetch region settings")
        }

        let statusCode = httpResponse.statusCode
        guard (200 ..< 300).contains(statusCode) else {
            let details = "HTTP \(statusCode): \(HTTP.describeErrorBody(data))"

            if (400 ..< 500).contains(statusCode) {
                throw LiveKitError(.validation, message: "Region settings error: \(details)")
            }

            throw LiveKitError(.regionManager, message: "Failed to fetch region settings: \(details)")
        }

        return data
    }

    /// Cloud region settings arrive as JSON over HTTPS; the nanopb-backed
    /// protocol layer has no JSON codec, so this endpoint is decoded with a
    /// Codable mirror of `livekit.RegionSettings`.
    private struct RegionSettingsJSON: Decodable {
        struct Region: Decodable {
            var region: String?
            var url: String?
            // proto3 JSON serializes int64 as a string; accept both.
            var distance: FlexibleInt64?
        }

        struct FlexibleInt64: Decodable {
            var value: Int64
            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let number = try? container.decode(Int64.self) {
                    value = number
                } else {
                    value = try Int64(container.decode(String.self)) ?? 0
                }
            }
        }

        var regions: [Region]?
    }

    /// The regions a response yielded, alongside how many entries it carried.
    ///
    /// The counts let the caller report entries dropped by ``RegionInfo``'s trust check; the
    /// parse itself is `nonisolated static` and so cannot reach the actor's logger.
    private struct ParsedRegions {
        let regions: [RegionInfo]
        let received: Int
    }

    private nonisolated static func parseRegionSettings(data: Data) throws -> ParsedRegions {
        do {
            let json = try JSONDecoder().decode(RegionSettingsJSON.self, from: data)
            let received = (json.regions ?? []).count
            let allRegions = (json.regions ?? []).compactMap { region in
                Livekit_RegionInfo.with {
                    $0.region = region.region ?? ""
                    $0.url = region.url ?? ""
                    $0.distance = region.distance?.value ?? 0
                }.toLKType()
            }
            guard !allRegions.isEmpty else {
                // Distinguishes "the server sent nothing" from "every entry was refused", so a
                // tampered or misconfigured response does not read as an empty region list.
                let reason = received > 0
                    ? "Fetched region data had no usable entries: all \(received) were refused as not an encrypted LiveKit Cloud URL."
                    : "Fetched region data is empty."
                throw LiveKitError(.regionManager, message: reason)
            }
            return ParsedRegions(regions: allRegions, received: received)
        } catch {
            throw LiveKitError(.regionManager, message: "Failed to parse region settings with error: \(error)")
        }
    }
}

extension RegionManager: TelemetryScoped {
    nonisolated var telemetryScope: TelemetryScope? { scope.scope }
}
