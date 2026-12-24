import Foundation
import XCTest
@testable import Pinemeter

/// Ticket #321: when the forced degraded winner is itself a lane held for the
/// credit reserve, the forced reason names the reserve. Every other reason
/// keeps its bytes. Every literal here is shared with
/// `routing/engine/credits_reserve_forced_reason_test.go`.
///
/// A method named `_red` fails before the clause exists. A method named
/// `_pin` passes before it and must keep passing.
final class ChatGPTCreditReserveForcedReasonTests: XCTestCase {
    private typealias Row = OracleSnapshot.ChatGPTRow
    private let now = BrokerFixture.now
    private let codex = BrokerCandidate(route: .codex, model: "gpt-6-astra")
    private let claude = BrokerCandidate(route: .native, model: "claude-opus-5-5")
    private let only = ["codex/gpt-6-astra"]
    private let chain = ["codex/gpt-6-astra", "native/claude-opus-5-5"]
    private let besideHealthy = ["codex/gpt-6-astra", "codex/gpt-plain"]

    private let forcedCodexWhy = "no candidate had headroom; forcing top choice codex/gpt-6-astra (degraded)"
    private let forcedBelowReserve = "; this pick spends prepaid credits below the reserve"
    private var forcedCodexHeldWhy: String { forcedCodexWhy + forcedBelowReserve }
    private let forcedReachableCodexWhy =
        "no reachable candidate had headroom; forcing top reachable choice codex/gpt-6-astra (degraded)"
    private let forcedClaudeWhy = "no candidate had headroom; forcing top choice native/claude-opus-5-5 (degraded)"
    private let forcedReachableClaudeWhy =
        "no reachable candidate had headroom; forcing top reachable choice native/claude-opus-5-5 (degraded)"
    private let forcedFaultAction = "For human confirmation, the operator can sign in at chatgpt.com in a browser and choose Scan for accounts in Pinemeter. "
        + "Codex routes use the ChatGPT account."
    private let refresh = BrokerDecision.refreshAndRepickAction
    private let restore = BrokerDecision.restoreActionFor(heldLanes: ["codex/gpt-6-astra"])
    private let belowWhy =
        "codex/gpt-6-astra chatgpt \"Codex weekly\" 60%; credits at reserve: balance 5, reserve 10; last known reading, account not polled"

    // MARK: world

    private struct Options {
        var name = "fresh"
        /// The main reading; fresh unless set.
        var state = BrokerQuotaState.fresh
        var lastUpdated: Date? = BrokerFixture.now
        var cooldowns: [String: Date] = [:]
        var claudeWeekly: Double = 70
        var claudeResetIn: TimeInterval = 60 * 3600
        var routes: [BrokerPolicy.Route]?
    }

    private var fresh: Options { Options() }
    private var old: Options { Options(name: "a old timestamp", lastUpdated: now.addingTimeInterval(-7200)) }
    private var staleKinds: [Options] {
        [old, Options(name: "b state stale", state: .stale), Options(name: "c state error", state: .error),
         Options(name: "d state unavailable", state: .unavailable), Options(name: "e no timestamp", lastUpdated: nil),
         Options(name: "f future timestamp", lastUpdated: now.addingTimeInterval(60))]
    }

    /// Refuses the Claude lane, so nothing in the chain has headroom.
    private func capped(_ options: Options) -> Options {
        var options = options
        options.claudeWeekly = 99
        return options
    }

    private func cooling(_ options: Options) -> Options {
        var options = options
        options.cooldowns = ["codex": now.addingTimeInterval(3600)]
        return options
    }

    /// Limits the default caller to `routes` and caps Claude.
    private func callerRoutes(_ routes: [BrokerPolicy.Route], _ options: Options) -> Options {
        var options = capped(options)
        options.routes = routes
        return options
    }

    private func held(_ balance: Double?, peak: Double? = nil, hasCredits: Bool = true,
                      unlimited: Bool = false) -> BrokerCreditsStatus {
        BrokerCreditsStatus(hasCredits: hasCredits, unlimited: unlimited, balance: balance,
                            burnPerHour: nil, exhaustsAt: nil, peakBalance: peak)
    }

    /// Account A's weekly row in the main reading.
    private func weeklyRow(_ used: Double, _ credits: BrokerCreditsStatus?) -> Row {
        .init(label: "Codex weekly", usedPercent: used, resetAt: now.addingTimeInterval(48 * 3600),
              windowRole: .chatGPTWeekly, account: "Workspace A", credits: credits)
    }

    /// Account A's last known weekly row, read two hours before `now`.
    private func lastKnownRow(_ used: Double, _ credits: BrokerCreditsStatus?) -> Row {
        .init(label: "Codex weekly", usedPercent: used, resetAt: now.addingTimeInterval(48 * 3600),
              windowRole: .chatGPTWeekly, account: "Workspace A", credits: credits,
              lastKnownAt: now.addingTimeInterval(-7200))
    }

    /// Account B's row in the main reading.
    private var healthyRow: Row {
        .init(label: "Codex weekly", usedPercent: 30, resetAt: now.addingTimeInterval(48 * 3600),
              windowRole: .chatGPTWeekly, account: "Workspace B")
    }

    private var atReserve: [Row] { [weeklyRow(100, held(10, peak: 100))] }
    private var lastKnownAtReserve: [Row] { [lastKnownRow(60, held(5, peak: 100))] }

    /// The decide world of `ChatGPTCreditReserveStaleTests`. With a last known
    /// list it is the world of `ChatGPTCreditReserveLastKnownTests`: each lane
    /// is mapped to its own account, and the main rows are account B's.
    private func world(_ options: Options, rows: [Row], lastKnown: [Row]?, chain: [String])
        -> (BrokerPolicy, OracleSnapshot, BrokerDemand) {
        var policy = BrokerFixture.policy(
            roles: ["review": chain],
            models: ["gpt-6-astra": .init(quota: .chatGPT(labelContains: nil))])
        policy.equalQuality = ["review": [["claude-opus-5-5", "gpt-6-astra"]]]
        policy.agentModelAliases["claude-opus-5-5"] = "opus"
        policy.thresholds.preferExpiringQuota = true
        if lastKnown != nil {
            for id in ["codex/gpt-6-astra", "t3/gpt-6-astra"] {
                policy.usageLanes[id] = .chatGPT(labelContains: "Workspace A")
            }
            policy.usageLanes["codex/gpt-plain"] = .chatGPT(labelContains: "Workspace B")
        }
        if let routes = options.routes {
            policy.callers = [BrokerPolicy.defaultCaller: BrokerCallerPolicy(routes: routes)]
        }
        let account = BrokerFixture.account(label: "Account A", weekly: options.claudeWeekly,
                                            weeklyResetAt: now.addingTimeInterval(options.claudeResetIn))
        let oracle = BrokerFixture.oracle(accounts: [account], chatGPTState: options.state, chatGPTRows: rows,
                                          chatGPTLastUpdated: options.lastUpdated, chatGPTConfigured: true,
                                          chatGPTLastKnownRows: lastKnown ?? [])
        let demand = BrokerDemand(historyDays: 3, historySufficient: true, roles: ["review": 100], pools: [
            "claude:acct-primary:weekly": .init(rateMilli: 100, windowDecisions: 6, ledgerDecisions: 12),
            "chatgpt:Workspace A:Codex weekly": .init(rateMilli: 100, windowDecisions: 6, ledgerDecisions: 12)])
        return (policy, oracle, demand)
    }

    /// A decision on the main rows only.
    private func decide(_ options: Options, _ rows: [Row], chain: [String]) throws -> BrokerDecision {
        let (policy, oracle, demand) = world(options, rows: rows, lastKnown: nil, chain: chain)
        return try BrokerEngine.decide(role: "review", caller: nil, policy: policy, oracle: oracle,
                                       cooldowns: options.cooldowns, now: now, t3: [:], demand: demand)
    }

    /// A decision with account A on the last known list and account B's
    /// healthy row in the main reading.
    private func decide(lastKnown: [Row], _ options: Options, chain: [String]) throws -> BrokerDecision {
        let (policy, oracle, demand) = world(options, rows: [healthyRow], lastKnown: lastKnown, chain: chain)
        return try BrokerEngine.decide(role: "review", caller: nil, policy: policy, oracle: oracle,
                                       cooldowns: options.cooldowns, now: now, t3: [:], demand: demand)
    }

    /// A forced degraded pick. The reason is checked apart from `retryable`
    /// and `suggestedAction`, which must equal `main` in every test here.
    private func assertForced(_ pick: BrokerDecision, model: String = "codex/gpt-6-astra", reason: String,
                              retryable: Bool, action: String? = nil, _ name: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(pick.model, model, name, file: file, line: line)
        XCTAssertTrue(pick.degraded, name, file: file, line: line)
        XCTAssertEqual(pick.source, .forcedDegraded, name, file: file, line: line)
        // A degraded pick carries its reason twice.
        XCTAssertEqual(pick.reason, reason, name, file: file, line: line)
        XCTAssertEqual(pick.degradedReason, reason, name, file: file, line: line)
        XCTAssertEqual(pick.retryable, retryable, name, file: file, line: line)
        XCTAssertEqual(pick.suggestedAction, retryable ? action ?? refresh : nil, name, file: file, line: line)
    }

    // MARK: RED

    /// The forced winner is refused by the fresh at-reserve gate.
    func test_forcedReason_freshAtReserveWinner_namesTheReserve_red() throws {
        assertForced(try decide(fresh, atReserve, chain: only), reason: forcedCodexHeldWhy, retryable: false, "only candidate")
        assertForced(try decide(capped(fresh), atReserve, chain: chain), reason: forcedCodexHeldWhy, retryable: false,
                     "others refused")
        // A cooldown refuses the lane before the ChatGPT gate runs. The flag
        // is copied onto that refusal, so the clause is shown.
        assertForced(try decide(cooling(fresh), atReserve, chain: only), reason: forcedCodexHeldWhy, retryable: false, "cooling")
        // The reserve can be unknown: an unknown balance is at the reserve.
        assertForced(try decide(fresh, [weeklyRow(100, held(nil))], chain: only), reason: forcedCodexHeldWhy,
                     retryable: false, "balance unknown")
    }

    /// The forced winner is held on the last known rows of a reading that is
    /// not fresh (ticket #320, PR #326).
    func test_forcedReason_staleHoldWinner_namesTheReserve_red() throws {
        for kind in staleKinds {
            assertForced(try decide(kind, atReserve, chain: only), reason: forcedCodexHeldWhy, retryable: true,
                         action: kind.state == .error ? forcedFaultAction : refresh, kind.name)
        }
        assertForced(try decide(capped(old), atReserve, chain: chain), reason: forcedCodexHeldWhy, retryable: true,
                     "others refused")
        assertForced(try decide(cooling(old), atReserve, chain: only), reason: forcedCodexHeldWhy, retryable: true, "cooling")
        // The hold does not depend on the cap.
        assertForced(try decide(cooling(old), [weeklyRow(60, held(5, peak: 100))], chain: only), reason: forcedCodexHeldWhy,
                     retryable: true, "below the cap, cooling")
    }

    /// The forced winner is held on the last known list of an account that is
    /// not polled (ticket #320, PR #328).
    func test_forcedReason_lastKnownHoldWinner_namesTheReserve_red() throws {
        assertForced(try decide(lastKnown: lastKnownAtReserve, fresh, chain: only), reason: forcedCodexHeldWhy,
                     retryable: true, action: restore, "only candidate")
        assertForced(try decide(lastKnown: lastKnownAtReserve, capped(fresh), chain: chain), reason: forcedCodexHeldWhy,
                     retryable: true, action: restore, "others refused")
        assertForced(try decide(lastKnown: lastKnownAtReserve, cooling(fresh), chain: only), reason: forcedCodexHeldWhy,
                     retryable: true, action: restore, "cooling")
        // The main reading is stale, but its row is account B's and holds nothing.
        assertForced(try decide(lastKnown: lastKnownAtReserve, old, chain: only), reason: forcedCodexHeldWhy,
                     retryable: true, action: restore, "beside a stale reading")
    }

    /// A caller filter changes the prefix of the forced reason, not the clause.
    func test_forcedReason_reachablePrefix_namesTheReserve_red() throws {
        let reason = forcedReachableCodexWhy + forcedBelowReserve
        assertForced(try decide(callerRoutes([.codex], fresh), atReserve, chain: chain), reason: reason, retryable: false, "fresh")
        assertForced(try decide(callerRoutes([.codex], old), atReserve, chain: chain), reason: reason, retryable: true, "stale")
        assertForced(try decide(lastKnown: lastKnownAtReserve, callerRoutes([.codex], fresh), chain: chain), reason: reason,
                     retryable: true, action: restore, "last known")
    }

    /// The clause follows the credit reserve flag of the winner's own
    /// evaluation, with either prefix.
    func test_buildReason_forcedClause_followsTheWinnersFlag_red() {
        let refused = [BrokerCandidateTried(candidate: "codex/gpt-6-astra", available: false, why: "refused")]
        let filtered = [BrokerCandidateTried(candidate: "native/claude-opus-5-5", available: false, callerFiltered: true,
                                             why: "filtered")] + refused
        let flagged = BrokerEngine.Evaluation.atCreditReserve("refused")
        XCTAssertEqual(BrokerEngine.buildReason(source: .forcedDegraded, winner: codex, evaluation: flagged, tried: refused),
                       forcedCodexHeldWhy)
        XCTAssertEqual(BrokerEngine.buildReason(source: .forcedDegraded, winner: codex, evaluation: flagged, tried: filtered),
                       forcedReachableCodexWhy + forcedBelowReserve)
    }

    // MARK: PIN

    /// Without the flag, and for a pick that is not forced, nothing is added.
    func test_buildReason_forcedClause_followsTheWinnersFlag_pin() {
        let refused = [BrokerCandidateTried(candidate: "codex/gpt-6-astra", available: false, why: "refused")]
        let filtered = [BrokerCandidateTried(candidate: "native/claude-opus-5-5", available: false, callerFiltered: true,
                                             why: "filtered")] + refused
        for evaluation in [nil, BrokerEngine.Evaluation.unavailable("refused")] {
            XCTAssertEqual(BrokerEngine.buildReason(source: .forcedDegraded, winner: codex, evaluation: evaluation, tried: refused),
                           forcedCodexWhy)
            XCTAssertEqual(BrokerEngine.buildReason(source: .forcedDegraded, winner: codex, evaluation: evaluation, tried: filtered),
                           forcedReachableCodexWhy)
        }
        XCTAssertEqual(BrokerEngine.buildReason(source: .policy, winner: claude, evaluation: .atCreditReserve("refused"),
                                                tried: refused), "refused")
    }

    /// A capped lane with no credits is forced with today's text.
    func test_forcedReason_cappedLaneWithoutCredits_isUnchanged_pin() throws {
        let bare = [weeklyRow(100, nil)]
        assertForced(try decide(fresh, bare, chain: only), reason: forcedCodexWhy, retryable: false, "fresh")
        assertForced(try decide(fresh, [weeklyRow(100, held(5, peak: 100, hasCredits: false))], chain: only),
                     reason: forcedCodexWhy, retryable: false, "fresh, credits off")
        assertForced(try decide(capped(fresh), bare, chain: chain), reason: forcedCodexWhy, retryable: false,
                     "fresh, others refused")
        assertForced(try decide(cooling(old), bare, chain: only), reason: forcedCodexWhy, retryable: false, "stale, cooling")
        assertForced(try decide(lastKnown: [], cooling(fresh), chain: only), reason: forcedCodexWhy, retryable: false,
                     "no list, cooling")
        assertForced(try decide(callerRoutes([.codex], fresh), bare, chain: chain), reason: forcedReachableCodexWhy,
                     retryable: false, "reachable")
    }

    /// The forced winner is a Claude lane. A held Codex lane in the chain,
    /// ranked lower or out of the caller's reach, does not change the text.
    func test_forcedReason_claudeWinnerBesideAHeldLane_isUnchanged_pin() throws {
        let lower = Array(chain.reversed())
        let native = "native/claude-opus-5-5"
        assertForced(try decide(capped(fresh), atReserve, chain: lower), model: native, reason: forcedClaudeWhy,
                     retryable: false, "fresh, ranked lower")
        assertForced(try decide(capped(old), atReserve, chain: lower), model: native, reason: forcedClaudeWhy,
                     retryable: true, "stale, ranked lower")
        assertForced(try decide(lastKnown: lastKnownAtReserve, capped(fresh), chain: lower), model: native,
                     reason: forcedClaudeWhy, retryable: true, action: restore, "last known, ranked lower")

        assertForced(try decide(callerRoutes([.native], fresh), atReserve, chain: chain), model: native,
                     reason: forcedReachableClaudeWhy, retryable: false, "fresh, unreachable")
        assertForced(try decide(callerRoutes([.native], old), atReserve, chain: chain), model: native,
                     reason: forcedReachableClaudeWhy, retryable: false, "stale, unreachable")
        assertForced(try decide(lastKnown: lastKnownAtReserve, callerRoutes([.native], fresh), chain: chain), model: native,
                     reason: forcedReachableClaudeWhy, retryable: false, "last known, unreachable")
    }

    /// A forced winner whose credits are spendable is not held.
    func test_forcedReason_winnerWithSpendableCredits_isUnchanged_pin() throws {
        let spendable = [weeklyRow(100, held(40, peak: 100))]
        assertForced(try decide(cooling(fresh), spendable, chain: only), reason: forcedCodexWhy, retryable: false, "fresh")
        assertForced(try decide(cooling(fresh), [weeklyRow(100, held(nil, hasCredits: false, unlimited: true))], chain: only),
                     reason: forcedCodexWhy, retryable: false, "fresh, unlimited")
        assertForced(try decide(cooling(old), spendable, chain: only), reason: forcedCodexWhy, retryable: false, "stale")
        assertForced(try decide(lastKnown: [lastKnownRow(60, held(40, peak: 100))], cooling(fresh), chain: only),
                     reason: forcedCodexWhy, retryable: false, "last known")
        // At the reserve below the cap is not a fresh hold: credits change nothing there.
        assertForced(try decide(cooling(fresh), [weeklyRow(60, held(5, peak: 100))], chain: only), reason: forcedCodexWhy,
                     retryable: false, "fresh, below the cap")
    }

    private func assertPick(_ pick: BrokerDecision, model: String, source: BrokerDecisionSource = .policy,
                            degraded: Bool = false, reason: String, _ name: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(pick.model, model, name, file: file, line: line)
        XCTAssertEqual(pick.source, source, name, file: file, line: line)
        XCTAssertEqual(pick.degraded, degraded, name, file: file, line: line)
        XCTAssertEqual(pick.reason, reason, name, file: file, line: line)
        XCTAssertEqual(pick.degradedReason, degraded ? reason : nil, name, file: file, line: line)
    }

    /// A reason that is not a forced pick keeps its bytes beside a held lane.
    func test_reasonsThatAreNotForcedPicks_areUnchangedBesideAHeldLane_pin() throws {
        let native = "native/claude-opus-5-5"
        let nativeOK = "native weekly 70% < 85% ok; session 10% ok"
        // A policy pick.
        assertPick(try decide(fresh, atReserve, chain: chain), model: native, reason: nativeOK, "policy, fresh")
        assertPick(try decide(old, atReserve, chain: chain), model: native, reason: nativeOK, "policy, stale")
        assertPick(try decide(lastKnown: lastKnownAtReserve, fresh, chain: besideHealthy), model: "codex/gpt-plain",
                   reason: "\(belowWhy), routing to codex", "policy, last known")
        // A fail-open pick: account B's lane fails open on a stale reading that holds nothing.
        assertPick(try decide(lastKnown: lastKnownAtReserve, old, chain: besideHealthy), model: "codex/gpt-plain", degraded: true,
                   reason: "codex/gpt-plain lane oracle has no fresh data; failing open (degraded)", "fail-open, last known")
        // A paced pick.
        var paced = fresh
        paced.claudeResetIn = 150 * 3600
        var pacedOld = old
        pacedOld.claudeResetIn = 150 * 3600
        let pacedWhy = "native weekly pacing risk; taken because no lane had spare pace"
        assertPick(try decide(paced, atReserve, chain: chain), model: native, reason: pacedWhy, "paced, fresh")
        assertPick(try decide(pacedOld, atReserve, chain: chain), model: native, reason: pacedWhy, "paced, stale")
        assertPick(try decide(lastKnown: lastKnownAtReserve, paced, chain: chain), model: native, reason: pacedWhy,
                   "paced, last known")
        // A human override, of the held lane and of the other lane.
        let worlds = [("fresh", world(fresh, rows: atReserve, lastKnown: nil, chain: chain)),
                      ("stale", world(old, rows: atReserve, lastKnown: nil, chain: chain)),
                      ("last known", world(fresh, rows: [healthyRow], lastKnown: lastKnownAtReserve, chain: chain))]
        for (name, (policy, oracle, _)) in worlds {
            for id in chain {
                let pick = try BrokerEngine.decideOverride(role: "review", caller: nil, overrideCandidate: id, policy: policy,
                                                           oracle: oracle, cooldowns: [:], now: now, t3: [:])
                assertPick(pick, model: id, source: .humanOverride, reason: "explicit human override: quota gates bypassed",
                           "\(name) \(id)")
            }
        }
    }
}
