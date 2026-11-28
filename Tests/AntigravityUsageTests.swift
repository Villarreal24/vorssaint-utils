// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import SQLite3

/// Antigravity (Agy CLI, Antigravity IDE, and Antigravity App) usage tracking
/// and Google Gemini API pricing.
enum AntigravityUsageTests {
    static func run(_ suite: TestSuite) {
        geminiPricing(suite)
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
}
