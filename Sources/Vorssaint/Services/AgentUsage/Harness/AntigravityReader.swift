// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

/// Parses compact usage and turn events emitted by `AgentAntigravityReader`.
struct AntigravityReader: AgentHarnessReader {
    var provider: AgentProvider { .antigravity }

    func parse(_ line: Data, state: inout AgentLogState, now: Date) -> [AgentLogEntry] {
        guard let json = AgentLogParser.object(line),
              let type = json["type"] as? String else { return [] }

        if type == "reset" {
            state = AgentLogState()
            return [.reset(now)]
        }

        if let session = json["session"] as? String, !session.isEmpty {
            state.session = AgentLogParser.native(session)
        }
        if let project = json["project"] as? String, !project.isEmpty {
            state.project = AgentLogParser.native(project)
        }
        if let parent = json["parent"] as? String {
            state.parentSession = AgentLogParser.native(parent)
        }

        switch type {
        case "turn":
            guard let event = json["event"] as? String else { return [] }
            let date = AgentLogParser.seconds(json["timestamp"]) ?? now
            if !state.parentSession.isEmpty {
                return event == "active" ? [.turnActive(date)] : []
            }
            switch event {
            case "began":
                state.turnOpen = true
                var entries: [AgentLogEntry] = [.turnBegan(date)]
                if !state.project.isEmpty || !state.model.isEmpty {
                    entries.append(.turnContext(model: state.model, project: state.project))
                }
                return entries
            case "active":
                state.turnOpen = true
                return [.turnActive(date)]
            case "ended":
                state.turnOpen = false
                let completed = json["completed"] as? Bool ?? true
                let duration = (json["duration"] as? NSNumber)?.doubleValue
                return [.turnEnded(date, completed: completed, duration: duration)]
            default:
                return []
            }

        case "usage":
            let input = AgentLogParser.int(json["input"])
            let cacheRead = AgentLogParser.int(json["cache_read"])
            let output = AgentLogParser.int(json["output"])
            let reasoning = AgentLogParser.int(json["reasoning"])
            let tokens = AgentTokens(input: input, cacheWrite: 0, cacheRead: cacheRead,
                                     output: output, reasoning: reasoning)
            guard tokens.total > 0 else { return [] }

            let model = AgentLogParser.native(json["model"] as? String ?? "")
            if !model.isEmpty { state.model = model }
            let date = AgentLogParser.seconds(json["timestamp"]) ?? now
            let fallbackTime = json["fallback_time"] as? Bool ?? false
            let billable = AgentBillable(tokens: tokens, hasEventTimestamp: !fallbackTime)
            let priced = AgentPricing.cost(billable, model: model, at: fallbackTime ? nil : date)

            let idx = (json["idx"] as? NSNumber)?.int64Value ?? 0
            let responseID = json["response_id"] as? String ?? ""
            let suffix = responseID.isEmpty ? "\(idx)" : "\(idx):\(responseID)"
            let key = "antigravity:\(state.session):\(suffix)"
            let record = AgentUsageRecord(provider: .antigravity, date: date, model: model,
                                          project: state.project, session: state.session,
                                          tokens: tokens, cost: priced.cost, savings: priced.savings)
            return [.usage(key: key, record: record, billable: billable)]

        default:
            return []
        }
    }
}
