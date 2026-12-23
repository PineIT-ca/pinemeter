import Foundation
import XCTest
@testable import Pinemeter

final class BrokerModelOnboardingTests: XCTestCase {
    private let now = BrokerFixture.now
    private let haiku = "claude-haiku-5-5"
    private let sonnet = "claude-sonnet-5-5"
    private let luna = "gpt-6-luna"

    /// A new model must have an established model in the next two chain positions.
    private func violations(_ chain: [BrokerCandidate], established: Set<String>) -> [Int] {
        chain.indices.filter { index in
            !established.contains(chain[index].model) && chain[index].id != "t3:pi/default" &&
                !chain.dropFirst(index + 1).prefix(2).contains { established.contains($0.model) }
        }
    }

    func test_onboardingRule_flagsUnsafePlacements() {
        for (models, expected) in [
            (["new"], [0]), (["est", "new"], [1]),
            (["new", "new2", "new3", "est"], [0]),
            (["est", "new", "est"], []), (["new", "new2", "est"], []),
        ] {
            let chain = models.map { BrokerCandidate(route: .auto, model: $0) }
            XCTAssertEqual(violations(chain, established: ["est"]), expected, "\(models)")
        }
    }

    private func shippedPresets() throws -> [BrokerAgentProfile] {
        let url = try XCTUnwrap(BrokerPresetManifestTests.bundledManifestURL())
        let presets = try BrokerPresetManifest.decode(from: Data(contentsOf: url)).presets
        XCTAssertEqual(presets.count, 7)
        return presets
    }

    private func establishedModels() throws -> Set<String> {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("TestSupport/broker-presets-phase27-base.json")
        let presets = try BrokerPresetManifest.decode(from: Data(contentsOf: url)).presets
        XCTAssertEqual(presets.count, 7)
        // The operator approved the permanent replacement of established Fable 5.1 (#279).
        // Opus 5.6 and Sonnet 5.6 replace 5.5 for good. The native `opus` and `sonnet`
        // aliases already resolve to them, so a 5.5 entry behind them is no fallback.
        return Set(presets.flatMap { $0.rules.roles.values.flatMap { $0.map(\.model) } })
            .union(["claude-fable-5-2", "claude-opus-5-6", "claude-sonnet-5-6"])
    }

    func test_shippedPresets_newModelsHaveEstablishedFallbacks() throws {
        let established = try establishedModels()
        var onboarded = Set<String>()
        for preset in try shippedPresets() {
            for (role, chain) in preset.rules.roles {
                onboarded.formUnion(chain.filter { $0.id != "t3:pi/default" }.map(\.model).filter { !established.contains($0) })
                XCTAssertEqual(violations(chain, established: established), [], "\(preset.name)/\(role)")
            }
        }
        XCTAssertEqual(onboarded, ["gpt-6.2-sol", "gpt-6.3-astra"])
    }

    private func expandedPolicy(_ preset: BrokerAgentProfile, established: Set<String>) -> BrokerPolicy {
        var policy = BrokerPolicy.bundledDefault
        policy.apply(preset.rules)
        let models = Set(policy.roles.values.flatMap { $0.map(\.model) }).filter {
            (established.contains($0) && $0.hasPrefix("claude-")) ||
                (!established.contains($0) && policy.agentModelAliases[$0] == nil)
        }.sorted()
        policy.t3 = .init(instanceByModel: [:], defaultInstance: "alpha")
        policy.t3Instances = ["alpha", "beta"].map { instance in
            // Codex itself plus alpha already use the two-route onboarding bound.
            let detected = models.filter { model in
                if instance == "beta", case .chatGPT? = policy.models[model]?.quota { return false }
                return true
            }
            return .init(id: instance, name: instance, boundAccountId: "acct-primary", origin: .detected,
                  driver: "claudeAgent", detectedModels: detected, lastSeenAt: now)
        }
        policy.usageLanes = [:]
        return policy
    }

    private func neutralWorld(_ policy: BrokerPolicy) -> (OracleSnapshot, BrokerDemand) {
        let reset = now.addingTimeInterval(96 * 3600)
        let oracle = BrokerFixture.oracle(accounts: [BrokerFixture.account(
            session: 0, weekly: 0, sonnet: 0, fable: 0,
            weeklyResetAt: reset, sonnetResetAt: reset, fableResetAt: reset)],
            chatGPTRows: [.init(label: "Codex weekly", usedPercent: 0, resetAt: reset,
                windowRole: .chatGPTWeekly, account: "Workspace A")], chatGPTConfigured: true)
        let keys = ["claude:acct-primary:weekly", "claude:acct-primary:sonnet",
                    "claude:acct-primary:fable", "chatgpt:Workspace A:Codex weekly"]
        let demand = BrokerDemand(historyDays: 3, historySufficient: true,
            roles: policy.roles.mapValues { _ in 100 }, pools: Dictionary(uniqueKeysWithValues: keys.map {
                ($0, BrokerDemand.PoolDemand(rateMilli: 100, windowDecisions: 6, ledgerDecisions: 12))
            }))
        return (oracle, demand)
    }

    func test_shippedOnboardedModels_alwaysListEstablishedBackup() throws {
        let established = try establishedModels()
        var checked = 0
        for preset in try shippedPresets() {
            let policy = expandedPolicy(preset, established: established)
            let (oracle, _) = neutralWorld(policy)
            for (role, chain) in policy.roles {
                for index in chain.indices where !established.contains(chain[index].model) && chain[index].id != "t3:pi/default" {
                    checked += 1
                    let candidate = chain[index]
                    // Both GPT models already ship, so each can back up the other.
                    func isFallback(_ model: String) -> Bool {
                        established.contains(model) || (model != candidate.model &&
                            ["gpt-6.2-sol", "gpt-6.3-astra"].contains(model))
                    }
                    XCTAssertEqual(BrokerEngine.expandingModelChoices([candidate], policy: policy, oracle: oracle, now: now).count, 2)
                    for caller in ["claude-code", "codex"] {
                        let heads = BrokerEngine.expandingModelChoices(Array(chain.prefix(index)), policy: policy,
                            oracle: oracle, now: now)
                        var cooldowns = Dictionary(uniqueKeysWithValues: heads.map { ($0.id, now.addingTimeInterval(3600)) })
                        let pick = try BrokerEngine.decide(role: role, caller: caller, policy: policy, oracle: oracle,
                            cooldowns: cooldowns, now: now, t3: BrokerFixture.reachable("alpha", "beta"))
                        XCTAssertEqual(String(pick.model.split(separator: "/", maxSplits: 1)[1]), candidate.model,
                            "\(preset.name)/\(role)/\(caller)")
                        XCTAssertTrue(pick.backups.contains { isFallback($0.model) }, "\(preset.name)/\(role)/\(caller)")
                        for route in BrokerEngine.expandingModelChoices([candidate], policy: policy, oracle: oracle, now: now) {
                            cooldowns[route.id] = now.addingTimeInterval(3600)
                        }
                        let fallback = try BrokerEngine.decide(role: role, caller: caller, policy: policy, oracle: oracle,
                            cooldowns: cooldowns, now: now, t3: BrokerFixture.reachable("alpha", "beta"))
                        XCTAssertTrue(isFallback(String(fallback.model.split(separator: "/", maxSplits: 1)[1])))
                    }
                }
            }
        }
        XCTAssertEqual(checked, 92)
    }

    private struct Choice {
        let candidate: String
        let effort: BrokerEffort

        init(_ candidate: String, _ effort: BrokerEffort) {
            self.candidate = candidate
            self.effort = effort
        }

        func invocation(caller: String, policy: BrokerPolicy) throws -> BrokerInvocation {
            let parts = candidate.split(separator: "/", maxSplits: 1).map(String.init)
            if parts[0] == "native" {
                return .agent(model: try XCTUnwrap(policy.agentModelAliases[parts[1]]), effort: effort)
            }
            return caller == "codex" ? .agent(model: parts[1], effort: effort) : .codexExec(model: parts[1], effort: effort)
        }
    }

    func test_shippedCodingPresets_pickNeutralHeadAndFallback() throws {
        let presets = Dictionary(uniqueKeysWithValues: try shippedPresets().map { ($0.name, $0) })
        let opus = "native/claude-opus-5-6"
        let sonnet = "native/claude-sonnet-5-6"
        let astra = "codex/gpt-6.3-astra"
        let sol = "codex/gpt-6.2-sol"
        // This world has no detected T3 instances, so a Codex caller, which cannot
        // use native routes, skips the Claude entries. A nil entry means the chain
        // holds no other route that caller can use.
        let cases: [(preset: String, role: String, claude: Choice, claudeNext: Choice, codex: Choice, codexNext: Choice?)] = [
            ("Balanced", "execution", Choice(opus, .medium), Choice(sol, .high), Choice(sol, .high), Choice(astra, .medium)),
            ("Balanced", "heavy", Choice(opus, .medium), Choice(sol, .high), Choice(sol, .high), Choice(astra, .high)),
            ("Balanced (No Opus)", "execution", Choice(astra, .medium), Choice(sol, .medium), Choice(astra, .medium), Choice(sol, .medium)),
            ("Balanced (No Opus)", "heavy", Choice(astra, .high), Choice(sol, .high), Choice(astra, .high), Choice(sol, .high)),
            ("Balanced (No Fable)", "execution", Choice(opus, .medium), Choice(sol, .high), Choice(sol, .high), Choice(astra, .medium)),
            ("Balanced (No Fable)", "heavy", Choice(opus, .medium), Choice(sol, .high), Choice(sol, .high), Choice(astra, .high)),
            ("Conserve Quota", "execution", Choice(sol, .medium), Choice(sonnet, .medium), Choice(sol, .medium), nil),
            ("Offload Execution", "execution", Choice(sol, .medium), Choice(astra, .medium), Choice(sol, .medium), Choice(astra, .medium)),
            ("Offload Execution", "heavy", Choice(sol, .high), Choice(opus, .medium), Choice(sol, .high), Choice(astra, .medium)),
            ("Max Quality", "execution", Choice(opus, .high), Choice(astra, .high), Choice(astra, .high), Choice(sol, .high)),
            ("Max Quality", "heavy", Choice(opus, .high), Choice(astra, .high), Choice(astra, .high), Choice(sol, .high)),
        ]
        for row in cases {
            let preset = try XCTUnwrap(presets[row.preset])
            var policy = BrokerPolicy.bundledDefault
            policy.assignExactRules(preset.rules)
            let (oracle, demand) = neutralWorld(policy)
            let scored = try BrokerScoringEngine.scoredRole(role: row.role, policy: policy,
                oracle: oracle, demand: demand, now: now)
            let head = try XCTUnwrap(scored.rows.first)
            XCTAssertEqual(head.candidate, row.claude.candidate, "\(row.preset)/\(row.role)")
            XCTAssertTrue(head.eligible, "\(row.preset)/\(row.role)")
            XCTAssertNil(head.raise, "\(row.preset)/\(row.role)")

            let callers: [(String, Choice, Choice?)] = [
                ("claude-code", row.claude, row.claudeNext), ("codex", row.codex, row.codexNext),
            ]
            for (caller, primary, next) in callers {
                let context = "\(row.preset)/\(row.role)/\(caller)"
                let pick = try BrokerEngine.decide(role: row.role, caller: caller, policy: policy, oracle: oracle,
                    cooldowns: [:], now: now, t3: [:], demand: demand)
                XCTAssertEqual(pick.model, primary.candidate, context)
                XCTAssertEqual(pick.effort, primary.effort, context)
                XCTAssertEqual(pick.invocation, try primary.invocation(caller: caller, policy: policy), context)
                XCTAssertFalse(pick.degraded, context)
                guard let next else { continue }

                let backup = try XCTUnwrap(pick.backups.first, context)
                XCTAssertEqual(backup.candidate, next.candidate, context)
                XCTAssertEqual(backup.effort, next.effort, context)

                let cooled = try BrokerEngine.decide(role: row.role, caller: caller, policy: policy, oracle: oracle,
                    cooldowns: [primary.candidate: now.addingTimeInterval(3600)], now: now, t3: [:], demand: demand)
                XCTAssertEqual(cooled.model, next.candidate, context)
                XCTAssertEqual(cooled.invocation, try next.invocation(caller: caller, policy: policy), context)
                XCTAssertFalse(cooled.degraded, context)
            }
        }
    }

    /// Opus leads while Claude usage is on pace. When the current rate would use up
    /// the window before it resets, work moves to GPT, and it moves back once the
    /// window has caught up. No configuration changes between the states.
    func test_shippedPresets_relieveClaudeWithGPTWhenAheadOfPace() throws {
        let presets = Dictionary(uniqueKeysWithValues: try shippedPresets().map { ($0.name, $0) })
        let opus = "claude-opus-5-6"
        let sonnet = "claude-sonnet-5-6"
        let sol = "gpt-6.2-sol"
        let astra = "gpt-6.3-astra"
        let cases: [(preset: String, role: String, lead: String, relief: String)] = [
            ("Balanced", "execution", opus, sol), ("Balanced", "heavy", opus, sol),
            ("Balanced", "standard", sonnet, sol), ("Balanced", "verification", sonnet, sol),
            ("Balanced", "review", opus, astra), ("Balanced", "planning", opus, astra),
            ("Balanced", "research", opus, sol),
            ("Balanced (No Fable)", "execution", opus, sol), ("Balanced (No Fable)", "heavy", opus, sol),
            ("Max Quality", "execution", opus, astra), ("Max Quality", "heavy", opus, astra),
            ("Max Quality", "standard", opus, sol),
        ]
        for row in cases {
            var policy = BrokerPolicy.bundledDefault
            policy.assignExactRules(try XCTUnwrap(presets[row.preset]).rules)
            policy.t3Instances = [.init(id: "claudeAgent", name: "Claude", boundAccountId: "acct-primary",
                origin: .detected, driver: "claudeAgent",
                detectedModels: [opus, sonnet, "claude-fable-5-2"], lastSeenAt: now)]
            policy.usageLanes = [:]
            let (_, demand) = neutralWorld(policy)
            // 72 of 168 weekly hours and 2 of 5 session hours have passed.
            let reset = now.addingTimeInterval(96 * 3600)
            let steps: [(name: String, weekly: Double, session: Double, want: String)] = [
                ("on pace", 40, 40, row.lead),
                ("weekly ahead of pace", 60, 40, row.relief),
                ("session ahead of pace", 40, 60, row.relief),
                ("weekly over its cap", 96, 40, row.relief),
                ("back on pace", 45, 40, row.lead),
            ]
            for step in steps {
                let oracle = BrokerFixture.oracle(accounts: [BrokerFixture.account(
                    session: step.session, weekly: step.weekly, sonnet: 0, fable: 0,
                    sessionResetAt: now.addingTimeInterval(3 * 3600), weeklyResetAt: reset,
                    sonnetResetAt: reset, fableResetAt: reset)],
                    chatGPTRows: [.init(label: "Codex weekly", usedPercent: 0, resetAt: reset,
                        windowRole: .chatGPTWeekly, account: "Workspace A")], chatGPTConfigured: true)
                for caller in ["claude-code", "codex"] {
                    let context = "\(row.preset)/\(row.role)/\(caller): \(step.name)"
                    let pick = try BrokerEngine.decide(role: row.role, caller: caller, policy: policy, oracle: oracle,
                        cooldowns: [:], now: now, t3: BrokerFixture.reachable("claudeAgent", "codex"), demand: demand)
                    XCTAssertFalse(pick.degraded, context)
                    XCTAssertEqual(String(pick.model.split(separator: "/", maxSplits: 1)[1]), step.want, context)
                }
            }
        }
    }

    // Sol leads these roles to keep the work off Claude, so a cheaper Claude window
    // must not pull it back while ChatGPT is usable.
    func test_codexFirstPresets_ignoreCheaperClaudeQuota() throws {
        let presets = Dictionary(uniqueKeysWithValues: try shippedPresets().map { ($0.name, $0) })
        XCTAssertEqual(Set(presets.values.filter { !$0.rules.thresholds.preferExpiringQuota }.map(\.name)),
                       ["Conserve Quota", "Offload Execution"])
        let sol = "codex/gpt-6.2-sol"
        let cases: [(preset: String, role: String)] = [
            ("Offload Execution", "execution"), ("Offload Execution", "heavy"),
            ("Offload Execution", "standard"), ("Offload Execution", "verification"),
            ("Conserve Quota", "execution"), ("Conserve Quota", "verification"),
        ]
        var drifted = 0
        for row in cases {
            var policy = BrokerPolicy.bundledDefault
            policy.assignExactRules(try XCTUnwrap(presets[row.preset]).rules)
            var priced = policy
            priced.thresholds.preferExpiringQuota = true
            let (_, demand) = neutralWorld(policy)
            for hours in [12.0, 48, 96] {
                let reset = now.addingTimeInterval(hours * 3600)
                for chatGPT in [20.0, 50, 70] {
                    let oracle = BrokerFixture.oracle(accounts: [BrokerFixture.account(
                        session: 0, weekly: 15, sonnet: 0, fable: 0,
                        weeklyResetAt: reset, sonnetResetAt: reset, fableResetAt: now.addingTimeInterval(96 * 3600))],
                        chatGPTRows: [.init(label: "Codex weekly", usedPercent: chatGPT,
                            resetAt: now.addingTimeInterval(96 * 3600),
                            windowRole: .chatGPTWeekly, account: "Workspace A")], chatGPTConfigured: true)
                    func pick(_ policy: BrokerPolicy) throws -> String {
                        try BrokerEngine.decide(role: row.role, caller: "claude-code", policy: policy, oracle: oracle,
                            cooldowns: [:], now: now, t3: [:], demand: demand).model
                    }
                    XCTAssertEqual(try pick(policy), sol, "\(row.preset)/\(row.role), \(hours)h, ChatGPT \(chatGPT)%")
                    if try pick(priced) != sol { drifted += 1 }
                }
            }
        }
        XCTAssertGreaterThan(drifted, 0, "no case reaches Claude with price ordering on, so this proves nothing")
    }

    func test_neutralPrices_keepShippedOrderWithT3RoutesExpanded() throws {
        let established = try establishedModels()
        var checked = 0
        for preset in try shippedPresets() {
            var policy = expandedPolicy(preset, established: established)
            // Two presets ship with price ordering off. The tables must hold with it on too.
            policy.thresholds.preferExpiringQuota = true
            let (oracle, demand) = neutralWorld(policy)
            let prices = BrokerPoolPricing.poolPrices(policy: policy, oracle: oracle, demand: demand, now: now)
            XCTAssertEqual(prices.count, 4, preset.name)
            XCTAssertEqual(prices.map(\.price), [500, 500, 500, 500], preset.name)
            var plain = policy
            plain.scoring = .empty
            plain.equalQuality = [:]
            for role in policy.roles.keys.sorted() {
                for caller in ["claude-code", "codex"] {
                    checked += 1
                    let rows = try BrokerScoringEngine.scoredRole(role: role, policy: policy, oracle: oracle, demand: demand, now: now)
                    XCTAssertFalse(rows.rows.isEmpty, "\(preset.name)/\(role)")
                    XCTAssertEqual(rows.rows.map(\.position), rows.rows.map(\.neutralPosition), "\(preset.name)/\(role)/\(caller)")
                    let neutral = try BrokerEngine.decide(role: role, caller: caller, policy: plain, oracle: oracle,
                        cooldowns: [:], now: now, t3: BrokerFixture.reachable("alpha", "beta"))
                    let priced = try BrokerEngine.decide(role: role, caller: caller, policy: policy, oracle: oracle,
                        cooldowns: [:], now: now, t3: BrokerFixture.reachable("alpha", "beta"), demand: demand)
                    XCTAssertEqual(priced, neutral, "\(preset.name)/\(role)/\(caller)")
                }
            }
        }
        XCTAssertEqual(checked, 140)
    }

    private func fixedPolicy() -> BrokerPolicy {
        let levels = BrokerEffortCapability(levels: BrokerEffort.builtInLevels, nilLabel: "Provider default")
        var policy = BrokerFixture.policy(roles: ["explore": []],
            t3: .init(instanceByModel: [:], defaultInstance: "alpha"),
            t3Instances: ["alpha", "beta"].map {
                .init(id: $0, name: $0, boundAccountId: "acct-secondary", origin: .detected,
                      driver: "claudeAgent", detectedModels: [haiku, sonnet], lastSeenAt: now)
            },
            models: [luna: .init(quota: .chatGPT(labelContains: "codex weekly"), effort: levels),
                     haiku: .init(effort: levels), sonnet: .init(effort: levels)],
            agentModelAliases: [sonnet: "sonnet"])
        policy.roles["explore"] = [.init(route: .auto, model: luna, effort: .medium),
                                   .init(route: .auto, model: haiku, effort: .medium),
                                   .init(route: .auto, model: sonnet, effort: .low)]
        policy.scoring = .init(latency: [haiku: ["medium": 11], sonnet: ["low": 6]],
            roles: ["explore": .init(floor: 299, latencyLimit: 11,
                quality: [luna: ["medium": 299], haiku: ["medium": 345], sonnet: ["low": 359]])])
        return policy
    }

    private func fixedOracle(chatGPT: Double = 95, secondary: Double = 10, priced: Bool = false) -> OracleSnapshot {
        let reset = now.addingTimeInterval(10 * 3600)
        return BrokerFixture.oracle(accounts: [
            BrokerFixture.account(weekly: 10, weeklyResetAt: reset),
            BrokerFixture.account(id: "acct-secondary", label: "Secondary", isPrimary: false,
                                  weekly: secondary, weeklyResetAt: reset)],
            chatGPTRows: [.init(label: "Codex weekly", usedPercent: chatGPT,
                resetAt: priced ? now.addingTimeInterval(60 * 3600) : reset,
                windowRole: .chatGPTWeekly, account: "Workspace A")], chatGPTConfigured: true)
    }

    private func assertAndRecord(oracle: OracleSnapshot, cooldowns: [String: Date] = [:],
                                 liveness: [String: T3Liveness] = BrokerFixture.reachable("alpha", "beta"),
                                 demand: BrokerDemand? = nil, winner: String) throws {
        let policy = fixedPolicy()
        let prices = BrokerPoolPricing.poolPrices(policy: policy, oracle: oracle, demand: demand, now: now)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: prices.map { ($0.pool, $0.priceLevel) }), [
            "claude:acct-primary:weekly": demand == nil ? 4 : 0,
            "claude:acct-secondary:weekly": demand == nil ? 4 : 0,
            "chatgpt:Workspace A:Codex weekly": 4,
        ])
        let pick = try BrokerEngine.decide(role: "explore", caller: "claude-code", policy: policy, oracle: oracle,
            cooldowns: cooldowns, now: now, t3: liveness, demand: demand)
        XCTAssertEqual(pick.model, winner)
        if winner.hasSuffix("/\(haiku)") {
            XCTAssertTrue(pick.backups.contains { [luna, sonnet].contains($0.model) })
            XCTAssertEqual(pick.effort, .medium)
        } else {
            XCTAssertEqual(pick.model, "native/\(sonnet)")
        }
        if demand != nil {
            XCTAssertEqual(pick.pickBasis, .quota)
            XCTAssertFalse(pick.reason.contains("; quota price raised effort"))
        }
        XCTAssertEqual(try recordedDecide(role: "explore", caller: "claude-code", policy: policy, oracle: oracle,
            cooldowns: cooldowns, now: now, t3: liveness, demand: demand), pick)
    }

    func test_onboardedModelBehindGatedHead_listsEstablishedBackup() throws {
        try assertAndRecord(oracle: fixedOracle(), winner: "t3:alpha/\(haiku)")
    }

    func test_onboardedModelPricedAhead_listsEstablishedBackup() throws {
        let demand = BrokerDemand(historyDays: 3, historySufficient: true, roles: ["explore": 100], pools: [
            "claude:acct-primary:weekly": .init(rateMilli: 100, windowDecisions: 6, ledgerDecisions: 12),
            "claude:acct-secondary:weekly": .init(rateMilli: 100, windowDecisions: 6, ledgerDecisions: 12),
            "chatgpt:Workspace A:Codex weekly": .init(rateMilli: 100, windowDecisions: 6, ledgerDecisions: 12),
        ])
        try assertAndRecord(oracle: fixedOracle(chatGPT: 70, priced: true), demand: demand, winner: "t3:alpha/\(haiku)")
    }

    func test_onboardedModelCooledDown_fallsBackToEstablished() throws {
        try assertAndRecord(oracle: fixedOracle(), cooldowns: BrokerFixture.cooldowns([
            "t3:alpha/\(haiku)": 3600, "t3:beta/\(haiku)": 3600]), winner: "native/\(sonnet)")
    }

    func test_onboardedModelInstancesUnreachable_fallsBackToEstablished() throws {
        try assertAndRecord(oracle: fixedOracle(), liveness: [
            "alpha": .init(reachable: false, why: "connection refused"),
            "beta": .init(reachable: false, why: "connection refused"),
        ], winner: "native/\(sonnet)")
    }

    func test_onboardedModelQuotaGated_fallsBackToEstablished() throws {
        try assertAndRecord(oracle: fixedOracle(secondary: 95), winner: "native/\(sonnet)")
    }
}
