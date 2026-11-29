// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import SQLite3

/// Incremental reading cursor state for one Antigravity conversation database.
struct AgentAntigravityProgress: Equatable {
    var lastStepIdx: Int64 = -1
    var lastGenIdx: Int64 = -1
    var openStepIndices: Set<Int64> = []
    var loadedMeta = false
    var session = ""
    var project = ""
    var parentSession = ""
    var turnStarted: TimeInterval?
    var stepTimestamps: [Int64: TimeInterval] = [:]
    var responseTimestamps: [String: TimeInterval] = [:]
}

/// Reads Antigravity (`agy` CLI, Antigravity IDE, and Antigravity App) usage
/// counters from a conversation SQLite database under `~/.gemini/*/conversations/`.
///
/// Only usage counters, model IDs, timestamps, workspace folder names, parent
/// references, and step turn boundaries leave the database; prompts, replies,
/// and thinking prose are never decoded or retained.
enum AgentAntigravityReader {
    /// When the database or its write-ahead log last changed; nil when missing.
    static func modified(_ path: String) -> Date? {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        var wal = stat()
        let walModified = stat(path + "-wal", &wal) == 0 ? date(wal.st_mtimespec) : .distantPast
        return max(date(info.st_mtimespec), walModified)
    }

    private static func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
    }

    /// Reads steps and generation metadata saved since the last read, emitting
    /// compact JSON payloads to `line`.
    static func readAppended(_ cursor: AgentLogCursor, since horizon: Date = .distantPast,
                             shouldContinue: () -> Bool = { true }, line: (Data) -> Void) {
        guard shouldContinue() else { return }
        var info = stat()
        guard stat(cursor.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return }
        let identity = UInt64(info.st_ino)
        if identity != cursor.identity {
            let replaced = cursor.identity != 0
            cursor.identity = identity
            cursor.antigravity = AgentAntigravityProgress()
            cursor.state = AgentLogState()
            if replaced { line(Data(#"{"type":"reset"}"#.utf8)) }
        }
        cursor.modified = modified(cursor.path) ?? date(info.st_mtimespec)

        guard let db = openReadOnly(cursor.path) else { return }
        defer { sqlite3_close(db) }

        if !cursor.antigravity.loadedMeta || (cursor.antigravity.project.isEmpty && cursor.antigravity.lastGenIdx < 0) {
            loadMetadata(db: db, path: cursor.path, into: &cursor.antigravity)
        }

        let stepFloor = cursor.antigravity.openStepIndices.min()
            .map { min(cursor.antigravity.lastStepIdx + 1, $0) }
            ?? (cursor.antigravity.lastStepIdx + 1)
        let (leading, trailingEnded) = readSteps(db: db, from: stepFloor, progress: &cursor.antigravity,
                                                 shouldContinue: shouldContinue)
        for payload in leading {
            emit(payload, line: line)
        }

        guard shouldContinue() else { return }
        readGenerations(db: db, cursor: cursor, since: horizon, shouldContinue: shouldContinue, line: line)
        for payload in trailingEnded {
            emit(payload, line: line)
        }
    }

    /// Opens a SQLite database strictly read-only. Plain `SQLITE_OPEN_READONLY`
    /// sees uncommitted live WAL frames; closed WAL databases whose `-shm` was
    /// removed fail with `SQLITE_CANTOPEN`, so those fall back to `immutable=1`
    /// without creating any sidecar files.
    private static func openReadOnly(_ path: String) -> OpaquePointer? {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        if rc == SQLITE_OK, let handle = db {
            sqlite3_busy_timeout(handle, 2000)
            var probe: OpaquePointer?
            let probeRC = sqlite3_prepare_v2(handle, "SELECT 1 FROM sqlite_master LIMIT 1", -1, &probe, nil)
            sqlite3_finalize(probe)
            if probeRC == SQLITE_OK { return handle }
            sqlite3_close(handle)
            db = nil
            if probeRC != SQLITE_CANTOPEN && probeRC != SQLITE_READONLY { return nil }
        } else {
            if let handle = db { sqlite3_close(handle) }
            db = nil
            guard rc == SQLITE_CANTOPEN || rc == SQLITE_READONLY else { return nil }
        }

        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        let uri = "file:\(encoded)?mode=ro&immutable=1"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let handle = db else {
            if let handle = db { sqlite3_close(handle) }
            return nil
        }
        return handle
    }

    private static func loadMetadata(db: OpaquePointer, path: String, into progress: inout AgentAntigravityProgress) {
        progress.loadedMeta = true
        let fallbackID = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        var session = ""
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT cascade_id FROM trajectory_meta LIMIT 1", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) {
                session = String(cString: text)
            }
        }
        sqlite3_finalize(stmt)

        var project = ""
        var parentSession = ""
        var blobCascade = ""
        if sqlite3_prepare_v2(db, "SELECT data FROM trajectory_metadata_blob WHERE id = 'main' LIMIT 1", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW, let data = columnBlob(stmt, 0) {
                var wsURI = ""
                ProtobufWire.scan(data) { field, wire in
                    switch (field, wire) {
                    case (1, .bytes(let sub)):
                        ProtobufWire.scan(sub) { innerField, innerWire in
                            if innerField == 1, case .bytes(let s) = innerWire,
                               let decoded = String(data: s, encoding: .utf8), !decoded.isEmpty, wsURI.isEmpty {
                                wsURI = decoded
                            }
                        }
                    case (5, .bytes(let s)):
                        if let decoded = String(data: s, encoding: .utf8), !decoded.isEmpty {
                            parentSession = decoded
                        }
                    case (6, .bytes(let s)):
                        if let decoded = String(data: s, encoding: .utf8), !decoded.isEmpty {
                            blobCascade = decoded
                        }
                    case (7, .bytes(let s)):
                        if wsURI.isEmpty, let decoded = String(data: s, encoding: .utf8), !decoded.isEmpty {
                            wsURI = decoded
                        }
                    default:
                        break
                    }
                }
                if !wsURI.isEmpty {
                    let localPath = wsURI.hasPrefix("file://") ? (URL(string: wsURI)?.path ?? wsURI) : wsURI
                    project = AgentLogParser.projectName(localPath)
                }
            }
        }
        sqlite3_finalize(stmt)

        let ownSession = session.isEmpty ? fallbackID : session
        if parentSession.isEmpty, !blobCascade.isEmpty, blobCascade != ownSession {
            parentSession = blobCascade
        }
        if parentSession.isEmpty,
           sqlite3_prepare_v2(db, "SELECT data FROM parent_references ORDER BY idx ASC LIMIT 1", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW, let data = columnBlob(stmt, 0) {
                ProtobufWire.scan(data) { field, wire in
                    if field == 1, case .bytes(let s) = wire,
                       let decoded = String(data: s, encoding: .utf8), !decoded.isEmpty, parentSession.isEmpty {
                        parentSession = decoded
                    }
                }
            }
            sqlite3_finalize(stmt)
        } else if parentSession.isEmpty {
            sqlite3_finalize(stmt)
        }
        if parentSession == ownSession { parentSession = "" }

        progress.session = ownSession
        progress.project = project
        progress.parentSession = parentSession
    }

    private struct StepRow {
        let idx: Int64
        let stepType: Int64
        let status: Int64
        let createdAt: TimeInterval?
        let completedAt: TimeInterval?
        let hasToolCalls: Bool
    }

    private static func readSteps(db: OpaquePointer, from minIdx: Int64,
                                  progress: inout AgentAntigravityProgress,
                                  shouldContinue: () -> Bool) -> (leading: [[String: Any]], trailingEnded: [[String: Any]]) {
        var stmt: OpaquePointer?
        var hasPayloadColumn = true
        let sqlWithPayload = "SELECT idx, step_type, status, metadata, step_payload FROM steps WHERE idx >= ? ORDER BY idx ASC"
        if sqlite3_prepare_v2(db, sqlWithPayload, -1, &stmt, nil) != SQLITE_OK {
            hasPayloadColumn = false
            let legacySQL = "SELECT idx, step_type, status, metadata FROM steps WHERE idx >= ? ORDER BY idx ASC"
            guard sqlite3_prepare_v2(db, legacySQL, -1, &stmt, nil) == SQLITE_OK else { return ([], []) }
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, minIdx)

        var rows: [StepRow] = []
        var nextOpenSteps = Set<Int64>()
        while shouldContinue() && sqlite3_step(stmt) == SQLITE_ROW {
            let idx = sqlite3_column_int64(stmt, 0)
            let stepType = sqlite3_column_int64(stmt, 1)
            let status = sqlite3_column_int64(stmt, 2)
            var createdAt: TimeInterval?
            var completedAt: TimeInterval?
            var responseID = ""
            if let blob = columnBlob(stmt, 3) {
                ProtobufWire.scan(blob) { field, wire in
                    switch (field, wire) {
                    case (1, .bytes(let sub)):
                        createdAt = decodeTimestamp(sub)
                    case (7, .bytes(let sub)):
                        completedAt = decodeTimestamp(sub)
                    case (32, .bytes(let sub)):
                        if completedAt == nil { completedAt = decodeTimestamp(sub) }
                    case (35, .bytes(let s)):
                        if let text = String(data: s, encoding: .utf8), !text.isEmpty {
                            responseID = text
                        }
                    default:
                        break
                    }
                }
            }
            let hasToolCalls = (stepType == 15 && hasPayloadColumn)
                ? columnBlob(stmt, 4).map(plannerHasToolCalls) ?? false
                : false
            if let createdAt {
                progress.stepTimestamps[idx] = createdAt
                if !responseID.isEmpty { progress.responseTimestamps[responseID] = createdAt }
            }
            if status == 1 || status == 2 {
                nextOpenSteps.insert(idx)
            }
            if idx > progress.lastStepIdx || progress.openStepIndices.contains(idx) {
                rows.append(StepRow(idx: idx, stepType: stepType, status: status,
                                    createdAt: createdAt, completedAt: completedAt,
                                    hasToolCalls: hasToolCalls))
            }
            progress.lastStepIdx = max(progress.lastStepIdx, idx)
        }
        progress.openStepIndices = nextOpenSteps

        func isTerminalPlanner(_ row: StepRow) -> Bool {
            row.stepType == 15 && row.status >= 3 && (!row.hasToolCalls || row.status >= 4)
        }
        func activePayload(at moment: TimeInterval?) -> [String: Any] {
            var json: [String: Any] = [
                "type": "turn",
                "event": "active",
                "session": progress.session,
                "project": progress.project,
                "parent": progress.parentSession,
            ]
            if let moment { json["timestamp"] = moment }
            return json
        }

        if !progress.parentSession.isEmpty {
            guard let lastRow = rows.last,
                  !nextOpenSteps.isEmpty || !isTerminalPlanner(lastRow) else { return ([], []) }
            return ([activePayload(at: lastRow.completedAt ?? lastRow.createdAt)], [])
        }

        var events: [[String: Any]] = []
        let lastIdx = rows.last?.idx
        func appendActive(at moment: TimeInterval?) {
            events.append(activePayload(at: moment))
        }
        func appendEnded(at moment: TimeInterval?, completed: Bool) {
            let duration: TimeInterval?
            if let started = progress.turnStarted, let moment, moment >= started {
                duration = moment - started
            } else {
                duration = nil
            }
            progress.turnStarted = nil
            var json: [String: Any] = [
                "type": "turn",
                "event": "ended",
                "completed": completed,
                "session": progress.session,
                "project": progress.project,
                "parent": progress.parentSession,
            ]
            if let moment { json["timestamp"] = moment }
            if let duration { json["duration"] = duration }
            events.append(json)
        }
        for row in rows {
            if row.stepType == 14 {
                let moment = row.createdAt ?? progress.stepTimestamps[row.idx]
                if let moment {
                    progress.turnStarted = moment
                    var json: [String: Any] = [
                        "type": "turn",
                        "event": "began",
                        "session": progress.session,
                        "project": progress.project,
                        "parent": progress.parentSession,
                        "timestamp": moment,
                    ]
                    if row.idx == lastIdx && row.status >= 3 && nextOpenSteps.isEmpty {
                        json["session_only"] = false
                    }
                    events.append(json)
                }
            } else if row.status == 1 || row.status == 2 {
                appendActive(at: row.createdAt ?? row.completedAt)
            } else if row.stepType == 15 && row.status >= 3 {
                let isTerminal = isTerminalPlanner(row) && row.idx == lastIdx && nextOpenSteps.isEmpty
                let moment = row.completedAt ?? row.createdAt
                if isTerminal {
                    appendEnded(at: moment, completed: row.status == 3)
                } else {
                    appendActive(at: moment)
                }
            } else if row.stepType == 101 && row.status == 3 {
                appendActive(at: row.createdAt ?? row.completedAt)
            } else if row.status >= 4 {
                appendActive(at: row.completedAt ?? row.createdAt)
            }
        }
        if events.last?["event"] as? String == "ended", let ended = events.popLast() {
            return (events, [ended])
        }
        return (events, [])
    }

    /// Checks protobuf wire tags only (`field 20 -> field 7`) to detect planner tool calls
    /// without decoding prompt text, model prose, or tool arguments.
    private static func plannerHasToolCalls(_ data: Data) -> Bool {
        var found = false
        ProtobufWire.scan(data) { field, wire in
            guard !found, field == 20, case .bytes(let planner) = wire else { return }
            ProtobufWire.scan(planner) { innerField, innerWire in
                if innerField == 7, case .bytes = innerWire {
                    found = true
                }
            }
        }
        return found
    }

    private static func readGenerations(db: OpaquePointer, cursor: AgentLogCursor, since horizon: Date,
                                        shouldContinue: () -> Bool, line: (Data) -> Void) {
        var stmt: OpaquePointer?
        let sql = "SELECT idx, data FROM gen_metadata WHERE idx > ? ORDER BY idx ASC"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, cursor.antigravity.lastGenIdx)

        let horizonSeconds = horizon.timeIntervalSince1970
        while shouldContinue() && sqlite3_step(stmt) == SQLITE_ROW {
            let idx = sqlite3_column_int64(stmt, 0)
            cursor.antigravity.lastGenIdx = idx
            guard let blob = columnBlob(stmt, 1), let parsed = decodeGeneration(blob) else { continue }
            guard parsed.input > 0 || parsed.output > 0 || parsed.cacheRead > 0 else { continue }

            let resolvedTS: TimeInterval? = (!parsed.responseID.isEmpty ? cursor.antigravity.responseTimestamps[parsed.responseID] : nil)
                ?? parsed.lastStepIndex.flatMap { cursor.antigravity.stepTimestamps[$0 + 1] ?? cursor.antigravity.stepTimestamps[$0] }
            let timestamp = resolvedTS ?? cursor.modified.timeIntervalSince1970
            if timestamp < horizonSeconds { continue }

            var payload: [String: Any] = [
                "type": "usage",
                "session": cursor.antigravity.session,
                "parent": cursor.antigravity.parentSession,
                "project": cursor.antigravity.project,
                "idx": idx,
                "response_id": parsed.responseID,
                "model": parsed.model,
                "timestamp": timestamp,
                "input": parsed.input,
                "cache_read": parsed.cacheRead,
                "output": parsed.output,
                "reasoning": parsed.thinking,
            ]
            if resolvedTS == nil { payload["fallback_time"] = true }
            emit(payload, line: line)
        }
    }

    private struct Generation {
        var model = ""
        var input = 0
        var output = 0
        var cacheRead = 0
        var thinking = 0
        var responseID = ""
        var lastStepIndex: Int64?
    }

    private static func decodeGeneration(_ blob: Data) -> Generation? {
        var gen = Generation()
        var label = ""
        var sawMessage = false
        guard ProtobufWire.scan(blob, handler: { field, wire in
            guard field == 1, case .bytes(let inner) = wire else { return }
            sawMessage = true
            _ = ProtobufWire.scan(inner) { f, w in
                switch (f, w) {
                case (4, .bytes(let usage)):
                    _ = ProtobufWire.scan(usage) { uf, uw in
                        switch (uf, uw) {
                        case (2, .varint(let v)): gen.input = clampedInt(v)
                        case (3, .varint(let v)): gen.output = clampedInt(v)
                        case (5, .varint(let v)): gen.cacheRead = clampedInt(v)
                        case (7, .bytes(let s)):
                            if gen.responseID.isEmpty, let text = String(data: s, encoding: .utf8) {
                                gen.responseID = text
                            }
                        case (9, .varint(let v)): gen.thinking = clampedInt(v)
                        case (11, .bytes(let s)):
                            if gen.responseID.isEmpty, let text = String(data: s, encoding: .utf8) {
                                gen.responseID = text
                            }
                        default:
                            break
                        }
                    }
                case (19, .bytes(let s)):
                    if let text = String(data: s, encoding: .utf8), !text.isEmpty { gen.model = text }
                case (20, .bytes(let kv)):
                    var key = ""
                    var value = ""
                    _ = ProtobufWire.scan(kv) { kf, kw in
                        guard case .bytes(let s) = kw, let text = String(data: s, encoding: .utf8) else { return }
                        if kf == 1 { key = text } else if kf == 2 { value = text }
                    }
                    if key == "last_step_index", let idx = Int64(value) {
                        gen.lastStepIndex = idx
                    }
                case (21, .bytes(let s)):
                    if let text = String(data: s, encoding: .utf8), !text.isEmpty { label = text }
                default:
                    break
                }
            }
        }), sawMessage else { return nil }

        if gen.model.isEmpty && !label.isEmpty {
            gen.model = normalizeDisplayLabel(label)
        }
        return gen
    }

    /// Converts labels like "Gemini 3.8 Flash (High)" into "gemini-3.8-flash-high".
    private static func normalizeDisplayLabel(_ label: String) -> String {
        label.lowercased()
            .replacingOccurrences(of: "(", with: "")
            .replacingOccurrences(of: ")", with: "")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: "-")
    }

    private static func decodeTimestamp(_ data: Data) -> TimeInterval? {
        var seconds: Int64?
        guard ProtobufWire.scan(data, handler: { field, wire in
            if field == 1, case .varint(let v) = wire {
                seconds = Int64(bitPattern: v)
            }
        }), let seconds, seconds > 1_000_000_000 else { return nil }
        return TimeInterval(seconds)
    }

    private static func clampedInt(_ value: UInt64) -> Int {
        Int(min(value, 1_000_000_000_000))
    }

    private static func columnBlob(_ stmt: OpaquePointer?, _ column: Int32) -> Data? {
        guard sqlite3_column_type(stmt, column) != SQLITE_NULL,
              let bytes = sqlite3_column_blob(stmt, column) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, column))
        guard count > 0 else { return nil }
        return Data(bytes: bytes, count: count)
    }

    private static func emit(_ object: [String: Any], line: (Data) -> Void) {
        if let data = try? JSONSerialization.data(withJSONObject: object) {
            line(data)
        }
    }
}

/// Minimal bounds-checked protobuf wire-format scanner with zero allocations
/// outside length-delimited slices.
private enum ProtobufWire {
    enum Value {
        case varint(UInt64)
        case bytes(Data)
        case fixed
    }

    @discardableResult
    static func scan(_ data: Data, handler: (Int, Value) -> Void) -> Bool {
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
                    handler(field, .fixed)
                case 2:
                    guard let length = readVarint(), length <= UInt64(count - index) else { return false }
                    let sub = Data(bytes: base + index, count: Int(length))
                    index += Int(length)
                    handler(field, .bytes(sub))
                case 5:
                    guard index + 4 <= count else { return false }
                    index += 4
                    handler(field, .fixed)
                default:
                    return false
                }
            }
            return true
        }
    }
}
