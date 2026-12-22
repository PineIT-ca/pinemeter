import Foundation
import XCTest
@testable import Pinemeter

/// Prepaid ChatGPT credits are ordinary quota until the balance reaches the
/// reserve floor; then the capped lane is refused until its window resets.
/// Every literal here is shared with `routing/engine/credits_reserve_test.go`.
final class ChatGPTCreditReserveTests: XCTestCase {
    private typealias State = BrokerCreditSpendability.State
    private let now = BrokerFixture.now
    private let weeklyReset = BrokerFixture.now.addingTimeInterval(48 * 3600)
    private let codex = BrokerCandidate(route: .codex, model: "gpt-6-astra")
    private let cappedHead = "codex/gpt-6-astra chatgpt \"Codex weekly\" 100% >= 90%"

    private func held(_ balance: Double?, peak: Double? = nil, hasCredits: Bool = true,
                      unlimited: Bool = false) -> BrokerCreditsStatus {
        BrokerCreditsStatus(hasCredits: hasCredits, unlimited: unlimited, balance: balance,
                            burnPerHour: nil, exhaustsAt: nil, peakBalance: peak)
    }

    // MARK: spendability

    func test_spendability_truthTable() {
        let rows: [(name: String, credits: BrokerCreditsStatus?, reserve: Double, want: State, detail: String)] = [
            ("1 nil", nil, 10, .none, ""),
            ("2 unlimited", held(0, unlimited: true), 10, .spendable, "unlimited credits"),
            ("3 no credits", held(40, peak: 100, hasCredits: false), 10, .none, ""),
            ("4 unknown balance, reserve 0", held(nil), 0, .spendable, "balance unknown, reserve 0%"),
            ("5 unknown balance", held(nil), 10, .atReserve, "balance unknown, reserve 10%"),
            ("6 unknown peak, reserve 0", held(40), 0, .spendable, "balance 40, peak unknown, reserve 0%"),
            ("7 empty, unknown peak, reserve 0", held(0), 0, .atReserve, "balance 0, peak unknown, reserve 0%"),
            ("8 unknown peak", held(40), 10, .atReserve, "balance 40, peak unknown, reserve 10%"),
            ("9 above reserve", held(40, peak: 100), 10, .spendable, "balance 40, reserve 10"),
            ("10 exactly at reserve", held(10, peak: 100), 10, .atReserve, "balance 10, reserve 10"),
            ("11 below reserve", held(5, peak: 100), 10, .atReserve, "balance 5, reserve 10"),
            ("12 stale peak", held(40, peak: 20), 10, .spendable, "balance 40, reserve 4"),
            ("13 reserve 100", held(40, peak: 100), 100, .atReserve, "balance 40, reserve 100"),
            ("14 negative reserve is 0", held(40, peak: 100), -5, .spendable, "balance 40, reserve 0"),
            ("14 reserve above 100 is 100", held(40, peak: 100), 150, .atReserve, "balance 40, reserve 100"),
            ("14 NaN reserve is 100", held(40, peak: 100), .nan, .atReserve, "balance 40, reserve 100"),
            ("14 infinite reserve is 100", held(nil), .infinity, .atReserve, "balance unknown, reserve 100%"),
            ("15 empty, reserve 0", held(0, peak: 100), 0, .atReserve, "balance 0, reserve 0"),
            ("fractional", held(28612.5, peak: 100_000), 12.5, .spendable, "balance 28612.5, reserve 12500"),
            ("A8 balance above bound", held(2e15, peak: 100), 10, .atReserve, "balance unknown, reserve 10%"),
            ("A8 peak above bound", held(40, peak: 2e15), 10, .atReserve, "balance 40, peak unknown, reserve 10%"),
            ("A8 negative balance", held(-1, peak: 100), 10, .atReserve, "balance unknown, reserve 10%"),
        ]
        for row in rows {
            let got = BrokerCreditSpendability.evaluate(row.credits, reservePct: row.reserve)
            XCTAssertEqual(got.state, row.want, row.name)
            XCTAssertEqual(got.detail, row.detail, row.name)
        }
    }

    // MARK: gate

    private func weeklyRow(_ used: Double, _ credits: BrokerCreditsStatus?) -> OracleSnapshot.ChatGPTRow {
        .init(label: "Codex weekly", usedPercent: used, resetAt: weeklyReset, windowRole: .chatGPTWeekly,
              account: "Workspace A", credits: credits)
    }

    private func lanePolicy(reserve: Double = 10) -> BrokerPolicy {
        var policy = BrokerFixture.policy(roles: [:], models: ["gpt-6-astra": .init(quota: .chatGPT(labelContains: nil))])
        policy.thresholds.chatgptCreditReservePct = reserve
        return policy
    }

    private func gate(_ rows: OracleSnapshot.ChatGPTRow..., reserve: Double = 10) throws -> BrokerEngine.Evaluation {
        let oracle = BrokerFixture.oracle(accounts: [], chatGPTRows: rows, chatGPTConfigured: true)
        return try XCTUnwrap(BrokerEngine.laneVerdict(for: codex, policy: lanePolicy(reserve: reserve), oracle: oracle, now: now))
    }

    func test_gate_atCapWithBalanceAboveReserve_isAvailableAndSaysCreditFunded() throws {
        let verdict = try gate(weeklyRow(100, held(40, peak: 100)))
        XCTAssertEqual(verdict, .available("\(cappedHead) credit-funded: balance 40, reserve 10"))
        XCTAssertFalse(verdict.failOpen)
        XCTAssertFalse(verdict.paced)
        let unlimited = try gate(weeklyRow(100, held(nil, hasCredits: false, unlimited: true)))
        XCTAssertEqual(unlimited, .available("\(cappedHead) credit-funded: unlimited credits"))
    }

    func test_gate_atCapWithBalanceAtOrBelowReserve_isUnavailableAndSaysAtReserve() throws {
        XCTAssertEqual(try gate(weeklyRow(100, held(10, peak: 100))),
                       .atCreditReserve("\(cappedHead); credits at reserve: balance 10, reserve 10", resolution: .operatorAction))
        XCTAssertEqual(try gate(weeklyRow(100, held(5, peak: 100))),
                       .atCreditReserve("\(cappedHead); credits at reserve: balance 5, reserve 10", resolution: .operatorAction))
    }

    /// #327: the first maximum wins a tie between matched rows, so the first row's
    /// label and credits are the ones judged and quoted. Twin of
    /// `TestFreshFirstMaximumWinsATie`; `max(by:)` keeps the first of equal rows.
    func test_gate_firstMaximumWinsATie() throws {
        func sessionRow(_ used: Double, _ credits: BrokerCreditsStatus?) -> OracleSnapshot.ChatGPTRow {
            .init(label: "Codex 5h", usedPercent: used, resetAt: now.addingTimeInterval(2 * 3600), windowRole: .chatGPT5h,
                  windowSeconds: 18000, account: "Workspace A", credits: credits)
        }
        let weeklyHead = "codex/gpt-6-astra chatgpt \"Codex weekly\" "
        let sessionHead = "codex/gpt-6-astra chatgpt \"Codex 5h\" "
        XCTAssertEqual(try gate(weeklyRow(50, nil), sessionRow(50, nil)), .available(weeklyHead + "50% < 90% ok"))
        XCTAssertEqual(try gate(sessionRow(50, nil), weeklyRow(50, nil)), .available(sessionHead + "50% < 90% ok"))
        XCTAssertEqual(try gate(weeklyRow(100, held(40, peak: 100)), sessionRow(100, held(40, peak: 100))),
                       .available(weeklyHead + "100% >= 90% credit-funded: balance 40, reserve 10"))
        XCTAssertEqual(try gate(weeklyRow(100, held(10, peak: 100)), sessionRow(100, held(5, peak: 100))),
                       .atCreditReserve(weeklyHead + "100% >= 90%; credits at reserve: balance 10, reserve 10", resolution: .operatorAction))
        XCTAssertEqual(try gate(sessionRow(100, held(10, peak: 100)), weeklyRow(100, held(5, peak: 100))),
                       .atCreditReserve(sessionHead + "100% >= 90%; credits at reserve: balance 10, reserve 10", resolution: .operatorAction))
    }

    /// Only the at-reserve result carries the flag.
    func test_gate_onlyTheAtReserveVerdictIsFlagged() throws {
        let reserved = try gate(weeklyRow(100, held(10, peak: 100)))
        XCTAssertTrue(reserved.atCreditReserve)
        XCTAssertFalse(reserved.available)
        for credits in [held(40, peak: 100), nil, held(0, hasCredits: false)] {
            XCTAssertFalse(try gate(weeklyRow(100, credits)).atCreditReserve)
        }
        XCTAssertFalse(try gate(weeklyRow(60, held(5, peak: 100))).atCreditReserve)
    }

    func test_gate_atCapWithoutCredits_reportsReset() throws {
        let want = BrokerEngine.Evaluation.unavailable(cappedHead, resolution: .retryAt(weeklyReset))
        XCTAssertEqual(try gate(weeklyRow(100, nil)), want)
        XCTAssertEqual(try gate(weeklyRow(100, held(0, hasCredits: false))), want)
    }

    func test_gate_plainCapRequiresEveryMatchingBlockerToHaveAResetAndNoCredits() throws {
        var policy = lanePolicy()
        policy.usageLanes[codex.id] = .chatGPT(labelContains: "Desk")
        let later = now.addingTimeInterval(120)
        let head = OracleSnapshot.ChatGPTRow(label: "Codex weekly", usedPercent: 100,
                                            resetAt: now.addingTimeInterval(60), account: "Desk A")
        let otherLane = OracleSnapshot.ChatGPTRow(label: "Codex weekly", usedPercent: 99,
                                                 resetAt: weeklyReset, account: "Outside", credits: held(5, peak: 100))
        let belowCap = OracleSnapshot.ChatGPTRow(label: "Codex weekly", usedPercent: 89, account: "Desk C")

        func verdict(_ reset: Date?, _ credits: BrokerCreditsStatus?, lastKnown: [OracleSnapshot.ChatGPTRow] = []) throws -> BrokerEngine.Evaluation {
            let second = OracleSnapshot.ChatGPTRow(label: "Codex 5h", usedPercent: 95, resetAt: reset,
                                                  account: "Desk B", credits: credits)
            let oracle = BrokerFixture.oracle(accounts: [], chatGPTRows: [head, second, otherLane, belowCap],
                                              chatGPTConfigured: true, chatGPTLastKnownRows: lastKnown)
            return try XCTUnwrap(BrokerEngine.laneVerdict(for: codex, policy: policy, oracle: oracle, now: now))
        }

        XCTAssertEqual(try verdict(later, held(0, hasCredits: false)), .unavailable(cappedHead, resolution: .retryAt(later)))
        for reset in [nil, now, now.addingTimeInterval(-0.25)] {
            XCTAssertEqual(try verdict(reset, nil), .unavailable(cappedHead))
        }
        for credits in [held(40, peak: 100), held(5, peak: 100)] {
            XCTAssertEqual(try verdict(later, credits), .unavailable(cappedHead))
        }
        let heldRow = OracleSnapshot.ChatGPTRow(label: "Codex weekly", usedPercent: 60, resetAt: weeklyReset,
                                               account: "Desk D", credits: held(5, peak: 100))
        XCTAssertEqual(try verdict(later, nil, lastKnown: [heldRow]), .unavailable(cappedHead))
    }

    func test_gate_belowCap_isUnchangedWithOrWithoutCredits() throws {
        let want = BrokerEngine.Evaluation.available("codex/gpt-6-astra chatgpt \"Codex weekly\" 60% < 90% ok")
        for credits in [nil, held(40, peak: 100), held(5, peak: 100)] {
            XCTAssertEqual(try gate(weeklyRow(60, credits)), want)
        }
    }

    /// A3: the credit states start at the cap, not at 100% used.
    func test_creditStates_triggerAtTheCap_notAtFullUse() throws {
        XCTAssertEqual(try gate(weeklyRow(95, held(40, peak: 100))), .available(
            "codex/gpt-6-astra chatgpt \"Codex weekly\" 95% >= 90% credit-funded: balance 40, reserve 10"))
        let reserved = try gate(weeklyRow(95, held(10, peak: 100)))
        XCTAssertFalse(reserved.available)
        XCTAssertTrue(reserved.why.hasSuffix("; credits at reserve: balance 10, reserve 10"))
        for pricing in [true, false] {
            let funded = try pool(used: 95, credits: held(40, peak: 100), pricing: pricing)
            XCTAssertEqual(funded.forecast.state, "credit_funded")
            XCTAssertEqual([funded.price, funded.priceLevel], [0, 0])
            XCTAssertTrue(BrokerPoolPricing.isCreditFunded(funded))
            let atReserve = try pool(used: 95, credits: held(10, peak: 100), pricing: pricing)
            XCTAssertEqual(atReserve.forecast.state, "credit_reserve")
            XCTAssertEqual([atReserve.price, atReserve.priceLevel], [BrokerPoolPricing.maxPrice, 4])
            XCTAssertFalse(BrokerPoolPricing.isCreditFunded(atReserve))
        }
        let with = try pool(used: 95, credits: held(40, hasCredits: false))
        let without = try pool(used: 95, credits: nil)
        XCTAssertEqual(with.forecast, without.forecast)
        XCTAssertEqual([with.price, with.priceLevel], [without.price, without.priceLevel])
        let below = try pool(used: 89.99, credits: held(40, peak: 100)).forecast.state
        XCTAssertFalse(["credit_funded", "credit_reserve"].contains(below))
        let row = try XCTUnwrap(scored(used: 95, credits: held(40, peak: 100), pricing: true).first { $0.model == "gpt-6-astra" })
        XCTAssertEqual(row.level, 0)
        XCTAssertEqual(row.score, row.effective)
        // Exactly at the cap counts as capped: used 90, cap 90.
        for pricing in [true, false] {
            XCTAssertEqual(try pool(used: 90, credits: held(40, peak: 100), pricing: pricing).forecast.state, "credit_funded")
            XCTAssertEqual(try pool(used: 90, credits: held(10, peak: 100), pricing: pricing).forecast.state, "credit_reserve")
        }
    }

    /// A7: a capped 5-hour row is credit-funded too, and every capped row must
    /// be spendable.
    func test_gate_cappedShortWindow_andMultipleAccounts() throws {
        let credits = held(40, peak: 100)
        let session = OracleSnapshot.ChatGPTRow(label: "Codex 5h", usedPercent: 100, windowRole: .chatGPT5h,
                                                windowSeconds: 18_000, account: "Workspace A", credits: credits)
        XCTAssertEqual(try gate(session, weeklyRow(40, credits)), .available(
            "codex/gpt-6-astra chatgpt \"Codex 5h\" 100% >= 90% credit-funded: balance 40, reserve 10"))
        func other(_ credits: BrokerCreditsStatus?) -> OracleSnapshot.ChatGPTRow {
            .init(label: "Codex weekly", usedPercent: 96, windowRole: .chatGPTWeekly, account: "Workspace B", credits: credits)
        }
        XCTAssertEqual(try gate(weeklyRow(100, credits), other(held(5, peak: 100))),
                       .atCreditReserve("\(cappedHead); credits at reserve: balance 5, reserve 10", resolution: .operatorAction))
        XCTAssertEqual(try gate(weeklyRow(100, credits), other(nil)), .unavailable(cappedHead))
        XCTAssertEqual(try gate(weeklyRow(100, credits), other(held(60, peak: 100))),
                       .available("\(cappedHead) credit-funded: balance 40, reserve 10"))
    }

    // MARK: pricing

    private func pool(used: Double, credits: BrokerCreditsStatus?, pricing: Bool = true) throws -> BrokerPoolPrice {
        var policy = BrokerFixture.policy(roles: [:])
        policy.thresholds.preferExpiringQuota = pricing
        let oracle = BrokerFixture.oracle(chatGPTRows: [weeklyRow(used, credits)], chatGPTConfigured: true)
        return try XCTUnwrap(BrokerPoolPricing.poolPrices(policy: policy, oracle: oracle, demand: nil, now: now)
            .first { $0.pool.hasPrefix("chatgpt:") })
    }

    private func canonical<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    func test_pricing_spendableCreditFundedPool_isLevelZero() throws {
        let credits = held(40, peak: 100)
        for pricing in [true, false] {
            let row = try pool(used: 100, credits: credits, pricing: pricing)
            XCTAssertEqual(row.forecast.state, "credit_funded")
            XCTAssertEqual(row.price, 0)
            XCTAssertEqual(row.priceLevel, 0)
            XCTAssertEqual(row.credits, credits)
        }
    }

    func test_pricing_creditsAtReserve_isCreditReserveAtMaxPrice() throws {
        for credits in [held(10, peak: 100), held(40)] {
            for pricing in [true, false] {
                let row = try pool(used: 100, credits: credits, pricing: pricing)
                XCTAssertEqual(row.forecast.state, "credit_reserve")
                XCTAssertEqual(row.price, BrokerPoolPricing.maxPrice)
                XCTAssertEqual(row.priceLevel, 4)
            }
        }
    }

    func test_pricing_poolBelowFullUse_isByteIdenticalWithAndWithoutCredits() throws {
        // The fixture cap is 90, so both rows sit below it.
        for used in [60, 89.99] {
            for credits in [held(40, peak: 100), held(5, peak: 100)] {
                var with = try pool(used: used, credits: credits)
                let without = try pool(used: used, credits: nil)
                XCTAssertEqual(with.credits, credits)
                with.credits = nil
                XCTAssertEqual(try canonical(with), try canonical(without))
            }
        }
    }

    func test_pricing_absentCredits_encodeExactlyAsBefore() throws {
        let json = try canonical(pool(used: 100, credits: nil))
        XCTAssertFalse(json.contains("credits"))
        XCTAssertFalse(json.contains("peakBalance"))
    }

    func test_creditsStatus_nilPeak_encodesExactlyAsBefore() throws {
        let status = BrokerCreditsStatus(hasCredits: true, unlimited: false, balance: 40, burnPerHour: 2, exhaustsAt: nil)
        XCTAssertEqual(try canonical(status), #"{"balance":40,"burnPerHour":2,"hasCredits":true,"unlimited":false}"#)
        var peaked = status
        peaked.peakBalance = 100
        let json = #"{"balance":40,"burnPerHour":2,"hasCredits":true,"peakBalance":100,"unlimited":false}"#
        XCTAssertEqual(try canonical(peaked), json)
        XCTAssertEqual(try JSONDecoder().decode(BrokerCreditsStatus.self, from: Data(json.utf8)), peaked)
        // The pushed oracle row carries the peak to the daemon.
        let row = try canonical(weeklyRow(100, peaked))
        XCTAssertTrue(row.contains(#""credits":{"balance":40,"burnPerHour":2,"hasCredits":true,"peakBalance":100,"unlimited":false}"#), row)
    }

    func test_tracker_passesThePeakThrough_exceptForUnlimited() {
        let tracker = ChatGPTCreditTracker()
        XCTAssertEqual(tracker.status(for: .init(hasCredits: true, balance: 40), peakBalance: 100).peakBalance, 100)
        XCTAssertNil(tracker.status(for: .init(hasCredits: true, balance: 40), peakBalance: nil).peakBalance)
        XCTAssertNil(tracker.status(for: .init(hasCredits: true, unlimited: true, balance: 40), peakBalance: 100).peakBalance)
        XCTAssertEqual(tracker.status(for: .init(hasCredits: true, balance: nil), peakBalance: 100).peakBalance, 100)
    }

    // MARK: scoring

    private func scoringWorld(used: Double, credits: BrokerCreditsStatus?, pricing: Bool,
                              chain: [String] = ["codex/gpt-6-astra", "native/claude-opus-5-5"])
        -> (BrokerPolicy, OracleSnapshot, BrokerDemand?) {
        var policy = BrokerFixture.policy(
            roles: ["review": chain],
            models: ["gpt-6-astra": .init(quota: .chatGPT(labelContains: nil))])
        policy.equalQuality = ["review": [["claude-opus-5-5", "gpt-6-astra"]]]
        policy.agentModelAliases["claude-opus-5-5"] = "opus"
        policy.thresholds.preferExpiringQuota = pricing
        // The Claude pool prices at the top level, as in the Go world, so an
        // at-reserve Codex ties with it and keeps its place at the head of the walk.
        let claude = BrokerFixture.account(label: "Account A", weekly: 70, weeklyResetAt: now.addingTimeInterval(60 * 3600))
        let oracle = BrokerFixture.oracle(accounts: [claude], chatGPTRows: [weeklyRow(used, credits)], chatGPTConfigured: true)
        let demand = BrokerDemand(historyDays: 3, historySufficient: true, roles: ["review": 100], pools: [
            "claude:acct-primary:weekly": .init(rateMilli: 100, windowDecisions: 6, ledgerDecisions: 12),
            "chatgpt:Workspace A:Codex weekly": .init(rateMilli: 100, windowDecisions: 6, ledgerDecisions: 12)])
        return (policy, oracle, pricing ? demand : nil)
    }

    private func scored(used: Double, credits: BrokerCreditsStatus?, pricing: Bool) -> [BrokerScoringEngine.ScoredRow] {
        let (policy, oracle, demand) = scoringWorld(used: used, credits: credits, pricing: pricing)
        return BrokerScoringEngine.scoredRows(policy.roles["review"]!, role: "review", policy: policy, oracle: oracle,
                                              demand: demand, now: now)
    }

    func test_scoring_creditFundedCodexOfEqualQuality_isNotDemotedAgainstPlanFundedClaude() throws {
        for pricing in [true, false] {
            let rows = scored(used: 100, credits: held(40, peak: 100), pricing: pricing)
            let codex = try XCTUnwrap(rows.first { $0.model == "gpt-6-astra" })
            let claude = try XCTUnwrap(rows.first { $0.model == "claude-opus-5-5" })
            XCTAssertEqual(codex.level, 0)
            XCTAssertEqual(codex.score, codex.effective, "pricing \(pricing)")
            XCTAssertGreaterThanOrEqual(codex.score, claude.score, "pricing \(pricing)")
            let claudeWithout = try XCTUnwrap(scored(used: 100, credits: nil, pricing: pricing).first { $0.model == "claude-opus-5-5" })
            XCTAssertEqual(claude.score, claudeWithout.score)
        }
    }

    /// A6: quota that expires at the reset earns an effort raise; credits do not.
    func test_scoring_creditFundedWinner_getsNoEffortRaise() throws {
        let (policy, base, demand) = BrokerScoringTests.raiseWorld()
        let winner = try XCTUnwrap(policy.roles["review"]?.first)
        XCTAssertEqual(BrokerScoringEngine.raiseTarget(for: winner, role: "review", policy: policy, oracle: base,
                                                        demand: demand, now: now), .xhigh)
        let rows = base.chatGPTRows.map {
            OracleSnapshot.ChatGPTRow(label: $0.label, usedPercent: 100, resetAt: $0.resetAt, windowRole: $0.windowRole,
                                      windowSeconds: $0.windowSeconds, account: $0.account, credits: held(40, peak: 100))
        }
        let oracle = BrokerFixture.oracle(accounts: base.accounts, chatGPTRows: rows, chatGPTConfigured: true)
        let row = try XCTUnwrap(BrokerScoringEngine.scoredRows(policy.roles["review"]!, role: "review", policy: policy,
                                                               oracle: oracle, demand: demand, now: now).first)
        XCTAssertEqual(row.level, 0)
        XCTAssertTrue(row.eligible)
        XCTAssertNil(BrokerScoringEngine.raiseTarget(for: winner, role: "review", policy: policy, oracle: oracle,
                                                      demand: demand, now: now))
        let pick = try BrokerEngine.decide(role: "review", caller: "codex", policy: policy, oracle: oracle,
                                           cooldowns: [:], now: now, t3: [:], demand: demand)
        XCTAssertEqual(pick.model, "codex/gpt-6-astra")
        XCTAssertEqual(pick.effort, .medium)
        XCTAssertFalse(pick.degraded)
        XCTAssertFalse(pick.reason.contains("raised effort"))
    }

    // MARK: decide

    private func decide(credits: BrokerCreditsStatus?, pricing: Bool = true,
                        chain: [String] = ["codex/gpt-6-astra", "native/claude-opus-5-5"],
                        cooldowns: [String: Date] = [:], t3Unreachable: Bool = false) throws -> BrokerDecision {
        let (policy, oracle, demand) = scoringWorld(used: 100, credits: credits, pricing: pricing, chain: chain)
        var t3: [String: T3Liveness] = [:]
        if t3Unreachable, let first = policy.roles["review"]?.first {
            t3[policy.resolvedInstance(for: first)] = T3Liveness(reachable: false, why: "down")
        }
        return try BrokerEngine.decide(role: "review", caller: nil, policy: policy, oracle: oracle,
                                       cooldowns: cooldowns, now: now, t3: t3, demand: demand)
    }

    /// A T3 liveness refusal must not hide the reserve either: it also returns
    /// before the ChatGPT gate, and liveness can be out of date.
    func test_decide_unreachableT3AtReserveLane_isNeverABackup() throws {
        let chain = ["t3/gpt-6-astra", "native/claude-opus-5-5"]
        for unreachable in [false, true] {
            let pick = try decide(credits: held(10, peak: 100), chain: chain, t3Unreachable: unreachable)
            XCTAssertEqual(pick.model, "native/claude-opus-5-5", "unreachable \(unreachable)")
            XCTAssertEqual(pick.backups.map(\.candidate), [], "unreachable \(unreachable)")
            // Without credits the refused T3 lane keeps its gated backup.
            let plain = try decide(credits: nil, chain: chain, t3Unreachable: unreachable)
            XCTAssertEqual(plain.backups.count, 1, "unreachable \(unreachable)")
            XCTAssertTrue(plain.backups.first?.why.contains("t3 ") == true, "unreachable \(unreachable)")
        }
    }

    /// A cooldown must not hide the reserve: the cooldown check runs before
    /// the ChatGPT gate, and a cooling lane is otherwise a tier 3 gated backup.
    func test_decide_coolingAtReserveLane_isNeverABackup() throws {
        for key in ["codex/gpt-6-astra", "codex"] {
            let cooldowns = [key: now.addingTimeInterval(3600)]
            let pick = try decide(credits: held(10, peak: 100), cooldowns: cooldowns)
            XCTAssertEqual(pick.model, "native/claude-opus-5-5", key)
            XCTAssertEqual(pick.backups.map(\.candidate), [], key)
            // Without credits the cooling lane keeps its gated backup.
            let plain = try decide(credits: nil, cooldowns: cooldowns)
            XCTAssertEqual(plain.backups.map(\.candidate), ["codex/gpt-6-astra"], key)
            XCTAssertTrue(plain.backups.first?.why.contains("in cooldown until") == true, key)
        }
    }

    func test_decide_creditReserveCandidate_isNeverPickedWhileAnotherLaneIsAvailable() throws {
        for pricing in [true, false] {
            let pick = try decide(credits: held(10, peak: 100), pricing: pricing)
            XCTAssertEqual(pick.model, "native/claude-opus-5-5")
            XCTAssertFalse(pick.degraded)
            let tried = try XCTUnwrap(pick.candidatesTried.first { $0.candidate == "codex/gpt-6-astra" }, "pricing \(pricing)")
            XCTAssertFalse(tried.available)
            XCTAssertEqual(tried.why, "\(cappedHead); credits at reserve: balance 10, reserve 10")
            // The reserve is a hard floor: a failed primary must never fall
            // through to the refused lane, so it is absent from the backups.
            XCTAssertFalse(pick.backups.contains { $0.candidate == "codex/gpt-6-astra" }, "pricing \(pricing)")
            // A capped lane with no credits keeps its place as the gated backup.
            let plain = try decide(credits: nil, pricing: pricing)
            XCTAssertEqual(plain.model, pick.model)
            XCTAssertEqual(plain.backups.map(\.candidate), ["codex/gpt-6-astra"])
            XCTAssertEqual(plain.backups.map(\.why),
                           ["gated, offered only because nothing better was available: \(cappedHead)"])
        }
    }

    /// A spendable credit-funded lane is an ordinary backup.
    func test_decide_spendableCreditFundedLane_isStillABackup() throws {
        let pick = try decide(credits: held(40, peak: 100), pricing: false,
                              chain: ["native/claude-opus-5-5", "codex/gpt-6-astra"])
        XCTAssertEqual(pick.model, "native/claude-opus-5-5")
        XCTAssertEqual(pick.backups.map(\.candidate), ["codex/gpt-6-astra"])
        XCTAssertEqual(pick.backups.map(\.why), ["next in chain"])
    }

    func test_decide_creditFundedCodex_isPickedAndNotDegraded() throws {
        let pick = try decide(credits: held(40, peak: 100), chain: ["codex/gpt-6-astra"])
        XCTAssertEqual(pick.model, "codex/gpt-6-astra")
        XCTAssertFalse(pick.degraded)
        XCTAssertTrue(pick.reason.contains("credit-funded: balance 40, reserve 10"), pick.reason)
    }

    func test_decide_creditReserveOnlyCandidate_matchesTodaysCappedLaneOutcome() {
        func outcome(_ credits: BrokerCreditsStatus?) -> String {
            do {
                let pick = try decide(credits: credits, chain: ["codex/gpt-6-astra"])
                return "\(pick.model) degraded=\(pick.degraded) source=\(pick.source)"
            } catch BrokerError.noHeadroom(let role, let tried, _) {
                return "noHeadroom \(role) \(tried.map(\.candidate))"
            } catch {
                return "error \(error)"
            }
        }
        XCTAssertEqual(outcome(held(10, peak: 100)), outcome(nil))
    }

    // MARK: peak

    private func peak(_ previousPeak: Double?, _ previousBalance: Double?, _ credits: ChatGPTCredits?) -> Double? {
        ChatGPTCreditPeak.next(previousPeak: previousPeak, previousBalance: previousBalance, credits: credits)
    }

    private func balance(_ value: Double?) -> ChatGPTCredits { .init(hasCredits: true, balance: value) }

    func test_peak_neverBelowCurrentBalance() {
        XCTAssertEqual(peak(nil, nil, balance(40)), 40)
        XCTAssertEqual(peak(30, 30, balance(30.2)), 30.2)
        XCTAssertEqual(peak(100, nil, balance(50)), 100, "an unknown previous balance is not a top-up")
    }

    func test_peak_topUpResetsToNewBalance() {
        XCTAssertEqual(peak(100, 20, balance(50)), 50)
        XCTAssertEqual(peak(100, 20, balance(21)), 21, "a rise of exactly 1% of the peak is a top-up")
    }

    func test_peak_fallingBalanceLeavesPeakUnchanged() {
        XCTAssertEqual(peak(100, 60, balance(40)), 100)
        XCTAssertEqual(peak(100, 40, balance(40)), 100)
    }

    func test_peak_ignoresNonFiniteAndNegativeBalances() {
        for bad in [Double.nan, .infinity, -1, 2e15] {
            XCTAssertEqual(peak(100, 40, balance(bad)), 100, "\(bad)")
        }
        XCTAssertEqual(peak(100, 40, balance(nil)), 100)
        XCTAssertNil(peak(nil, nil, balance(nil)))
    }

    func test_peak_unlimitedClearsIt() {
        XCTAssertNil(peak(100, 40, .init(hasCredits: true, unlimited: true, balance: 40)))
    }

    func test_peak_missingCreditsKeepsPeak() {
        XCTAssertEqual(peak(100, 40, nil), 100)
        XCTAssertNil(peak(nil, nil, nil))
    }

    func test_peak_smallRiseAtReserveDoesNotReopenLane() throws {
        let next = peak(100, 5, balance(5.01))
        XCTAssertEqual(next, 100)
        let verdict = try gate(weeklyRow(100, held(5.01, peak: next)))
        XCTAssertFalse(verdict.available)
        XCTAssertTrue(verdict.why.contains("; credits at reserve: balance 5.01, reserve 10"), verdict.why)
    }

    func test_peak_survivesCacheRoundTrip_andOldCacheDecodesToNil() throws {
        let rows: [ChatGPTUsageData.LimitRow] = [.init(label: "Codex weekly", usedPercent: 100, resetAt: nil)]
        let data = ChatGPTUsageData(rows: rows, lastUpdated: now, credits: balance(40), creditPeakBalance: 100)
        let encoded = try JSONEncoder().encode(data)
        let decoded = try JSONDecoder().decode(ChatGPTUsageData.self, from: encoded)
        XCTAssertEqual(decoded, data)
        XCTAssertEqual(decoded.creditPeakBalance, 100)

        let plain = ChatGPTUsageData(rows: rows, lastUpdated: now, credits: balance(40))
        let old = try String(decoding: JSONEncoder().encode(plain), as: UTF8.self)
        XCTAssertFalse(old.contains("credit_peak_balance"))
        XCTAssertNil(try JSONDecoder().decode(ChatGPTUsageData.self, from: Data(old.utf8)).creditPeakBalance)

        // A bad stored peak is unknown; it never fails the cache decode.
        let marker = try XCTUnwrap(old.lastIndex(of: "}"))
        for bad in ["-1", "2e15", "\"100\"", "null"] {
            let json = old[..<marker] + ",\"credit_peak_balance\":\(bad)}"
            let lenient = try JSONDecoder().decode(ChatGPTUsageData.self, from: Data(json.utf8))
            XCTAssertNil(lenient.creditPeakBalance, bad)
            XCTAssertEqual(lenient.rows, rows)
        }
    }

    /// The Mac's poll-to-poll carry, including a restart through the cache.
    func test_withCreditPeak_carriesThePeakFromPollToPoll_andAcrossARestart() throws {
        func usage(_ credits: ChatGPTCredits?) -> ChatGPTUsageData {
            .init(rows: [.init(label: "Codex weekly", usedPercent: 100, resetAt: nil)], lastUpdated: now, credits: credits)
        }
        let first = AppModel.withCreditPeak(usage(balance(400)), previous: nil)
        XCTAssertEqual(first.creditPeakBalance, 400)
        let second = AppModel.withCreditPeak(usage(balance(300)), previous: first)
        XCTAssertEqual(second.creditPeakBalance, 400)
        XCTAssertEqual(AppModel.withCreditPeak(usage(balance(300)), previous: second), second, "a repeated poll changes nothing")
        let reloaded = try JSONDecoder().decode(ChatGPTUsageData.self, from: JSONEncoder().encode(second))
        let third = AppModel.withCreditPeak(usage(balance(250)), previous: reloaded)
        XCTAssertEqual(third.creditPeakBalance, 400)
        let missing = AppModel.withCreditPeak(usage(nil), previous: third)
        XCTAssertEqual(missing.creditPeakBalance, 400)
        // The poll without credits has no balance, so the next rise is not a top-up.
        XCTAssertEqual(AppModel.withCreditPeak(usage(balance(260)), previous: missing).creditPeakBalance, 400)
        XCTAssertEqual(AppModel.withCreditPeak(usage(balance(900)), previous: third).creditPeakBalance, 900)
        XCTAssertNil(AppModel.withCreditPeak(usage(.init(hasCredits: true, unlimited: true)), previous: third).creditPeakBalance)
    }

    /// The primary slot keeps a known peak when it merges onto an account the
    /// app already tracks, and a new account starts from its own balance.
    func test_primaryUsageWithCreditPeak_keepsAKnownPeakAcrossAnIdentityChange() {
        func usage(_ value: Double, peak: Double? = nil) -> ChatGPTUsageData {
            var usage = ChatGPTUsageData(rows: [.init(label: "Codex weekly", usedPercent: 100, resetAt: nil)],
                                         lastUpdated: now, credits: balance(value))
            usage.creditPeakBalance = peak
            return usage
        }
        func peak(currentId: String?, previousId: String? = "account-a") -> Double? {
            AppModel.primaryUsageWithCreditPeak(
                usage(300), previousId: previousId, currentId: currentId,
                previousPrimary: usage(350, peak: 1000), known: ["account-b": usage(320, peak: 500)]
            ).creditPeakBalance
        }
        XCTAssertEqual(peak(currentId: "account-a"), 1000, "the same account carries its own peak")
        XCTAssertEqual(peak(currentId: "account-a", previousId: nil), 1000, "no earlier primary id keeps the slot's peak")
        XCTAssertEqual(peak(currentId: "account-b"), 500, "a merge onto a known account keeps that account's peak")
        XCTAssertEqual(peak(currentId: "account-c"), 300, "an unknown account starts from its own balance")
        XCTAssertEqual(peak(currentId: nil), 300)
    }

    /// A8: an amount above 1e15 is unknown in the provider decode.
    func test_creditsDecode_rejectsAmountsAboveTheBound() throws {
        func decode(_ balance: String) throws -> ChatGPTCredits {
            try JSONDecoder().decode(ChatGPTCredits.self, from: Data("{\"has_credits\":true,\"balance\":\(balance)}".utf8))
        }
        XCTAssertNil(try decode("2e15").balance)
        XCTAssertNil(try decode("\"2000000000000000\"").balance)
        XCTAssertEqual(try decode("1e15").balance, 1e15)
        XCTAssertTrue(try decode("2e15").hasCredits)
    }

    // MARK: policy

    private func thresholds(_ json: String) throws -> BrokerThresholds {
        try JSONDecoder().decode(BrokerThresholds.self, from: Data(json.utf8))
    }

    func test_oldSavedPolicy_decodesReserveTen() throws {
        let old = try thresholds(#"{"chatgpt_weekly_pct":85,"weekly_pct":70}"#)
        XCTAssertEqual(old.chatgptCreditReservePct, 10)
        XCTAssertEqual(old.chatgptWeeklyPct, 85)
        XCTAssertEqual(BrokerThresholds.default.chatgptCreditReservePct, 10)
    }

    func test_reservePct_encodesOnlyWhenNotDefault_andRoundTrips() throws {
        var value = BrokerThresholds.default
        XCTAssertFalse(try canonical(value).contains("chatgpt_credit_reserve_pct"))
        value.chatgptCreditReservePct = 25
        let json = try canonical(value)
        XCTAssertTrue(json.hasPrefix(#"{"chatgpt_credit_reserve_pct":25,"chatgpt_weekly_pct":90,"#), json)
        XCTAssertEqual(try thresholds(json), value)
        value.chatgptCreditReservePct = 0
        XCTAssertTrue(try canonical(value).contains(#""chatgpt_credit_reserve_pct":0,"#))
        XCTAssertEqual(try thresholds(try canonical(value)).chatgptCreditReservePct, 0)
    }

    func test_profileThresholdFields_listCreditReserve() {
        let fields = BrokerRoutingThresholdChange.Field.allCases
        XCTAssertTrue(fields.contains(.chatgptCreditReservePct))
        XCTAssertEqual(BrokerRoutingThresholdChange.Field.chatgptCreditReservePct.label, "ChatGPT credit reserve")
    }
}
