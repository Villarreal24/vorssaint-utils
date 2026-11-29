// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import SQLite3

/// Reads Antigravity IDE's locally synced user-status protobuf from `state.vscdb`
/// strictly read-only, extracting only the active plan tier and per-model quota
/// windows without touching credentials, OAuth tokens, or personal identity fields.
enum AgentAntigravityQuota {
    /// Readings older than this may have missed activity from `agy` CLI or other
    /// sessions and are presented as stale.
    static let freshness: TimeInterval = 30 * 60
    static let passiveActivityGrace: TimeInterval = 10 * 60
    static let cliVisibleFreshness: TimeInterval = 60
    static let cliBackgroundFreshness: TimeInterval = 5 * 60
    static let cliRetryAfter: TimeInterval = 5 * 60
    static let cliSettledRetry: TimeInterval = 30 * 60
    static let cliTimeout: TimeInterval = 15
    static let databaseKey = "antigravityUnifiedStateSync.userStatus"
    private static let sentinelKey = "userStatusSentinelKey"
    private static let maximumHistoryBytes = 8 << 20

    struct ModelQuota: Equatable {
        let model: String
        let usedPercent: Double
        let resetsAt: Date
    }

    struct Reading: Equatable {
        let observedAt: Date
        let plan: AgentPlan?
        let models: [ModelQuota]
    }

    static func candidateDatabaseURLs(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [
            home.appending(path: "Library/Application Support/Antigravity IDE/User/globalStorage/state.vscdb", directoryHint: .notDirectory),
            home.appending(path: "Library/Application Support/Antigravity/User/globalStorage/state.vscdb", directoryHint: .notDirectory)
        ]
    }

    static func databaseURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        candidateDatabaseURLs(home: home)
            .compactMap { url -> (url: URL, modified: Date)? in
                guard let modified = modified(at: url) else { return nil }
                return (url, modified)
            }
            .max { $0.modified < $1.modified }?
            .url
    }

    static func modified(at url: URL) -> Date? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        let dbDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let walURL = URL(fileURLWithPath: url.path + "-wal")
        let walDate = (try? walURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        switch (dbDate, walDate) {
        case (.some(let a), .some(let b)): return max(a, b)
        case (.some(let a), .none): return a
        case (.none, .some(let b)): return b
        case (.none, .none): return nil
        }
    }

    static func read(from url: URL, observedAt: Date? = nil) -> Reading? {
        guard let rawValue = readUserStatusValue(at: url),
              let timestamp = observedAt ?? modified(at: url) else { return nil }
        return parse(base64Value: rawValue, observedAt: timestamp)
    }

    static func parse(base64Value: String, observedAt: Date) -> Reading? {
        guard let envelopeData = Data(base64Encoded: base64Value, options: .ignoreUnknownCharacters) else { return nil }
        var innerBase64: String?
        let envelopeOK = scanWire(envelopeData) { field, value in
            guard field == 1, case .bytes(let entryData) = value else { return }
            var key: String?
            var innerContainer: Data?
            _ = scanWire(entryData) { subField, subValue in
                if subField == 1, case .bytes(let data) = subValue {
                    key = String(data: data, encoding: .utf8)
                } else if subField == 2, case .bytes(let data) = subValue {
                    innerContainer = data
                }
            }
            guard key == sentinelKey, let innerContainer else { return }
            _ = scanWire(innerContainer) { subField, subValue in
                if subField == 1, case .bytes(let data) = subValue {
                    innerBase64 = String(data: data, encoding: .utf8)
                }
            }
        }
        guard envelopeOK, let innerBase64,
              let userStatusData = Data(base64Encoded: innerBase64, options: .ignoreUnknownCharacters) else { return nil }

        var plan: AgentPlan?
        var models: [ModelQuota] = []
        let statusOK = scanWire(userStatusData) { field, value in
            switch field {
            case 33:
                guard case .bytes(let container) = value else { return }
                _ = scanWire(container) { subField, subValue in
                    guard subField == 1, case .bytes(let modelBytes) = subValue,
                          let quota = parseModelQuota(modelBytes) else { return }
                    models.append(quota)
                }
            case 36:
                guard case .bytes(let tierBytes) = value else { return }
                plan = parsePlan(tierBytes)
            default:
                // Deliberately ignore personal identity, email, URLs, and auth fields.
                break
            }
        }
        guard statusOK, (plan != nil || !models.isEmpty) else { return nil }
        return Reading(observedAt: observedAt, plan: plan, models: models)
    }

    /// Collapses identical model pools into one clean plan-wide window, or keeps
    /// distinct family/duration pools when models diverge.
    static func limits(from reading: Reading, now: Date) -> AgentLimits? {
        guard reading.observedAt <= now.addingTimeInterval(300),
              now.timeIntervalSince(reading.observedAt) < 7 * 86_400 else { return nil }
        let active = reading.models.filter { $0.resetsAt > now }
        guard !active.isEmpty else { return nil }

        let classified = active.map { entry -> (model: ModelQuota, kind: AgentLimitWindow.Kind, minutes: Int, family: String?) in
            let span = entry.resetsAt.timeIntervalSince(reading.observedAt)
            let kind: AgentLimitWindow.Kind = span <= 12 * 3_600 ? .session : .weekly
            let minutes = kind == .session ? 300 : 10_080
            return (entry, kind, minutes, modelFamily(entry.model))
        }

        if let first = classified.first,
           classified.allSatisfy({
               $0.kind == first.kind
                   && abs($0.model.usedPercent - first.model.usedPercent) <= 0.5
                   && abs($0.model.resetsAt.timeIntervalSince(first.model.resetsAt)) <= 60
           }) {
            let maxUsed = classified.map(\.model.usedPercent).max() ?? first.model.usedPercent
            let earliestReset = classified.map(\.model.resetsAt).min() ?? first.model.resetsAt
            let window = AgentLimitWindow(id: "antigravity.\(first.kind.rawValue)", kind: first.kind,
                                          minutes: first.minutes, scope: nil, usedPercent: maxUsed,
                                          resetsAt: earliestReset)
            return AgentLimits(provider: .antigravity, windows: [window], observedAt: reading.observedAt,
                               source: .antigravityApp)
        }

        struct PoolKey: Hashable {
            let familyKey: String
            let familyLabel: String?
            let kind: AgentLimitWindow.Kind
            let minutes: Int
        }

        var grouped: [PoolKey: ModelQuota] = [:]
        for item in classified {
            let key = PoolKey(familyKey: (item.family ?? "other").lowercased(), familyLabel: item.family,
                              kind: item.kind, minutes: item.minutes)
            if let existing = grouped[key] {
                if item.model.usedPercent > existing.usedPercent
                    || (item.model.usedPercent == existing.usedPercent && item.model.resetsAt < existing.resetsAt) {
                    grouped[key] = item.model
                }
            } else {
                grouped[key] = item.model
            }
        }

        let windows = grouped.map { key, quota in
            AgentLimitWindow(id: "antigravity.\(key.familyKey).\(key.kind.rawValue)", kind: key.kind,
                             minutes: key.minutes, scope: key.familyLabel, usedPercent: quota.usedPercent,
                             resetsAt: quota.resetsAt)
        }.sorted { lhs, rhs in
            if lhs.kind != rhs.kind {
                return lhs.kind == .session
            }
            if lhs.usedPercent != rhs.usedPercent {
                return lhs.usedPercent > rhs.usedPercent
            }
            return lhs.id < rhs.id
        }

        guard !windows.isEmpty else { return nil }
        return AgentLimits(provider: .antigravity, windows: windows, observedAt: reading.observedAt,
                           source: .antigravityApp)
    }

    // MARK: - CodexBar Local History & Live CLI

    static func codexBarHistoryURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appending(path: "Library/Application Support/com.steipete.codexbar/history/antigravity.json",
                       directoryHint: .notDirectory)
    }

    static func codexBarCLIExecutable(apps: [URL] = [],
                                      home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                      searchPath: String? = ProcessInfo.processInfo.environment["PATH"]) -> URL? {
        var candidates: [URL] = [
            URL(fileURLWithPath: "/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI"),
            home.appending(path: "Applications/CodexBar.app/Contents/Helpers/CodexBarCLI", directoryHint: .notDirectory)
        ]
        for app in apps {
            candidates.append(app.appending(path: "Contents/Helpers/CodexBarCLI", directoryHint: .notDirectory))
        }
        let folders = ["/opt/homebrew/bin", "/usr/local/bin", home.appending(path: ".local/bin").path]
            + (searchPath ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        candidates += folders.map { URL(fileURLWithPath: $0, isDirectory: true).appending(path: "codexbar") }
        return candidates.first { url in
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory)
                && !directory.boolValue
                && FileManager.default.isExecutableFile(atPath: url.path)
        }
    }

    static func cliInterval(failed: Bool, repeated: Int, pageVisible: Bool) -> TimeInterval {
        guard failed else { return pageVisible ? cliVisibleFreshness : cliBackgroundFreshness }
        return min(cliSettledRetry, cliRetryAfter * Double(1 << min(3, max(0, repeated - 1))))
    }

    static func isStale(_ limits: AgentLimits, lastActivity: Date?, now: Date) -> Bool {
        let age = now.timeIntervalSince(limits.observedAt)
        if age >= freshness { return true }
        if limits.source == .antigravityApp, let lastActivity,
           lastActivity.timeIntervalSince(limits.observedAt) > passiveActivityGrace {
            return true
        }
        return false
    }

    static func bestLimits(account: AgentLimits?, history: AgentLimits?, ide: AgentLimits?, now: Date) -> AgentLimits? {
        let validAccount = currentLimits(account, now: now)
        if let validAccount, now.timeIntervalSince(validAccount.observedAt) < freshness {
            return validAccount
        }
        return [validAccount, currentLimits(history, now: now), currentLimits(ide, now: now)]
            .compactMap { $0 }
            .max { $0.observedAt < $1.observedAt }
    }

    static func parseCodexBarHistory(_ data: Data, now: Date) -> AgentLimits? {
        guard data.count <= maximumHistoryBytes,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (json["version"] as? NSNumber)?.intValue == 1 else { return nil }
        let accounts = json["accounts"] as? [String: Any] ?? [:]
        let preferredKey = json["preferredAccountKey"] as? String

        var candidateLists: [[[String: Any]]] = []
        if let preferredKey, let list = accounts[preferredKey] as? [[String: Any]] {
            candidateLists.append(list)
        } else {
            for value in accounts.values {
                if let list = value as? [[String: Any]] { candidateLists.append(list) }
            }
        }
        if candidateLists.isEmpty, let unscoped = json["unscoped"] as? [[String: Any]] {
            candidateLists.append(unscoped)
        }

        var best: AgentLimits?
        for list in candidateLists {
            guard let parsed = parseCodexBarHistoryWindows(list, now: now) else { continue }
            if best == nil || parsed.observedAt > best!.observedAt { best = parsed }
        }
        return best
    }

    static func parseCodexBarCLI(_ data: Data, now: Date) -> (limits: AgentLimits, plan: AgentPlan?)? {
        guard !data.isEmpty, let jsonObject = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let items: [[String: Any]]
        if let array = jsonObject as? [[String: Any]] {
            items = array
        } else if let dict = jsonObject as? [String: Any] {
            items = [dict]
        } else {
            return nil
        }

        guard let entry = items.first(where: { ($0["provider"] as? String)?.lowercased() == "antigravity" })
                ?? (items.count == 1 ? items.first : nil),
              let usage = entry["usage"] as? [String: Any] else { return nil }

        let observedAt = (usage["updatedAt"] as? String).flatMap(parseISO8601) ?? now
        guard observedAt <= now.addingTimeInterval(300), now.timeIntervalSince(observedAt) < 7 * 86_400 else {
            return nil
        }

        let identity = usage["identity"] as? [String: Any]
        let planName = normalizePlan(tierID: identity?["plan"] as? String ?? usage["loginMethod"] as? String,
                                     displayName: identity?["plan"] as? String)
        let plan = planName.map { AgentPlan(name: $0, monthlyPrice: nil) }

        var candidates: [CLICandidate] = []
        if let extra = usage["extraRateWindows"] as? [[String: Any]] {
            for item in extra {
                guard let window = item["window"] as? [String: Any],
                      let parsed = parseCodexBarWindow(window, title: item["title"] as? String, now: now) else { continue }
                candidates.append(CLICandidate(kind: parsed.kind, minutes: parsed.minutes,
                                               usedPercent: parsed.usedPercent, resetsAt: parsed.resetsAt,
                                               family: (item["title"] as? String).flatMap(modelFamily)))
            }
        }
        if candidates.isEmpty {
            let labels = entry["rateWindowLabels"] as? [String: Any]
            for (slot, defaultMinutes, labelKey) in [("primary", 300, "primary"), ("secondary", 10_080, "secondary")] {
                if let window = usage[slot] as? [String: Any],
                   let parsed = parseCodexBarWindow(window, title: nil, defaultMinutes: defaultMinutes, now: now) {
                    let label = labels?[labelKey] as? String
                    candidates.append(CLICandidate(kind: parsed.kind, minutes: parsed.minutes,
                                                   usedPercent: parsed.usedPercent, resetsAt: parsed.resetsAt,
                                                   family: label.flatMap(modelFamily)))
                }
            }
        }
        guard !candidates.isEmpty else { return nil }

        var windows: [AgentLimitWindow] = []
        for kind in [AgentLimitWindow.Kind.session, .weekly, .other] {
            let matching = candidates.filter { $0.kind == kind }
            guard !matching.isEmpty else { continue }
            let activeNonZero = matching.filter { $0.usedPercent > 0 || $0.resetsAt != nil }
            let pool = activeNonZero.isEmpty ? matching : activeNonZero
            let activeFamilies = Set(pool.filter { $0.usedPercent > 0 }.compactMap(\.family))
            if activeFamilies.count > 1 {
                for family in activeFamilies.sorted() {
                    let familyCandidates = pool.filter { $0.family == family }
                    if let chosen = pickBestCodexBarCandidate(familyCandidates, kind: kind, scope: family) {
                        windows.append(chosen)
                    }
                }
            } else if let chosen = pickBestCodexBarCandidate(pool, kind: kind, scope: nil) {
                windows.append(chosen)
            }
        }

        guard !windows.isEmpty else { return nil }
        return (AgentLimits(provider: .antigravity, windows: windows, observedAt: observedAt, source: .account), plan)
    }

    static func fetchCodexBarCLI(executable: URL, timeout: TimeInterval = cliTimeout) -> Data? {
        let process = Process()
        let stdout = Pipe()
        process.executableURL = executable
        process.arguments = ["usage", "--provider", "antigravity", "--format", "json", "--no-color"]
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }

        var output = Data()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            output = stdout.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 1)
            _ = readGroup.wait(timeout: .now() + 1)
            return nil
        }
        _ = readGroup.wait(timeout: .now() + 2)
        guard process.terminationStatus == 0, !output.isEmpty else { return nil }
        return output
    }

    // MARK: - Helpers

    private static func currentLimits(_ limits: AgentLimits?, now: Date) -> AgentLimits? {
        guard var limits, limits.observedAt <= now.addingTimeInterval(300),
              now.timeIntervalSince(limits.observedAt) < 7 * 86_400 else { return nil }
        limits.windows.removeAll { $0.resetsAt.map { $0 <= now } ?? false }
        return limits.windows.isEmpty ? nil : limits
    }

    private static func parseCodexBarHistoryWindows(_ list: [[String: Any]], now: Date) -> AgentLimits? {
        var byKind: [AgentLimitWindow.Kind: (window: AgentLimitWindow, capturedAt: Date)] = [:]
        for item in list {
            let name = (item["name"] as? String)?.lowercased() ?? ""
            let windowMinutes = (item["windowMinutes"] as? NSNumber)?.intValue ?? 0
            guard let entries = item["entries"] as? [[String: Any]], let latest = entries.last,
                  let capturedStr = latest["capturedAt"] as? String, let capturedAt = parseISO8601(capturedStr),
                  capturedAt <= now.addingTimeInterval(300), now.timeIntervalSince(capturedAt) < 7 * 86_400,
                  let rawUsed = (latest["usedPercent"] as? NSNumber)?.doubleValue, rawUsed.isFinite else { continue }
            let resetsAt = (latest["resetsAt"] as? String).flatMap(parseISO8601).flatMap {
                $0.timeIntervalSince1970 > 86_400 ? $0 : nil
            }
            if let resetsAt, resetsAt <= now { continue }

            let kind: AgentLimitWindow.Kind
            let minutes: Int
            if name == "session" || (windowMinutes > 0 && windowMinutes <= 720) {
                kind = .session
                minutes = windowMinutes > 0 ? windowMinutes : 300
            } else if name == "weekly" || windowMinutes > 720 {
                kind = .weekly
                minutes = windowMinutes > 0 ? windowMinutes : 10_080
            } else {
                continue
            }

            let usedPercent = min(100, max(0, rawUsed))
            let window = AgentLimitWindow(id: "antigravity.\(kind.rawValue)", kind: kind, minutes: minutes,
                                          scope: nil, usedPercent: usedPercent, resetsAt: resetsAt)
            if let existing = byKind[kind] {
                if usedPercent > existing.window.usedPercent
                    || (usedPercent == existing.window.usedPercent && capturedAt > existing.capturedAt) {
                    byKind[kind] = (window, capturedAt)
                }
            } else {
                byKind[kind] = (window, capturedAt)
            }
        }
        guard !byKind.isEmpty else { return nil }
        let ordered = [AgentLimitWindow.Kind.session, .weekly, .other].compactMap { byKind[$0] }
        let observedAt = ordered.map(\.capturedAt).max() ?? now
        return AgentLimits(provider: .antigravity, windows: ordered.map(\.window), observedAt: observedAt,
                           source: .antigravityApp)
    }

    private static func parseCodexBarWindow(_ window: [String: Any], title: String?,
                                            defaultMinutes: Int = 300, now: Date)
        -> (kind: AgentLimitWindow.Kind, minutes: Int, usedPercent: Double, resetsAt: Date?)? {
        guard let rawUsed = (window["usedPercent"] as? NSNumber)?.doubleValue, rawUsed.isFinite else { return nil }
        let resetsAt = (window["resetsAt"] as? String).flatMap(parseISO8601).flatMap {
            $0.timeIntervalSince1970 > 86_400 ? $0 : nil
        }
        if let resetsAt, resetsAt <= now { return nil }
        let rawMinutes = (window["windowMinutes"] as? NSNumber)?.intValue ?? defaultMinutes
        let minutes = rawMinutes > 0 ? rawMinutes : defaultMinutes
        let lowerTitle = title?.lowercased() ?? ""
        let kind: AgentLimitWindow.Kind = (minutes <= 720 || lowerTitle.contains("5-hour")) ? .session : .weekly
        return (kind, minutes, min(100, max(0, rawUsed)), resetsAt)
    }

    private struct CLICandidate {
        let kind: AgentLimitWindow.Kind
        let minutes: Int
        let usedPercent: Double
        let resetsAt: Date?
        let family: String?
    }

    private static func pickBestCodexBarCandidate(_ candidates: [CLICandidate], kind: AgentLimitWindow.Kind,
                                                  scope: String?) -> AgentLimitWindow? {
        guard let best = candidates.max(by: { lhs, rhs in
            if lhs.usedPercent != rhs.usedPercent { return lhs.usedPercent < rhs.usedPercent }
            if (lhs.resetsAt != nil) != (rhs.resetsAt != nil) { return lhs.resetsAt == nil }
            return false
        }) else { return nil }
        let prefix = scope.map { "antigravity.\($0.lowercased())." } ?? "antigravity."
        return AgentLimitWindow(id: prefix + kind.rawValue, kind: kind, minutes: best.minutes,
                                scope: scope, usedPercent: best.usedPercent, resetsAt: best.resetsAt)
    }

    private static func parseISO8601(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        return basic.date(from: value)
    }

    private static func readUserStatusValue(at url: URL) -> String? {
        if let direct = queryUserStatus(path: url.path, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX) {
            return direct
        }
        guard let encoded = url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        return queryUserStatus(path: "file:\(encoded)?mode=ro&immutable=1",
                               flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI)
    }

    private static func queryUserStatus(path: String, flags: Int32) -> String? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)

        var stmt: OpaquePointer?
        let sql = "SELECT value FROM ItemTable WHERE key = ? LIMIT 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, databaseKey, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }

        let type = sqlite3_column_type(stmt, 0)
        if type == SQLITE_TEXT, let cString = sqlite3_column_text(stmt, 0) {
            return String(cString: cString)
        }
        if type == SQLITE_BLOB, let bytes = sqlite3_column_blob(stmt, 0) {
            let count = Int(sqlite3_column_bytes(stmt, 0))
            guard count > 0 else { return nil }
            return String(data: Data(bytes: bytes, count: count), encoding: .utf8)
        }
        return nil
    }

    private static func parsePlan(_ data: Data) -> AgentPlan? {
        var tierID: String?
        var displayName: String?
        let ok = scanWire(data) { field, value in
            guard case .bytes(let bytes) = value, let text = String(data: bytes, encoding: .utf8) else { return }
            if field == 1 { tierID = text }
            else if field == 2 { displayName = text }
        }
        guard ok, let name = normalizePlan(tierID: tierID, displayName: displayName) else { return nil }
        return AgentPlan(name: name, monthlyPrice: nil)
    }

    private static func normalizePlan(tierID: String?, displayName: String?) -> String? {
        let combined = [tierID, displayName].compactMap { $0?.lowercased() }.joined(separator: " ")
        if combined.contains("ultra") { return "Ultra" }
        if combined.contains("pro") { return "Pro" }
        if combined.contains("team") { return "Team" }
        if combined.contains("enterprise") { return "Enterprise" }
        if combined.contains("starter") || combined.contains("free") { return "Starter" }
        guard let raw = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        var cleaned = raw
        for token in ["Antigravity", "Quota"] {
            cleaned = cleaned.replacingOccurrences(of: token, with: "", options: .caseInsensitive)
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func parseModelQuota(_ data: Data) -> ModelQuota? {
        var name: String?
        var quotaBytes: Data?
        let ok = scanWire(data) { field, value in
            guard case .bytes(let bytes) = value else { return }
            if field == 1 { name = String(data: bytes, encoding: .utf8) }
            else if field == 15 { quotaBytes = bytes }
        }
        guard ok, let name, !name.isEmpty, let quotaBytes else { return nil }

        var remaining: Float?
        var resetEpoch: UInt64?
        let quotaOK = scanWire(quotaBytes) { field, value in
            if field == 1, case .fixed32(let bits) = value {
                let decoded = Float(bitPattern: bits)
                if decoded.isFinite { remaining = decoded }
            } else if field == 2, case .bytes(let tsBytes) = value {
                _ = scanWire(tsBytes) { tsField, tsValue in
                    if tsField == 1, case .varint(let seconds) = tsValue {
                        resetEpoch = seconds
                    }
                }
            }
        }
        guard quotaOK, let resetEpoch, resetEpoch > 0 else { return nil }
        // Proto3 omits default 0.0 float values on the wire when quota is exhausted.
        let clampedRemaining = min(1.0, max(0.0, Double(remaining ?? 0.0)))
        let usedPercent = min(100.0, max(0.0, (1.0 - clampedRemaining) * 100.0))
        return ModelQuota(model: name, usedPercent: usedPercent, resetsAt: Date(timeIntervalSince1970: TimeInterval(resetEpoch)))
    }

    private static func modelFamily(_ name: String) -> String? {
        let lower = name.lowercased()
        if lower.contains("gemini") { return "Gemini" }
        if lower.contains("claude") { return "Claude" }
        if lower.contains("gpt") { return "GPT" }
        return nil
    }

    private enum WireValue {
        case varint(UInt64)
        case bytes(Data)
        case fixed32(UInt32)
        case fixed64
    }

    @discardableResult
    private static func scanWire(_ data: Data, handler: (Int, WireValue) -> Void) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return true }
            let count = raw.count
            var index = 0
            func readVarint() -> UInt64? {
                var value: UInt64 = 0
                var shift: UInt64 = 0
                while index < count {
                    let byte = base[index]
                    index += 1
                    guard shift < 64 else { return nil }
                    value |= UInt64(byte & 0x7F) << shift
                    if byte < 0x80 { return value }
                    shift += 7
                }
                return nil
            }

            while index < count {
                guard let key = readVarint() else { return false }
                let field = Int(key >> 3)
                let wire = Int(key & 0x07)
                switch wire {
                case 0:
                    guard let value = readVarint() else { return false }
                    handler(field, .varint(value))
                case 1:
                    guard index + 8 <= count else { return false }
                    index += 8
                    handler(field, .fixed64)
                case 2:
                    guard let length = readVarint(), length <= UInt64(count - index) else { return false }
                    let sub = Data(bytes: base + index, count: Int(length))
                    index += Int(length)
                    handler(field, .bytes(sub))
                case 5:
                    guard index + 4 <= count else { return false }
                    let bits = UInt32(base[index])
                        | (UInt32(base[index + 1]) << 8)
                        | (UInt32(base[index + 2]) << 16)
                        | (UInt32(base[index + 3]) << 24)
                    index += 4
                    handler(field, .fixed32(bits))
                default:
                    return false
                }
            }
            return true
        }
    }
}
