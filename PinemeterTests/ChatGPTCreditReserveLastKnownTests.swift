import Foundation
import XCTest
@testable import Pinemeter

/// Ticket #320, second part: a separate list of last known ChatGPT rows holds
/// the lane of an account that is not polled, whatever the freshness of the
/// main reading, and no other reader sees it. Every literal here is shared
/// with `routing/engine/credits_reserve_last_known_test.go`.
///
/// A method named `_red` fails before the rule exists. A method named `_pin`
/// passes before it and must keep passing.
final class ChatGPTCreditReserveLastKnownTests: XCTestCase {
    private typealias Row = OracleSnapshot.ChatGPTRow
    private let now = BrokerFixture.now
    private let codex = BrokerCandidate(route: .codex, model: "gpt-6-astra")
    private let claude = BrokerCandidate(route: .native, model: "claude-opus-5-5")
    /// Account A's lane, then the lane of the healthy account B.
    private let besideHealthy = ["codex/gpt-6-astra", "codex/gpt-plain"]
    private let besideClaude = ["codex/gpt-6-astra", "native/claude-opus-5-5"]
    private let only = ["codex/gpt-6-astra"]

    private let tail = "; last known reading, account not polled"
    private var belowWhy: String {
        "codex/gpt-6-astra chatgpt \"Codex weekly\" 60%; credits at reserve: balance 5, reserve 10\(tail)"
    }
    private var cappedWhy: String {
        "codex/gpt-6-astra chatgpt \"Codex weekly\" 100%; credits at reserve: balance 5, reserve 10\(tail)"
    }
    private let healthy = "codex/gpt-plain chatgpt \"Codex weekly\" 30% < 90% ok"
    private let cappedHead = "codex/gpt-6-astra chatgpt \"Codex weekly\" 100% >= 90%"
    private var staleReserve: String { "\(cappedHead); credits at reserve: balance 10, reserve 10" }
    private var staleWhy: String { "\(staleReserve); last known, ChatGPT reading is stale" }
    private let openWhy = "codex/gpt-6-astra lane oracle has no fresh data; failing open"
    private let forcedCodexWhy = "no candidate had headroom; forcing top choice codex/gpt-6-astra (degraded)"
    /// A forced winner that is held names the reserve (ticket #321).
    private var forcedCodexHeldWhy: String { "\(forcedCodexWhy); this pick spends prepaid credits below the reserve" }

    // MARK: world

    private func held(_ balance: Double?, peak: Double? = nil, hasCredits: Bool = true,
                      unlimited: Bool = false) -> BrokerCreditsStatus {
        BrokerCreditsStatus(hasCredits: hasCredits, unlimited: unlimited, balance: balance,
                            burnPerHour: nil, exhaustsAt: nil, peakBalance: peak)
    }

    /// Account A's last known weekly row, read two hours before `now`.
    private func lastKnownRow(_ used: Double?, _ credits: BrokerCreditsStatus?, resetIn: TimeInterval? = 48 * 3600,
                              readAgo: TimeInterval? = 7200, account: String = "Workspace A") -> Row {
        .init(label: "Codex weekly", usedPercent: used, resetAt: resetIn.map { now.addingTimeInterval($0) },
              windowRole: .chatGPTWeekly, account: account, credits: credits,
              lastKnownAt: readAgo.map { now.addingTimeInterval(-$0) })
    }

    private func sessionRow(_ used: Double, _ credits: BrokerCreditsStatus?) -> Row {
        .init(label: "Codex 5h", usedPercent: used, resetAt: now.addingTimeInterval(2 * 3600), windowRole: .chatGPT5h,
              windowSeconds: 18000, account: "Workspace A", credits: credits, lastKnownAt: now.addingTimeInterval(-7200))
    }

    /// Account A's row in the main reading.
    private func mainRow(_ used: Double, _ credits: BrokerCreditsStatus?) -> Row {
        .init(label: "Codex weekly", usedPercent: used, resetAt: now.addingTimeInterval(48 * 3600),
              windowRole: .chatGPTWeekly, account: "Workspace A", credits: credits)
    }

    /// Account B's row in the main reading.
    private var healthyRow: Row {
        .init(label: "Codex weekly", usedPercent: 30, resetAt: now.addingTimeInterval(48 * 3600),
              windowRole: .chatGPTWeekly, account: "Workspace B")
    }

    private struct Options {
        /// The main reading; fresh unless set.
        var state = BrokerQuotaState.fresh
        var lastUpdated: Date? = BrokerFixture.now
        /// The main rows; account B's healthy row unless set.
        var rows: [Row]?
        var cooldowns: [String: Date] = [:]
        var t3: [String: T3Liveness] = [:]
        var claudeWeekly: Double = 70
        var edit: (inout BrokerPolicy) -> Void = { _ in }
    }

    private var staleReading: Options { Options(lastUpdated: now.addingTimeInterval(-7200)) }

    /// The decide world of `ChatGPTCreditReserveStaleTests`, with each lane
    /// mapped to its own account and the last known list set.
    private func world(_ lastKnown: [Row], chain: [String], _ options: Options)
        -> (BrokerPolicy, OracleSnapshot, BrokerDemand) {
        var policy = BrokerFixture.policy(
            roles: ["review": chain],
            models: ["gpt-6-astra": .init(quota: .chatGPT(labelContains: nil))])
        policy.equalQuality = ["review": [["claude-opus-5-5", "gpt-6-astra"]]]
        policy.agentModelAliases["claude-opus-5-5"] = "opus"
        policy.thresholds.preferExpiringQuota = true
        for id in ["codex/gpt-6-astra", "t3/gpt-6-astra"] {
            policy.usageLanes[id] = .chatGPT(labelContains: "Workspace A")
        }
        policy.usageLanes["codex/gpt-plain"] = .chatGPT(labelContains: "Workspace B")
        options.edit(&policy)
        let account = BrokerFixture.account(label: "Account A", weekly: options.claudeWeekly,
                                            weeklyResetAt: now.addingTimeInterval(60 * 3600))
        let oracle = BrokerFixture.oracle(accounts: [account], chatGPTState: options.state,
                                          chatGPTRows: options.rows ?? [healthyRow],
                                          chatGPTLastUpdated: options.lastUpdated, chatGPTConfigured: true,
                                          chatGPTLastKnownRows: lastKnown)
        let demand = BrokerDemand(historyDays: 3, historySufficient: true, roles: ["review": 100], pools: [
            "claude:acct-primary:weekly": .init(rateMilli: 100, windowDecisions: 6, ledgerDecisions: 12),
            "chatgpt:Workspace A:Codex weekly": .init(rateMilli: 100, windowDecisions: 6, ledgerDecisions: 12)])
        return (policy, oracle, demand)
    }

    private func decide(_ lastKnown: [Row], chain: [String]? = nil, _ options: Options = Options()) throws -> BrokerDecision {
        let (policy, oracle, demand) = world(lastKnown, chain: chain ?? besideHealthy, options)
        return try BrokerEngine.decide(role: "review", caller: nil, policy: policy, oracle: oracle,
                                       cooldowns: options.cooldowns, now: now, t3: options.t3, demand: demand)
    }

    private func evaluate(_ candidate: BrokerCandidate, _ lastKnown: [Row], t3: [String: T3Liveness] = [:],
                          local: BrokerLocalLoad? = nil, edit: @escaping (inout BrokerPolicy) -> Void = { _ in })
        -> BrokerEngine.Evaluation {
        var options = Options()
        options.edit = edit
        let (policy, oracle, _) = world(lastKnown, chain: [candidate.id], options)
        return BrokerEngine.evaluate(
            candidate: candidate, policy: policy, oracle: oracle,
            block: BrokerEngine.oracleBlock(from: oracle, thresholds: policy.thresholds, now: now),
            cooldowns: [:], now: now, t3: t3, local: local)
    }

    /// The canonical decision without the echo of the last known list.
    private func bytes(_ decision: BrokerDecision) throws -> String {
        let data = try BrokerDecision.makeEncoder().encode(decision)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var oracle = try XCTUnwrap(object["oracle"] as? [String: Any])
        oracle["chatGPTLastKnownRows"] = nil
        object["oracle"] = oracle
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    /// The list changes nothing in the decision. Returns the decision made with it.
    private func assertUnchanged(_ lastKnown: [Row], _ name: String, chain: [String]? = nil, _ options: Options = Options(),
                                 file: StaticString = #filePath, line: UInt = #line) throws -> BrokerDecision {
        let with = try decide(lastKnown, chain: chain, options)
        XCTAssertEqual(try bytes(with), try bytes(try decide([], chain: chain, options)), name, file: file, line: line)
        return with
    }

    /// Today's fail-open pick of account A's lane, with or without the list.
    private func assertOpen(_ lastKnown: [Row], _ name: String, _ options: Options = Options(),
                            file: StaticString = #filePath, line: UInt = #line) throws {
        let pick = try assertUnchanged(lastKnown, name, options, file: file, line: line)
        XCTAssertEqual(pick.model, "codex/gpt-6-astra", name, file: file, line: line)
        XCTAssertTrue(pick.degraded, name, file: file, line: line)
        XCTAssertEqual(pick.source, .policy, name, file: file, line: line)
        XCTAssertEqual(pick.reason, "\(openWhy) (degraded)", name, file: file, line: line)
    }

    /// The lane is refused with `why` and is not a backup.
    private func assertHeld(_ pick: BrokerDecision, _ id: String = "codex/gpt-6-astra", why: String, _ name: String,
                            resolution: BrokerCandidateResolution? = nil,
                            file: StaticString = #filePath, line: UInt = #line) {
        let row = pick.candidatesTried.first { $0.candidate == id }
        XCTAssertEqual(row, BrokerCandidateTried(candidate: id, available: false, why: why, resolution: resolution), name, file: file, line: line)
        XCTAssertFalse(pick.backups.contains { $0.candidate == id }, name, file: file, line: line)
    }

    /// The hold of account A's lane next to the healthy account B: A is
    /// refused with `why`, B is the pick, and A is in no tier.
    private func assertHeldBesideHealthy(_ pick: BrokerDecision, why: String, _ name: String,
                                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(pick.model, "codex/gpt-plain", name, file: file, line: line)
        XCTAssertFalse(pick.degraded, name, file: file, line: line)
        XCTAssertEqual(pick.source, .policy, name, file: file, line: line)
        XCTAssertEqual(pick.reason, "\(why), routing to codex", name, file: file, line: line)
        assertHeld(pick, why: why, name, file: file, line: line)
        XCTAssertEqual(pick.candidatesTried.first { $0.candidate == "codex/gpt-plain" },
                       BrokerCandidateTried(candidate: "codex/gpt-plain", available: true, why: healthy), name, file: file, line: line)
        XCTAssertEqual(pick.backups.map(\.candidate), [], name, file: file, line: line)
    }

    /// Account B's decision with B first in the chain. It is the same with and
    /// without the list.
    private func healthyPick(_ lastKnown: [Row], file: StaticString = #filePath, line: UInt = #line) throws -> BrokerDecision {
        let pick = try decide(lastKnown, chain: besideHealthy.reversed())
        XCTAssertEqual(pick.model, "codex/gpt-plain", file: file, line: line)
        XCTAssertFalse(pick.degraded, file: file, line: line)
        XCTAssertEqual(pick.source, .policy, file: file, line: line)
        XCTAssertEqual(pick.reason, healthy, file: file, line: line)
        XCTAssertEqual(pick.candidatesTried, [BrokerCandidateTried(candidate: "codex/gpt-plain", available: true, why: healthy)],
                       file: file, line: line)
        return pick
    }

    /// Account A's lane is still B's backup.
    private func assertHealthyKeepsItsBackup(_ lastKnown: [Row], file: StaticString = #filePath, line: UInt = #line) throws {
        let pick = try healthyPick(lastKnown, file: file, line: line)
        XCTAssertEqual(pick.backups.map(\.candidate), ["codex/gpt-6-astra"], file: file, line: line)
        XCTAssertEqual(pick.backups.map(\.why), ["headroom unverified: \(openWhy)"], file: file, line: line)
    }

    // MARK: a, b

    /// A fresh reading for account B, and account A's last known row at the
    /// reserve below the cap.
    func test_lastKnown_atReserveBelowCap_holdsTheLaneBesideAHealthyAccount_red() throws {
        let lastKnown = [lastKnownRow(60, held(5, peak: 100))]
        assertHeldBesideHealthy(try decide(lastKnown), why: belowWhy, "below cap")
        XCTAssertEqual(evaluate(codex, lastKnown), .atCreditReserve(belowWhy))
        XCTAssertEqual(try healthyPick(lastKnown).backups.map(\.candidate), [])
    }

    /// The same with account A capped. The text carries no cap clause.
    func test_lastKnown_atReserveCapped_holdsTheLaneBesideAHealthyAccount_red() throws {
        let lastKnown = [lastKnownRow(100, held(5, peak: 100))]
        assertHeldBesideHealthy(try decide(lastKnown), why: cappedWhy, "capped")
        XCTAssertEqual(evaluate(codex, lastKnown), .atCreditReserve(cappedWhy))
        XCTAssertEqual(try healthyPick(lastKnown).backups.map(\.candidate), [])
    }

    /// Without the list account B's decision is today's.
    func test_lastKnown_absent_keepsTheHealthyAccountsDecision_pin() throws {
        try assertHealthyKeepsItsBackup([])
        try assertOpen([], "empty")
    }

    // MARK: c

    /// Last known credits that are not at the reserve never hold.
    func test_lastKnown_rowsNotAtReserve_changeNothing_pin() throws {
        let cases: [(String, BrokerCreditsStatus?)] = [
            ("spendable", held(40, peak: 100)),
            ("unlimited", held(nil, hasCredits: false, unlimited: true)),
            ("no credits", nil),
            ("hasCredits false", held(0, hasCredits: false)),
        ]
        for (name, credits) in cases {
            for used in [60.0, 100.0] {
                try assertOpen([lastKnownRow(used, credits)], "\(name) \(used)")
            }
        }
    }

    // MARK: d expiry

    /// A last known row counts until its window resets.
    func test_lastKnown_rowIsTrustedUntilItsResetTime_red() throws {
        assertHeldBesideHealthy(try decide([lastKnownRow(60, held(5, peak: 100), resetIn: 1)]), why: belowWhy, "+1s")
    }

    func test_lastKnown_resetRow_isNotTrusted_pin() throws {
        try assertOpen([lastKnownRow(60, held(5, peak: 100), resetIn: 0)], "at now")
        try assertOpen([lastKnownRow(60, held(5, peak: 100), resetIn: -1)], "-1s")
    }

    private var windowRows: [(label: String, role: ChatGPTUsageData.MenuBarQuotaRole, seconds: Double?, window: TimeInterval)] {
        [("Codex weekly", .chatGPTWeekly, nil, 604800), ("Codex 5h", .chatGPT5h, 18000, 18000),
         ("Codex monthly", .chatGPTMonthly, nil, 2592000)]
    }

    private func windowRow(_ label: String, _ role: ChatGPTUsageData.MenuBarQuotaRole, _ seconds: Double?, readAgo: TimeInterval) -> Row {
        .init(label: label, usedPercent: 60, resetAt: nil, windowRole: role, windowSeconds: seconds,
              account: "Workspace A", credits: held(5, peak: 100), lastKnownAt: now.addingTimeInterval(-readAgo))
    }

    /// With no reset time the row is trusted for its own window after its own
    /// reading, not the main reading.
    func test_lastKnown_missingResetAt_isTrustedForTheRowsOwnWindow_red() throws {
        for (label, role, seconds, window) in windowRows {
            let why = belowWhy.replacingOccurrences(of: "Codex weekly", with: label)
            assertHeldBesideHealthy(try decide([windowRow(label, role, seconds, readAgo: 7200)]), why: why, "\(label) 7200")
            assertHeldBesideHealthy(try decide([windowRow(label, role, seconds, readAgo: window - 1)]), why: why,
                                    "\(label) last second")
        }
    }

    func test_lastKnown_missingResetAt_expiresWithTheRowsOwnWindow_pin() throws {
        for (label, role, seconds, window) in windowRows {
            try assertOpen([windowRow(label, role, seconds, readAgo: window)], "\(label) at expiry")
            try assertOpen([windowRow(label, role, seconds, readAgo: window + 1)], "\(label) past expiry")
        }
    }

    /// A row with no reset time and no reading time is never trusted.
    func test_lastKnown_rowWithNeitherTime_isNotTrusted_pin() throws {
        try assertOpen([lastKnownRow(60, held(5, peak: 100), resetIn: nil, readAgo: nil)], "neither")
        // Swift only: a `Date` can hold a value that is not finite. Such a
        // reading time gives no window.
        for value in [Double.infinity, -Double.infinity, Double.nan] {
            let row = Row(label: "Codex weekly", usedPercent: 60, resetAt: nil,
                          windowRole: .chatGPTWeekly, account: "Workspace A", credits: held(5, peak: 100),
                          lastKnownAt: Date(timeIntervalSinceReferenceDate: value))
            XCTAssertTrue(evaluate(codex, [row]).available, "\(value)")
            XCTAssertFalse(evaluate(codex, [row]).atCreditReserve, "\(value)")
        }
    }

    /// Review round 1, F4: the reset time alone is enough. A row with no
    /// reading time is trusted until its reset time, as a main row of a stale
    /// reading with no time is.
    func test_lastKnown_rowWithoutAReadingTime_isTrustedUntilItsResetTime_red() throws {
        assertHeldBesideHealthy(try decide([lastKnownRow(60, held(5, peak: 100), readAgo: nil)]), why: belowWhy, "+48h")
        assertHeldBesideHealthy(try decide([lastKnownRow(60, held(5, peak: 100), resetIn: 1, readAgo: nil)]), why: belowWhy, "+1s")
        // Swift only: the reset time wins over a reading time that is not finite.
        for value in [Double.infinity, -Double.infinity, Double.nan] {
            let row = Row(label: "Codex weekly", usedPercent: 60, resetAt: now.addingTimeInterval(48 * 3600),
                          windowRole: .chatGPTWeekly, account: "Workspace A", credits: held(5, peak: 100),
                          lastKnownAt: Date(timeIntervalSinceReferenceDate: value))
            XCTAssertEqual(evaluate(codex, [row]), .atCreditReserve(belowWhy), "\(value)")
        }
    }

    func test_lastKnown_resetRowWithoutAReadingTime_isNotTrusted_pin() throws {
        try assertOpen([lastKnownRow(60, held(5, peak: 100), resetIn: 0, readAgo: nil)], "at now")
        try assertOpen([lastKnownRow(60, held(5, peak: 100), resetIn: -1, readAgo: nil)], "-1s")
    }

    /// Review round 1, T5: the reset time wins over the window. A row with a
    /// future reset time is trusted although its reading is older than its
    /// own window.
    func test_lastKnown_resetTime_winsOverAnOldReadingTime_pin() throws {
        assertHeldBesideHealthy(try decide([lastKnownRow(60, held(5, peak: 100), readAgo: 604801)]), why: belowWhy, "weekly")
        let session = Row(label: "Codex 5h", usedPercent: 60, resetAt: now.addingTimeInterval(2 * 3600), windowRole: .chatGPT5h,
                          windowSeconds: 18000, account: "Workspace A", credits: held(5, peak: 100),
                          lastKnownAt: now.addingTimeInterval(-18001))
        assertHeldBesideHealthy(try decide([session]), why: belowWhy.replacingOccurrences(of: "Codex weekly", with: "Codex 5h"), "5h")
    }

    /// Review round 1, T3: a reading time in the future is not rejected and
    /// not clamped. With no reset time the row is trusted until that time plus
    /// its own window, as the stale hold does for a future time of the main
    /// reading. The reset time still wins.
    func test_lastKnown_futureReadingTime_isTrustedLikeAFutureMainReading_pin() throws {
        let row = { (readIn: TimeInterval, resetIn: TimeInterval?) in
            self.lastKnownRow(60, self.held(5, peak: 100), resetIn: resetIn, readAgo: -readIn)
        }
        assertHeldBesideHealthy(try decide([row(3600, nil)]), why: belowWhy, "+1h, no reset time")
        assertHeldBesideHealthy(try decide([row(30 * 86400, nil)]), why: belowWhy, "+30d, no reset time")
        assertHeldBesideHealthy(try decide([row(3600, 1)]), why: belowWhy, "+1h, future reset time")
        try assertOpen([row(3600, 0)], "+1h, reset time at now")
        try assertOpen([row(30 * 86400, -1)], "+30d, reset time passed")

        // The same evidence on the main rows: a reading dated in the future is
        // not fresh, and its row with no reset time is held.
        let main = Row(label: "Codex weekly", usedPercent: 60, resetAt: nil, windowRole: .chatGPTWeekly,
                       account: "Workspace A", credits: held(5, peak: 100))
        for readIn: TimeInterval in [3600, 30 * 86400] {
            var options = Options()
            options.lastUpdated = now.addingTimeInterval(readIn)
            options.rows = [main]
            let (policy, oracle, _) = world([], chain: only, options)
            let hold = BrokerEngine.staleCreditReserve(for: codex, policy: policy, oracle: oracle, now: now)
            XCTAssertEqual(hold?.atCreditReserve, true, "\(readIn)")
            XCTAssertEqual(hold?.available, false, "\(readIn)")
        }
    }

    /// Review round 1, T2: only a trusted row is judged for credits. An
    /// expired row at the reserve does not hold beside a trusted spendable
    /// row, and a trusted row at the reserve holds beside an expired
    /// spendable row.
    func test_lastKnown_expiredRow_isNotJudgedBesideATrustedRow_pin() throws {
        let expired = { (used: Double, credits: BrokerCreditsStatus) in self.lastKnownRow(used, credits, resetIn: 0) }
        try assertOpen([expired(100, held(5, peak: 100)), sessionRow(60, held(40, peak: 100))], "expired first")
        try assertOpen([sessionRow(60, held(40, peak: 100)), expired(100, held(5, peak: 100))], "expired last")
        try assertOpen([expired(10, held(5, peak: 100)), sessionRow(60, held(40, peak: 100))], "expired is not worst")
        try assertOpen([lastKnownRow(100, held(5, peak: 100), resetIn: nil, readAgo: 604800), sessionRow(60, held(40, peak: 100))],
                       "expired by its window")
        let why = belowWhy.replacingOccurrences(of: "Codex weekly", with: "Codex 5h")
        assertHeldBesideHealthy(try decide([expired(100, held(40, peak: 100)), sessionRow(60, held(5, peak: 100))]), why: why,
                                "expired first")
        assertHeldBesideHealthy(try decide([sessionRow(60, held(5, peak: 100)), expired(100, held(40, peak: 100))]), why: why,
                                "expired last")
    }

    /// The main reading's time is not the row's time: a fresh main reading
    /// does not extend a last known row.
    func test_lastKnown_expiry_ignoresTheMainReadingsTime_pin() throws {
        try assertOpen([lastKnownRow(60, held(5, peak: 100), resetIn: nil, readAgo: 604800)], "expired beside a fresh reading")
    }

    // MARK: e needle

    /// A lane whose needle does not match the last known row is not held.
    func test_lastKnown_needle_filtersOtherAccounts_pin() throws {
        let other = lastKnownRow(60, held(5, peak: 100), account: "Workspace C")
        try assertOpen([other], "another account")
        try assertHealthyKeepsItsBackup([other])
        // A row with no used percent matches no lane, as in the main list.
        try assertOpen([lastKnownRow(nil, held(5, peak: 100))], "no used percent")
    }

    /// The needle is matched as in the main list, on the account and the
    /// label, and a lane with no needle matches every row.
    func test_lastKnown_needle_matchesAccountAndLabel_red() {
        let lastKnown = [lastKnownRow(60, held(5, peak: 100))]
        for needle in ["codex WEEKLY", nil, ""] {
            let got = evaluate(codex, lastKnown) { $0.usageLanes["codex/gpt-6-astra"] = .chatGPT(labelContains: needle) }
            XCTAssertEqual(got, .atCreditReserve(belowWhy), needle ?? "none")
        }
    }

    /// Every trusted last known row is judged. The worst row (first maximum)
    /// is named and judged first, then the rows in row order.
    func test_lastKnown_worstRowIsNamed_andEveryRowIsJudged_red() throws {
        let cases: [(String, [Row], String)] = [
            ("blocking row is not the worst",
             [lastKnownRow(100, held(40, peak: 100)), sessionRow(40, held(5, peak: 100))], cappedWhy),
            ("worst row judged first", [sessionRow(60, held(4, peak: 100)), lastKnownRow(100, held(5, peak: 100))], cappedWhy),
            ("first maximum wins a tie", [lastKnownRow(100, held(5, peak: 100)), sessionRow(100, held(4, peak: 100))], cappedWhy),
            ("expired worst row is not named",
             [lastKnownRow(100, held(4, peak: 100), resetIn: 0), sessionRow(60, held(5, peak: 100))],
             belowWhy.replacingOccurrences(of: "Codex weekly", with: "Codex 5h")),
        ]
        for (name, rows, why) in cases {
            assertHeldBesideHealthy(try decide(rows), why: why, name)
        }
    }

    // MARK: f forced pick

    private func assertForced(_ pick: BrokerDecision, model: String = "codex/gpt-6-astra", reason: String? = nil,
                              retryable: Bool, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(pick.model, model, name, file: file, line: line)
        XCTAssertTrue(pick.degraded, name, file: file, line: line)
        XCTAssertEqual(pick.source, .forcedDegraded, name, file: file, line: line)
        XCTAssertEqual(pick.reason, reason ?? forcedCodexWhy, name, file: file, line: line)
        XCTAssertEqual(pick.retryable, retryable, name, file: file, line: line)
        // A forced pick that is retryable only on a last known hold asks for
        // the account's poll to be restored (`test_lastKnown_forcedPickAction_*`).
        XCTAssertEqual(pick.suggestedAction, retryable ? BrokerDecision.restoreActionFor(heldLanes: ["codex/gpt-6-astra"]) : nil, name, file: file, line: line)
    }

    private var cooling: Options { Options(cooldowns: ["codex": now.addingTimeInterval(3600)]) }

    /// The forced pick over a last known hold stays retryable, through the
    /// same mechanism as the stale hold.
    func test_lastKnown_hold_keepsTheForcedPickRetryable_red() throws {
        let lastKnown = [lastKnownRow(60, held(5, peak: 100))]
        assertForced(try decide(lastKnown, chain: only), reason: forcedCodexHeldWhy, retryable: true, "only candidate")
        // A second candidate that is refused for another reason.
        assertForced(try decide(lastKnown, chain: besideClaude, Options(claudeWeekly: 99)), reason: forcedCodexHeldWhy,
                     retryable: true, "others refused")
        // The forced winner is another candidate, not the held lane.
        assertForced(try decide(lastKnown, chain: besideClaude.reversed(), Options(claudeWeekly: 99)),
                     model: "native/claude-opus-5-5",
                     reason: "no candidate had headroom; forcing top choice native/claude-opus-5-5 (degraded)",
                     retryable: true, "another winner")
        // A cooling held lane is still a hold.
        assertForced(try decide(lastKnown, chain: only, cooling), reason: forcedCodexHeldWhy, retryable: true, "cooling")
    }

    func test_lastKnown_forcedPickWithoutAReachableHold_isNotRetryable_pin() throws {
        let lastKnown = [lastKnownRow(60, held(5, peak: 100))]
        // A held lane the caller cannot reach is not a hold for that caller.
        var filtered = Options(claudeWeekly: 99)
        filtered.edit = { $0.callers = [BrokerPolicy.defaultCaller: BrokerCallerPolicy(routes: [.native])] }
        assertForced(try decide(lastKnown, chain: besideClaude, filtered), model: "native/claude-opus-5-5",
                     reason: "no reachable candidate had headroom; forcing top reachable choice native/claude-opus-5-5 (degraded)",
                     retryable: false, "caller filtered")
        // Without a hold a cooling lane's forced pick is not retryable.
        assertForced(try decide([], chain: only, cooling), retryable: false, "no list, cooling")
        // A last known row that does not hold leaves the forced pick as it was.
        assertForced(try decide([lastKnownRow(60, held(40, peak: 100))], chain: only, cooling), retryable: false,
                     "spendable, cooling")
    }

    // MARK: forced pick action (amendment C14)

    private let restoreBase = "For human confirmation, explain that restoring the ChatGPT account's poll or login in Pinemeter can clear the hold. "
        + "Do not repeat refresh: it cannot clear a hold on the account's last known credits."
    /// The whole hint: the held lane is named (ticket #334).
    private var restore: String { BrokerDecision.restoreActionFor(heldLanes: ["codex/gpt-6-astra"]) }

    private func assertAction(_ pick: BrokerDecision, _ action: String, _ name: String,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(pick.source, .forcedDegraded, name, file: file, line: line)
        XCTAssertEqual(pick.retryable, true, name, file: file, line: line)
        XCTAssertEqual(pick.suggestedAction, action, name, file: file, line: line)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = try encoder.encode(pick)
        let text = String(decoding: try encoder.encode(action), as: UTF8.self)
        XCTAssertTrue(String(decoding: encoded, as: UTF8.self).hasSuffix("\"suggested_action\":\(text)}"), name, file: file, line: line)
        XCTAssertEqual(try JSONDecoder().decode(BrokerDecision.self, from: encoded).suggestedAction, action, name, file: file, line: line)
    }

    /// Account B's row in the main reading, at its reserve.
    private var heldB: Row {
        .init(label: "Codex weekly", usedPercent: 100, resetAt: now.addingTimeInterval(48 * 3600),
              windowRole: .chatGPTWeekly, account: "Workspace B", credits: held(10, peak: 100))
    }

    /// Ticket #334: the hint names the lane that is held, not the forced pick's
    /// account, and never says the held account is "not polled" (its reading can
    /// be hidden or carried). Twin of `TestLastKnownHintNamesTheHeldLaneNotTheForcedPick`.
    func test_lastKnown_hint_namesTheHeldLane_notTheForcedPick() throws {
        let pick = try decide([lastKnownRow(60, held(5, peak: 100))], chain: besideClaude.reversed(), Options(claudeWeekly: 99))
        XCTAssertEqual(pick.model, "native/claude-opus-5-5")
        XCTAssertEqual(pick.source, .forcedDegraded)
        XCTAssertEqual(pick.retryable, true)
        let want = "The hold is on codex/gpt-6-astra: for each, the last known credits of the ChatGPT account behind it are at the reserve. " + restoreBase
        XCTAssertEqual(pick.suggestedAction, want)
        XCTAssertTrue(BrokerDecision.restoreActionFor(heldLanes: ["codex/gpt-6-astra", "codex/gpt-plain"])
            .hasPrefix("The hold is on codex/gpt-6-astra, codex/gpt-plain: for each"))
        XCTAssertFalse(try XCTUnwrap(pick.suggestedAction).contains("not polled"))
    }

    /// Two lanes held on the same last known account: the forced pick's action names both
    /// in the order the chain lists them. Twin of `TestForcedPickNamesEveryHeldLaneInChainOrder`.
    func test_lastKnown_hint_namesEveryHeldLaneInChainOrder() throws {
        var options = Options(claudeWeekly: 99)
        options.edit = { $0.usageLanes["codex/gpt-plain"] = .chatGPT(labelContains: "Workspace A") }
        let lastKnown = [lastKnownRow(60, held(5, peak: 100))]
        for lanes in [["codex/gpt-6-astra", "codex/gpt-plain"], ["codex/gpt-plain", "codex/gpt-6-astra"]] {
            let pick = try decide(lastKnown, chain: ["native/claude-opus-5-5"] + lanes, options)
            XCTAssertEqual(pick.model, "native/claude-opus-5-5")
            XCTAssertEqual(pick.source, .forcedDegraded)
            XCTAssertEqual(pick.retryable, true)
            XCTAssertEqual(pick.suggestedAction, BrokerDecision.restoreActionFor(heldLanes: lanes))
            XCTAssertTrue(try XCTUnwrap(pick.suggestedAction).hasPrefix("The hold is on \(lanes.joined(separator: ", ")): "))
        }
    }

    /// A refresh cannot clear a hold on the last known list: only a correct
    /// poll of that account can. A forced pick that is retryable only because
    /// of such a hold tells the caller to have the account's poll restored.
    func test_lastKnown_forcedPickAction_namesTheAccountPoll_red() throws {
        XCTAssertEqual(BrokerDecision.restoreAccountPollAction, restoreBase)
        let lastKnown = [lastKnownRow(60, held(5, peak: 100))]
        try assertAction(try decide(lastKnown, chain: only), restore, "a last known hold only")
        // The main reading is stale, but its row is account B's and spendable.
        try assertAction(try decide(lastKnown, chain: only, staleReading), restore, "a stale reading that holds nothing")
        // B's lane is held on the stale main rows but is on a route the
        // caller may not use; the only reachable hold is A's last known one.
        var unreachable = staleReading
        unreachable.rows = [heldB]
        unreachable.edit = {
            $0.usageLanes["t3/gpt-plain"] = .chatGPT(labelContains: "Workspace B")
            $0.callers = [BrokerPolicy.defaultCaller: BrokerCallerPolicy(routes: [.codex])]
        }
        let pick = try decide(lastKnown, chain: ["codex/gpt-6-astra", "t3/gpt-plain"], unreachable)
        XCTAssertEqual(pick.model, "codex/gpt-6-astra")
        try assertAction(pick, restore, "a stale hold the caller cannot reach")
    }

    /// When a stale reading holds a reachable candidate on the main rows, a
    /// refresh can help, and the text of ticket #326 stays. A provider fault
    /// on the winner keeps its own text.
    func test_lastKnown_forcedPickAction_keepsTheRefreshTextBesideAStaleHold_pin() throws {
        let lastKnown = [lastKnownRow(60, held(5, peak: 100))]
        var otherLane = staleReading
        otherLane.rows = [heldB]
        let beside = try decide(lastKnown, chain: besideHealthy, otherLane)
        XCTAssertEqual(beside.candidatesTried.first?.why, belowWhy)
        XCTAssertEqual(beside.candidatesTried.last?.why.hasSuffix("; last known, ChatGPT reading is stale"), true)
        try assertAction(beside, BrokerDecision.refreshAndRepickAction, "a stale reading holds another reachable candidate")

        var sameLane = staleReading
        sameLane.rows = [mainRow(100, held(10, peak: 100))]
        let same = try decide(lastKnown, chain: only, sameLane)
        XCTAssertEqual(same.candidatesTried.first?.why, staleWhy)
        try assertAction(same, BrokerDecision.refreshAndRepickAction, "a stale reading holds the same lane")
        try assertAction(try decide([], chain: only, sameLane), BrokerDecision.refreshAndRepickAction, "without the list")

        let fault = try decide(lastKnown, chain: only, Options(state: .error))
        try assertAction(fault, "For human confirmation, the operator can sign in at chatgpt.com in a browser and choose Scan for accounts in Pinemeter. "
            + "Codex routes use the ChatGPT account.", "provider fault")
    }

    // MARK: g refused by another gate

    private let t3Chain = ["t3/gpt-6-astra", "native/claude-opus-5-5"]
    /// This policy omits the instance, so its missing signal is structural. A connection failure needs a person.
    private let t3Resolutions: [String: BrokerCandidateResolution] = [
        "absent": .configuration, "unreachable": .operatorAction,
    ]
    private var t3Worlds: [(name: String, t3: [String: T3Liveness])] {
        [("absent", [:]), ("unreachable", ["claudeAgent": T3Liveness(reachable: false, why: "down")]),
         ("reachable", ["claudeAgent": T3Liveness(reachable: true, why: "http 200")])]
    }

    /// A lane another gate refused first keeps its reason, gains the flag and
    /// is never a backup.
    func test_lastKnown_holdOnARefusedLane_isNeverABackup_red() throws {
        let lastKnown = [lastKnownRow(60, held(5, peak: 100))]
        for key in ["codex/gpt-6-astra", "codex"] {
            let pick = try decide(lastKnown, chain: besideClaude, Options(cooldowns: [key: now.addingTimeInterval(3600)]))
            XCTAssertEqual(pick.model, "native/claude-opus-5-5", key)
            XCTAssertEqual(pick.backups.map(\.candidate), [], key)
            let row = try XCTUnwrap(pick.candidatesTried.first { $0.candidate == "codex/gpt-6-astra" })
            XCTAssertFalse(row.available, key)
            XCTAssertTrue(row.why.contains("in cooldown until"), row.why)
            XCTAssertFalse(row.why.contains("last known"), row.why)
        }
        let want = [
            "absent": "t3 signal absent for instance \"claudeAgent\" (route unavailable off the T3 desktop host)",
            "unreachable": "t3 unreachable: down",
            "reachable": belowWhy.replacingOccurrences(of: "codex/", with: "t3/"),
        ]
        for (name, t3) in t3Worlds {
            let pick = try decide(lastKnown, chain: t3Chain, Options(t3: t3))
            XCTAssertEqual(pick.model, "native/claude-opus-5-5", name)
            XCTAssertEqual(pick.backups.map(\.candidate), [], name)
            assertHeld(pick, "t3/gpt-6-astra", why: want[name]!, name, resolution: t3Resolutions[name])
        }
    }

    func test_lastKnown_refusedLaneWithoutTheList_keepsItsGatedBackup_pin() throws {
        for key in ["codex/gpt-6-astra", "codex"] {
            let plain = try decide([], chain: besideClaude, Options(cooldowns: [key: now.addingTimeInterval(3600)]))
            XCTAssertEqual(plain.backups.map(\.candidate), ["codex/gpt-6-astra"], key)
            XCTAssertTrue(plain.backups.first?.why.contains("in cooldown until") == true, key)
        }
        for (name, t3) in t3Worlds {
            let plain = try decide([], chain: t3Chain, Options(t3: t3))
            if name == "reachable" {
                XCTAssertEqual(plain.model, "t3/gpt-6-astra")
                XCTAssertTrue(plain.degraded)
                XCTAssertEqual(plain.reason, "t3/gpt-6-astra lane oracle has no fresh data; t3 reachable, failing open (degraded)")
            } else {
                XCTAssertEqual(plain.backups.map(\.candidate), ["t3/gpt-6-astra"], name)
            }
        }
    }

    private func local(_ lastKnown: [Row], load: BrokerLocalLoad?) throws -> BrokerEngine.Evaluation {
        let route = BrokerLocalRouteTests.route()
        let candidate = try XCTUnwrap(BrokerCandidate(id: route.candidate))
        return evaluate(candidate, lastKnown, t3: BrokerLocalRouteTests.t3, local: load) {
            $0.localRoutes = [route]
            $0.usageLanes[route.candidate] = .chatGPT(labelContains: "Workspace A")
        }
    }

    /// The local gate keeps its reason and gains the flag.
    func test_lastKnown_localGateRefusal_keepsItsReasonAndIsFlagged_red() throws {
        let lastKnown = [lastKnownRow(60, held(5, peak: 100))]
        XCTAssertEqual(try local(lastKnown, load: nil), .atCreditReserve("local host 'gpu-a' load unknown"))
        XCTAssertEqual(try local(lastKnown, load: BrokerLocalRouteTests.snapshot()),
                       .atCreditReserve(belowWhy.replacingOccurrences(of: "codex/gpt-6-astra", with: "t3:pi/lab/qwen-27b")))
    }

    func test_lastKnown_localGateRefusalWithoutTheList_isNotFlagged_pin() throws {
        XCTAssertEqual(try local([], load: nil), .unavailable("local host 'gpu-a' load unknown"))
    }

    // MARK: h reserve

    private func reserve(_ pct: Double) -> Options {
        var options = Options()
        options.edit = { $0.thresholds.chatgptCreditReservePct = pct }
        return options
    }

    /// The reserve percent is the current one.
    func test_lastKnown_hold_usesTheCurrentReserve_red() throws {
        let half = try decide([lastKnownRow(60, held(40, peak: 100))], reserve(50))
        assertHeldBesideHealthy(half, why: "codex/gpt-6-astra chatgpt \"Codex weekly\" 60%; credits at reserve: balance 40, reserve 50\(tail)",
                                "reserve 50")
        let empty = try decide([lastKnownRow(60, held(0, peak: 100))], reserve(0))
        assertHeldBesideHealthy(empty, why: "codex/gpt-6-astra chatgpt \"Codex weekly\" 60%; credits at reserve: balance 0, reserve 0\(tail)",
                                "reserve 0, empty")
    }

    func test_lastKnown_spendableUnderTheCurrentReserve_isNotHeld_pin() throws {
        try assertOpen([lastKnownRow(60, held(5, peak: 100))], "reserve 0 with a balance", reserve(0))
        try assertOpen([lastKnownRow(60, held(40, peak: 100))], "reserve 10", reserve(10))
    }

    // MARK: i both lists

    /// When the stale hold on the main rows applies, its result and text win.
    func test_lastKnown_staleHoldOnTheMainRows_wins_pin() throws {
        var stale = staleReading
        stale.rows = [mainRow(100, held(10, peak: 100))]
        let pick = try assertUnchanged([lastKnownRow(60, held(5, peak: 100))], "both", chain: besideClaude, stale)
        XCTAssertEqual(pick.model, "native/claude-opus-5-5")
        XCTAssertFalse(pick.degraded)
        assertHeld(pick, why: staleWhy, "both")
    }

    /// A stale main reading that does not hold leaves the last known rows to judge.
    func test_lastKnown_staleReadingThatDoesNotHold_leavesTheListToJudge_red() throws {
        for (name, reading) in [("stale", staleReading), ("fault", Options(state: .error))] {
            var options = reading
            options.rows = [mainRow(100, held(40, peak: 100))]
            let pick = try decide([lastKnownRow(60, held(5, peak: 100))], chain: besideClaude, options)
            XCTAssertEqual(pick.model, "native/claude-opus-5-5", name)
            XCTAssertFalse(pick.degraded, name)
            XCTAssertEqual(pick.backups.map(\.candidate), [], name)
            assertHeld(pick, why: belowWhy, name)
        }
    }

    // MARK: a fresh verdict on the same lane

    /// A fresh at-reserve verdict keeps its text.
    func test_lastKnown_freshAtReserveVerdict_keepsItsText_pin() throws {
        let pick = try assertUnchanged([lastKnownRow(60, held(5, peak: 100))], "fresh at reserve", chain: besideClaude,
                                       Options(rows: [mainRow(100, held(10, peak: 100))]))
        assertHeld(pick, why: staleReserve, "fresh at reserve", resolution: .operatorAction)
    }

    /// A fresh refusal keeps its reason and gains the flag; a fresh available
    /// verdict is replaced by the hold.
    func test_lastKnown_holdBesideAFreshVerdictOnTheSameLane_red() throws {
        let lastKnown = [lastKnownRow(60, held(5, peak: 100))]
        let capped = try decide(lastKnown, chain: besideClaude, Options(rows: [mainRow(100, nil)]))
        assertHeld(capped, why: cappedHead, "fresh capped")
        XCTAssertEqual(capped.backups.map(\.candidate), [], "fresh capped")
        for (name, rows) in [("fresh ok", [mainRow(30, nil)]), ("fresh credit-funded", [mainRow(100, held(40, peak: 100))])] {
            assertHeld(try decide(lastKnown, chain: besideClaude, Options(rows: rows)), why: belowWhy, name)
        }
    }

    // MARK: j routes

    /// A native candidate never calls the lane gate, so an explicit ChatGPT
    /// usage lane on it changes nothing.
    func test_lastKnown_nativeCandidateWithAChatGPTLane_isUnchanged_pin() {
        func native(_ lastKnown: [Row]) -> BrokerEngine.Evaluation {
            evaluate(claude, lastKnown) { $0.usageLanes["native/claude-opus-5-5"] = .chatGPT(labelContains: "Workspace A") }
        }
        let got = native([lastKnownRow(60, held(5, peak: 100))])
        XCTAssertTrue(got.available)
        XCTAssertFalse(got.atCreditReserve)
        XCTAssertFalse(got.failOpen)
        XCTAssertEqual(got, native([]))
    }

    /// A lane mapped to a Claude account is not judged on last known ChatGPT rows.
    func test_lastKnown_claudeLane_ignoresTheList_pin() {
        func lane(_ lastKnown: [Row]) -> BrokerEngine.Evaluation {
            evaluate(codex, lastKnown) {
                $0.usageLanes["codex/gpt-6-astra"] = .claudeAccount(accountId: "acct-primary", labelContains: nil, isPrimary: nil)
            }
        }
        let got = lane([lastKnownRow(60, held(5, peak: 100))])
        XCTAssertTrue(got.available)
        XCTAssertFalse(got.atCreditReserve)
        XCTAssertEqual(got, lane([]))
    }

    /// No reader other than the hold sees the list. Pricing, the pool keys,
    /// the headroom and the expiring window are those of the world without it.
    func test_lastKnown_list_isInvisibleToEveryOtherReader_pin() {
        let chain = besideHealthy + ["native/claude-opus-5-5"]
        // Rows that would move every reader if they were in the main list.
        let lastKnown = [lastKnownRow(99, held(40, peak: 100)), lastKnownRow(1, held(nil, hasCredits: false, unlimited: true))]
        let (policy, with, demand) = world(lastKnown, chain: chain, Options())
        let (_, without, _) = world([], chain: chain, Options())
        XCTAssertEqual(BrokerPoolPricing.poolPrices(policy: policy, oracle: with, demand: demand, now: now),
                       BrokerPoolPricing.poolPrices(policy: policy, oracle: without, demand: demand, now: now))
        for candidate in BrokerFixture.candidates(chain) {
            XCTAssertEqual(BrokerEngine.headroom(for: candidate, policy: policy, oracle: with, now: now),
                           BrokerEngine.headroom(for: candidate, policy: policy, oracle: without, now: now), candidate.id)
            XCTAssertEqual(BrokerEngine.expiringWindowResetAt(for: candidate, policy: policy, oracle: with, now: now),
                           BrokerEngine.expiringWindowResetAt(for: candidate, policy: policy, oracle: without, now: now), candidate.id)
            // Review round 1, R4: a candidate's pool keys come from the main rows.
            XCTAssertEqual(BrokerPoolPricing.candidatePoolKeys(candidate, policy: policy, oracle: with),
                           BrokerPoolPricing.candidatePoolKeys(candidate, policy: policy, oracle: without), candidate.id)
        }
        XCTAssertEqual(BrokerPoolPricing.candidatePoolKeys(codex, policy: policy, oracle: with), [])
        XCTAssertEqual(BrokerPoolPricing.candidatePoolKeys(BrokerCandidate(route: .codex, model: "gpt-plain"), policy: policy, oracle: with),
                       ["chatgpt:Workspace B:Codex weekly"])
        let poolKeys = { (oracle: OracleSnapshot) in
            BrokerPoolPricing.poolPrices(policy: policy, oracle: oracle, demand: demand, now: self.now).map(\.pool)
        }
        XCTAssertEqual(poolKeys(with), poolKeys(without))
        XCTAssertFalse(poolKeys(with).isEmpty)

        // Review round 1, R3: demand reads the window of a pool from the main
        // rows. The main row is monthly; a last known row with the same pool
        // key is weekly. A decision ten days old is in the monthly window only.
        var options = Options()
        options.rows = [Row(label: "Codex weekly", usedPercent: 30, resetAt: now.addingTimeInterval(48 * 3600),
                            windowRole: .chatGPTMonthly, account: "Workspace B")]
        let shadow = Row(label: "Codex weekly", usedPercent: 30, resetAt: now.addingTimeInterval(48 * 3600),
                         windowRole: .chatGPTWeekly, account: "Workspace B", lastKnownAt: now.addingTimeInterval(-7200))
        let records = [BrokerLedgerRecord(timestamp: now.addingTimeInterval(-240 * 3600), role: "review", candidate: "codex/gpt-plain")]
        let summarize = { (lastKnown: [Row]) -> BrokerDemand in
            let (policy, oracle, _) = self.world(lastKnown, chain: chain, options)
            return BrokerDemandForecast.summarize(policy: policy, oracle: oracle, records: records, days: [],
                                                  rollupLoadFailed: false, now: self.now)
        }
        let plain = summarize([])
        XCTAssertEqual(summarize([shadow] + lastKnown), plain)
        XCTAssertEqual(plain.pools["chatgpt:Workspace B:Codex weekly"]?.windowDecisions, 1)
        XCTAssertEqual(plain.pools["chatgpt:Workspace B:Codex weekly"]?.ledgerDecisions, 1)
    }

    // MARK: k encoding

    /// Replays one recorded world, with its last known list replaced.
    private func golden(_ name: String, lastKnown: [Row]?) throws -> (got: Data, want: Data) {
        let directory = GoldenFixture.decisionsDirectory
        let input = try GoldenFixture.decoder().decode(
            GoldenInput.self, from: Data(contentsOf: directory.appendingPathComponent("\(name).input.json")))
        var oracle = try XCTUnwrap(input.oracle).snapshot()
        if let lastKnown {
            oracle = OracleSnapshot(generatedAt: oracle.generatedAt, accounts: oracle.accounts, chatGPTState: oracle.chatGPTState,
                                    chatGPTRows: oracle.chatGPTRows, chatGPTLastUpdated: oracle.chatGPTLastUpdated,
                                    chatGPTConfigured: oracle.chatGPTConfigured, chatGPTLastKnownRows: lastKnown)
        }
        let decision = try GoldenFrozenTables.withFrozenLocalQuality {
            try BrokerEngine.decide(role: input.role, caller: input.caller, policy: input.policy, oracle: oracle,
                                    cooldowns: input.cooldowns, now: input.now, t3: input.liveness(), demand: input.demand)
        }
        return (try GoldenFixture.canonicalEncoder().encode(decision),
                try Data(contentsOf: directory.appendingPathComponent("\(name).decision.json")))
    }

    /// With the list absent or empty, a recorded decision keeps its bytes and
    /// the key is not written.
    func test_lastKnown_absentOrEmptyList_keepsTheRecordedBytes_pin() throws {
        for name in ["BrokerPoolPricingTests.test_staleReadingAtCreditReserve_isRefusedAndNeverABackup.1",
                     "BrokerPoolPricingTests.test_creditFundedCodexAboveReserve_isAvailableAndUnpriced.1"] {
            for lastKnown in [nil, [Row]()] {
                let (got, want) = try golden(name, lastKnown: lastKnown)
                XCTAssertEqual(String(decoding: got, as: UTF8.self), String(decoding: want, as: UTF8.self), name)
                XCTAssertFalse(String(decoding: got, as: UTF8.self).contains("LastKnown"), name)
            }
        }
        let block = try BrokerDecision.makeEncoder().encode(BrokerOracleBlock(present: true, stale: false, chatGPTLastKnownRows: []))
        XCTAssertEqual(String(decoding: block, as: UTF8.self),
                       "{\"ageSeconds\":null,\"chatGPTRows\":[],\"fable\":null,\"fableResetAt\":null,\"present\":true,\"session\":null,"
                           + "\"sessionResetAt\":null,\"sonnet\":null,\"sonnetResetAt\":null,\"stale\":false,\"weekly\":null,\"weeklyResetAt\":null}")
        // The recorded input of a world without the list carries no key either.
        let oracle = try GoldenFixture.inputEncoder().encode(GoldenOracle(BrokerFixture.oracle(chatGPTLastKnownRows: [])))
        XCTAssertFalse(String(decoding: oracle, as: UTF8.self).contains("LastKnown"))
    }

    /// A row that carries every field a last known row can have.
    private var fullRow: Row {
        .init(label: "Codex 5h", usedPercent: 60, resetAt: now.addingTimeInterval(2 * 3600), windowRole: .chatGPT5h,
              windowSeconds: 18000, account: "Workspace A",
              credits: BrokerCreditsStatus(hasCredits: true, unlimited: false, balance: 5, burnPerHour: 2,
                                           exhaustsAt: now.addingTimeInterval(7 * 3600), peakBalance: 100),
              lastKnownAt: now.addingTimeInterval(-7200))
    }

    private let fullRowJSON = "{\"account\":\"Workspace A\",\"credits\":{\"balance\":5,\"burnPerHour\":2,\"exhaustsAt\":\"2023-11-15T05:13:20Z\","
        + "\"hasCredits\":true,\"peakBalance\":100,\"unlimited\":false},\"label\":\"Codex 5h\",\"lastKnownAt\":\"2023-11-14T20:13:20Z\","
        + "\"resetAt\":\"2023-11-15T00:13:20Z\",\"usedPercent\":60,\"windowRole\":\"chatGPT5h\",\"windowSeconds\":18000}"

    /// A decision made with the list carries it in its oracle block, before
    /// the main rows in key order, and a round trip keeps every field.
    func test_lastKnown_list_roundTripsThroughTheDecision_red() throws {
        let decision = try decide([fullRow])
        let encoded = try BrokerDecision.makeEncoder().encode(decision)
        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertTrue(text.contains(",\"chatGPTLastKnownRows\":[\(fullRowJSON)],\"chatGPTRows\":["), text)
        let decoded = try GoldenFixture.decoder().decode(BrokerDecision.self, from: encoded)
        XCTAssertEqual(decoded.oracle.chatGPTLastKnownRows, [fullRow])
        XCTAssertEqual(try BrokerDecision.makeEncoder().encode(decoded), encoded)
    }

    /// A pushed oracle document with `value` under the new key.
    private func oracleJSON(_ value: String) -> Data {
        Data(("{\"accounts\":[],\"chatGPTConfigured\":true,\"chatGPTLastKnownRows\":\(value)"
            + ",\"chatGPTLastUpdated\":\"2023-11-14T22:13:20Z\",\"chatGPTRows\":[],\"chatGPTState\":\"fresh\","
            + "\"generatedAt\":\"2023-11-14T22:13:20Z\"}").utf8)
    }

    /// The recorded oracle reads and writes the list with every field.
    func test_lastKnown_list_decodesFromAnOracleDocument_red() throws {
        let oracle = try GoldenFixture.decoder().decode(GoldenOracle.self, from: oracleJSON("[\(fullRowJSON)]")).snapshot()
        XCTAssertEqual(oracle.chatGPTLastKnownRows, [fullRow])
        XCTAssertEqual(oracle.chatGPTRows, [])
        let encoded = try BrokerDecision.makeEncoder().encode(GoldenOracle(oracle))
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self), String(decoding: oracleJSON("[\(fullRowJSON)]"), as: UTF8.self))
    }

    /// An absent key, a null and an empty array are an empty list.
    func test_lastKnown_absentKey_decodesAsAnEmptyList_pin() throws {
        let absent = Data(String(decoding: oracleJSON("[]"), as: UTF8.self)
            .replacingOccurrences(of: "\"chatGPTLastKnownRows\":[],", with: "").utf8)
        for (name, data) in [("absent", absent), ("null", oracleJSON("null")), ("empty", oracleJSON("[]"))] {
            let oracle = try GoldenFixture.decoder().decode(GoldenOracle.self, from: data).snapshot()
            XCTAssertEqual(oracle.chatGPTLastKnownRows, [], name)
        }
        let block = "{\"present\":true,\"stale\":false,\"chatGPTLastKnownRows\":null}"
        XCTAssertEqual(try GoldenFixture.decoder().decode(BrokerOracleBlock.self, from: Data(block.utf8)).chatGPTLastKnownRows, [])
    }

    /// The list is capped at 64 in the decoder and in the decision.
    func test_lastKnown_list_isCappedAt64_red() throws {
        let rows = (0..<65).map {
            Row(label: "Row \($0)", usedPercent: 60, resetAt: now.addingTimeInterval(48 * 3600), windowRole: .chatGPTWeekly,
                account: "Workspace A", credits: held(40, peak: 100), lastKnownAt: now.addingTimeInterval(-7200))
        }
        let decision = try decide(rows)
        XCTAssertEqual(decision.oracle.chatGPTLastKnownRows.count, 64)
        XCTAssertEqual(decision.oracle.chatGPTLastKnownRows.last?.label, "Row 63")
        // The block caps a list that was built by hand.
        XCTAssertEqual(BrokerOracleBlock(present: true, stale: false, chatGPTLastKnownRows: rows).chatGPTLastKnownRows.count, 64)
        let items = (0..<65).map { "{\"label\":\"Row \($0)\",\"lastKnownAt\":\"2023-11-14T20:13:20Z\"}" }.joined(separator: ",")
        let oracle = try GoldenFixture.decoder().decode(GoldenOracle.self, from: oracleJSON("[\(items)]")).snapshot()
        XCTAssertEqual(oracle.chatGPTLastKnownRows.count, 64)
        XCTAssertEqual(oracle.chatGPTLastKnownRows.last?.label, "Row 63")
        let block = "{\"present\":true,\"stale\":false,\"chatGPTLastKnownRows\":[\(items)]}"
        XCTAssertEqual(try GoldenFixture.decoder().decode(BrokerOracleBlock.self, from: Data(block.utf8)).chatGPTLastKnownRows.count, 64)
    }

    /// A malformed entry rejects the document, as a malformed main row does. A
    /// missing reading time decodes, and the row is trusted only until its
    /// reset time (`test_lastKnown_rowWithoutAReadingTime_isTrustedUntilItsResetTime_red`).
    func test_lastKnown_malformedEntries_rejectTheDocument_red() throws {
        let cases = [
            ("not an array", "{\"label\":\"Codex weekly\"}"),
            ("entry is not an object", "[42]"),
            ("entry is null", "[null]"),
            ("label missing", "[{\"usedPercent\":60}]"),
            ("reading time not a time", "[{\"label\":\"Codex weekly\",\"lastKnownAt\":1700000000}]"),
            ("reading time unparsable", "[{\"label\":\"Codex weekly\",\"lastKnownAt\":\"yesterday\"}]"),
        ]
        for (name, value) in cases {
            XCTAssertThrowsError(try GoldenFixture.decoder().decode(GoldenOracle.self, from: oracleJSON(value)), name)
            let block = "{\"present\":true,\"stale\":false,\"chatGPTLastKnownRows\":\(value)}"
            XCTAssertThrowsError(try GoldenFixture.decoder().decode(BrokerOracleBlock.self, from: Data(block.utf8)), name)
        }
        let bare = try GoldenFixture.decoder().decode(
            GoldenOracle.self, from: oracleJSON("[{\"label\":\"Codex weekly\",\"usedPercent\":60}]")).snapshot()
        XCTAssertEqual(bare.chatGPTLastKnownRows, [Row(label: "Codex weekly", usedPercent: 60)])
    }

    /// The main list rejects the same shapes today.
    func test_lastKnown_malformedMainRow_rejectsTheDocument_pin() {
        let main = String(decoding: oracleJSON("[]"), as: UTF8.self)
            .replacingOccurrences(of: "\"chatGPTRows\":[]", with: "\"chatGPTRows\":[42]")
        XCTAssertThrowsError(try GoldenFixture.decoder().decode(GoldenOracle.self, from: Data(main.utf8)))
    }

    /// A pushed oracle document whose one main row, account B's healthy row,
    /// carries `extra` after its label.
    private func mainDocument(_ extra: String) -> Data {
        Data(("{\"accounts\":[],\"chatGPTConfigured\":true,\"chatGPTLastUpdated\":\"2023-11-14T22:13:20Z\","
            + "\"chatGPTRows\":[{\"account\":\"Workspace B\",\"label\":\"Codex weekly\"\(extra),\"resetAt\":\"2023-11-16T22:13:20Z\","
            + "\"usedPercent\":30,\"windowRole\":\"chatGPTWeekly\"}],\"chatGPTState\":\"fresh\",\"generatedAt\":\"2023-11-14T22:13:20Z\"}").utf8)
    }

    /// Review round 1, F2: `lastKnownAt` belongs to the last known list only.
    /// In a main row the key is ignored, whatever its value: the document is
    /// accepted, the row is the row without the key, and the decision and its
    /// oracle block keep their bytes. A malformed value in a last known row
    /// still rejects the document
    /// (`test_lastKnown_malformedEntries_rejectTheDocument_red`).
    func test_lastKnown_keyInAMainRow_isIgnored_red() throws {
        let chain = Array(besideHealthy.reversed())
        let encoder = BrokerDecision.makeEncoder()
        func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }
        let plain = try GoldenFixture.decoder().decode(GoldenOracle.self, from: mainDocument("")).snapshot()
        XCTAssertEqual(plain.chatGPTRows, [healthyRow])
        var options = Options()
        options.rows = plain.chatGPTRows
        let want = try decide([], chain: chain, options)
        let wantBytes = text(try encoder.encode(want))
        let wantBlock = text(try encoder.encode(want.oracle))
        for (name, value) in [("valid", "\"2023-11-14T20:13:20Z\""), ("malformed string", "\"garbage\""), ("number", "5"),
                              ("null", "null"), ("object", "{\"a\":1}")] {
            let extra = ",\"lastKnownAt\":\(value)"
            let oracle = try GoldenFixture.decoder().decode(GoldenOracle.self, from: mainDocument(extra)).snapshot()
            XCTAssertEqual(oracle.chatGPTRows, plain.chatGPTRows, name)
            XCTAssertEqual(oracle.chatGPTLastKnownRows, [], name)
            // The recorded oracle writes the main row without the key.
            XCTAssertEqual(text(try encoder.encode(GoldenOracle(oracle))), text(try encoder.encode(GoldenOracle(plain))), name)
            options.rows = oracle.chatGPTRows
            let got = try decide([], chain: chain, options)
            XCTAssertEqual(text(try encoder.encode(got)), wantBytes, name)
            XCTAssertEqual(text(try encoder.encode(got.oracle)), wantBlock, name)
            // The decision decoder ignores the key in an echoed main row too.
            let head = "\"chatGPTRows\":[{\"account\":\"Workspace B\",\"label\":\"Codex weekly\""
            let injected = wantBytes.replacingOccurrences(of: head, with: head + extra)
            XCTAssertNotEqual(injected, wantBytes, name)
            let decoded = try GoldenFixture.decoder().decode(BrokerDecision.self, from: Data(injected.utf8))
            XCTAssertEqual(decoded.oracle.chatGPTRows, want.oracle.chatGPTRows, name)
            XCTAssertEqual(text(try encoder.encode(decoded)), wantBytes, name)
        }
        // The encoding never writes the key for a main row, even one built by hand.
        let built = Row(label: "Codex weekly", usedPercent: 30, resetAt: now.addingTimeInterval(48 * 3600),
                        windowRole: .chatGPTWeekly, account: "Workspace B", lastKnownAt: now.addingTimeInterval(-7200))
        options.rows = [built]
        let got = try decide([], chain: chain, options)
        XCTAssertEqual(text(try encoder.encode(got)), wantBytes)
        XCTAssertEqual(text(try encoder.encode(got.oracle)), wantBlock)
        XCTAssertFalse(text(try encoder.encode(built)).contains("lastKnownAt"))
    }

    // MARK: Mac compatibility

    /// A decision that carries the new key decodes with a decoder that does
    /// not know it: keyed decoding reads only the keys it asks for. This test
    /// reads no new property, so it passes on a build without the change.
    func test_lastKnown_decisionWithTheKey_decodesOnABuildThatDoesNotKnowIt_pin() throws {
        let (_, recorded) = try golden("BrokerPoolPricingTests.test_staleReadingAtCreditReserve_isRefusedAndNeverABackup.1", lastKnown: nil)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: recorded) as? [String: Any])
        var oracle = try XCTUnwrap(object["oracle"] as? [String: Any])
        oracle["chatGPTLastKnownRows"] = try JSONSerialization.jsonObject(with: Data("[\(fullRowJSON)]".utf8))
        oracle["aKeyNoBuildKnows"] = ["nested": true]
        object["oracle"] = oracle
        let decoded = try GoldenFixture.decoder().decode(BrokerDecision.self, from: JSONSerialization.data(withJSONObject: object))
        let plain = try GoldenFixture.decoder().decode(BrokerDecision.self, from: recorded)
        XCTAssertEqual(decoded.model, plain.model)
        XCTAssertEqual(decoded.reason, plain.reason)
        XCTAssertEqual(decoded.candidatesTried, plain.candidatesTried)
        XCTAssertEqual(decoded.oracle.chatGPTRows, plain.oracle.chatGPTRows)
    }
}
