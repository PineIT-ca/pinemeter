import Foundation
import XCTest
@testable import Pinemeter

/// Ticket #320: while the ChatGPT reading is not fresh, a trusted last known
/// row whose credits are at the reserve holds the lane. Every literal here is
/// shared with `routing/engine/credits_reserve_stale_test.go`.
///
/// A method named `_red` fails before the rule exists. A method named `_pin`
/// passes before it and must keep passing.
final class ChatGPTCreditReserveStaleTests: XCTestCase {
    private typealias Row = OracleSnapshot.ChatGPTRow
    private let now = BrokerFixture.now
    private let codex = BrokerCandidate(route: .codex, model: "gpt-6-astra")
    private let claude = BrokerCandidate(route: .native, model: "claude-opus-5-5")
    private let chain = ["codex/gpt-6-astra", "native/claude-opus-5-5"]

    private let cappedHead = "codex/gpt-6-astra chatgpt \"Codex weekly\" 100% >= 90%"
    private let staleTail = "; last known, ChatGPT reading is stale"
    private var staleReserve: String { "\(cappedHead); credits at reserve: balance 10, reserve 10" }
    private var staleWhy: String { staleReserve + staleTail }
    private var staleFaultWhy: String {
        staleReserve + "; last known, ChatGPT usage poll is failing (account disconnected). Codex routes use the ChatGPT account. "
            + "Sign in at chatgpt.com in your browser, then choose Scan for accounts in Pinemeter"
    }
    private let openWhy = "codex/gpt-6-astra lane oracle has no fresh data; failing open"
    private let openFaultWhy = "codex/gpt-6-astra ChatGPT usage poll is failing (account disconnected); failing open. "
        + "Codex routes use the ChatGPT account. Sign in at chatgpt.com in your browser, then choose Scan for accounts in Pinemeter."
    private let forcedCodexWhy = "no candidate had headroom; forcing top choice codex/gpt-6-astra (degraded)"

    // MARK: world

    /// One way a ChatGPT reading is, fresh or not.
    private struct Reading {
        var name = "fresh"
        var state = BrokerQuotaState.fresh
        var lastUpdated: Date? = BrokerFixture.now
        var configured = true
    }

    private func aged(_ seconds: TimeInterval) -> Reading {
        Reading(name: "age \(Int(seconds))", lastUpdated: now.addingTimeInterval(-seconds))
    }
    private var old: Reading { Reading(name: "a old timestamp", lastUpdated: now.addingTimeInterval(-7200)) }
    private var faulted: Reading { Reading(name: "c state error", state: .error) }
    private var noTimestamp: Reading { Reading(name: "e no timestamp", lastUpdated: nil) }
    private var staleKinds: [Reading] {
        [old, Reading(name: "b state stale", state: .stale), faulted,
         Reading(name: "d state unavailable", state: .unavailable), noTimestamp,
         Reading(name: "f future timestamp", lastUpdated: now.addingTimeInterval(60))]
    }

    private func held(_ balance: Double?, peak: Double? = nil, hasCredits: Bool = true,
                      unlimited: Bool = false) -> BrokerCreditsStatus {
        BrokerCreditsStatus(hasCredits: hasCredits, unlimited: unlimited, balance: balance,
                            burnPerHour: nil, exhaustsAt: nil, peakBalance: peak)
    }

    private func weeklyRow(_ used: Double, _ credits: BrokerCreditsStatus?, resetIn: TimeInterval? = 48 * 3600) -> Row {
        .init(label: "Codex weekly", usedPercent: used, resetAt: resetIn.map { now.addingTimeInterval($0) },
              windowRole: .chatGPTWeekly, account: "Workspace A", credits: credits)
    }

    private func sessionRow(_ used: Double, _ credits: BrokerCreditsStatus?) -> Row {
        .init(label: "Codex 5h", usedPercent: used, resetAt: now.addingTimeInterval(2 * 3600), windowRole: .chatGPT5h,
              windowSeconds: 18000, account: "Workspace A", credits: credits)
    }

    /// The decide world of `ChatGPTCreditReserveTests`, with its rows replaced
    /// and the reading aged.
    private func world(_ reading: Reading, _ rows: [Row], chain: [String], claudeWeekly: Double = 70)
        -> (BrokerPolicy, OracleSnapshot, BrokerDemand) {
        var policy = BrokerFixture.policy(
            roles: ["review": chain],
            models: ["gpt-6-astra": .init(quota: .chatGPT(labelContains: nil))])
        policy.equalQuality = ["review": [["claude-opus-5-5", "gpt-6-astra"]]]
        policy.agentModelAliases["claude-opus-5-5"] = "opus"
        policy.thresholds.preferExpiringQuota = true
        let account = BrokerFixture.account(label: "Account A", weekly: claudeWeekly, weeklyResetAt: now.addingTimeInterval(60 * 3600))
        let oracle = BrokerFixture.oracle(accounts: [account], chatGPTState: reading.state, chatGPTRows: rows,
                                          chatGPTLastUpdated: reading.lastUpdated, chatGPTConfigured: reading.configured)
        let demand = BrokerDemand(historyDays: 3, historySufficient: true, roles: ["review": 100], pools: [
            "claude:acct-primary:weekly": .init(rateMilli: 100, windowDecisions: 6, ledgerDecisions: 12),
            "chatgpt:Workspace A:Codex weekly": .init(rateMilli: 100, windowDecisions: 6, ledgerDecisions: 12)])
        return (policy, oracle, demand)
    }

    private func decide(_ reading: Reading, _ rows: [Row], chain: [String]? = nil, cooldowns: [String: Date] = [:],
                        t3: [String: T3Liveness] = [:], claudeWeekly: Double = 70,
                        edit: (inout BrokerPolicy) -> Void = { _ in }) throws -> BrokerDecision {
        var (policy, oracle, demand) = world(reading, rows, chain: chain ?? self.chain, claudeWeekly: claudeWeekly)
        edit(&policy)
        return try BrokerEngine.decide(role: "review", caller: nil, policy: policy, oracle: oracle,
                                       cooldowns: cooldowns, now: now, t3: t3, demand: demand)
    }

    private func evaluate(_ reading: Reading, _ candidate: BrokerCandidate, _ rows: [Row], t3: [String: T3Liveness] = [:],
                          local: BrokerLocalLoad? = nil, edit: (inout BrokerPolicy) -> Void = { _ in }) -> BrokerEngine.Evaluation {
        var (policy, oracle, _) = world(reading, rows, chain: [candidate.id])
        edit(&policy)
        return BrokerEngine.evaluate(
            candidate: candidate, policy: policy, oracle: oracle,
            block: BrokerEngine.oracleBlock(from: oracle, thresholds: policy.thresholds, now: now),
            cooldowns: [:], now: now, t3: t3, local: local)
    }

    /// The lane is refused with `why` and is not a backup.
    private func assertHeld(_ pick: BrokerDecision, _ id: String = "codex/gpt-6-astra", why: String, _ name: String,
                            resolution: BrokerCandidateResolution? = nil,
                            file: StaticString = #filePath, line: UInt = #line) {
        let row = pick.candidatesTried.first { $0.candidate == id }
        XCTAssertEqual(row, BrokerCandidateTried(candidate: id, available: false, why: why, resolution: resolution), name, file: file, line: line)
        XCTAssertFalse(pick.backups.contains { $0.candidate == id }, name, file: file, line: line)
    }

    /// Today's fail-open decision for the codex-then-native chain.
    private func assertOpen(_ pick: BrokerDecision, why: String? = nil, _ name: String,
                            resolution: BrokerCandidateResolution? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let why = why ?? openWhy
        XCTAssertEqual(pick.model, "codex/gpt-6-astra", name, file: file, line: line)
        XCTAssertTrue(pick.degraded, name, file: file, line: line)
        XCTAssertEqual(pick.source, .policy, name, file: file, line: line)
        XCTAssertEqual(pick.reason, "\(why) (degraded)", name, file: file, line: line)
        let expectedRow = BrokerCandidateTried(candidate: "codex/gpt-6-astra", available: true, why: why, resolution: resolution)
        XCTAssertEqual(pick.candidatesTried, [expectedRow], name, file: file, line: line)
        XCTAssertEqual(pick.backups.map(\.candidate), ["native/claude-opus-5-5"], name, file: file, line: line)
        XCTAssertEqual(pick.backups.map(\.why), ["next in chain"], name, file: file, line: line)
        XCTAssertEqual(pick.retryable, true, name, file: file, line: line)
    }

    // MARK: 1, 2

    func test_stale_atReserveLane_isRefusedFlaggedAndNeverABackup_red() throws {
        for kind in staleKinds {
            let why = kind.state == .error ? staleFaultWhy : staleWhy
            let pick = try decide(kind, [weeklyRow(100, held(10, peak: 100))])
            XCTAssertEqual(pick.model, "native/claude-opus-5-5", kind.name)
            XCTAssertFalse(pick.degraded, kind.name)
            XCTAssertEqual(pick.source, .policy, kind.name)
            assertHeld(pick, why: why, kind.name)
            XCTAssertEqual(pick.backups.map(\.candidate), [], kind.name)
            let reversed = try decide(kind, [weeklyRow(100, held(10, peak: 100))], chain: chain.reversed())
            XCTAssertEqual(reversed.model, "native/claude-opus-5-5", kind.name)
            XCTAssertEqual(reversed.backups.map(\.candidate), [], kind.name)
        }
    }

    func test_stale_evaluate_returnsAFlaggedRefusal_red() {
        XCTAssertEqual(evaluate(old, codex, [weeklyRow(100, held(10, peak: 100))]), .atCreditReserve(staleWhy))
    }

    // MARK: 3 cooldown

    func test_stale_coolingAtReserveLane_isNeverABackup_red() throws {
        for key in ["codex/gpt-6-astra", "codex"] {
            let pick = try decide(old, [weeklyRow(100, held(10, peak: 100))], cooldowns: [key: now.addingTimeInterval(3600)])
            XCTAssertEqual(pick.model, "native/claude-opus-5-5", key)
            XCTAssertEqual(pick.backups.map(\.candidate), [], key)
            let why = try XCTUnwrap(pick.candidatesTried.first { $0.candidate == "codex/gpt-6-astra" }).why
            XCTAssertTrue(why.contains("in cooldown until"), why)
            XCTAssertFalse(why.contains("last known"), why)
        }
    }

    func test_stale_coolingLaneWithoutCredits_keepsItsGatedBackup_pin() throws {
        for key in ["codex/gpt-6-astra", "codex"] {
            let plain = try decide(old, [weeklyRow(100, nil)], cooldowns: [key: now.addingTimeInterval(3600)])
            XCTAssertEqual(plain.backups.map(\.candidate), ["codex/gpt-6-astra"], key)
            XCTAssertTrue(plain.backups.first?.why.contains("in cooldown until") == true, key)
        }
    }

    // MARK: 4 T3

    private let t3Chain = ["t3/gpt-6-astra", "native/claude-opus-5-5"]
    /// This policy omits the instance, so its missing signal is structural. A connection failure needs a person.
    private let t3Resolutions: [String: BrokerCandidateResolution] = [
        "absent": .configuration, "unreachable": .operatorAction,
    ]
    private var t3Worlds: [(name: String, t3: [String: T3Liveness])] {
        [("absent", [:]), ("unreachable", ["claudeAgent": T3Liveness(reachable: false, why: "down")]),
         ("reachable", ["claudeAgent": T3Liveness(reachable: true, why: "http 200")])]
    }

    func test_stale_t3AtReserveLane_isNeverABackup_red() throws {
        let want = [
            "absent": "t3 signal absent for instance \"claudeAgent\" (route unavailable off the T3 desktop host)",
            "unreachable": "t3 unreachable: down",
            "reachable": staleWhy.replacingOccurrences(of: "codex/", with: "t3/"),
        ]
        for (name, t3) in t3Worlds {
            let pick = try decide(old, [weeklyRow(100, held(10, peak: 100))], chain: t3Chain, t3: t3)
            XCTAssertEqual(pick.model, "native/claude-opus-5-5", name)
            XCTAssertEqual(pick.backups.map(\.candidate), [], name)
            assertHeld(pick, "t3/gpt-6-astra", why: want[name]!, name, resolution: t3Resolutions[name])
        }
    }

    func test_stale_t3LaneWithoutCredits_keepsTodaysResult_pin() throws {
        for (name, t3) in t3Worlds {
            let plain = try decide(old, [weeklyRow(100, nil)], chain: t3Chain, t3: t3)
            if name == "reachable" {
                XCTAssertEqual(plain.model, "t3/gpt-6-astra")
                XCTAssertTrue(plain.degraded)
                XCTAssertEqual(plain.reason, "t3/gpt-6-astra lane oracle has no fresh data; t3 reachable, failing open (degraded)")
            } else {
                XCTAssertEqual(plain.backups.map(\.candidate), ["t3/gpt-6-astra"], name)
                XCTAssertTrue(plain.backups.first?.why.contains("t3 ") == true, name)
            }
        }
    }

    // MARK: 5 quota-blind (B6)

    /// A quota-blind T3 expansion has no usage lane, so the rule never sees it
    /// and it keeps its decision and its text.
    func test_stale_quotaBlindT3Candidate_keepsItsDecision_pin() throws {
        func pick(_ credits: BrokerCreditsStatus?) throws -> BrokerDecision {
            var (policy, oracle, _) = world(old, [weeklyRow(100, credits)], chain: ["t3:*/plain-model"])
            policy.t3Instances = [T3InstanceConfig(id: "beta", name: "Beta", detectedModels: ["plain-model"])]
            return try BrokerEngine.decide(role: "review", caller: nil, policy: policy, oracle: oracle,
                                           cooldowns: [:], now: now, t3: BrokerFixture.reachable("beta"))
        }
        let got = try pick(held(10, peak: 100))
        XCTAssertEqual(got.model, "t3:beta/plain-model")
        XCTAssertTrue(got.degraded)
        XCTAssertEqual(got.candidatesTried, [BrokerCandidateTried(
            candidate: "t3:beta/plain-model", available: true,
            why: "t3 reachable (http 200); instance \"beta\" has no bound account, so its headroom is unknown")])
        let plain = try pick(nil)
        XCTAssertEqual([plain.model, plain.reason], [got.model, got.reason])
        XCTAssertEqual(plain.candidatesTried, got.candidatesTried)
        XCTAssertEqual(plain.backups.count, got.backups.count)
    }

    // MARK: 6 unchanged cases, B2

    func test_stale_unchangedCases_keepTodaysDecision_pin() throws {
        let cases: [(String, [Row])] = [
            ("spendable", [weeklyRow(100, held(40, peak: 100))]),
            ("no credits", [weeklyRow(100, nil)]),
            ("hasCredits false", [weeklyRow(100, held(0, hasCredits: false))]),
            ("no rows", []),
            ("unlimited", [weeklyRow(100, held(nil, hasCredits: false, unlimited: true))]),
            ("below cap spendable", [weeklyRow(60, held(40, peak: 100))]),
            ("below cap bare", [weeklyRow(60, nil)]),
            ("below cap empty", [weeklyRow(60, held(0, hasCredits: false))]),
        ]
        for (name, rows) in cases {
            assertOpen(try decide(old, rows), name, resolution: rows.isEmpty ? nil : .refresh)
        }
        assertOpen(try decide(faulted, [weeklyRow(100, held(40, peak: 100))]), why: openFaultWhy, "fault", resolution: .operatorAction)

        // No oracle at all carries nothing to hold.
        let (policy, _, demand) = world(old, [], chain: chain)
        let blind = try BrokerEngine.decide(role: "review", caller: nil, policy: policy, oracle: nil,
                                            cooldowns: [:], now: now, t3: [:], demand: demand)
        XCTAssertEqual(blind.model, "codex/gpt-6-astra")
        XCTAssertTrue(blind.degraded)
        XCTAssertEqual(blind.reason, "\(openWhy) (degraded)")
    }

    /// B2: the hold does not depend on the cap.
    func test_stale_belowCapAtReserve_isHeld_red() throws {
        let why = "codex/gpt-6-astra chatgpt \"Codex weekly\" 60%; credits at reserve: balance 5, reserve 10\(staleTail)"
        let pick = try decide(old, [weeklyRow(60, held(5, peak: 100))])
        XCTAssertEqual(pick.model, "native/claude-opus-5-5")
        XCTAssertFalse(pick.degraded)
        XCTAssertEqual(pick.backups.map(\.candidate), [])
        assertHeld(pick, why: why, "below cap")
        XCTAssertEqual(evaluate(old, codex, [weeklyRow(60, held(5, peak: 100))]), .atCreditReserve(why))
    }

    // MARK: 7 window reset

    func test_stale_unresetWindow_holdsTheLane_red() throws {
        assertHeld(try decide(old, [weeklyRow(100, held(10, peak: 100), resetIn: 1)]), why: staleWhy, "+1s")
    }

    func test_stale_windowReset_releasesTheLane_pin() throws {
        assertOpen(try decide(old, [weeklyRow(100, held(10, peak: 100), resetIn: 0)]), "at now", resolution: .refresh)
        assertOpen(try decide(old, [weeklyRow(100, held(10, peak: 100), resetIn: -1)]), "-1s", resolution: .refresh)
    }

    // MARK: 8 missing resetAt (B5)

    private var windowRows: [(row: Row, window: TimeInterval)] {
        func row(_ label: String, _ role: ChatGPTUsageData.MenuBarQuotaRole, _ seconds: Double?) -> Row {
            .init(label: label, usedPercent: 100, resetAt: nil, windowRole: role, windowSeconds: seconds,
                  account: "Workspace A", credits: held(10, peak: 100))
        }
        return [(row("Codex weekly", .chatGPTWeekly, nil), 604800), (row("Codex 5h", .chatGPT5h, 18000), 18000),
                (row("Codex monthly", .chatGPTMonthly, nil), 2592000)]
    }

    /// A row with no reset time is trusted for its own window after the reading.
    func test_stale_missingResetAt_isHeldForTheRowsOwnWindow_red() throws {
        for (row, window) in windowRows {
            let why = staleWhy.replacingOccurrences(of: "Codex weekly", with: row.label)
            assertHeld(try decide(aged(7200), [row]), why: why, "\(row.label) 7200")
            assertHeld(try decide(aged(window - 1), [row]), why: why, "\(row.label) last second")
        }
    }

    func test_stale_missingResetAt_expiresWithTheRowsOwnWindow_pin() throws {
        for (row, window) in windowRows {
            assertOpen(try decide(aged(window), [row]), "\(row.label) at expiry", resolution: .refresh)
            assertOpen(try decide(aged(window + 1), [row]), "\(row.label) past expiry", resolution: .refresh)
            assertOpen(try decide(noTimestamp, [row]), "\(row.label) no timestamp")
        }
    }

    // MARK: 9 multiple rows

    func test_stale_multipleRows_onlyUnresetRowsCount_red() throws {
        let credits = held(10, peak: 100)
        let pick = try decide(old, [sessionRow(100, credits), weeklyRow(50, credits)])
        assertHeld(pick, why: staleWhy.replacingOccurrences(of: "Codex weekly", with: "Codex 5h"), "5h capped")
        // B2: the row that has not reset still carries at-reserve credits.
        let below = try decide(old, [weeklyRow(100, credits, resetIn: -3600), sessionRow(30, credits)])
        assertHeld(below, why: "codex/gpt-6-astra chatgpt \"Codex 5h\" 30%; credits at reserve: balance 10, reserve 10\(staleTail)",
                   "5h below cap")
    }

    func test_stale_resetRowWithNoOtherCredits_isNotHeld_pin() throws {
        let rows = [weeklyRow(100, held(10, peak: 100), resetIn: -3600), sessionRow(30, nil)]
        assertOpen(try decide(old, rows), "weekly reset", resolution: .refresh)
    }

    // MARK: 10 reserve

    func test_stale_reserveZeroAndCurrentReserve_red() throws {
        let empty = try decide(old, [weeklyRow(100, held(0, peak: 100))]) { $0.thresholds.chatgptCreditReservePct = 0 }
        assertHeld(empty, why: "\(cappedHead); credits at reserve: balance 0, reserve 0\(staleTail)", "empty")
        // The reserve percent is the current one.
        let half = try decide(old, [weeklyRow(100, held(40, peak: 100))]) { $0.thresholds.chatgptCreditReservePct = 50 }
        assertHeld(half, why: "\(cappedHead); credits at reserve: balance 40, reserve 50\(staleTail)", "reserve 50")
    }

    func test_stale_reserveZeroAndUnlimited_pin() throws {
        assertOpen(try decide(old, [weeklyRow(100, held(5, peak: 100))]) { $0.thresholds.chatgptCreditReservePct = 0 },
                   "reserve 0 with balance", resolution: .refresh)
        assertOpen(try decide(old, [weeklyRow(100, held(nil, hasCredits: false, unlimited: true))]) {
            $0.thresholds.chatgptCreditReservePct = 0
        }, "unlimited", resolution: .refresh)
    }

    // MARK: 11 forced pick (B1)

    /// A forced winner that is held names the reserve (ticket #321).
    private func assertForced(_ pick: BrokerDecision, held: Bool = true, retryable: Bool, action: String? = nil, _ name: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(pick.model, "codex/gpt-6-astra", name, file: file, line: line)
        XCTAssertTrue(pick.degraded, name, file: file, line: line)
        XCTAssertEqual(pick.source, .forcedDegraded, name, file: file, line: line)
        XCTAssertEqual(pick.reason, forcedCodexWhy + (held ? "; this pick spends prepaid credits below the reserve" : ""),
                       name, file: file, line: line)
        XCTAssertEqual(pick.retryable, retryable, name, file: file, line: line)
        XCTAssertEqual(pick.suggestedAction, retryable ? action ?? BrokerDecision.refreshAndRepickAction : nil,
                       name, file: file, line: line)
    }

    /// A stale hold on the forced pick stays retryable.
    func test_stale_onlyCandidate_isForcedAndStaysRetryable_red() throws {
        let rows = [weeklyRow(100, held(10, peak: 100))]
        let only = ["codex/gpt-6-astra"]
        assertForced(try decide(old, rows, chain: only), retryable: true, "stale")
        assertForced(try decide(faulted, rows, chain: only), retryable: true,
                     action: BrokerProviderFault.chatGPTDisconnected.agentAction, "fault")
        // Several candidates, every other one refused.
        assertForced(try decide(old, rows, claudeWeekly: 99), retryable: true, "stale, others refused")
        // A cooling held lane is still a stale hold.
        assertForced(try decide(old, rows, chain: only, cooldowns: ["codex": now.addingTimeInterval(3600)]),
                     retryable: true, "stale, cooling")
    }

    /// A fresh at-reserve forced pick is not retryable. The pinned behaviour is
    /// `retryable` and the action; the expected reason gained the reserve
    /// clause with ticket #321, so the reason part fails on a build before it.
    func test_fresh_forcedPick_isNotRetryable_pin() throws {
        let rows = [weeklyRow(100, held(10, peak: 100))]
        let only = ["codex/gpt-6-astra"]
        let cooling = ["codex": now.addingTimeInterval(3600)]
        assertForced(try decide(Reading(), rows, chain: only), retryable: false, "fresh")
        assertForced(try decide(Reading(), [weeklyRow(100, nil)], chain: only), held: false, retryable: false, "fresh bare")
        assertForced(try decide(Reading(), rows, claudeWeekly: 99), retryable: false, "fresh, others refused")
        assertForced(try decide(Reading(), rows, chain: only, cooldowns: cooling), retryable: false, "fresh, cooling")
        // A stale capped lane with no credits and a cooldown: forced, no hold.
        assertForced(try decide(old, [weeklyRow(100, nil)], chain: only, cooldowns: cooling), held: false, retryable: false,
                     "stale bare, cooling")
    }

    // MARK: 12 fresh reading

    func test_fresh_reading_neverUsesTheLastKnownRule_pin() throws {
        // (i) Age equal to the threshold is fresh.
        assertHeld(try decide(aged(1200), [weeklyRow(100, held(10, peak: 100))]), why: staleReserve, "1200", resolution: .operatorAction)
        // (ii) A fresh plain refusal keeps its gated backup, whatever another row holds.
        let rows = [weeklyRow(100, nil, resetIn: -3600), sessionRow(95, held(10, peak: 100))]
        let pick = try decide(Reading(), rows)
        XCTAssertEqual(pick.candidatesTried.first { $0.candidate == "codex/gpt-6-astra" },
                       BrokerCandidateTried(candidate: "codex/gpt-6-astra", available: false, why: cappedHead))
        XCTAssertEqual(pick.backups.map(\.candidate), ["codex/gpt-6-astra"])
        XCTAssertEqual(pick.backups.map(\.why), ["gated, offered only because nothing better was available: \(cappedHead)"])
    }

    func test_stale_oneSecondPastTheThreshold_usesTheLastKnownRule_red() throws {
        assertHeld(try decide(aged(1201), [weeklyRow(100, held(10, peak: 100))]), why: staleWhy, "1201")
    }

    // MARK: B7 routes

    /// A native candidate never calls the lane gate, so an explicit ChatGPT
    /// usage lane on it changes nothing.
    func test_stale_nativeCandidateWithAChatGPTLane_isUnchanged_pin() {
        func native(_ credits: BrokerCreditsStatus?) -> BrokerEngine.Evaluation {
            evaluate(old, claude, [weeklyRow(100, credits)]) { $0.usageLanes["native/claude-opus-5-5"] = .chatGPT(labelContains: nil) }
        }
        let got = native(held(10, peak: 100))
        XCTAssertTrue(got.available)
        XCTAssertFalse(got.atCreditReserve)
        XCTAssertFalse(got.failOpen)
        XCTAssertEqual(got, native(nil))
    }

    // MARK: B8 paths

    private var unconfigured: Reading { Reading(name: "unconfigured", state: .unavailable, configured: false) }

    func test_stale_unconfiguredSourceWithTrustedRows_isHeld_red() throws {
        let pick = try decide(unconfigured, [weeklyRow(100, held(10, peak: 100))])
        XCTAssertEqual(pick.model, "native/claude-opus-5-5")
        XCTAssertEqual(pick.backups.map(\.candidate), [])
        assertHeld(pick, why: staleWhy, "unconfigured")
    }

    func test_stale_unconfiguredSourceWithoutCredits_staysUnverified_pin() {
        XCTAssertEqual(evaluate(unconfigured, codex, [weeklyRow(100, nil)]), .available(
            failOpen: true, unconfigured: true, "codex/gpt-6-astra lane has no configured quota source; failing open unverified"))
    }

    private func local(_ credits: BrokerCreditsStatus?, load: BrokerLocalLoad?) throws -> BrokerEngine.Evaluation {
        let route = BrokerLocalRouteTests.route()
        let candidate = try XCTUnwrap(BrokerCandidate(id: route.candidate))
        return evaluate(old, candidate, [weeklyRow(100, credits)], t3: BrokerLocalRouteTests.t3, local: load) {
            $0.localRoutes = [route]
            $0.usageLanes[route.candidate] = .chatGPT(labelContains: nil)
        }
    }

    /// The local gate keeps its reason and gains the flag.
    func test_stale_localGateRefusal_keepsItsReasonAndIsFlagged_red() throws {
        XCTAssertEqual(try local(held(10, peak: 100), load: nil), .atCreditReserve("local host 'gpu-a' load unknown"))
        // With the host ready the lane is held by the stale rule itself.
        XCTAssertEqual(try local(held(10, peak: 100), load: BrokerLocalRouteTests.snapshot()),
                       .atCreditReserve(staleWhy.replacingOccurrences(of: "codex/gpt-6-astra", with: "t3:pi/lab/qwen-27b")))
    }

    func test_stale_localGateRefusalWithoutCredits_isNotFlagged_pin() throws {
        XCTAssertEqual(try local(nil, load: nil), .unavailable("local host 'gpu-a' load unknown"))
    }

    /// Another account's at-reserve row does not hold a lane whose label needle
    /// does not match it.
    func test_stale_labelNeedle_filtersOtherAccounts_pin() throws {
        let other = Row(label: "Codex weekly", usedPercent: 100, resetAt: now.addingTimeInterval(48 * 3600),
                        windowRole: .chatGPTWeekly, account: "Workspace B", credits: held(5, peak: 100))
        let pick = try decide(old, [other, weeklyRow(30, nil)]) {
            $0.usageLanes["codex/gpt-6-astra"] = .chatGPT(labelContains: "Workspace A")
        }
        assertOpen(pick, "needle", resolution: .refresh)
    }

    /// A held lane a later route is picked around reads cleanly.
    func test_stale_faultReasonBeforeRoutingTo_hasNoFullStop_red() throws {
        for (reading, why) in [(old, staleWhy), (faulted, staleFaultWhy)] {
            let pick = try decide(reading, [weeklyRow(100, held(10, peak: 100))], chain: ["codex/gpt-6-astra", "codex/gpt-plain"])
            XCTAssertEqual(pick.model, "codex/gpt-plain", reading.name)
            XCTAssertFalse(pick.degraded, reading.name)
            XCTAssertEqual(pick.reason, "\(why), routing to codex", reading.name)
        }
    }

    /// Every trusted row is judged, not only the worst one. Two accounts can
    /// match one lane; the worst row is named and the blocking credits are quoted.
    func test_stale_anotherAccountsAtReserveRow_holdsTheLane_red() throws {
        let other = Row(label: "Codex weekly", usedPercent: 40, resetAt: now.addingTimeInterval(48 * 3600),
                        windowRole: .chatGPTWeekly, account: "Workspace B", credits: held(5, peak: 100))
        let pick = try decide(old, [weeklyRow(100, held(40, peak: 100)), other])
        assertHeld(pick, why: "\(cappedHead); credits at reserve: balance 5, reserve 10\(staleTail)", "second account")
    }

    /// A lane mapped to a Claude account is not judged on ChatGPT rows.
    func test_stale_claudeLane_ignoresChatGPTRows_pin() throws {
        for credits in [held(10, peak: 100), nil] {
            let pick = try decide(old, [weeklyRow(100, credits)], chain: ["codex/gpt-6-astra"]) {
                $0.usageLanes["codex/gpt-6-astra"] = .claudeAccount(accountId: "acct-primary", labelContains: nil, isPrimary: nil)
            }
            XCTAssertEqual(pick.model, "codex/gpt-6-astra")
            XCTAssertFalse(pick.degraded)
            XCTAssertEqual(pick.reason, "codex/gpt-6-astra account \"Account A\" weekly 70% ok")
        }
    }

    /// A held lane the caller cannot reach is not a hold for that caller, so
    /// its forced pick is not retryable.
    func test_stale_holdOnACallerFilteredLane_isNotRetryable_pin() throws {
        let pick = try decide(old, [weeklyRow(100, held(10, peak: 100))], claudeWeekly: 99) {
            $0.callers = [BrokerPolicy.defaultCaller: BrokerCallerPolicy(routes: [.native])]
        }
        XCTAssertEqual(pick.model, "native/claude-opus-5-5")
        XCTAssertEqual(pick.source, .forcedDegraded)
        XCTAssertEqual(pick.retryable, false)
        XCTAssertEqual(pick.reason, "no reachable candidate had headroom; forcing top reachable choice native/claude-opus-5-5 (degraded)")
    }

    // MARK: review round 1 invariants

    /// The worst row is judged before the rows in row order, so its credits
    /// are the ones quoted when an earlier row is at the reserve too.
    func test_stale_worstRow_isJudgedFirst_red() throws {
        let pick = try decide(old, [sessionRow(60, held(5, peak: 100)), weeklyRow(100, held(10, peak: 100))])
        assertHeld(pick, why: staleWhy, "worst first")
    }

    /// The first maximum wins a tie between rows, as in the fresh gate.
    func test_stale_firstMaximum_winsATie_red() throws {
        let pick = try decide(old, [weeklyRow(100, held(10, peak: 100)), sessionRow(100, held(5, peak: 100))])
        assertHeld(pick, why: staleWhy, "tie")
    }

    /// A worst row at exactly the cap carries the cap text.
    func test_stale_exactlyAtTheCap_carriesTheCapText_red() throws {
        let why = "codex/gpt-6-astra chatgpt \"Codex weekly\" 90% >= 90%; credits at reserve: balance 10, reserve 10\(staleTail)"
        assertHeld(try decide(old, [weeklyRow(90, held(10, peak: 100))]), why: why, "at the cap")
    }

    /// The worst row is named, not the row whose credits hold the lane.
    func test_stale_namesTheWorstRow_notTheBlockingRow_red() throws {
        let pick = try decide(old, [weeklyRow(100, held(40, peak: 100)), sessionRow(40, held(5, peak: 100))])
        assertHeld(pick, why: "\(cappedHead); credits at reserve: balance 5, reserve 10\(staleTail)", "blocking row")
    }

    /// The forced pick of another candidate, with the held lane refused.
    private func forcedOtherCandidate(_ reading: Reading, file: StaticString = #filePath, line: UInt = #line) throws -> BrokerDecision {
        let pick = try decide(reading, [weeklyRow(100, held(10, peak: 100))], chain: chain.reversed(), claudeWeekly: 99)
        XCTAssertEqual(pick.model, "native/claude-opus-5-5", reading.name, file: file, line: line)
        XCTAssertEqual(pick.source, .forcedDegraded, reading.name, file: file, line: line)
        XCTAssertTrue(pick.degraded, reading.name, file: file, line: line)
        XCTAssertEqual(pick.reason, "no candidate had headroom; forcing top choice native/claude-opus-5-5 (degraded)",
                       reading.name, file: file, line: line)
        XCTAssertEqual(pick.candidatesTried.first { $0.candidate == "codex/gpt-6-astra" }?.available, false,
                       reading.name, file: file, line: line)
        return pick
    }

    /// B1: a stale hold keeps the forced pick retryable when the forced winner
    /// is another candidate, not the held lane.
    func test_stale_holdKeepsAForcedPickOfAnotherCandidateRetryable_red() throws {
        XCTAssertEqual(try forcedOtherCandidate(old).retryable, true)
    }

    func test_fresh_forcedPickOfAnotherCandidate_isNotRetryable_pin() throws {
        XCTAssertEqual(try forcedOtherCandidate(Reading()).retryable, false)
    }
}
