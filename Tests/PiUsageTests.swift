// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

/// Pi, Gentle-Pi and Gentle-Agents usage counts with Claude's or Codex's API
/// value, history and models, and with nothing that describes those accounts.
enum PiUsageTests {
    private static let now = AgentTimestamp.parse("2026-11-23T18:00:00.000Z")!
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private static let header = #"{"type":"session","version":3,"id":"pi-session-1","timestamp":"2026-11-23T14:00:00.000Z","cwd":"/Users/me/code/shop"}"#

    private static func message(id: String, response: String?, model: String = "claude-sonnet-5-5", at time: String = "2026-11-23T15:00:00.000Z",
                                input: Int = 4, output: Int = 100, read: Int = 1000, write: Int = 500,
                                cost: String = #""cost":{"total":1.5}"#, provider: String = "anthropic") -> String {
        let responseField = response.map { #","responseId":"\#($0)""# } ?? ""
        return #"{"type":"message","id":"\#(id)","parentId":"x","timestamp":"\#(time)","message":{"role":"assistant","provider":"\#(provider)","model":"\#(model)","usage":{"input":\#(input),"output":\#(output),"cacheRead":\#(read),"cacheWrite":\#(write),"reasoning":30,\#(cost)},"stopReason":"toolUse"\#(responseField)}}"#
    }

    private static func warm(id: String, model: String = "claude-sonnet-5-5", at time: String = "2026-11-23T15:10:00.000Z",
                             cost: String = #""cost":{"total":0.11}"#) -> String {
        #"{"type":"usage","id":"\#(id)","parentId":"x","timestamp":"\#(time)","kind":"cache_warm","provider":"anthropic","model":"\#(model)","usage":{"input":2,"output":1,"cacheRead":900,"cacheWrite":0,\#(cost)}}"#
    }

    private static func parse(_ lines: [String], into store: AgentUsageStore, file: String, state: inout AgentLogState) {
        for text in lines {
            let entries = PiReader().parse(Data(text.utf8), state: &state, now: now)
            store.apply(entries, file: file, provider: .pi, tracksTurns: false, modified: now, now: now)
        }
    }

    private static func claude(_ store: AgentUsageStore, key: String, model: String, cost: Double, output: Int, at date: Date? = nil) {
        let tokens = AgentTokens(input: 10, cacheWrite: 0, cacheRead: 0, output: output)
        let record = AgentUsageRecord(provider: .claude, date: date ?? now.addingTimeInterval(-3 * 3600), model: model,
                                      project: "shop", session: "c1", tokens: tokens, cost: cost, savings: 0)
        store.apply([.usage(key: key, record: record, billable: AgentBillable(tokens: tokens))], file: "/claude/c1.jsonl",
                    provider: .claude, tracksTurns: true, modified: now, now: now)
    }

    private static func codex(_ store: AgentUsageStore, key: String, model: String, cost: Double, output: Int, at date: Date? = nil) {
        let tokens = AgentTokens(input: 20, cacheWrite: 0, cacheRead: 100, output: output)
        let record = AgentUsageRecord(provider: .codex, date: date ?? now.addingTimeInterval(-3 * 3600), model: model,
                                      project: "shop", session: "x1", tokens: tokens, cost: cost, savings: 0)
        store.apply([.usage(key: key, record: record, billable: AgentBillable(tokens: tokens))], file: "/codex/x1.jsonl",
                    provider: .codex, tracksTurns: true, modified: now, now: now)
    }

    private static func snapshot(_ store: AgentUsageStore,
                                 providers: Set<AgentProvider> = [.claude, .pi]) -> AgentUsageSnapshot {
        store.snapshot(plans: [:], providers: providers, now: now, calendar: calendar)
    }

    static func run(_ suite: TestSuite) {
        let close = { (a: Double, b: Double) in abs(a - b) < 1e-9 }

        // The reported case: Claude Code $10.39 plus Pi $2.11 is $12.50 in one card.
        let store = AgentUsageStore()
        claude(store, key: "claude:a:1", model: "claude-sonnet-5-5", cost: 10.39, output: 700)
        var state = AgentLogState()
        parse([header,
               message(id: "m1", response: "msg_1", cost: #""cost":{"total":1.5}"#),
               warm(id: "w1", cost: #""cost":{"total":0.11}"#),
               message(id: "m2", response: "msg_2", model: "claude-opus-5-5", cost: #""cost":{"total":0.5}"#)],
              into: store, file: "/pi/a.jsonl", state: &state)
        var today = snapshot(store).usage(.today)
        suite.expect(close(today.total.cost, 12.5), "Claude Code and Pi add up to one API value: \(today.total.cost)")
        suite.expect(today.total.tokens.total == (10 + 700) + (4 + 100 + 1000 + 500) + (2 + 1 + 900) + (4 + 100 + 1000 + 500),
                     "tokens from both agents are summed exactly, reasoning not counted twice: \(today.total.tokens.total)")
        suite.expect(today.byProvider[.claude]?.cost == today.total.cost && today.byProvider[.pi] == nil,
                     "Pi shows under Claude's card, not as an agent of its own")
        suite.expect(snapshot(store).days.last?.byProvider[.claude].map { close($0.cost, 12.5) } == true,
                     "the trend counts Pi with Claude")
        suite.expect(today.projects.first { $0.name == "shop" }.map { close($0.totals.cost, 12.5) } == true,
                     "projects count Pi's folder")

        // Models: the same model joins, other versions stay apart.
        claude(store, key: "claude:a:2", model: "claude-opus-4-1", cost: 1, output: 10)
        today = snapshot(store).usage(.today)
        let names = today.models.map(\.name)
        suite.expect(names.filter { $0 == AgentPricing.displayName("claude-sonnet-5-5") }.count == 1,
                     "the same Sonnet from both agents is one row: \(names)")
        suite.expect(AgentPricing.displayName("claude-opus-5-5") != AgentPricing.displayName("claude-opus-4-1")
                     && names.contains(AgentPricing.displayName("claude-opus-5-5"))
                     && names.contains(AgentPricing.displayName("claude-opus-4-1")), "Opus versions stay separate: \(names)")
        suite.expect(today.models.first { $0.name == AgentPricing.displayName("claude-sonnet-5-5") }
                        .map { close($0.totals.cost, 10.39 + 1.5 + 0.11) } == true, "the Sonnet row holds both agents' cost")

        // Harnesses: same model, two origins, two rows; Spending stays combined.
        let harnesses = today.harnesses
        suite.expect(harnesses.map(\.name).sorted() == ["Claude Code", "Pi"], "Harnesses lists Claude Code and Pi apart: \(harnesses.map(\.name))")
        suite.expect(harnesses.first { $0.name == "Claude Code" }.map { close($0.totals.cost, 10.39 + 1) && $0.totals.tokens.total == 710 + 20 } == true,
                     "the Claude Code row holds only Claude Code's cost and tokens")
        suite.expect(harnesses.first { $0.name == "Pi" }.map { close($0.totals.cost, 2.11) && $0.totals.tokens.total == 1604 + 903 + 1604 } == true,
                     "the Pi row holds only Pi's cost and exact tokens")
        suite.expect(close(harnesses.reduce(0.0) { $0 + $1.totals.cost }, today.total.cost), "Harnesses add up to Spending")
        suite.expect(AgentUsageStore().snapshot(plans: [:], providers: [.claude, .pi], now: now, calendar: calendar)
                        .usage(.today).harnesses.isEmpty, "Harnesses is empty without use")

        // Periods: a record from last month is outside today and the week.
        let old = AgentUsageStore()
        parse([header, message(id: "o1", response: "msg_old", at: "2026-10-30T15:00:00.000Z")], into: old, file: "/pi/old.jsonl", state: &state)
        let oldSnapshot = snapshot(old)
        suite.expect(oldSnapshot.usage(.today).total.cost == 0 && oldSnapshot.usage(.week).total.cost == 0,
                     "an old Pi reply is outside today and the week")
        let week = AgentUsageStore()
        parse([header, message(id: "w1", response: "msg_wk", at: "2026-11-19T15:00:00.000Z")], into: week, file: "/pi/week.jsonl", state: &state)
        let weekSnapshot = snapshot(week)
        suite.expect(weekSnapshot.usage(.today).total.cost == 0 && close(weekSnapshot.usage(.week).total.cost, 1.5)
                     && close(weekSnapshot.usage(.month).total.cost, 1.5), "a reply from four days ago counts for the week and month")

        // Duplicates: a copied, reopened or forked session counts once.
        let dup = AgentUsageStore()
        var other = AgentLogState()
        parse([header, message(id: "m1", response: "msg_1")], into: dup, file: "/pi/a.jsonl", state: &state)
        parse([header, message(id: "m1", response: "msg_1"), message(id: "m9", response: nil), warm(id: "w1")],
              into: dup, file: "/pi/fork.jsonl", state: &other)
        parse([warm(id: "w1")], into: dup, file: "/pi/fork2.jsonl", state: &other)
        suite.expect(dup.records.count == 3, "copied replies and warm-ups count once: \(dup.records.count)")
        suite.expect(close(snapshot(dup).usage(.today).total.cost, 1.5 + 1.5 + 0.11), "duplicates add no cost")

        // Two agents' replies never collapse into each other, even with the same ids and model.
        let both = AgentUsageStore()
        let tokens = AgentTokens(input: 4, cacheWrite: 500, cacheRead: 1000, output: 100)
        both.apply([.usage(key: "claude:msg_1:", record: AgentUsageRecord(provider: .claude, date: now.addingTimeInterval(-3600),
                       model: "claude-sonnet-5-5", project: "shop", session: "c", tokens: tokens, cost: 2, savings: 0),
                       billable: AgentBillable(tokens: tokens))], file: "/claude/c.jsonl", provider: .claude, tracksTurns: true,
                   modified: now, now: now)
        parse([header, message(id: "m1", response: "msg_1")], into: both, file: "/pi/a.jsonl", state: &state)
        suite.expect(both.records.count == 2 && close(snapshot(both).usage(.today).total.cost, 3.5),
                     "the same model and response id from another agent stays separate")

        // Other providers and empty replies are not counted.
        let skipped = AgentUsageStore()
        parse([header, message(id: "x1", response: "r", provider: "google"),
               message(id: "x1b", response: "rb", provider: "unknown"),
               message(id: "x2", response: "r2", input: 0, output: 0, read: 0, write: 0, cost: #""cost":{"total":0}"#)],
              into: skipped, file: "/pi/s.jsonl", state: &state)
        suite.expect(skipped.records.isEmpty, "only billed Anthropic and OpenAI/Codex replies count")

        // Codex + Gentle-Shell (openai & openai-codex) + Gentle-Agents subagents.
        let codexStore = AgentUsageStore()
        codex(codexStore, key: "codex:cli:1", model: "gpt-6-luna", cost: 0.45, output: 200)
        var mainState = AgentLogState()
        parse([header,
               message(id: "g1", response: "resp_1", model: "gpt-6.2-sol", input: 565, output: 211, read: 217_344, write: 0,
                       cost: #""cost":{"total":6.0}"#, provider: "openai"),
               message(id: "g2", response: "resp_2", model: "gpt-6.2-sol", input: 400, output: 150, read: 100_000, write: 0,
                       cost: #""cost":{"total":1.2}"#, provider: "openai-codex")],
              into: codexStore, file: "/pi/sessions/main.jsonl", state: &mainState)
        var subState = AgentLogState()
        parse([#"{"type":"session","version":3,"id":"sub-1","timestamp":"2026-11-23T14:30:00.000Z","cwd":"/Users/me/code/shop"}"#,
               message(id: "s1", response: "resp_sub_1", model: "gpt-6-luna", input: 19_184, output: 1452, read: 11_264, write: 0,
                       cost: #""cost":{"total":0.35}"#, provider: "openai")],
              into: codexStore, file: "/pi/gentle-agents/sessions/sub.jsonl", state: &subState)
        let codexToday = snapshot(codexStore, providers: [.codex, .piCodex]).usage(.today)
        suite.expect(close(codexToday.total.cost, 8.0),
                     "Codex CLI, Gentle-Shell main sessions and subagents add up to one Codex API value: \(codexToday.total.cost)")
        suite.expect(codexToday.byProvider[.codex].map { close($0.cost, 8.0) } == true && codexToday.byProvider[.piCodex] == nil,
                     "Pi Codex usage shows under Codex's card, not as an agent of its own")
        suite.expect(snapshot(codexStore, providers: [.codex, .piCodex]).days.last?.byProvider[.codex].map { close($0.cost, 8.0) } == true,
                     "the trend counts Pi Codex usage with Codex")
        suite.expect(codexToday.models.first { $0.name == AgentPricing.displayName("gpt-6.2-sol") }
                        .map { close($0.totals.cost, 7.2) } == true,
                     "GPT-6.2 Sol combines openai and openai-codex replies from Pi")
        suite.expect(codexToday.models.first { $0.name == AgentPricing.displayName("gpt-6-luna") }
                        .map { close($0.totals.cost, 0.8) } == true,
                     "GPT-6 Luna combines Codex CLI and gentle-agents subagents into one model row")
        suite.expect(codexToday.harnesses.map(\.name).sorted() == ["Codex", "Pi"],
                     "Harnesses lists Codex and Pi apart: \(codexToday.harnesses.map(\.name))")
        suite.expect(codexToday.harnesses.first { $0.name == "Codex" }.map { close($0.totals.cost, 0.45) } == true
                     && codexToday.harnesses.first { $0.name == "Pi" }.map { close($0.totals.cost, 7.55) } == true,
                     "Harnesses splits Codex CLI ($0.45) and Pi/Gentle-Shell ($7.55) accurately")

        // Mixed file with Anthropic + OpenAI/Codex respects independent Claude and Codex toggles,
        // and combines both Pi streams into one Pi row in Harnesses when both are on.
        let combined = AgentUsageStore()
        claude(combined, key: "claude:m:1", model: "claude-sonnet-5-5", cost: 2.0, output: 100)
        codex(combined, key: "codex:m:1", model: "gpt-6-luna", cost: 0.5, output: 100)
        var mixedState = AgentLogState()
        parse([header,
               message(id: "ma", response: "resp_ma", model: "claude-sonnet-5-5", cost: #""cost":{"total":1.0}"#, provider: "anthropic"),
               message(id: "mo", response: "resp_mo", model: "gpt-6.2-sol", cost: #""cost":{"total":3.0}"#, provider: "openai")],
              into: combined, file: "/pi/mixed.jsonl", state: &mixedState)
        let codexOnlySnap = snapshot(combined, providers: [.codex, .piCodex])
        suite.expect(close(codexOnlySnap.usage(.today).total.cost, 3.5) && !codexOnlySnap.seen.contains(.claude),
                     "with Claude off and Codex on, only Codex and Pi Codex usage count")
        let claudeOnlySnap = snapshot(combined, providers: [.claude, .pi])
        suite.expect(close(claudeOnlySnap.usage(.today).total.cost, 3.0) && !claudeOnlySnap.seen.contains(.codex),
                     "with Codex off and Claude on, only Claude and Pi Anthropic usage count")
        let allSnap = snapshot(combined, providers: [.claude, .codex, .pi, .piCodex]).usage(.today)
        suite.expect(allSnap.harnesses.map(\.name).sorted() == ["Claude Code", "Codex", "Pi"]
                     && allSnap.harnesses.first { $0.name == "Pi" }.map { close($0.totals.cost, 4.0) } == true
                     && close(allSnap.harnesses.reduce(0.0) { $0 + $1.totals.cost }, 6.5),
                     "Harnesses combines Pi Anthropic and Pi Codex into one Pi row alongside Claude Code and Codex")

        // Pi Codex leaves Codex's burn rate, activity, live turns and limits alone.
        let codexAlone = AgentUsageStore()
        codex(codexAlone, key: "codex:n:1", model: "gpt-6-luna", cost: 0.45, output: 100)
        let codexBefore = snapshot(codexAlone, providers: [.codex, .piCodex])
        let codexMixed = AgentUsageStore()
        codex(codexMixed, key: "codex:n:1", model: "gpt-6-luna", cost: 0.45, output: 100)
        var recentCodexState = AgentLogState()
        parse([header, message(id: "nc1", response: "nc1", model: "gpt-6.2-sol", at: "2026-11-23T17:50:00.000Z",
                               cost: #""cost":{"total":2.5}"#, provider: "openai")],
              into: codexMixed, file: "/pi/nc.jsonl", state: &recentCodexState)
        let codexAfter = snapshot(codexMixed, providers: [.codex, .piCodex])
        suite.expect(codexBefore.burnRate == codexAfter.burnRate && codexBefore.lastActivity == codexAfter.lastActivity
                     && codexBefore.live == codexAfter.live && codexBefore.limits == codexAfter.limits,
                     "Pi Codex leaves Codex burn rate, activity, live turns and limits alone")

        // Archive round-trip preserves Pi Codex recorded costs across repricing.
        let savedCodex = AgentUsageArchive.encode(.init(providers: [.codex, .piCodex], store: codexStore.saved, cursors: []), build: "1.0-1")
        let restoredCodex = AgentUsageArchive.decode(savedCodex, build: "1.0-1")
        suite.expect(restoredCodex != nil && restoredCodex?.store == codexStore.saved, "Pi Codex records survive the archive round trip")
        if let restoredCodex {
            let resumedCodex = AgentUsageStore(saved: restoredCodex.store)
            resumedCodex.reprice()
            let piCodexCost = resumedCodex.records.filter { $0.provider == .piCodex }.reduce(0.0) { $0 + ($1.cost ?? 0) }
            suite.expect(close(piCodexCost, 7.55) && resumedCodex.records.filter { $0.provider == .piCodex }.allSatisfy(\.reportedCost),
                         "repricing after relaunch keeps Pi Codex recorded costs: \(piCodexCost)")
        }

        // Costs: recorded wins; missing or invalid falls back to the catalog, then to partial USD.
        let costs = AgentUsageStore()
        parse([header,
               message(id: "c1", response: "c1", model: "pi-unlisted-model", cost: #""cost":{"total":0.75}"#),
               message(id: "c2", response: "c2", model: "pi-unlisted-model", cost: #""cost":{"total":-1}"#),
               message(id: "c3", response: "c3", model: "pi-unlisted-model", cost: #""cost":{"total":"high"}"#),
               message(id: "c4", response: "c4", model: "pi-unlisted-model", cost: #""note":1"#),
               message(id: "c5", response: "c5", model: "pi-unlisted-model", cost: #""cost":{"total":0}"#)],
              into: costs, file: "/pi/c.jsonl", state: &state)
        suite.expect(costs.records.map(\.cost) == [0.75, nil, nil, nil, nil], "recorded cost is kept and unusable ones stay unpriced: \(costs.records.map(\.cost))")
        let partial = snapshot(costs).usage(.today)
        suite.expect(!partial.fullyPriced && close(partial.total.cost, 0.75) && partial.total.tokens.total == 5 * 1604,
                     "unpriced replies keep their tokens and mark the USD as partial")
        let listed = AgentUsageStore()
        parse([header, message(id: "k1", response: "k1", cost: #""note":1"#)], into: listed, file: "/pi/k.jsonl", state: &state)
        var listBill = AgentBillable(); listBill.tokens = AgentTokens(input: 4, cacheWrite: 500, cacheRead: 1000, output: 100)
        suite.expect(listed.records.first?.cost == AgentPricing.cost(listBill, model: "claude-sonnet-5-5").cost
                     && listed.records.first?.reportedCost == false, "a missing cost uses the catalog when it knows the model")

        // Restart and repricing keep the recorded cost.
        let saved = AgentUsageArchive.encode(.init(providers: [.claude, .pi], store: store.saved, cursors: []), build: "1.0-1")
        let restored = AgentUsageArchive.decode(saved, build: "1.0-1")
        suite.expect(restored != nil && restored?.store == store.saved, "Pi records survive the archive round trip")
        if let restored {
            let resumed = AgentUsageStore(saved: restored.store)
            resumed.reprice()
            let piCost = resumed.records.filter { $0.provider == .pi }.reduce(0.0) { $0 + ($1.cost ?? 0) }
            suite.expect(close(piCost, 2.11) && resumed.records.filter { $0.provider == .pi }.allSatisfy(\.reportedCost),
                         "a relaunch with new prices keeps what Pi recorded: \(piCost)")
        }
        store.reprice()
        suite.expect(close(store.records.filter { $0.provider == .pi }.reduce(0.0) { $0 + ($1.cost ?? 0) }, 2.11),
                     "repricing leaves recorded costs alone")

        // Nothing about the account or the present changes.
        let alone = AgentUsageStore()
        claude(alone, key: "claude:a:1", model: "claude-sonnet-5-5", cost: 10.39, output: 700)
        let before = snapshot(alone)
        let mixed = AgentUsageStore()
        claude(mixed, key: "claude:a:1", model: "claude-sonnet-5-5", cost: 10.39, output: 700)
        parse([header, message(id: "n1", response: "n1", at: "2026-11-23T17:50:00.000Z")], into: mixed, file: "/pi/n.jsonl", state: &state)
        let after = snapshot(mixed)
        suite.expect(before.claudeBlock == after.claudeBlock && before.burnRate == after.burnRate
                     && before.lastActivity == after.lastActivity && before.live == after.live && before.limits == after.limits,
                     "Pi leaves the Claude window, burn rate, activity, live turns and limits alone")
        suite.expect(AgentClaudeAppUsage.sessionStart(mixed.records, samples: []) == AgentClaudeAppUsage.sessionStart(alone.records, samples: []),
                     "Pi does not place the Claude session start")
        let plain = snapshot(alone).usage(.today)
        suite.expect(close(plain.total.cost, 10.39) && plain.total.tokens.total == 710, "without Pi sessions Claude's numbers are unchanged")

        // Incremental reads: a log read in two steps counts each reply once.
        let folder = FileManager.default.temporaryDirectory.appending(path: "vorss-pi-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let log = folder.appending(path: "2026-11-23T14-00-00-000Z_pi.jsonl")
        let incremental = AgentUsageStore()
        let cursor = AgentLogCursor(path: log.path, provider: .pi)
        func readMore() {
            AgentLogReader.readAppended(cursor) { line in
                let entries = PiReader().parse(line, state: &cursor.state, now: now)
                incremental.apply(entries, file: cursor.path, provider: .pi, tracksTurns: cursor.tracksTurns,
                                  parent: cursor.parent, modified: cursor.modified, now: now)
            }
        }
        try? Data(([header, message(id: "i1", response: "i1")].joined(separator: "\n") + "\n").utf8).write(to: log)
        readMore()
        let half = message(id: "i2", response: "i2")
        if let handle = try? FileHandle(forWritingTo: log) {
            handle.seekToEndOfFile()
            handle.write(Data((String(half.prefix(60))).utf8))
            try? handle.close()
        }
        readMore()
        suite.expect(incremental.records.count == 1, "a reply still being written waits for its line to end")
        if let handle = try? FileHandle(forWritingTo: log) {
            handle.seekToEndOfFile()
            handle.write(Data((String(half.dropFirst(60)) + "\n").utf8))
            try? handle.close()
        }
        readMore()
        suite.expect(incremental.records.count == 2 && close(snapshot(incremental).usage(.today).total.cost, 3.0)
                     && incremental.records.allSatisfy { $0.project == "shop" && $0.session == "pi-session-1" },
                     "appended replies are read once with the session's folder")

        // Roots: the six default folders (sessions + gentle-agents/sessions),
        // read when Claude or Codex is on.
        let home = URL(fileURLWithPath: "/tmp/vorss-home-none")
        let roots = AgentLogRoot.piRoots(home: home).map { $0.url.path }
        suite.expect(roots.count == 6
                     && roots[0].hasSuffix(".local/share/gentle-shell/install/agent/sessions")
                     && roots[1].hasSuffix(".local/share/gentle-shell/install/agent/gentle-agents/sessions")
                     && roots[2].hasSuffix(".gentle-shell/agent/sessions")
                     && roots[3].hasSuffix(".gentle-shell/agent/gentle-agents/sessions")
                     && roots[4].hasSuffix(".pi/agent/sessions")
                     && roots[5].hasSuffix(".pi/agent/gentle-agents/sessions"),
                     "Gentle-Pi, Gentle-Agents and Pi session folders are all read: \(roots)")
        suite.expect(AgentLogRoot.all(home: home, providers: [.codex, .piCodex]).contains { $0.provider == .pi },
                     "Pi roots are discovered when Codex is on even with Claude off")
        let domain = "com.vorssaint.tests.pi-usage.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        suite.expect(NotchAgentSupport.readers(in: defaults).contains(.pi)
                     && NotchAgentSupport.readers(in: defaults).contains(.piCodex)
                     && !NotchAgentSupport.providers(in: defaults).contains(.pi)
                     && !NotchAgentSupport.providers(in: defaults).contains(.piCodex),
                     "Pi follows Claude and Codex but has no switch of its own")
        defaults.set(false, forKey: DefaultsKey.notchAgentsClaude)
        suite.expect(!NotchAgentSupport.readers(in: defaults).contains(.pi)
                     && NotchAgentSupport.readers(in: defaults).contains(.piCodex),
                     "turning Claude off stops Pi Anthropic while keeping Pi Codex")
        suite.expect(NotchAgentSupport.tiles(cards: [.harnesses], providers: [.codex]).map(\.card) == [.harnesses]
                     && NotchAgentSupport.tiles(cards: [.harnesses], providers: [.copilot]).isEmpty,
                     "Harnesses stays visible while Claude or Codex is on")
        defaults.set(false, forKey: DefaultsKey.notchAgentsCodex)
        suite.expect(!NotchAgentSupport.readers(in: defaults).contains(.piCodex),
                     "Pi Codex is not read once Codex is off")
    }
}
