// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import SQLite3

/// Antigravity (Agy CLI, Antigravity IDE, and Antigravity App) usage tracking
/// and Google Gemini API pricing.
enum AntigravityUsageTests {
    static func run(_ suite: TestSuite) {
        geminiPricing(suite)
        sqliteAndProtobufReader(suite)
        liveTurnLifecycle(suite)
        discoveryPollingAndArchive(suite)
        settingsAndUITiles(suite)
    }

    private static func geminiPricing(_ suite: TestSuite) {
        let neon = AgentPricing.price(for: "gemini-4-neon")
        let neonHigh = AgentPricing.price(for: "gemini-4-neon-high")
        suite.expect(neon != nil && neon == neonHigh && neon?.input == 3 && neon?.output == 15 && neon?.cacheRead == 0.15,
                     "Gemini 4 Neon and its effort-suffixed IDs share official API rates")

        let hydrogen = AgentPricing.price(for: "gemini-4-hydrogen")
        let argon = AgentPricing.price(for: "gemini-4-argon-trial")
        let carbon = AgentPricing.price(for: "gemini-4-carbon")
        suite.expect(hydrogen?.input == 1.5 && hydrogen?.output == 7.5 && hydrogen?.cacheRead == 0.075
                        && argon?.input == 2 && argon?.output == 10 && argon?.cacheRead == 0.1
                        && carbon?.input == 2 && carbon?.output == 10 && carbon?.cacheRead == 0.1,
                     "Gemini 4 Hydrogen, Argon and Carbon carry official API rates")

        let flash38 = AgentPricing.price(for: "gemini-3.8-flash")
        let flash38N = AgentPricing.price(for: "gemini-3.8-flash-n")
        let flash38Tiered = AgentPricing.price(for: "gemini-3.8-flash-tiered")
        let flash37 = AgentPricing.price(for: "gemini-3p7-flash-exp-c")
        suite.expect(flash38?.input == 0.75 && flash38?.output == 3.75 && flash38?.cacheRead == 0.075
                        && flash38N == flash38 && flash38Tiered == flash38 && flash37 == flash38,
                     "Gemini 3.8 and 3.7 Flash variants (including 3p7 spelling) resolve to Flash API rates")

        let pro25 = AgentBillable(tokens: AgentTokens(input: 250_000, output: 1_000))
        let pro25Cost = AgentPricing.cost(pro25, model: "gemini-2.5-pro")
        suite.expectClose(pro25Cost.cost ?? -1, (250_000 * 1.25 * 2 + 1_000 * 10 * 1.5) / 1_000_000,
                          "Gemini 2.5 Pro applies long-context multipliers past 200K prompt tokens")

        let opus55 = AgentPricing.price(for: "claude-opus-5-5-medium")
        let opus46 = AgentPricing.price(for: "claude-opus-4-6-thinking")
        suite.expect(opus55?.input == 4 && opus46?.input == 5,
                     "Claude models run through Antigravity continue matching Claude pricing")

        suite.expect(AgentPricing.displayName("gemini-4-neon") == "Gemini 4 Neon"
                        && AgentPricing.displayName("gemini-4-neon-high") == "Gemini 4 Neon"
                        && AgentPricing.displayName("gemini-4-hydrogen-medium") == "Gemini 4 Hydrogen"
                        && AgentPricing.displayName("gemini-4-argon-trial") == "Gemini 4 Argon"
                        && AgentPricing.displayName("gemini-4-carbon") == "Gemini 4 Carbon"
                        && AgentPricing.displayName("gemini-3.8-flash") == "Gemini 3.8 Flash"
                        && AgentPricing.displayName("gemini-3.8-flash-n") == "Gemini 3.8 Flash"
                        && AgentPricing.displayName("gemini-3.8-flash-tiered") == "Gemini 3.8 Flash"
                        && AgentPricing.displayName("gemini-3.8-flash-high") == "Gemini 3.8 Flash"
                        && AgentPricing.displayName("gemini-3p7-flash-exp-c") == "Gemini 3.7 Flash",
                     "Gemini display names unify internal and effort variants cleanly")

        // Upstream daily price downloads omit the fork's gemini section; keep bundled Gemini prices.
        let shipped = AgentPricing.list
        let upstreamPayload = Data(#"""
        {"schema":1,"updated":"2026-12-05","claude":{"webSearch":0.01,"usOnlyMultiplier":1.1,"models":[{"id":"claude-opus-5","input":5,"output":25,"cacheRead":0.5}],"plans":[{"match":"pro","name":"Pro","monthly":20}]},"codex":{"models":[{"id":"gpt-6-astra","input":10,"output":50,"cacheRead":1}],"plans":[{"match":"plus","name":"Plus","monthly":20}]}}
        """#.utf8)
        let downloaded = AgentPriceList.decode(upstreamPayload)
        let merged = AgentPriceList.newer(shipped, downloaded)
        suite.expect(downloaded != nil && downloaded?.gemini.isEmpty == true
                        && merged != nil && merged?.gemini == shipped.gemini && !(merged?.gemini.isEmpty ?? true),
                     "upstream price updates without a gemini section preserve bundled Gemini rates")
    }

    // MARK: Protobuf fixture helpers

    private static func pbVarint(_ field: Int, _ value: UInt64) -> Data {
        var out = Data()
        func appendVarint(_ v: UInt64) {
            var x = v
            while x >= 0x80 {
                out.append(UInt8(x & 0x7F) | 0x80)
                x >>= 7
            }
            out.append(UInt8(x))
        }
        appendVarint(UInt64(field << 3))
        appendVarint(value)
        return out
    }

    private static func pbBytes(_ field: Int, _ payload: Data) -> Data {
        var out = Data()
        var key = UInt64((field << 3) | 2)
        while key >= 0x80 { out.append(UInt8(key & 0x7F) | 0x80); key >>= 7 }
        out.append(UInt8(key))
        var len = UInt64(payload.count)
        while len >= 0x80 { out.append(UInt8(len & 0x7F) | 0x80); len >>= 7 }
        out.append(UInt8(len))
        out.append(payload)
        return out
    }

    private static func pbString(_ field: Int, _ text: String) -> Data {
        pbBytes(field, Data(text.utf8))
    }

    private static func trajectoryMetaBlob(workspaceURI: String, cascadeID: String) -> Data {
        let ws = pbString(1, workspaceURI)
        return pbBytes(1, ws) + pbString(6, cascadeID)
    }

    private static func stepMetaBlob(createdAt: Int64, completedAt: Int64? = nil, responseID: String? = nil) -> Data {
        var data = pbBytes(1, pbVarint(1, UInt64(createdAt)))
        if let completedAt {
            data += pbBytes(7, pbVarint(1, UInt64(completedAt)))
        }
        if let responseID {
            data += pbString(35, responseID)
        }
        return data
    }

    private static func genMetadataBlob(model: String?, label: String? = nil, input: Int, output: Int,
                                        cacheRead: Int, thinking: Int, responseID: String,
                                        lastStepIndex: Int? = nil) -> Data {
        let usage = pbVarint(2, UInt64(input))
            + pbVarint(3, UInt64(output))
            + pbVarint(5, UInt64(cacheRead))
            + pbString(7, responseID)
            + pbVarint(9, UInt64(thinking))
        var inner = pbBytes(4, usage)
        if let model { inner += pbString(19, model) }
        if let lastStepIndex {
            inner += pbBytes(20, pbString(1, "last_step_index") + pbString(2, "\(lastStepIndex)"))
        }
        if let label { inner += pbString(21, label) }
        return pbBytes(1, inner)
    }

    private static func plannerStepPayload(hasToolCalls: Bool) -> Data {
        pbBytes(20, hasToolCalls ? pbBytes(7, Data([0x08, 0x01])) : pbVarint(12, 2))
    }

    private static func createDB(at path: String, wal: Bool = true) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            return nil
        }
        let schema = """
        CREATE TABLE trajectory_meta (trajectory_id TEXT PRIMARY KEY, cascade_id TEXT, trajectory_type INTEGER, source INTEGER);
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL DEFAULT 0, status INTEGER NOT NULL DEFAULT 0, has_subtrajectory NUMERIC NOT NULL DEFAULT 0, metadata BLOB, step_payload BLOB);
        CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE parent_references (idx INTEGER PRIMARY KEY, data BLOB);
        CREATE TABLE trajectory_metadata_blob (id TEXT PRIMARY KEY, data BLOB);
        """
        sqlite3_exec(db, schema, nil, nil, nil)
        if wal { sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil) }
        return db
    }

    private static func insertBlob(_ db: OpaquePointer?, sql: String, idx: Int64? = nil, extraInts: [Int64] = [], text: String? = nil, blob: Data) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        var col: Int32 = 1
        if let idx { sqlite3_bind_int64(stmt, col, idx); col += 1 }
        if let text { sqlite3_bind_text(stmt, col, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)); col += 1 }
        for val in extraInts { sqlite3_bind_int64(stmt, col, val); col += 1 }
        _ = blob.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, col, raw.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        sqlite3_step(stmt)
    }

    private static func sqliteAndProtobufReader(_ suite: TestSuite) {
        suite.expect(AgentProvider.antigravity.displayName == "Antigravity" && AgentProvider.antigravity.reportsLimits,
                     "Antigravity exposes its display name and card capability")

        let tempRoot = FileManager.default.temporaryDirectory.appending(path: "vorss-agy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        // 1. Closed WAL DB (no -wal/-shm sidecars): must succeed read-only via immutable=1 without creating sidecars.
        let closedPath = tempRoot.appending(path: "conv-closed.db").path
        let dbClosed = createDB(at: closedPath, wal: true)
        let ts1: Int64 = 1_795_854_942
        let ts2: Int64 = 1_795_854_955
        insertBlob(dbClosed, sql: "INSERT INTO trajectory_metadata_blob (id, data) VALUES (?, ?)",
                   text: "main", blob: trajectoryMetaBlob(workspaceURI: "file:///Users/me/code/vorssaint-utils", cascadeID: "conv-closed"))
        insertBlob(dbClosed, sql: "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)",
                   idx: 0, extraInts: [14, 3], blob: stepMetaBlob(createdAt: ts1))
        insertBlob(dbClosed, sql: "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)",
                   idx: 1, extraInts: [15, 3], blob: stepMetaBlob(createdAt: ts2, completedAt: ts2 + 2, responseID: "resp-1"))
        insertBlob(dbClosed, sql: "INSERT INTO gen_metadata (idx, data, size) VALUES (?, ?, 0)",
                   idx: 0, blob: genMetadataBlob(model: "gemini-4-neon", label: "Gemini 4 Neon (High)",
                                                 input: 10_000, output: 2_000, cacheRead: 100_000, thinking: 500,
                                                 responseID: "resp-1", lastStepIndex: 0))
        // Corrupt blob at idx 1 should be skipped safely.
        insertBlob(dbClosed, sql: "INSERT INTO gen_metadata (idx, data, size) VALUES (?, ?, 0)",
                   idx: 1, blob: Data([0xFF, 0xFF, 0xFF]))
        sqlite3_exec(dbClosed, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
        sqlite3_close(dbClosed)
        try? FileManager.default.removeItem(atPath: closedPath + "-wal")
        try? FileManager.default.removeItem(atPath: closedPath + "-shm")

        let closedCursor = AgentLogCursor(path: closedPath, provider: .antigravity)
        let now = Date(timeIntervalSince1970: TimeInterval(ts2 + 10))
        let horizon = now.addingTimeInterval(-86_400 * 91)
        let store = AgentUsageStore()
        var closedLines: [Data] = []
        AgentAntigravityReader.readAppended(closedCursor, since: horizon) { line in
            closedLines.append(line)
            let entries = AntigravityReader().parse(line, state: &closedCursor.state, now: now)
            store.apply(entries, file: closedCursor.path, provider: .antigravity, tracksTurns: closedCursor.tracksTurns,
                        modified: closedCursor.modified, now: now)
        }
        suite.expect(!FileManager.default.fileExists(atPath: closedPath + "-shm")
                        && !FileManager.default.fileExists(atPath: closedPath + "-wal"),
                     "reading a closed WAL Antigravity DB creates zero sidecar files")
        suite.expect(store.records.count == 1 && store.records.first?.model == "gemini-4-neon"
                        && store.records.first?.project == "vorssaint-utils"
                        && store.records.first?.tokens == AgentTokens(input: 10_000, cacheWrite: 0, cacheRead: 100_000, output: 2_000, reasoning: 500)
                        && store.records.first?.date == Date(timeIntervalSince1970: TimeInterval(ts2)),
                     "closed WAL DB decodes model, project, tokens (with reasoning) and exact response_id timestamp")
        let expectedCost = (10_000 * 3.0 + 100_000 * 0.15 + 2_000 * 15.0) / 1_000_000
        suite.expectClose(store.records.first?.cost ?? -1, expectedCost, "Gemini 4 Neon record computes expected API value")

        // 2. Active WAL DB (open write connection with uncommitted WAL frames) + incremental append + live turn.
        let activePath = tempRoot.appending(path: "conv-active.db").path
        let dbActive = createDB(at: activePath, wal: true)
        insertBlob(dbActive, sql: "INSERT INTO trajectory_metadata_blob (id, data) VALUES (?, ?)",
                   text: "main", blob: trajectoryMetaBlob(workspaceURI: "file:///Users/me/code/app", cascadeID: "conv-active"))
        insertBlob(dbActive, sql: "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)",
                   idx: 0, extraInts: [14, 3], blob: stepMetaBlob(createdAt: ts1))
        insertBlob(dbActive, sql: "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)",
                   idx: 1, extraInts: [15, 2], blob: stepMetaBlob(createdAt: ts2, responseID: "resp-a"))
        insertBlob(dbActive, sql: "INSERT INTO gen_metadata (idx, data, size) VALUES (?, ?, 0)",
                   idx: 0, blob: genMetadataBlob(model: nil, label: "Gemini 3.8 Flash (High)",
                                                 input: 1_000, output: 500, cacheRead: 20_000, thinking: 100,
                                                 responseID: "resp-missing", lastStepIndex: 0))

        let activeCursor = AgentLogCursor(path: activePath, provider: .antigravity)
        AgentAntigravityReader.readAppended(activeCursor, since: horizon) { line in
            let entries = AntigravityReader().parse(line, state: &activeCursor.state, now: now)
            store.apply(entries, file: activeCursor.path, provider: .antigravity, tracksTurns: activeCursor.tracksTurns,
                        modified: activeCursor.modified, now: now)
        }
        suite.expect(store.records.count == 2 && store.turns[activePath] != nil
                        && store.records.last?.date == Date(timeIntervalSince1970: TimeInterval(ts2)),
                     "active WAL frames are read live, open turns appear, and last_step_index+1 timestamp fallback works")

        // Append step completion and second response while WAL remains open.
        sqlite3_exec(dbActive, "UPDATE steps SET status = 3 WHERE idx = 1;", nil, nil, nil)
        insertBlob(dbActive, sql: "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)",
                   idx: 2, extraInts: [15, 3], blob: stepMetaBlob(createdAt: ts2 + 5, completedAt: ts2 + 7, responseID: "resp-b"))
        insertBlob(dbActive, sql: "INSERT INTO gen_metadata (idx, data, size) VALUES (?, ?, 0)",
                   idx: 1, blob: genMetadataBlob(model: "claude-opus-5-5-medium",
                                                 input: 500, output: 200, cacheRead: 5_000, thinking: 0,
                                                 responseID: "resp-b", lastStepIndex: 1))
        AgentAntigravityReader.readAppended(activeCursor, since: horizon) { line in
            let entries = AntigravityReader().parse(line, state: &activeCursor.state, now: now)
            store.apply(entries, file: activeCursor.path, provider: .antigravity, tracksTurns: activeCursor.tracksTurns,
                        modified: activeCursor.modified, now: now)
        }
        suite.expect(store.records.count == 3 && store.turns[activePath] == nil,
                     "incremental WAL read emits only new rows and closes the live turn once DONE")
        sqlite3_close(dbActive)

        // 3. Subagent DB: parent_references populates parentSession and does not open a top-level live turn.
        let subPath = tempRoot.appending(path: "conv-sub.db").path
        let dbSub = createDB(at: subPath, wal: false)
        insertBlob(dbSub, sql: "INSERT INTO trajectory_metadata_blob (id, data) VALUES (?, ?)",
                   text: "main", blob: trajectoryMetaBlob(workspaceURI: "file:///Users/me/code/app", cascadeID: "conv-sub"))
        insertBlob(dbSub, sql: "INSERT INTO parent_references (idx, data) VALUES (?, ?)",
                   idx: 0, blob: pbString(1, "conv-active"))
        insertBlob(dbSub, sql: "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)",
                   idx: 0, extraInts: [14, 3], blob: stepMetaBlob(createdAt: ts1))
        insertBlob(dbSub, sql: "INSERT INTO gen_metadata (idx, data, size) VALUES (?, ?, 0)",
                   idx: 0, blob: genMetadataBlob(model: "gemini-4-hydrogen",
                                                 input: 2_000, output: 400, cacheRead: 0, thinking: 0,
                                                 responseID: "resp-sub", lastStepIndex: 0))
        sqlite3_close(dbSub)
        let subCursor = AgentLogCursor(path: subPath, provider: .antigravity)
        AgentAntigravityReader.readAppended(subCursor, since: horizon) { line in
            let entries = AntigravityReader().parse(line, state: &subCursor.state, now: now)
            store.apply(entries, file: subCursor.path, provider: .antigravity, tracksTurns: false,
                        parent: activePath, modified: subCursor.modified, now: now)
        }
        suite.expect(subCursor.state.parentSession == "conv-active" && store.records.count == 4,
                     "subagent DB reports its parent conversation and rolls usage into records")
    }

    private static func liveTurnLifecycle(_ suite: TestSuite) {
        let tempRoot = FileManager.default.temporaryDirectory.appending(path: "vorss-agy-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        func insertStep(_ db: OpaquePointer?, idx: Int64, stepType: Int64, status: Int64,
                        metadata: Data, payload: Data? = nil) {
            let sql = payload == nil
                ? "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)"
                : "INSERT INTO steps (idx, step_type, status, metadata, step_payload) VALUES (?, ?, ?, ?, ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, idx)
            sqlite3_bind_int64(stmt, 2, stepType)
            sqlite3_bind_int64(stmt, 3, status)
            _ = metadata.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 4, raw.baseAddress, Int32(metadata.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            if let payload {
                _ = payload.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, 5, raw.baseAddress, Int32(payload.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
            }
            sqlite3_step(stmt)
        }

        @discardableResult
        func poll(_ cursor: AgentLogCursor, into store: AgentUsageStore, now: Date) -> [AgentUsageEvent] {
            var events: [AgentUsageEvent] = []
            let horizon = now.addingTimeInterval(-86_400 * 91)
            AgentAntigravityReader.readAppended(cursor, since: horizon) { line in
                let entries = AntigravityReader().parse(line, state: &cursor.state, now: now)
                events.append(contentsOf: store.apply(entries, file: cursor.path, provider: .antigravity,
                                                      tracksTurns: cursor.tracksTurns,
                                                      modified: cursor.modified, now: now))
            }
            return events
        }

        // S1 (+ S2): Intermediate step_type=15 with tool_calls keeps live turn open and accumulates final generation cost.
        let s1Path = tempRoot.appending(path: "s1-tools.db").path
        let db1 = createDB(at: s1Path, wal: true)
        let t0: Int64 = 1_795_855_000
        insertBlob(db1, sql: "INSERT INTO trajectory_metadata_blob (id, data) VALUES (?, ?)",
                   text: "main", blob: trajectoryMetaBlob(workspaceURI: "file:///Users/me/code/agy-app", cascadeID: "s1-tools"))
        insertStep(db1, idx: 0, stepType: 14, status: 3, metadata: stepMetaBlob(createdAt: t0))
        insertStep(db1, idx: 1, stepType: 15, status: 3,
                   metadata: stepMetaBlob(createdAt: t0 + 2, completedAt: t0 + 3, responseID: "r1"),
                   payload: plannerStepPayload(hasToolCalls: true))
        let tokens0 = AgentTokens(input: 10_000, cacheWrite: 0, cacheRead: 50_000, output: 1_000, reasoning: 200)
        let cost0 = AgentPricing.cost(AgentBillable(tokens: tokens0), model: "gemini-4-neon").cost ?? 0
        insertBlob(db1, sql: "INSERT INTO gen_metadata (idx, data, size) VALUES (?, ?, 0)",
                   idx: 0, blob: genMetadataBlob(model: "gemini-4-neon", input: tokens0.input, output: tokens0.output,
                                                 cacheRead: tokens0.cacheRead, thinking: tokens0.reasoning,
                                                 responseID: "r1", lastStepIndex: 0))

        let store1 = AgentUsageStore()
        store1.reportsTransitions = true
        let cursor1 = AgentLogCursor(path: s1Path, provider: .antigravity)
        let events1a = poll(cursor1, into: store1, now: Date(timeIntervalSince1970: TimeInterval(t0 + 4)))
        suite.expect(events1a.isEmpty && store1.turns[s1Path] != nil
                        && abs((store1.turns[s1Path]?.cost ?? -1) - cost0) < 1e-12
                        && store1.turns[s1Path]?.tokens == tokens0,
                     "S1: intermediate step_type=15 with tool_calls keeps live turn open with accumulated gen 0 cost")

        // Appending step 2 (132, 2) preserves started timestamp and accumulated cost.
        insertStep(db1, idx: 2, stepType: 132, status: 2, metadata: stepMetaBlob(createdAt: t0 + 5))
        let events1b = poll(cursor1, into: store1, now: Date(timeIntervalSince1970: TimeInterval(t0 + 6)))
        suite.expect(events1b.isEmpty && store1.turns[s1Path]?.started == Date(timeIntervalSince1970: TimeInterval(t0))
                        && abs((store1.turns[s1Path]?.cost ?? -1) - cost0) < 1e-12,
                     "S1: appending tool execution step preserves turn start time and accumulated cost")

        // Completing step 2 and appending final step 3 (15, 3, hasToolCalls: false) + gen 1 closes turn and totals both generations.
        sqlite3_exec(db1, "UPDATE steps SET status = 3 WHERE idx = 2;", nil, nil, nil)
        insertStep(db1, idx: 3, stepType: 15, status: 3,
                   metadata: stepMetaBlob(createdAt: t0 + 8, completedAt: t0 + 10, responseID: "r2"),
                   payload: plannerStepPayload(hasToolCalls: false))
        let tokens1 = AgentTokens(input: 4_000, cacheWrite: 0, cacheRead: 20_000, output: 800, reasoning: 100)
        let cost1 = AgentPricing.cost(AgentBillable(tokens: tokens1), model: "gemini-4-neon").cost ?? 0
        insertBlob(db1, sql: "INSERT INTO gen_metadata (idx, data, size) VALUES (?, ?, 0)",
                   idx: 1, blob: genMetadataBlob(model: "gemini-4-neon", input: tokens1.input, output: tokens1.output,
                                                 cacheRead: tokens1.cacheRead, thinking: tokens1.reasoning,
                                                 responseID: "r2", lastStepIndex: 2))
        let events1c = poll(cursor1, into: store1, now: Date(timeIntervalSince1970: TimeInterval(t0 + 12)))
        var s1FinishedMatches = false
        if case .finished(.antigravity, _, let cost, let tokens, _)? = events1c.first, events1c.count == 1 {
            s1FinishedMatches = abs(cost - (cost0 + cost1)) < 1e-12 && tokens == tokens0.total + tokens1.total
        }
        suite.expect(store1.turns[s1Path] == nil && s1FinishedMatches,
                     "S1/S2: final step_type=15 closes turn after gen_metadata 1 and reports combined cost and tokens")
        sqlite3_close(db1)

        // S3a: Parallel open steps both updated to status=3 before poll 2 must close the turn.
        let s3aPath = tempRoot.appending(path: "s3a-parallel.db").path
        let db3a = createDB(at: s3aPath, wal: true)
        insertStep(db3a, idx: 0, stepType: 14, status: 3, metadata: stepMetaBlob(createdAt: t0))
        insertStep(db3a, idx: 1, stepType: 132, status: 2, metadata: stepMetaBlob(createdAt: t0 + 1))
        insertStep(db3a, idx: 2, stepType: 15, status: 2,
                   metadata: stepMetaBlob(createdAt: t0 + 2),
                   payload: plannerStepPayload(hasToolCalls: false))
        let store3a = AgentUsageStore()
        let cursor3a = AgentLogCursor(path: s3aPath, provider: .antigravity)
        poll(cursor3a, into: store3a, now: Date(timeIntervalSince1970: TimeInterval(t0 + 3)))
        let s3aOpened = store3a.turns[s3aPath] != nil
        sqlite3_exec(db3a, "UPDATE steps SET status = 3 WHERE idx IN (1, 2);", nil, nil, nil)
        poll(cursor3a, into: store3a, now: Date(timeIntervalSince1970: TimeInterval(t0 + 4)))
        suite.expect(s3aOpened && store3a.turns[s3aPath] == nil,
                     "S3a: parallel open steps completing together close the live turn")
        sqlite3_close(db3a)

        // S3b: Subagent/system wakeup (step_type == 101, status=3) reactivates turn until subsequent final step_type=15.
        let s3bPath = tempRoot.appending(path: "s3b-wakeup.db").path
        let db3b = createDB(at: s3bPath, wal: true)
        insertStep(db3b, idx: 0, stepType: 14, status: 3, metadata: stepMetaBlob(createdAt: t0))
        insertStep(db3b, idx: 1, stepType: 15, status: 3,
                   metadata: stepMetaBlob(createdAt: t0 + 2, completedAt: t0 + 3),
                   payload: plannerStepPayload(hasToolCalls: false))
        let store3b = AgentUsageStore()
        let cursor3b = AgentLogCursor(path: s3bPath, provider: .antigravity)
        poll(cursor3b, into: store3b, now: Date(timeIntervalSince1970: TimeInterval(t0 + 4)))
        let s3bInitiallyClosed = store3b.turns[s3bPath] == nil
        insertStep(db3b, idx: 2, stepType: 101, status: 3, metadata: stepMetaBlob(createdAt: t0 + 5))
        poll(cursor3b, into: store3b, now: Date(timeIntervalSince1970: TimeInterval(t0 + 6)))
        let s3bReactivated = store3b.turns[s3bPath] != nil
        insertStep(db3b, idx: 3, stepType: 15, status: 3,
                   metadata: stepMetaBlob(createdAt: t0 + 8, completedAt: t0 + 9),
                   payload: plannerStepPayload(hasToolCalls: false))
        poll(cursor3b, into: store3b, now: Date(timeIntervalSince1970: TimeInterval(t0 + 10)))
        suite.expect(s3bInitiallyClosed && s3bReactivated && store3b.turns[s3bPath] == nil,
                     "S3b: step_type=101 wakeup reactivates closed turn and subsequent final step_type=15 closes it")
        sqlite3_close(db3b)

        // S3c: Terminal error/cancel (status >= 4) closes turn with completed=false (no .finished event).
        let s3cPath = tempRoot.appending(path: "s3c-error.db").path
        let db3c = createDB(at: s3cPath, wal: true)
        insertStep(db3c, idx: 0, stepType: 14, status: 3, metadata: stepMetaBlob(createdAt: t0))
        let store3c = AgentUsageStore()
        store3c.reportsTransitions = true
        let cursor3c = AgentLogCursor(path: s3cPath, provider: .antigravity)
        poll(cursor3c, into: store3c, now: Date(timeIntervalSince1970: TimeInterval(t0 + 1)))
        let s3cOpened = store3c.turns[s3cPath] != nil
        insertStep(db3c, idx: 1, stepType: 132, status: 4, metadata: stepMetaBlob(createdAt: t0 + 2, completedAt: t0 + 3))
        let events3c = poll(cursor3c, into: store3c, now: Date(timeIntervalSince1970: TimeInterval(t0 + 4)))
        suite.expect(s3cOpened && store3c.turns[s3cPath] == nil && events3c.isEmpty,
                     "S3c: terminal status >= 4 closes turn without emitting .finished")
        sqlite3_close(db3c)

        // S3d: Legacy DB omitting step_payload column reads steps & generations and closes on step_type=15, status=3.
        let s3dPath = tempRoot.appending(path: "s3d-legacy.db").path
        var db3d: OpaquePointer?
        sqlite3_open_v2(s3dPath, &db3d, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil)
        let legacySchema = """
        CREATE TABLE trajectory_meta (trajectory_id TEXT PRIMARY KEY, cascade_id TEXT, trajectory_type INTEGER, source INTEGER);
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL DEFAULT 0, status INTEGER NOT NULL DEFAULT 0, has_subtrajectory NUMERIC NOT NULL DEFAULT 0, metadata BLOB);
        CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE parent_references (idx INTEGER PRIMARY KEY, data BLOB);
        CREATE TABLE trajectory_metadata_blob (id TEXT PRIMARY KEY, data BLOB);
        """
        sqlite3_exec(db3d, legacySchema, nil, nil, nil)
        insertBlob(db3d, sql: "INSERT INTO trajectory_metadata_blob (id, data) VALUES (?, ?)",
                   text: "main", blob: trajectoryMetaBlob(workspaceURI: "file:///Users/me/code/legacy", cascadeID: "s3d-legacy"))
        insertStep(db3d, idx: 0, stepType: 14, status: 3, metadata: stepMetaBlob(createdAt: t0))
        insertStep(db3d, idx: 1, stepType: 15, status: 3, metadata: stepMetaBlob(createdAt: t0 + 2, completedAt: t0 + 4, responseID: "r-leg"))
        insertBlob(db3d, sql: "INSERT INTO gen_metadata (idx, data, size) VALUES (?, ?, 0)",
                   idx: 0, blob: genMetadataBlob(model: "gemini-4-neon", input: 1_000, output: 200, cacheRead: 0, thinking: 0,
                                                 responseID: "r-leg", lastStepIndex: 0))
        sqlite3_close(db3d)
        let store3d = AgentUsageStore()
        store3d.reportsTransitions = true
        let cursor3d = AgentLogCursor(path: s3dPath, provider: .antigravity)
        let events3d = poll(cursor3d, into: store3d, now: Date(timeIntervalSince1970: TimeInterval(t0 + 5)))
        suite.expect(store3d.records.count == 1 && store3d.turns[s3dPath] == nil && events3d.count == 1,
                     "S3d: legacy DB without step_payload column still reads generations and closes turn")

        // S2b: Multi-turn cold replay where Turn 1 ended and Turn 2 is still open leaves Turn 2 open.
        let s2bPath = tempRoot.appending(path: "s2b-multiturn.db").path
        let db2b = createDB(at: s2bPath, wal: false)
        let t2Start = t0 + 100
        insertStep(db2b, idx: 0, stepType: 14, status: 3, metadata: stepMetaBlob(createdAt: t0))
        insertStep(db2b, idx: 1, stepType: 15, status: 3,
                   metadata: stepMetaBlob(createdAt: t0 + 2, completedAt: t0 + 3),
                   payload: plannerStepPayload(hasToolCalls: false))
        insertStep(db2b, idx: 2, stepType: 14, status: 3, metadata: stepMetaBlob(createdAt: t2Start))
        insertStep(db2b, idx: 3, stepType: 132, status: 2, metadata: stepMetaBlob(createdAt: t2Start + 1))
        sqlite3_close(db2b)
        let store2b = AgentUsageStore()
        let cursor2b = AgentLogCursor(path: s2bPath, provider: .antigravity)
        poll(cursor2b, into: store2b, now: Date(timeIntervalSince1970: TimeInterval(t2Start + 2)))
        suite.expect(store2b.turns[s2bPath] != nil
                        && store2b.turns[s2bPath]?.started == Date(timeIntervalSince1970: TimeInterval(t2Start)),
                     "S2b: multi-turn cold replay keeps Turn 2 open with Turn 2 start timestamp")
    }

    private static func discoveryPollingAndArchive(_ suite: TestSuite) {
        let tempHome = FileManager.default.temporaryDirectory.appending(path: "vorss-agy-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempHome) }
        let cliRoot = tempHome.appending(path: ".gemini/antigravity-cli/conversations", directoryHint: .isDirectory)
        let ideRoot = tempHome.appending(path: ".gemini/antigravity-ide/conversations", directoryHint: .isDirectory)
        let appRoot = tempHome.appending(path: ".gemini/antigravity/conversations", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: cliRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: ideRoot, withIntermediateDirectories: true)

        let roots = AgentLogRoot.antigravityRoots(home: tempHome)
        suite.expect(roots.map(\.url.path) == [
            AgentLogRoot.canonical(cliRoot).path,
            AgentLogRoot.canonical(ideRoot).path,
            AgentLogRoot.canonical(appRoot).path,
        ], "antigravityRoots lists CLI, IDE and App conversation folders")

        let cliMatch = AgentLogRoot(provider: .antigravity, url: AgentLogRoot.canonical(cliRoot))
        suite.expect(cliMatch.accepts(cliMatch.url.appending(path: "a.db").path)
                        && !cliMatch.accepts(cliMatch.url.appending(path: ".hidden.db").path)
                        && !cliMatch.accepts(cliMatch.url.appending(path: "a.db-wal").path)
                        && !cliMatch.accepts(cliMatch.url.appending(path: "nested/a.db").path)
                        && AgentLogReader.isLog(cliMatch.url.appending(path: "a.db").path)
                        && AgentLogReader.isLog(cliMatch.url.appending(path: "a.db-wal").path),
                     "root accepts only direct .db files while file events wake on .db and .db-wal")

        let now = Date()
        let ts = Int64(now.timeIntervalSince1970)
        let cliDB = cliRoot.appending(path: "cli-1.db").path
        let ideDB = ideRoot.appending(path: "ide-1.db").path
        let cliSubDB = cliRoot.appending(path: "cli-sub.db").path

        let dbCLI = createDB(at: cliDB, wal: true)
        insertBlob(dbCLI, sql: "INSERT INTO trajectory_metadata_blob (id, data) VALUES (?, ?)",
                   text: "main", blob: trajectoryMetaBlob(workspaceURI: "file:///Users/me/code/cli-proj", cascadeID: "cli-1"))
        insertBlob(dbCLI, sql: "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)",
                   idx: 0, extraInts: [14, 3], blob: stepMetaBlob(createdAt: ts - 10))
        insertBlob(dbCLI, sql: "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)",
                   idx: 1, extraInts: [15, 2], blob: stepMetaBlob(createdAt: ts - 5, responseID: "r-cli-1"))
        insertBlob(dbCLI, sql: "INSERT INTO gen_metadata (idx, data, size) VALUES (?, ?, 0)",
                   idx: 0, blob: genMetadataBlob(model: "gemini-4-neon", input: 1000, output: 500, cacheRead: 0, thinking: 0, responseID: "r-cli-1"))

        let dbIDE = createDB(at: ideDB, wal: false)
        insertBlob(dbIDE, sql: "INSERT INTO trajectory_metadata_blob (id, data) VALUES (?, ?)",
                   text: "main", blob: trajectoryMetaBlob(workspaceURI: "file:///Users/me/code/ide-proj", cascadeID: "ide-1"))
        insertBlob(dbIDE, sql: "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)",
                   idx: 0, extraInts: [14, 3], blob: stepMetaBlob(createdAt: ts - 20))
        insertBlob(dbIDE, sql: "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)",
                   idx: 1, extraInts: [15, 3], blob: stepMetaBlob(createdAt: ts - 15, completedAt: ts - 14, responseID: "r-ide-1"))
        insertBlob(dbIDE, sql: "INSERT INTO gen_metadata (idx, data, size) VALUES (?, ?, 0)",
                   idx: 0, blob: genMetadataBlob(model: "gemini-4-hydrogen", input: 2000, output: 1000, cacheRead: 0, thinking: 0, responseID: "r-ide-1"))
        sqlite3_close(dbIDE)

        let dbSub = createDB(at: cliSubDB, wal: false)
        insertBlob(dbSub, sql: "INSERT INTO trajectory_metadata_blob (id, data) VALUES (?, ?)",
                   text: "main", blob: trajectoryMetaBlob(workspaceURI: "file:///Users/me/code/cli-proj", cascadeID: "cli-1") + pbString(5, "cli-1"))
        insertBlob(dbSub, sql: "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)",
                   idx: 0, extraInts: [14, 3], blob: stepMetaBlob(createdAt: ts - 8))
        insertBlob(dbSub, sql: "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)",
                   idx: 1, extraInts: [15, 3], blob: stepMetaBlob(createdAt: ts - 4, completedAt: ts - 3, responseID: "r-sub-1"))
        insertBlob(dbSub, sql: "INSERT INTO gen_metadata (idx, data, size) VALUES (?, ?, 0)",
                   idx: 0, blob: genMetadataBlob(model: "gemini-3.8-flash", input: 4000, output: 1000, cacheRead: 0, thinking: 0, responseID: "r-sub-1"))
        sqlite3_close(dbSub)

        let discovered = AgentLogReader.discover(AgentLogRoot.all(home: tempHome, providers: [.antigravity]),
                                                 since: now.addingTimeInterval(-3600))
        suite.expect(Set(discovered.map(\.path)) == Set([AgentLogRoot.canonical(URL(fileURLWithPath: cliDB)).path,
                                                          AgentLogRoot.canonical(URL(fileURLWithPath: ideDB)).path,
                                                          AgentLogRoot.canonical(URL(fileURLWithPath: cliSubDB)).path]),
                     "discover finds Antigravity DBs across both CLI and IDE roots")

        let host = AgentUsageReadTests.Host()
        host.home = tempHome
        host.start(session: 1, providers: [.antigravity], cancellation: AgentUsageReadTests.Cancellation())
        suite.expect(host.store.records.count == 3 && host.snapshot.seen == [.antigravity]
                        && host.snapshot.usage(.today).projects.map(\.name).sorted() == ["cli-proj", "ide-proj"],
                     "service startup discovers and aggregates CLI, IDE and subagent DBs")
        let canonicalCLI = AgentLogRoot.canonical(URL(fileURLWithPath: cliDB)).path
        suite.expect(host.store.turns[canonicalCLI] != nil && host.store.turns.count == 1,
                     "only root active conversation opens a live turn; subagent does not duplicate turns")
        suite.expect(host.store.saved.records.isEmpty && host.store.saved.turns.isEmpty && host.progressMark == 0,
                     "Antigravity DB records and turns stay out of the binary archive like OpenCode")

        // Live WAL update picked up via filesChanged on -wal while write handle is open.
        sqlite3_exec(dbCLI, "UPDATE steps SET status = 3 WHERE idx = 1;", nil, nil, nil)
        insertBlob(dbCLI, sql: "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)",
                   idx: 2, extraInts: [15, 3], blob: stepMetaBlob(createdAt: ts, completedAt: ts + 1, responseID: "r-cli-2"))
        insertBlob(dbCLI, sql: "INSERT INTO gen_metadata (idx, data, size) VALUES (?, ?, 0)",
                   idx: 1, blob: genMetadataBlob(model: "gemini-4-neon", input: 500, output: 100, cacheRead: 0, thinking: 0, responseID: "r-cli-2"))
        host.filesChanged([canonicalCLI + "-wal"], rescan: false)
        sqlite3_close(dbCLI)
        suite.expect(host.store.records.count == 4 && host.store.turns.isEmpty,
                     "file event on -wal reads appended Antigravity generation and settles turn")

        let archive = AgentUsageArchive.Contents(providers: [.antigravity, .codex], store: AgentUsageStore.Saved(), cursors: [])
        let decoded = AgentUsageArchive.decode(AgentUsageArchive.encode(archive, build: "1.0-1"), build: "1.0-1")
        suite.expect(decoded?.providers == [.antigravity, .codex], "archive round-trips .antigravity provider set")
    }

    private static func settingsAndUITiles(_ suite: TestSuite) {
        suite.expect(Defaults.registeredDefaults[DefaultsKey.notchAgentsAntigravity] as? Bool == true,
                     "Antigravity provider defaults to enabled")
        let domain = "vorss.tests.antigravity.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        suite.expect(NotchAgentSupport.providers(in: defaults).contains(.antigravity)
                        && NotchAgentSupport.readers(in: defaults).contains(.antigravity),
                     "enabled Antigravity appears in providers and readers")
        defaults.set(false, forKey: DefaultsKey.notchAgentsAntigravity)
        suite.expect(!NotchAgentSupport.providers(in: defaults).contains(.antigravity)
                        && !NotchAgentSupport.readers(in: defaults).contains(.antigravity),
                     "disabled Antigravity leaves providers and readers")

        let tiles = NotchAgentSupport.tiles(cards: [.limits, .spend, .trend, .models, .projects, .live],
                                            providers: [.antigravity])
        suite.expect(tiles.contains(NotchAgentTile(card: .limits, provider: .antigravity))
                        && tiles.contains(NotchAgentTile(card: .spend, provider: nil))
                        && tiles.contains(NotchAgentTile(card: .models, provider: nil)),
                     "Antigravity gets its own card alongside Spend, Trend, Models, Projects and Live")
    }
}
