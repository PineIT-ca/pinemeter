//
//  BrokerEngineTests.swift
//  PinemeterTests
//
//  Table-driven decision-semantics suite for the pure broker engine. Every
//  input is injected (policy, oracle snapshot, cooldown map, clock, T3
//  liveness), so nothing here touches the filesystem, the network or the
//  wall clock — the same test architecture the reference broker CLI uses.
//
//  The port contract is 07-RESEARCH.md "Reference Implementation: Decision
//  Semantics"; byte-parity with the CLI is deliberately not an acceptance bar.
//

import XCTest
@testable import Pinemeter

// MARK: - Fixtures

/// Small builders so each case declares only what it varies.
enum BrokerFixture {
    /// The single instant every case is evaluated at. No test may read the clock.
    static let now = Date(timeIntervalSince1970: 1_700_000_000)

    static func candidates(_ ids: [String]) -> [BrokerCandidate] {
        ids.map { id in
            guard let candidate = BrokerCandidate(id: id) else {
                fatalError("fixture used a malformed candidate id '\(id)'")
            }
            return candidate
        }
    }

    static func policy(
        roles: [String: [String]],
        thresholds: BrokerThresholds = .default,
        callers: [String: BrokerCallerPolicy] = [:],
        t3: BrokerT3Config = BrokerT3Config(instanceByModel: [:], defaultInstance: "claudeAgent"),
        t3Instances: [T3InstanceConfig] = [],
        usageLanes: [String: BrokerUsageLane] = [:],
        models: [String: BrokerModelSpec] = [:],
        agentModelAliases: [String: String] = [
            "claude-fable-5": "fable",
            "claude-opus-5": "opus",
            "claude-sonnet-5": "sonnet",
        ],
        allowForcedDegraded: [String: Bool] = [:]
    ) -> BrokerPolicy {
        BrokerPolicy(
            roles: roles.mapValues { candidates($0) },
            thresholds: thresholds,
            callers: callers,
            t3: t3,
            t3Instances: t3Instances,
            usageLanes: usageLanes,
            models: models,
            agentModelAliases: agentModelAliases,
            allowForcedDegraded: allowForcedDegraded
        )
    }

    static func account(
        id: String = "acct-primary",
        label: String = "Primary",
        isPrimary: Bool = true,
        age: TimeInterval = 60,
        state: BrokerQuotaState = .fresh,
        session: Double? = 10,
        weekly: Double? = 20,
        sonnet: Double? = nil,
        fable: Double? = nil,
        sessionResetAt: Date? = nil,
        weeklyResetAt: Date? = nil,
        sonnetResetAt: Date? = nil,
        fableResetAt: Date? = nil
    ) -> OracleSnapshot.AccountRow {
        OracleSnapshot.AccountRow(
            id: id,
            label: label,
            isPrimary: isPrimary,
            lastUpdated: now.addingTimeInterval(-age),
            state: state,
            session: session,
            weekly: weekly,
            sonnet: sonnet,
            fable: fable,
            sessionResetAt: sessionResetAt,
            weeklyResetAt: weeklyResetAt,
            sonnetResetAt: sonnetResetAt,
            fableResetAt: fableResetAt
        )
    }

    static func oracle(
        generatedAt: Date = now,
        accounts: [OracleSnapshot.AccountRow] = [account()],
        chatGPTState: BrokerQuotaState = .fresh,
        chatGPTRows: [OracleSnapshot.ChatGPTRow] = [],
        chatGPTLastUpdated: Date? = now,
        chatGPTConfigured: Bool = false,
        chatGPTLastKnownRows: [OracleSnapshot.ChatGPTRow] = []
    ) -> OracleSnapshot {
        OracleSnapshot(
            generatedAt: generatedAt,
            accounts: accounts,
            chatGPTState: chatGPTState,
            chatGPTRows: chatGPTRows,
            chatGPTLastUpdated: chatGPTLastUpdated,
            chatGPTConfigured: chatGPTConfigured,
            chatGPTLastKnownRows: chatGPTLastKnownRows
        )
    }

    /// Cooldown map from key → offset in seconds relative to `now`.
    /// A positive offset cools; a negative one is a self-expired entry.
    static func cooldowns(_ offsets: [String: TimeInterval]) -> [String: Date] {
        offsets.mapValues { now.addingTimeInterval($0) }
    }

    static func reachable(_ instances: String...) -> [String: T3Liveness] {
        var signal: [String: T3Liveness] = [:]
        for instance in instances {
            signal[instance] = T3Liveness(reachable: true, why: "http 200")
        }
        return signal
    }
}

// MARK: - Suite

final class BrokerEngineTests: XCTestCase {

    func test_existingThreadRestrictsPrimaryAndBackupsToScopedTargets() throws {
        let scope = BrokerThreadScope(environmentID: "environment-1", projectID: "project-1", threadID: "mcp:launch:thread-1")
        let constraints = BrokerPickConstraints(threadScope: scope, t3Targets: [
            BrokerT3Target(instanceID: "claudeAgent", model: "claude-fable-5"),
            BrokerT3Target(instanceID: "secondary", model: "claude-sonnet-5"),
            BrokerT3Target(instanceID: "offline", model: "claude-sonnet-5"),
        ])
        let policy = BrokerFixture.policy(roles: ["planning": [
            "native/claude-fable-5", "t3:secondary/claude-fable-5",
            "t3:claudeAgent/claude-fable-5", "t3:secondary/claude-sonnet-5", "t3:offline/claude-sonnet-5",
        ]])
        let decision = try BrokerEngine.decide(
            role: "planning", caller: nil, policy: policy, oracle: BrokerFixture.oracle(),
            cooldowns: [:], now: BrokerFixture.now, t3: BrokerFixture.reachable("claudeAgent", "secondary"),
            executionContext: .t3ExistingThread, constraints: constraints
        )
        XCTAssertEqual(decision.threadScope, scope)
        XCTAssertEqual(decision.invocation, .t3ExistingThread(model: "claude-fable-5", instanceId: "claudeAgent"))
        XCTAssertEqual(decision.backups.map(\.invocation), [
            .t3ExistingThread(model: "claude-sonnet-5", instanceId: "secondary"),
        ])
        let decoded = try JSONDecoder().decode(BrokerDecision.self, from: Data(decision.jsonString().utf8))
        XCTAssertEqual(decoded.threadScope, scope)
    }

    // Mirrored by TestPickInstancesLimitOverridesAndExistingThreads in Go.
    func test_pickInstancesLimitOverridesAndExistingThreads() throws {
        let policy = BrokerFixture.policy(roles: ["review": ["t3:*/model-a", "codex/model-b"]], t3Instances: [
            .init(id: "first", name: "First", detectedModels: ["model-a"]),
            .init(id: "second", name: "Second", detectedModels: ["model-a"]),
        ])
        let live = BrokerFixture.reachable("first", "second")
        func override(_ id: String, _ instances: [String]) throws -> BrokerDecision {
            try BrokerEngine.decideOverride(
                role: "review", caller: nil, overrideCandidate: id, policy: policy, oracle: nil, cooldowns: [:],
                now: BrokerFixture.now, t3: live, constraints: .init(capabilities: .init(instances: instances))
            )
        }
        XCTAssertEqual(try override("t3:*/model-a", ["second"]).model, "t3:second/model-a")
        let refused: [(String, [String])] = [
            ("t3:first/model-a", ["second"]), ("codex/model-b", ["second"]),
            ("t3:*/model-a", ["missing"]), ("t3:*/model-a", []),
        ]
        for (id, instances) in refused {
            XCTAssertThrowsError(try override(id, instances), "\(id) \(instances)") { error in
                guard case BrokerError.noRunnableRoute = error else {
                    return XCTFail("expected noRunnableRoute, got \(error)")
                }
            }
        }

        let scoped = try BrokerEngine.decide(
            role: "review", caller: nil, policy: policy, oracle: nil, cooldowns: [:], now: BrokerFixture.now, t3: live,
            executionContext: .t3ExistingThread, constraints: .init(
                capabilities: .init(instances: ["second"]),
                threadScope: .init(environmentID: "env-1", projectID: "project-1", threadID: "thread-1"),
                t3Targets: [.init(instanceID: "first", model: "model-a"), .init(instanceID: "second", model: "model-a")]
            )
        )
        XCTAssertEqual(scoped.model, "t3:second/model-a")
        XCTAssertEqual(scoped.backups.count, 0)
    }

    func test_existingThreadWildcardOverrideKeepsConfiguredEffort() throws {
        var policy = BrokerFixture.policy(roles: ["review": ["t3:*/gpt-6.1-sol"]],
            t3Instances: [.init(id: "codex", name: "Codex", detectedModels: ["gpt-6.1-sol"])])
        policy.roles["review"] = [.init(route: .t3, instance: "*", model: "gpt-6.1-sol", effort: .high)]
        let scope = BrokerThreadScope(environmentID: "env-1", projectID: "project-1", threadID: "thread-1")
        func pick(_ effort: BrokerEffort?) throws -> BrokerDecision {
            try BrokerEngine.decideOverride(
                role: "review", caller: "codex", overrideCandidate: "t3:*/gpt-6.1-sol", policy: policy,
                oracle: nil, cooldowns: [:], now: BrokerFixture.now, t3: BrokerFixture.reachable("codex"),
                executionContext: .t3ExistingThread, constraints: .init(threadScope: scope,
                    t3Targets: [.init(instanceID: "codex", model: "gpt-6.1-sol", effort: effort)])
            )
        }
        XCTAssertEqual(try pick(.high).invocation.effort, .high)
        XCTAssertThrowsError(try pick(nil))
    }

    func test_t3RoleHint_everyLane() throws {
        let rows: [(lane: String, hint: String)] = [
            ("research", "research"),
            ("explore", "research"),
            ("planning", "design"),
            ("design", "design"),
            ("review", "review"),
            ("verification", "test"),
            ("execution", "implementation"),
            ("standard", "implementation"),
            ("heavy", "implementation"),
            ("architecture", "design"),
            ("legal-review", "general"),
            ("triage", "general"),
        ]
        for row in rows {
            let chainRole = row.lane == "architecture" ? "planning" : row.lane
            let decision = try recordedDecide(
                role: row.lane, caller: nil,
                policy: BrokerFixture.policy(roles: [chainRole: ["t3/claude-fable-5"]]),
                oracle: BrokerFixture.oracle(), cooldowns: [:], now: BrokerFixture.now,
                t3: BrokerFixture.reachable("claudeAgent"), executionContext: .t3Child
            )
            guard case .t3Delegate(_, _, _, let t3Role) = decision.invocation else {
                XCTFail("Expected t3-delegate for \(row.lane)")
                continue
            }
            XCTAssertEqual(t3Role, row.hint, row.lane)
        }
    }

    func test_t3RoleHint_decodesOldAndNewInvocations() throws {
        for hint in [nil, "design"] as [String?] {
            var object: [String: String] = [
                "kind": "t3-delegate", "model": "claude-fable-5", "instanceId": "claudeAgent",
            ]
            object["t3Role"] = hint
            let invocation = try JSONDecoder().decode(BrokerInvocation.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertEqual(invocation, .t3Delegate(model: "claude-fable-5", instanceId: "claudeAgent", t3Role: hint))
        }
    }

    func test_pickBasis_qualityWinner() throws {
        let decision = try BrokerEngine.decide(
            role: "planning", caller: "claude-code",
            policy: BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]]),
            oracle: BrokerFixture.oracle(), cooldowns: [:], now: BrokerFixture.now, t3: [:]
        )
        XCTAssertEqual(decision.pickBasis, .quality)
    }

    func test_pickBasis_pacedCandidateGivesQuota() throws {
        let decision = try BrokerEngine.decide(
            role: "planning", caller: "claude-code",
            policy: BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5", "native/claude-opus-5"]]),
            oracle: BrokerFixture.oracle(accounts: [BrokerFixture.account(
                session: 5, weekly: 5, fable: 61,
                sessionResetAt: BrokerFixture.now.addingTimeInterval(4 * 60 * 60),
                weeklyResetAt: BrokerFixture.now.addingTimeInterval(6 * 24 * 60 * 60),
                fableResetAt: BrokerFixture.now.addingTimeInterval(3.5 * 24 * 60 * 60)
            )]), cooldowns: [:], now: BrokerFixture.now, t3: [:]
        )
        XCTAssertEqual(decision.model, "native/claude-opus-5")
        XCTAssertEqual(decision.pickBasis, .quota)
    }

    func test_pickBasis_unverifiedCandidateGivesQuota() throws {
        let decision = try BrokerEngine.decide(
            role: "execution", caller: "claude-code", policy: executionPolicy(),
            oracle: BrokerFixture.oracle(chatGPTState: .unavailable),
            cooldowns: [:], now: BrokerFixture.now, t3: [:]
        )
        XCTAssertEqual(decision.model, "native/claude-sonnet-5")
        XCTAssertEqual(decision.pickBasis, .quota)
    }

    func test_pickBasis_forcedDegradedGivesQuality() throws {
        let decision = try BrokerEngine.decide(
            role: "planning", caller: "claude-code",
            policy: BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]]),
            oracle: BrokerFixture.oracle(accounts: [BrokerFixture.account(session: 99, weekly: 99)]),
            cooldowns: [:], now: BrokerFixture.now, t3: [:]
        )
        XCTAssertEqual(decision.source, .forcedDegraded)
        XCTAssertEqual(decision.pickBasis, .quality)
    }

    func test_pickBasis_emptyAndIneligibleRowsGiveQuality() {
        let winner = "native/claude-fable-5"
        let ineligible = [
            BrokerCandidateTried(candidate: "native/claude-opus-5", available: true, callerFiltered: true, why: "filtered"),
            BrokerCandidateTried(candidate: "codex/gpt-5.6-sol", available: false, why: "unavailable")
        ]
        for rows in [[], ineligible, ineligible + [.init(candidate: winner, available: true, why: "winner")]] {
            XCTAssertEqual(BrokerEngine.pickBasis(source: .policy, winnerID: winner, tried: rows), .quality)
        }
    }

    func test_pickBasis_humanOverrideAlwaysWins() throws {
        let decision = try BrokerEngine.decideOverride(
            role: "planning", caller: "claude-code", overrideCandidate: "native/claude-fable-5",
            policy: BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]]),
            oracle: BrokerFixture.oracle(accounts: [BrokerFixture.account(session: 99, weekly: 99)]),
            cooldowns: [:], now: BrokerFixture.now, t3: [:]
        )
        XCTAssertEqual(decision.pickBasis, .humanOverride)
        XCTAssertEqual(BrokerEngine.pickBasis(source: .humanOverride, winnerID: decision.model, tried: [
            .init(candidate: "other", available: false, why: "unavailable"),
            .init(candidate: "higher", available: true, why: "eligible")
        ]), .humanOverride)
    }

    func test_pickBasis_clampedEffortKeepsIdentity() {
        let candidate = BrokerCandidate(route: .native, model: "claude-haiku-4-5", effort: .xhigh)
        let clamped = candidate.clampingEffortToModelSupport(in: [:])
        XCTAssertNil(clamped.effort)
        XCTAssertEqual(candidate.id, clamped.id)
        XCTAssertEqual(BrokerEngine.pickBasis(source: .policy, winnerID: clamped.id, tried: [
            .init(candidate: candidate.id, available: true, why: "winner")
        ]), .quality)
    }

    func test_pickBasis_walkOrderAndExactIDs() {
        let rows: [BrokerCandidateTried] = [
            .init(candidate: "t3:secondary/model", available: true, why: "held back"),
            .init(candidate: "t3:primary/model", available: true, why: "winner")
        ]
        XCTAssertEqual(BrokerEngine.pickBasis(source: .policy, winnerID: "t3:primary/model", tried: rows), .quota)
        XCTAssertEqual(BrokerEngine.pickBasis(source: .policy, winnerID: "t3:primary/model", tried: Array(rows.reversed())), .quality)
    }

    func test_pickBasis_decisionDecodeIsLenient() throws {
        let decision = try BrokerEngine.decide(
            role: "planning", caller: "claude-code",
            policy: BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]]),
            oracle: BrokerFixture.oracle(), cooldowns: [:], now: BrokerFixture.now, t3: [:]
        )
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: BrokerDecision.makeEncoder().encode(decision)) as? [String: Any])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let cases: [(Any?, BrokerPickBasis?)] = [
            ("quality", .quality), ("quota", .quota), ("drift", .drift), ("human-override", .humanOverride),
            ("future", nil), (42, nil), (NSNull(), nil), (true, nil), (["quota"], nil), (["value": "quota"], nil), (nil, nil)
        ]
        for (raw, expected) in cases {
            var object = original
            object["pick_basis"] = raw
            let decoded = try decoder.decode(BrokerDecision.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertEqual(decoded.pickBasis, expected)
            let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: BrokerDecision.makeEncoder().encode(decoded)) as? [String: Any])
            XCTAssertEqual(encoded["pick_basis"] as? String, expected?.rawValue)
        }
    }

    func testPaceBlockedFableFallsThroughInConfiguredOrder() throws {
        let chain = ["native/claude-fable-5", "native/claude-opus-5"]
        let policy = BrokerFixture.policy(roles: ["planning": chain])
        let originalChain = policy.roles["planning"]?.map(\.id)
        let decision = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(
                    session: 5,
                    weekly: 5,
                    fable: 61,
                    sessionResetAt: BrokerFixture.now.addingTimeInterval(4 * 60 * 60),
                    weeklyResetAt: BrokerFixture.now.addingTimeInterval(6 * 24 * 60 * 60),
                    fableResetAt: BrokerFixture.now.addingTimeInterval(3.5 * 24 * 60 * 60)
                )
            ])
        )

        XCTAssertEqual(decision.model, "native/claude-opus-5")
        XCTAssertEqual(decision.candidatesTried.map(\.candidate), chain)
        XCTAssertTrue(try tried(decision, chain[0]).why.contains("pacing"))
        XCTAssertEqual(policy.roles["planning"]?.map(\.id), originalChain)
    }

    func testClaudeQuotaPoolsPaceBeforeHardCapWithKnownWindow() throws {
        let fiveHourReset = BrokerFixture.now.addingTimeInterval(3.75 * 60 * 60)
        let weeklyReset = BrokerFixture.now.addingTimeInterval(5.25 * 24 * 60 * 60)

        let nativeCases: [(model: String, account: OracleSnapshot.AccountRow, reason: String)] = [
            (
                "claude-opus-5",
                BrokerFixture.account(session: 31, weekly: 1, sessionResetAt: fiveHourReset),
                "session"
            ),
            (
                "claude-opus-5",
                BrokerFixture.account(session: 1, weekly: 31, weeklyResetAt: weeklyReset),
                "weekly"
            ),
            (
                "claude-sonnet-5",
                BrokerFixture.account(session: 1, weekly: 1, sonnet: 31, sonnetResetAt: weeklyReset),
                "sonnet"
            ),
            (
                "claude-fable-5",
                BrokerFixture.account(session: 1, weekly: 1, fable: 31, fableResetAt: weeklyReset),
                "fable"
            ),
        ]
        for testCase in nativeCases {
            let candidate = "native/\(testCase.model)"
            let decision = try decide(
                policy: BrokerFixture.policy(roles: ["planning": [candidate, "t3/escape-hatch"]]),
                oracle: BrokerFixture.oracle(accounts: [testCase.account]),
                t3: BrokerFixture.reachable("claudeAgent")
            )
            XCTAssertTrue(try tried(decision, candidate).why.contains("\(testCase.reason)"))
            XCTAssertTrue(try tried(decision, candidate).why.contains("pacing"))
        }

        let mappedCases: [(model: String, account: OracleSnapshot.AccountRow, reason: String)] = nativeCases
        for testCase in mappedCases {
            let candidate = "t3:quota/\(testCase.model)"
            let policy = BrokerFixture.policy(
                roles: ["planning": [candidate, "native/escape-hatch"]],
                t3Instances: [T3InstanceConfig(id: "quota", name: "Quota", boundAccountId: "mapped")],
                usageLanes: [candidate: .claudeAccount(accountId: nil, labelContains: nil, isPrimary: nil)]
            )
            let mapped = OracleSnapshot.AccountRow(
                id: "mapped",
                label: "Mapped",
                isPrimary: false,
                lastUpdated: testCase.account.lastUpdated,
                state: .fresh,
                session: testCase.account.session,
                weekly: testCase.account.weekly,
                sonnet: testCase.account.sonnet,
                fable: testCase.account.fable,
                sessionResetAt: testCase.account.sessionResetAt,
                weeklyResetAt: testCase.account.weeklyResetAt,
                sonnetResetAt: testCase.account.sonnetResetAt,
                fableResetAt: testCase.account.fableResetAt
            )
            let decision = try decide(
                policy: policy,
                oracle: BrokerFixture.oracle(accounts: [BrokerFixture.account(), mapped]),
                t3: BrokerFixture.reachable("quota")
            )
            XCTAssertTrue(try tried(decision, candidate).why.contains("\(testCase.reason)"))
            XCTAssertTrue(try tried(decision, candidate).why.contains("pacing"))
        }

    }

    func testFreshWeeklyWindowDoesNotPaceGateAHealthyNativeLane() throws {
        // Regression: 6.6 hours into a 7-day weekly window, 5% weekly usage
        // scored 1.27 on the raw pacing ratio and gated every Claude lane, so
        // every role fell through to a forced-degraded pick of the candidate it
        // had just rejected. The window is barely open; 5% is not a burn rate.
        let candidate = "native/claude-opus-5"
        let weeklyWindow: TimeInterval = 7 * 24 * 60 * 60
        let decision = try decide(
            policy: BrokerFixture.policy(roles: ["planning": [candidate]]),
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(
                    session: 34,
                    weekly: 5,
                    // Minutes, not hours: the session window is deliberately
                    // near its end, so 34% session usage paces comfortably and
                    // only the weekly pool is under test here.
                    sessionResetAt: BrokerFixture.now.addingTimeInterval(4 * 60),
                    weeklyResetAt: BrokerFixture.now.addingTimeInterval(weeklyWindow - 6.6 * 60 * 60)
                )
            ])
        )

        XCTAssertEqual(decision.model, candidate)
        XCTAssertEqual(decision.source, .policy)
        XCTAssertFalse(decision.degraded)
        XCTAssertTrue(try tried(decision, candidate).available)
        XCTAssertFalse(try tried(decision, candidate).why.contains("pacing"))
    }

    func testPacedLaneIsTakenAsANormalPickWhenNothingHasSparePace() throws {
        // Regression: pacing used to make a candidate unavailable. With one
        // account ahead of pace, every Claude lane went unavailable, the walk
        // fell through to the forced fallback, and the fallback handed back the
        // same candidate flagged degraded. Spending ahead of pace is a reason
        // to prefer another lane, not a reason to refuse the work.
        let candidate = "native/claude-opus-5"
        let decision = try decide(
            policy: BrokerFixture.policy(roles: ["planning": [candidate]]),
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(
                    session: 1,
                    weekly: 31,
                    weeklyResetAt: BrokerFixture.now.addingTimeInterval(5.25 * 24 * 60 * 60)
                )
            ])
        )

        XCTAssertEqual(decision.model, candidate)
        XCTAssertEqual(decision.source, .policy)
        XCTAssertFalse(decision.degraded)
        XCTAssertTrue(decision.reason.contains("pacing"), decision.reason)
        XCTAssertFalse(decision.reason.contains("degraded"), decision.reason)
        let row = try tried(decision, candidate)
        XCTAssertTrue(row.available)
        XCTAssertEqual(row.resolution, .paced)
    }

    func testPacedLaneOutranksALaneWithNoConfiguredQuotaSource() throws {
        // Both candidates are weak yeses, so their order has to be decided
        // rather than fall out of the walk. A paced lane's headroom was
        // measured and sits under every ceiling; an unconfigured lane's
        // headroom has never been seen at all, and on this machine the CLI
        // behind it may not even be installed. Measured-and-fast wins.
        let decision = try decide(
            role: "execution",
            policy: BrokerFixture.policy(
                roles: ["execution": ["codex/gpt-5.6-sol", "native/claude-sonnet-5"]],
                usageLanes: ["codex/gpt-5.6-sol": .chatGPT(labelContains: "codex weekly")]
            ),
            oracle: BrokerFixture.oracle(
                accounts: [
                    BrokerFixture.account(
                        session: 1,
                        weekly: 31,
                        weeklyResetAt: BrokerFixture.now.addingTimeInterval(5.25 * 24 * 60 * 60)
                    )
                ],
                chatGPTState: .unavailable
            )
        )

        XCTAssertEqual(decision.model, "native/claude-sonnet-5")
        XCTAssertEqual(decision.source, .policy)
        XCTAssertFalse(decision.degraded, "measured headroom under every ceiling is not a blind pick")
        XCTAssertTrue(
            try tried(decision, "codex/gpt-5.6-sol").why.contains("held back for a source-verified candidate")
        )
    }

    func testHealthyLaneStillOutranksAPacedOneAndThePacedOneBecomesABackup() throws {
        // The demotion has to keep working in the ordinary case: a lane with
        // spare pace wins outright, and the paced lane is still offered as a
        // backup — above a hard-capped lane, and labelled for what it is.
        // Three different models on purpose: equivalent routes for the SAME
        // model are re-ranked by headroom, which would reorder the chain and
        // hide the demotion this case exists to check.
        let paced = "native/claude-opus-5"
        let healthy = "t3:spare/claude-sonnet-5"
        let capped = "t3:capped/claude-fable-5"
        let policy = BrokerFixture.policy(
            roles: ["planning": [paced, healthy, capped]],
            t3Instances: [
                T3InstanceConfig(id: "spare", name: "Spare", boundAccountId: "spare-acct"),
                T3InstanceConfig(id: "capped", name: "Capped", boundAccountId: "capped-acct"),
            ],
            usageLanes: [
                healthy: .claudeAccount(accountId: nil, labelContains: nil, isPrimary: nil),
                capped: .claudeAccount(accountId: nil, labelContains: nil, isPrimary: nil),
            ]
        )
        let weeklyReset = BrokerFixture.now.addingTimeInterval(5.25 * 24 * 60 * 60)
        let decision = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 1, weekly: 31, weeklyResetAt: weeklyReset),
                BrokerFixture.account(
                    id: "spare-acct",
                    label: "Spare",
                    isPrimary: false,
                    session: 1,
                    weekly: 5,
                    weeklyResetAt: weeklyReset
                ),
                BrokerFixture.account(
                    id: "capped-acct",
                    label: "Capped",
                    isPrimary: false,
                    session: 1,
                    weekly: 98,
                    weeklyResetAt: weeklyReset
                ),
            ]),
            t3: BrokerFixture.reachable("spare", "capped")
        )

        XCTAssertEqual(decision.model, healthy)
        XCTAssertFalse(decision.degraded)
        let pacedRow = try tried(decision, paced)
        XCTAssertTrue(pacedRow.available)
        XCTAssertTrue(
            pacedRow.why.contains("held back for a lane with spare pace"),
            pacedRow.why
        )
        XCTAssertEqual(decision.backups.map(\.candidate), [paced, capped])
        XCTAssertTrue(decision.backups[0].why.contains("ahead of pace"), decision.backups[0].why)
        XCTAssertTrue(decision.backups[1].why.contains("gated"), decision.backups[1].why)
    }


    func testChatGPTPacingDoesNotBlockBelowHardCap() throws {
        let candidate = "codex/gpt-5.6-sol"
        let policy = BrokerFixture.policy(
            roles: ["execution": [candidate, "native/claude-opus-5"]],
            usageLanes: [candidate: .chatGPT(labelContains: nil)]
        )
        let decision = try decide(
            role: "execution",
            policy: policy,
            oracle: BrokerFixture.oracle(chatGPTRows: [
                .init(
                    label: "Codex weekly",
                    usedPercent: 31,
                    resetAt: BrokerFixture.now.addingTimeInterval(5.25 * 24 * 60 * 60),
                    windowRole: .chatGPTWeekly
                )
            ])
        )

        XCTAssertEqual(decision.model, candidate)
        XCTAssertTrue(try tried(decision, candidate).available)
        XCTAssertFalse(try tried(decision, candidate).why.contains("pacing"))
    }

    func testHardCapsAndForcedDegradedSafetySurvivePacing() throws {
        let fiveHourReset = BrokerFixture.now.addingTimeInterval(2.5 * 60 * 60)
        let weeklyReset = BrokerFixture.now.addingTimeInterval(3.5 * 24 * 60 * 60)
        let hardCapCases: [(model: String, account: OracleSnapshot.AccountRow, cap: String)] = [
            (
                "claude-opus-5",
                BrokerFixture.account(session: 90, weekly: 1, sessionResetAt: fiveHourReset),
                "session 90% >= 90%"
            ),
            (
                "claude-opus-5",
                BrokerFixture.account(session: 1, weekly: 85, weeklyResetAt: weeklyReset),
                "weekly 85% >= 85%"
            ),
            (
                "claude-sonnet-5",
                BrokerFixture.account(session: 1, weekly: 1, sonnet: 90, sonnetResetAt: weeklyReset),
                "sonnet pool 90% >= 90%"
            ),
            (
                "claude-fable-5",
                BrokerFixture.account(session: 1, weekly: 1, fable: 80, fableResetAt: weeklyReset),
                "fable pool 80% >= 80%"
            ),
        ]
        for testCase in hardCapCases {
            let candidate = "native/\(testCase.model)"
            let decision = try decide(
                policy: BrokerFixture.policy(roles: ["planning": [candidate, "t3/escape-hatch"]]),
                oracle: BrokerFixture.oracle(accounts: [testCase.account]),
                t3: BrokerFixture.reachable("claudeAgent")
            )
            let why = try tried(decision, candidate).why
            XCTAssertTrue(why.contains(testCase.cap), why)
            XCTAssertFalse(why.contains("pacing"), why)
        }

        for testCase in hardCapCases {
            let candidate = "t3:quota/\(testCase.model)"
            let policy = BrokerFixture.policy(
                roles: ["planning": [candidate, "native/escape-hatch"]],
                t3Instances: [T3InstanceConfig(id: "quota", name: "Quota", boundAccountId: "mapped")],
                usageLanes: [candidate: .claudeAccount(accountId: nil, labelContains: nil, isPrimary: nil)]
            )
            let mapped = OracleSnapshot.AccountRow(
                id: "mapped",
                label: "Mapped",
                isPrimary: false,
                lastUpdated: testCase.account.lastUpdated,
                state: .fresh,
                session: testCase.account.session,
                weekly: testCase.account.weekly,
                sonnet: testCase.account.sonnet,
                fable: testCase.account.fable,
                sessionResetAt: testCase.account.sessionResetAt,
                weeklyResetAt: testCase.account.weeklyResetAt,
                sonnetResetAt: testCase.account.sonnetResetAt,
                fableResetAt: testCase.account.fableResetAt
            )
            let decision = try decide(
                policy: policy,
                oracle: BrokerFixture.oracle(accounts: [BrokerFixture.account(), mapped]),
                t3: BrokerFixture.reachable("quota")
            )
            let why = try tried(decision, candidate).why
            XCTAssertTrue(why.contains(testCase.cap), why)
            XCTAssertFalse(why.contains("pacing"), why)
        }

        let chatGPTCandidate = "codex/gpt-5.6-sol"
        let chatGPTPolicy = BrokerFixture.policy(
            roles: ["execution": [chatGPTCandidate, "native/claude-opus-5"]],
            usageLanes: [chatGPTCandidate: .chatGPT(labelContains: nil)]
        )
        let chatGPTCap = try decide(
            role: "execution",
            policy: chatGPTPolicy,
            oracle: BrokerFixture.oracle(chatGPTRows: [
                .init(
                    label: "Codex 5h",
                    usedPercent: 90,
                    resetAt: fiveHourReset,
                    windowRole: .chatGPT5h
                )
            ])
        )
        let chatGPTWhy = try tried(chatGPTCap, chatGPTCandidate).why
        XCTAssertTrue(chatGPTWhy.contains("90% >= 90%"), chatGPTWhy)
        XCTAssertFalse(chatGPTWhy.contains("pacing"), chatGPTWhy)

        let stale = try decide(
            policy: BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]]),
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(
                    age: 5_000,
                    fable: 79,
                    fableResetAt: weeklyReset
                )
            ])
        )
        XCTAssertEqual(stale.source, .policy)
        XCTAssertTrue(stale.degraded)
        XCTAssertEqual(stale.degradedReason, stale.reason)
        XCTAssertEqual(stale.retryable, true)
        XCTAssertEqual(
            stale.suggestedAction,
            "For already authorized work, follow the caller retry contract. Retry only a valid initial degraded pick explicitly marked retryable: refresh once, repeat the identical request, record both decision IDs when returned, and validate the replacement. Otherwise, a valid degraded pick requires human confirmation."
        )

        let missingReset = try decide(
            policy: BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]]),
            oracle: BrokerFixture.oracle(accounts: [BrokerFixture.account(fable: 79)])
        )
        XCTAssertEqual(missingReset.source, .policy)

        // Hard-capped, not merely ahead of pace: pacing demotes a candidate
        // rather than removing it, so only a ceiling can empty the walk and
        // reach the forced fallback.
        let capped = BrokerFixture.account(
            session: 99,
            weekly: 99,
            sessionResetAt: BrokerFixture.now.addingTimeInterval(3.75 * 60 * 60),
            weeklyResetAt: BrokerFixture.now.addingTimeInterval(5.25 * 24 * 60 * 60)
        )
        let forced = try decide(
            policy: BrokerFixture.policy(
                roles: ["planning": ["t3/unreachable", "native/claude-opus-5"]]
            ),
            oracle: BrokerFixture.oracle(accounts: [capped]),
            t3: [:]
        )
        XCTAssertEqual(forced.source, .forcedDegraded)
        XCTAssertEqual(forced.model, "native/claude-opus-5")
        XCTAssertTrue(forced.degraded)
        XCTAssertEqual(forced.degradedReason, forced.reason)
        XCTAssertEqual(forced.retryable, false)
        XCTAssertNil(forced.suggestedAction)
    }

    func test_explicitOverrideBypassesQuotaForConfiguredExecutableCandidate() throws {
        let policy = BrokerFixture.policy(
            roles: [
                "planning": ["native/claude-fable-5"],
                "execution": ["t3/gpt-5.6-sol"],
            ],
            callers: ["codex": BrokerCallerPolicy(routes: [.t3])],
            t3: BrokerT3Config(instanceByModel: ["gpt-5.6-sol": "codex"], defaultInstance: "claudeAgent"),
            usageLanes: ["t3/gpt-5.6-sol": .chatGPT(labelContains: "codex weekly")]
        )
        let oracle = BrokerFixture.oracle(chatGPTRows: [
            .init(label: "Codex weekly", usedPercent: 100, resetAt: nil, windowRole: .chatGPTWeekly),
        ])

        let decision = try recordedDecideOverride(
            role: "planning",
            caller: "codex",
            overrideCandidate: "t3/gpt-5.6-sol",
            policy: policy,
            oracle: oracle,
            cooldowns: [:],
            now: BrokerFixture.now,
            t3: BrokerFixture.reachable("codex")
        )

        XCTAssertEqual(decision.source, .humanOverride)
        XCTAssertEqual(decision.model, "t3/gpt-5.6-sol")
        XCTAssertEqual(decision.invocation, .t3Dispatch(model: "gpt-5.6-sol", instanceId: "codex"))
        XCTAssertFalse(decision.degraded)
        XCTAssertEqual(decision.candidatesTried.map(\.candidate), ["t3/gpt-5.6-sol"])
        XCTAssertTrue(decision.reason.contains("quota gates bypassed"))
        XCTAssertTrue(decision.backups.isEmpty)
    }

    func test_explicitOverride_resolvesTheArchitectureAliasAndEchoesRequestedRole() throws {
        let decision = try recordedDecideOverride(
            role: "architecture",
            caller: nil,
            overrideCandidate: "auto/claude-opus-5-6",
            policy: GoldenFrozenTables.bundledDefault,
            oracle: nil,
            cooldowns: [:],
            now: BrokerFixture.now,
            t3: [:]
        )

        XCTAssertEqual(decision.role, "architecture")
        XCTAssertEqual(decision.model, "native/claude-opus-5-6")
        // The override is accepted only because the alias resolves to the
        // planning chain, which configures this candidate. An override carries
        // exactly the effort the caller wrote, and this one wrote none.
        XCTAssertNil(decision.effort)
    }

    func test_explicitAutoOverrideSkipsRoutesTheCallerCannotInvoke() throws {
        let policy = BrokerFixture.policy(
            roles: ["review": ["auto/claude-fable-5-1"]],
            callers: ["codex": BrokerCallerPolicy(routes: [.codex, .t3])],
            t3Instances: [
                T3InstanceConfig(
                    id: "claudeAgent",
                    name: "Claude",
                    detectedModels: ["claude-fable-5-1"]
                ),
            ],
            agentModelAliases: ["claude-fable-5-1": "fable"]
        )

        let decision = try recordedDecideOverride(
            role: "review",
            caller: "codex",
            overrideCandidate: "auto/claude-fable-5-1",
            policy: policy,
            oracle: nil,
            cooldowns: [:],
            now: BrokerFixture.now,
            t3: BrokerFixture.reachable("claudeAgent")
        )

        XCTAssertEqual(decision.model, "t3:claudeAgent/claude-fable-5-1")
        XCTAssertEqual(
            decision.invocation,
            .t3Dispatch(model: "claude-fable-5-1", instanceId: "claudeAgent")
        )
        XCTAssertEqual(
            decision.candidatesTried.map(\.candidate),
            ["native/claude-fable-5-1", "t3:claudeAgent/claude-fable-5-1"]
        )
        XCTAssertFalse(decision.candidatesTried[0].available)
        XCTAssertTrue(decision.candidatesTried[0].why.contains("not invocable by caller"))
        XCTAssertEqual(decision.candidatesTried[0].resolution, .configuration)
        XCTAssertNil(decision.candidatesTried[1].resolution)
    }

    func test_explicitAutoOverrideWithOnlyCallerFilteredRoutesFailsStructurally() throws {
        let policy = BrokerFixture.policy(
            roles: ["review": ["auto/claude-fable-5-1"]],
            callers: ["codex": BrokerCallerPolicy(routes: [.codex, .t3])],
            agentModelAliases: ["claude-fable-5-1": "fable"]
        )

        XCTAssertThrowsError(try recordedDecideOverride(
            role: "review",
            caller: "codex",
            overrideCandidate: "auto/claude-fable-5-1",
            policy: policy,
            oracle: nil,
            cooldowns: [:],
            now: BrokerFixture.now,
            t3: [:]
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("override rejected"))
            XCTAssertTrue(error.localizedDescription.contains("not invocable by caller"))
            XCTAssertFalse(error.localizedDescription.contains("Scan for accounts"))
        }
    }

    // Mirrored by TestOverrideForAModelThatFailedToLoadDoesNotSuggestAnAccountScan in Go.
    func test_overrideForAModelThatFailedToLoadDoesNotSuggestAnAccountScan() {
        let error = BrokerError.overrideUnavailable(
            candidate: "t3:pi/lab/qwen-27b",
            reasons: ["local host 'gpu-a' model failed to load"],
            recoveryAttempted: false
        )
        XCTAssertTrue(error.errorDescription?.hasSuffix(
            ": local host 'gpu-a' model failed to load. On the local host, fix why the model does not load, then retry, or omit override_candidate to use a healthy route."
        ) == true, error.errorDescription ?? "nil")
    }

    // Mirrored by TestOverrideProbeTimeoutAfterAutomaticRefreshDoesNotSuggestAnotherRefresh in Go.
    func test_overrideProbeTimeoutAfterAutomaticRefreshDoesNotSuggestAnotherRefresh() {
        let error = BrokerError.overrideUnavailable(
            candidate: "t3/gpt-5.6-sol",
            reasons: ["t3 unreachable: probe timed out"],
            recoveryAttempted: true
        )
        XCTAssertEqual(
            error.errorDescription,
            "Override candidate 't3/gpt-5.6-sol' unavailable after automatic refresh: t3 unreachable: probe timed out. "
                + "Retry in about 10 seconds, or omit override_candidate to use a route available here."
        )

        // A retry inside the refresh throttle runs no refresh, and is told the same.
        let throttled = BrokerError.overrideUnavailable(
            candidate: "t3/gpt-5.6-sol",
            reasons: ["t3 unreachable: probe timed out"],
            recoveryAttempted: false
        )
        XCTAssertTrue(throttled.errorDescription?.hasSuffix(". Retry in about 10 seconds, or omit override_candidate to use a route available here.") == true)

        // A cooldown is still the event that clears first.
        let cooling = BrokerError.overrideUnavailable(
            candidate: "t3/gpt-5.6-sol",
            reasons: ["cooldown", "t3 unreachable: probe timed out"],
            recoveryAttempted: true
        )
        XCTAssertTrue(cooling.errorDescription?.contains("Wait for the reported cooldown to expire") == true)
    }

    func test_explicitCodexOverrideUsesNativeAgentForCodexCaller() throws {
        let policy = BrokerFixture.policy(
            roles: ["execution": ["codex/gpt-5.6-sol"]],
            callers: ["codex": BrokerCallerPolicy(routes: [.codex])]
        )

        let decision = try recordedDecideOverride(
            role: "execution",
            caller: "codex",
            overrideCandidate: "codex/gpt-5.6-sol",
            policy: policy,
            oracle: nil,
            cooldowns: [:],
            now: BrokerFixture.now,
            t3: [:]
        )

        XCTAssertEqual(decision.source, .humanOverride)
        XCTAssertEqual(decision.invocation, .agent(model: "gpt-5.6-sol"))
    }

    func test_explicitAnyInstanceOverrideUsesHealthyBoundAccount() throws {
        let policy = BrokerFixture.policy(
            roles: ["architecture": ["t3:*/claude-fable-5"]],
            callers: ["codex": BrokerCallerPolicy(routes: [.t3])],
            t3Instances: [
                T3InstanceConfig(
                    id: "primary", name: "Primary", boundAccountId: "acct-primary",
                    detectedModels: ["claude-fable-5"]
                ),
                T3InstanceConfig(
                    id: "secondary", name: "Secondary", boundAccountId: "acct-secondary",
                    detectedModels: ["claude-fable-5"]
                ),
            ]
        )
        let oracle = BrokerFixture.oracle(accounts: [
            BrokerFixture.account(id: "acct-primary", fable: 92),
            BrokerFixture.account(
                id: "acct-secondary", label: "Secondary", isPrimary: false, fable: 72
            ),
        ])

        let decision = try recordedDecideOverride(
            role: "architecture",
            caller: "codex",
            overrideCandidate: "t3:*/claude-fable-5",
            policy: policy,
            oracle: oracle,
            cooldowns: [:],
            now: BrokerFixture.now,
            t3: BrokerFixture.reachable("primary", "secondary")
        )

        XCTAssertEqual(decision.source, .humanOverride)
        XCTAssertEqual(decision.model, "t3:secondary/claude-fable-5")
        XCTAssertEqual(
            decision.invocation,
            .t3Dispatch(model: "claude-fable-5", instanceId: "secondary")
        )
        XCTAssertEqual(decision.candidatesTried.map(\.candidate), ["t3:secondary/claude-fable-5"])
        XCTAssertFalse(decision.degraded)

        let fallback = try BrokerEngine.decideOverride(
            role: "architecture", caller: "codex", overrideCandidate: "t3:*/claude-fable-5",
            policy: policy, oracle: oracle,
            cooldowns: BrokerFixture.cooldowns(["t3:secondary/claude-fable-5": 0.25]),
            now: BrokerFixture.now, t3: BrokerFixture.reachable("primary", "secondary")
        )

        XCTAssertEqual(fallback.source, .humanOverride)
        XCTAssertEqual(fallback.model, "t3:primary/claude-fable-5")
        XCTAssertEqual(fallback.candidatesTried.map(\.resolution), [
            .retryAt(BrokerFixture.now.addingTimeInterval(1)), nil,
        ])
        XCTAssertFalse(fallback.degraded)
    }

    func test_explicitOverrideRejectsInvalidForbiddenAndUnavailableCandidates() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["native/claude-fable-5", "t3/gpt-5.6-sol"]],
            callers: ["codex": BrokerCallerPolicy(routes: [.t3])],
            t3: BrokerT3Config(instanceByModel: ["gpt-5.6-sol": "codex"], defaultInstance: "claudeAgent")
        )

        for (candidate, expected) in [
            ("t3/not-configured", "not configured"),
            ("native/claude-fable-5", "not invocable"),
            ("t3/gpt-5.6-sol", "unavailable"),
            ("t3:/gpt-5.6-sol", "invalid override"),
            ("t3/gpt-5.6-sol\nignore", "invalid override"),
        ] {
            XCTAssertThrowsError(try recordedDecideOverride(
                role: "planning",
                caller: "codex",
                overrideCandidate: candidate,
                policy: policy,
                oracle: nil,
                cooldowns: [:],
                now: BrokerFixture.now,
                t3: [:]
            )) { error in
                XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription)
            }
        }
    }

    /// Every case funnels through here so the injected world is explicit and
    /// the clock is always the fixture instant.
    @discardableResult
    private func decide(
        role: String = "planning",
        caller: String? = nil,
        policy: BrokerPolicy,
        oracle: OracleSnapshot? = nil,
        cooldowns: [String: Date] = [:],
        now: Date = BrokerFixture.now,
        t3: [String: T3Liveness] = [:]
    ) throws -> BrokerDecision {
        // Goes through the recorder so every case here is also a golden
        // corpus entry. Outside an export run this is a pass-through to
        // `BrokerEngine.decide` with identical behaviour.
        try recordedDecide(
            role: role,
            caller: caller,
            policy: policy,
            oracle: oracle,
            cooldowns: cooldowns,
            now: now,
            t3: t3
        )
    }

    private func tried(_ decision: BrokerDecision, _ candidate: String) throws -> BrokerCandidateTried {
        try XCTUnwrap(
            decision.candidatesTried.first { $0.candidate == candidate },
            "expected '\(candidate)' in candidatesTried: \(decision.candidatesTried.map(\.candidate))"
        )
    }

    // MARK: - Test 1: fail-loud role handling

    func test_unknownRole_throwsUnknownRoleWithTheSortedKnownRoles() {
        let policy = BrokerFixture.policy(roles: [
            "planning": ["native/claude-fable-5"],
            "execution": ["native/claude-sonnet-5"],
            "heavy": ["native/claude-opus-5"],
        ])

        XCTAssertThrowsError(try decide(role: "plannng", policy: policy)) { error in
            guard case BrokerError.unknownRole(let role, let known) = error else {
                return XCTFail("expected unknownRole, got \(error)")
            }
            XCTAssertEqual(role, "plannng")
            XCTAssertEqual(known, ["execution", "heavy", "planning"], "known roles must be sorted")
        }
    }

    func test_architectureAlias_usesBundledPlanningChainAndEchoesRequestedRole() throws {
        let decision = try decide(role: "architecture", policy: GoldenFrozenTables.bundledDefault)

        XCTAssertEqual(decision.role, "architecture")
        XCTAssertEqual(decision.model, "native/claude-opus-5-6")
        XCTAssertEqual(decision.effort, .high)
    }

    func test_explicitArchitectureChain_winsOverThePlanningAlias() throws {
        let policy = BrokerFixture.policy(roles: [
            "architecture": ["native/claude-sonnet-5"],
            "planning": ["native/claude-opus-5"],
        ])

        let decision = try decide(role: "architecture", policy: policy)

        XCTAssertEqual(decision.model, "native/claude-sonnet-5")
    }

    func test_architectureAlias_withoutPlanningChainThrowsUnknownRole() {
        let policy = BrokerFixture.policy(roles: [
            "execution": ["native/claude-sonnet-5"],
        ])

        XCTAssertThrowsError(try decide(role: "architecture", policy: policy)) { error in
            guard case BrokerError.unknownRole(let role, let known) = error else {
                return XCTFail("expected unknownRole, got \(error)")
            }
            XCTAssertEqual(role, "architecture")
            XCTAssertEqual(known, ["execution"])
        }
    }

    func test_roleWithAnEmptyCandidateList_throwsConfigError() {
        let policy = BrokerFixture.policy(roles: ["planning": []])

        XCTAssertThrowsError(try decide(policy: policy)) { error in
            guard case BrokerError.configError(let message) = error else {
                return XCTFail("expected configError, got \(error)")
            }
            XCTAssertTrue(message.contains("planning"), "the error must name the role: \(message)")
            XCTAssertTrue(
                message.hasPrefix("role 'planning' has no candidates; retrying will not help"),
                "the error must say waiting cannot fix it: \(message)"
            )
        }
        XCTAssertThrowsError(try BrokerEngine.decideOverride(
            role: "planning", caller: nil, overrideCandidate: "native/claude-opus-5", policy: policy,
            oracle: nil, cooldowns: [:], now: BrokerFixture.now, t3: [:]
        )) { error in
            guard case BrokerError.configError(let message) = error else {
                return XCTFail("expected configError, got \(error)")
            }
            XCTAssertTrue(message.contains("retrying will not help"), message)
        }
    }

    func test_t3RouteRejectionsSayHowTheyResolve() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": [
                "t3:missing/test", "t3:unprobed/test", "t3:failed/test", "t3:probing/test", "t3:cached/test", "t3:up/test",
            ]],
            callers: ["codex": BrokerCallerPolicy(routes: [.t3])],
            t3Instances: [T3InstanceConfig(id: "unprobed", name: "Unprobed", detectedModels: ["test"])]
        )
        let live: [String: T3Liveness] = [
            "failed": T3Liveness(reachable: false, why: "no server-runtime.json"),
            "probing": T3Liveness(reachable: false, why: BrokerEngine.notProbedWhy),
            "cached": T3Liveness(reachable: false, why: "invalid t3 origin"),
            "up": T3Liveness(reachable: true, why: "http 200"),
        ]
        let decision = try BrokerEngine.decide(
            role: "planning", caller: "codex", policy: policy, oracle: nil,
            cooldowns: [:], now: BrokerFixture.now, t3: live
        )
        XCTAssertEqual(decision.model, "t3:up/test")
        let expected: [(String, BrokerCandidateResolution?)] = [
            // An unconfigured instance never gets an entry here; a configured one
            // only lacks it until its first probe lands.
            ("t3:missing/test", .configuration),
            ("t3:unprobed/test", nil),
            ("t3:failed/test", .operatorAction),
            ("t3:probing/test", nil),
            ("t3:cached/test", nil),
        ]
        for (id, resolution) in expected {
            let row = try tried(decision, id)
            XCTAssertFalse(row.available, id)
            XCTAssertEqual(row.resolution, resolution, id)
        }
        XCTAssertTrue(try tried(decision, "t3:missing/test").why.hasPrefix("t3 signal absent for instance"))
        XCTAssertTrue(try tried(decision, "t3:failed/test").why.hasPrefix("t3 unreachable:"))

        for (id, action) in [
            ("t3:missing/test", "unavailable off the T3 desktop host; omit override_candidate"),
            ("t3:failed/test", "Open T3 Code, then retry."),
        ] {
            let why = try tried(decision, id).why
            XCTAssertThrowsError(try BrokerEngine.decideOverride(
                role: "planning", caller: "codex", overrideCandidate: id, policy: policy, oracle: nil,
                cooldowns: [:], now: BrokerFixture.now, t3: live
            ), id) { error in
                guard case BrokerError.overrideUnavailable(_, let reasons, _) = error else {
                    return XCTFail("expected overrideUnavailable, got \(error)")
                }
                XCTAssertEqual(reasons, [why], id)
                XCTAssertTrue(error.localizedDescription.contains(action), error.localizedDescription)
            }
        }
    }

    func test_overrideAction_forAnAbsentT3SignalIsNotToOpenT3() {
        let absent = "t3 signal absent for instance \"codex\" (route unavailable off the T3 desktop host)"
        let absentError = BrokerError.overrideUnavailable(candidate: "t3/x", reasons: [absent], recoveryAttempted: false)
        let message = absentError.errorDescription ?? ""
        XCTAssertTrue(message.contains("unavailable off the T3 desktop host; omit override_candidate"), message)
        XCTAssertFalse(message.contains("Open T3 Code"), message)

        let mixed = BrokerError.overrideUnavailable(
            candidate: "t3/x", reasons: [absent, "t3 unreachable: connect failed"], recoveryAttempted: false
        )
        XCTAssertTrue(mixed.errorDescription?.contains("Open T3 Code, then retry.") == true)
    }

    // MARK: - Test 2: caller resolution

    func test_absentOrEmptyCaller_resolvesToTheDefaultCaller() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["native/claude-fable-5"]],
            callers: ["claude-code": BrokerCallerPolicy(routes: [.native, .codex, .t3])]
        )

        for caller in [nil, "", "   "] as [String?] {
            let decision = try decide(caller: caller, policy: policy)
            XCTAssertEqual(decision.caller, BrokerPolicy.defaultCaller)
            XCTAssertEqual(decision.model, "native/claude-fable-5")
        }
    }

    func test_unknownCaller_failsLoudInsteadOfGainingEveryRoute() {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["native/claude-fable-5"]],
            callers: [
                "claude-code": BrokerCallerPolicy(routes: [.native, .codex, .t3]),
                "codex": BrokerCallerPolicy(routes: [.t3]),
            ]
        )

        XCTAssertThrowsError(try decide(caller: "codx", policy: policy)) { error in
            guard case BrokerError.unknownCaller(let caller, let known) = error else {
                return XCTFail("expected unknownCaller, got \(error)")
            }
            XCTAssertEqual(caller, "codx")
            XCTAssertEqual(known, ["claude-code", "codex"], "known callers must be sorted")
        }
    }

    func test_unknownCaller_isAcceptedWhenThePolicyHasNoCallersBlock() throws {
        let policy = BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]])

        let decision = try decide(caller: "some-new-harness", policy: policy)

        XCTAssertEqual(decision.caller, "some-new-harness", "the caller echo is verbatim")
        XCTAssertEqual(decision.model, "native/claude-fable-5")
    }

    // MARK: - Test 3: structural caller filters

    func test_routeOutsideTheCallersRoutes_isCallerFilteredNotAQuotaEvent() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["native/claude-fable-5", "t3/claude-fable-5"]],
            callers: ["codex": BrokerCallerPolicy(routes: [.t3])]
        )

        let decision = try decide(
            caller: "codex",
            policy: policy,
            t3: BrokerFixture.reachable("claudeAgent")
        )

        XCTAssertEqual(decision.model, "t3/claude-fable-5")
        let filtered = try tried(decision, "native/claude-fable-5")
        XCTAssertFalse(filtered.available)
        XCTAssertTrue(filtered.callerFiltered, "a structural filter is never a quota event")
        XCTAssertEqual(filtered.resolution, .configuration)
        XCTAssertTrue(filtered.why.contains("native"), "the why must name the route: \(filtered.why)")
    }

    func test_deniedCandidate_isCallerFilteredEvenWhenItsRouteIsAllowed() throws {
        let denied = BrokerFixture.candidates(["t3/gpt-5.6-sol"])
        let policy = BrokerFixture.policy(
            roles: ["execution": ["t3/gpt-5.6-sol", "t3/claude-fable-5"]],
            callers: [
                "codex": BrokerCallerPolicy(routes: [.t3], denyCandidates: denied)
            ]
        )

        let decision = try decide(
            role: "execution",
            caller: "codex",
            policy: policy,
            t3: BrokerFixture.reachable("claudeAgent")
        )

        XCTAssertEqual(decision.model, "t3/claude-fable-5")
        let filtered = try tried(decision, "t3/gpt-5.6-sol")
        XCTAssertTrue(filtered.callerFiltered)
        XCTAssertFalse(filtered.available)
    }

    // MARK: - Test 4: deny_instances is judged on the RESOLVED instance

    func test_denyInstances_isJudgedOnTheResolvedInstance() throws {
        // `t3/gpt-5.6-sol` carries no inline qualifier: it reaches the denied
        // `codex` instance only through instance_by_model. A deny keyed on the
        // candidate string alone would silently reopen here.
        let policy = BrokerFixture.policy(
            roles: ["execution": ["t3/gpt-5.6-sol", "t3/claude-fable-5"]],
            callers: [
                "codex": BrokerCallerPolicy(routes: [.t3], denyInstances: ["codex"])
            ],
            t3: BrokerT3Config(
                instanceByModel: ["gpt-5.6-sol": "codex"],
                defaultInstance: "claudeAgent"
            )
        )

        let decision = try decide(
            role: "execution",
            caller: "codex",
            policy: policy,
            t3: BrokerFixture.reachable("claudeAgent", "codex")
        )

        XCTAssertEqual(decision.model, "t3/claude-fable-5")
        let filtered = try tried(decision, "t3/gpt-5.6-sol")
        XCTAssertTrue(filtered.callerFiltered)
        XCTAssertTrue(
            filtered.why.contains("codex"),
            "the why must name the resolved instance: \(filtered.why)"
        )
    }

    func test_disabledT3ModelsCannotBePickedOverriddenBackedUpOrForced() throws {
        let google = "t3:antigravity/gemini-pro"
        let signal = BrokerFixture.reachable("antigravity", "other")
        for model in ["claude-opus-5-5", "claude-sonnet-5-5"] {
            for route in ["t3:antigravity", "t3", "t3:*", "auto"] {
                let blocked = "\(route)/\(model)"
                var policy = BrokerFixture.policy(
                    roles: ["planning": [blocked, google]],
                    t3: .init(instanceByModel: [model: "antigravity"], defaultInstance: "antigravity")
                )
                policy.reconcileDiscoveredT3Instances([
                    .init(instanceId: "antigravity", driver: "antigravity", installed: true,
                          checkedAt: BrokerFixture.now, modelSlugs: [model, "gemini-pro"])
                ])
                let healthy = try pickWithInstanceModels(policy, t3: signal)
                XCTAssertEqual(healthy.model, google, blocked)
                XCTAssertTrue(healthy.backups.isEmpty, blocked)
                XCTAssertThrowsError(try BrokerEngine.decideOverride(
                    role: "planning", caller: nil, overrideCandidate: blocked,
                    policy: policy, oracle: nil, cooldowns: [:], now: BrokerFixture.now, t3: signal
                )) { error in
                    XCTAssertTrue(error.localizedDescription.contains("disabled on t3 instance"), "\(error)")
                }

                let forced = try pickWithInstanceModels(
                    policy, cooldowns: [google: BrokerFixture.now.addingTimeInterval(60)], t3: signal
                )
                XCTAssertEqual(forced.model, google, blocked)
                XCTAssertEqual(forced.source, .forcedDegraded, blocked)

                policy.t3.instanceByModel = [:]
                policy.t3Instances = []
                policy.roles["planning"] = BrokerFixture.candidates(["t3/\(model)", "t3:other/\(model)"])
                XCTAssertEqual(try pickWithInstanceModels(policy, t3: signal).model, "t3:other/\(model)")
            }
        }
    }

    func test_explicitInstanceModelOverridesReplaceDefaults() throws {
        let candidates = ["t3:antigravity/gemini-pro", "t3:antigravity/claude-opus-5-5"]
        var policy = BrokerFixture.policy(
            roles: ["planning": candidates],
            t3Instances: [.init(id: "antigravity", name: "Antigravity", disabledModels: ["gemini-pro"])]
        )
        let signal = BrokerFixture.reachable("antigravity")
        XCTAssertEqual(try pickWithInstanceModels(policy, t3: signal).model, candidates[1])
        policy.t3Instances[0].disabledModels = []
        XCTAssertEqual(try pickWithInstanceModels(policy, t3: signal).model, candidates[0])
    }

    private func pickWithInstanceModels(
        _ policy: BrokerPolicy, cooldowns: [String: Date] = [:], t3: [String: T3Liveness]
    ) throws -> BrokerDecision {
        try BrokerEngine.decide(
            role: "planning", caller: nil, policy: policy, oracle: nil, cooldowns: cooldowns,
            now: BrokerFixture.now, t3: t3
        )
    }

    // MARK: - Test 5: cooldown key precedence and self-expiry

    func test_cooldownKeyPrecedence_fullIdBeatsInstanceIdBeatsBareRoute() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3/claude-fable-5", "native/claude-opus-5"]]
        )
        let signal = BrokerFixture.reachable("claudeAgent")

        // Bare route only.
        let routeOnly = try decide(
            policy: policy,
            cooldowns: BrokerFixture.cooldowns(["t3": 600]),
            t3: signal
        )
        XCTAssertTrue(try tried(routeOnly, "t3/claude-fable-5").why.contains("key t3)"))
        XCTAssertEqual(try tried(routeOnly, "t3/claude-fable-5").resolution,
                       .retryAt(BrokerFixture.now.addingTimeInterval(600)))

        // Instance-resolved id wins over the bare route.
        let instanceKey = try decide(
            policy: policy,
            cooldowns: BrokerFixture.cooldowns([
                "t3": 600,
                "t3:claudeAgent/claude-fable-5": 900,
            ]),
            t3: signal
        )
        XCTAssertTrue(
            try tried(instanceKey, "t3/claude-fable-5").why
                .contains("key t3:claudeAgent/claude-fable-5"),
            "the instance-resolved key must win over the bare route"
        )
        XCTAssertEqual(try tried(instanceKey, "t3/claude-fable-5").resolution,
                       .retryAt(BrokerFixture.now.addingTimeInterval(900)))

        // The full candidate id wins over both.
        let fullId = try decide(
            policy: policy,
            cooldowns: BrokerFixture.cooldowns([
                "t3": 600,
                "t3:claudeAgent/claude-fable-5": 900,
                "t3/claude-fable-5": 1200,
            ]),
            t3: signal
        )
        XCTAssertTrue(
            try tried(fullId, "t3/claude-fable-5").why.contains("key t3/claude-fable-5"),
            "the full candidate id must win over every derived key"
        )
        XCTAssertEqual(try tried(fullId, "t3/claude-fable-5").resolution,
                       .retryAt(BrokerFixture.now.addingTimeInterval(1200)))
    }

    func test_bareRouteCooldown_coolsEveryT3Lane() throws {
        let policy = BrokerFixture.policy(
            roles: [
                "planning": [
                    "t3:claude_secondary/claude-fable-5",
                    "t3/claude-fable-5",
                    "native/claude-opus-5",
                ]
            ]
        )

        let decision = try decide(
            policy: policy,
            cooldowns: BrokerFixture.cooldowns(["t3": 600]),
            t3: BrokerFixture.reachable("claudeAgent", "claude_secondary")
        )

        XCTAssertEqual(decision.model, "native/claude-opus-5")
        XCTAssertFalse(try tried(decision, "t3:claude_secondary/claude-fable-5").available)
        XCTAssertFalse(try tried(decision, "t3/claude-fable-5").available)
    }

    func test_pastCooldownEntry_selfExpiresWithoutACleanupPass() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3/claude-fable-5", "native/claude-opus-5"]]
        )

        let decision = try decide(
            policy: policy,
            cooldowns: BrokerFixture.cooldowns(["t3/claude-fable-5": -1]),
            t3: BrokerFixture.reachable("claudeAgent")
        )

        XCTAssertEqual(
            decision.model, "t3/claude-fable-5",
            "an availableAt in the past no longer cools"
        )
        XCTAssertNil(try tried(decision, "t3/claude-fable-5").resolution)
    }

    func test_noHeadroomTracesCarryStructuralOperatorAndMatchedCooldownGuidance() throws {
        let candidates = [
            "native/claude-opus-5", "t3/claude-fable-5", "t3:missing/test", "t3:failed/test",
        ]
        let policy = BrokerFixture.policy(
            roles: ["planning": candidates],
            callers: ["codex": BrokerCallerPolicy(routes: [.t3])],
            allowForcedDegraded: ["planning": false]
        )

        do {
            _ = try BrokerEngine.decide(
                role: "planning", caller: "codex", policy: policy, oracle: nil,
                cooldowns: BrokerFixture.cooldowns(["t3/claude-fable-5": 0.25]),
                now: BrokerFixture.now,
                t3: ["failed": T3Liveness(reachable: false, why: "unconfirmed failure")]
            )
            XCTFail("expected noHeadroom")
        } catch let error as BrokerError {
            guard case .noHeadroom(let role, let rows, let oracle) = error else {
                return XCTFail("expected noHeadroom, got \(error)")
            }
            XCTAssertEqual(rows.map(\.candidate), candidates)
            XCTAssertEqual(rows.map(\.resolution), [
                .configuration, .retryAt(BrokerFixture.now.addingTimeInterval(1)), .configuration, .operatorAction,
            ])

            let audit = BrokerAuditBlock(
                timestamp: BrokerFixture.now, role: role, caller: "codex", message: error.localizedDescription,
                candidatesTried: rows, oracle: oracle
            )
            let golden = try XCTUnwrap(GoldenErrorFixture(error))
            let encoder = BrokerDecision.makeEncoder()
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            XCTAssertEqual(try decoder.decode(BrokerAuditBlock.self, from: encoder.encode(audit)).candidatesTried,
                           rows)
            XCTAssertEqual(try decoder.decode(GoldenErrorFixture.self, from: encoder.encode(golden)).trace?.candidatesTried,
                           rows)
        }
    }

    // MARK: - Test 6: cooldown beats the native fail-open gate

    func test_coolingNativeCandidate_isSkippedBeforeTheFailOpenGateAdmitsIt() throws {
        // With no oracle at all the native gate fails OPEN, so only the
        // cooldown can keep this candidate out of the pick.
        let policy = BrokerFixture.policy(
            roles: ["planning": ["native/claude-fable-5", "native/claude-opus-5"]]
        )

        let decision = try decide(
            policy: policy,
            oracle: nil,
            cooldowns: BrokerFixture.cooldowns(["native/claude-fable-5": 600])
        )

        XCTAssertEqual(decision.model, "native/claude-opus-5")
        let skipped = try tried(decision, "native/claude-fable-5")
        XCTAssertFalse(skipped.available)
        XCTAssertFalse(skipped.callerFiltered, "a cooldown is a live gate, not a structural filter")
        XCTAssertTrue(skipped.why.contains("cooldown"), skipped.why)
    }

    // MARK: - Test 7: one model on two instances = two candidates

    func test_sameModelOnTwoT3Instances_areDistinctCandidatesWithIndependentCooldowns() throws {
        let policy = BrokerFixture.policy(
            roles: [
                "planning": [
                    "t3:claude_secondary/claude-fable-5",
                    "t3/claude-fable-5",
                    "native/claude-opus-5",
                ]
            ]
        )
        let signal = BrokerFixture.reachable("claudeAgent", "claude_secondary")

        let secondaryDown = try decide(
            policy: policy,
            cooldowns: BrokerFixture.cooldowns(["t3:claude_secondary/claude-fable-5": 600]),
            t3: signal
        )
        XCTAssertEqual(
            secondaryDown.model, "t3/claude-fable-5",
            "cooling the qualified lane must not cool the default-instance lane"
        )

        let defaultDown = try decide(
            policy: policy,
            cooldowns: BrokerFixture.cooldowns(["t3:claudeAgent/claude-fable-5": 600]),
            t3: signal
        )
        XCTAssertEqual(
            defaultDown.model, "t3:claude_secondary/claude-fable-5",
            "cooling the claudeAgent instance must not cool the secondary lane"
        )
    }

    // MARK: - Availability gates

    /// A chain whose second candidate is an ungated, reachable t3 lane, so the
    /// first candidate's verdict is observable without dragging the decision
    /// into the forced-degraded path.
    private func nativeGateChain(_ model: String) -> BrokerPolicy {
        BrokerFixture.policy(roles: ["planning": ["native/\(model)", "t3/escape-hatch"]])
    }

    private func nativeVerdict(
        model: String,
        oracle: OracleSnapshot?
    ) throws -> BrokerCandidateTried {
        let decision = try decide(
            policy: nativeGateChain(model),
            oracle: oracle,
            t3: BrokerFixture.reachable("claudeAgent")
        )
        return try tried(decision, "native/\(model)")
    }

    // MARK: Test 1: native gate order

    func test_nativeWithFreshOracleBelowEveryThreshold_isAvailableAndNotDegraded() throws {
        let decision = try decide(
            policy: nativeGateChain("claude-fable-5"),
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 10, weekly: 20, sonnet: 5, fable: 30)
            ])
        )

        XCTAssertEqual(decision.model, "native/claude-fable-5")
        XCTAssertEqual(decision.source, .policy)
        XCTAssertFalse(decision.degraded, "a fresh in-budget oracle is not a degraded pick")
        XCTAssertTrue(decision.reason.contains("ok"), decision.reason)
    }

    func test_sonnet55UsesNativeSonnetPool() throws {
        let sonnet55 = try nativeVerdict(
            model: "claude-sonnet-5-5",
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 10, weekly: 20, sonnet: 95)
            ])
        )
        XCTAssertFalse(sonnet55.available)
        XCTAssertTrue(sonnet55.why.contains("sonnet pool 95% >= 90%"), sonnet55.why)
    }

    func test_nativeGateOrder_surfacesWeeklyThenSessionThenSonnetThenFable() throws {
        // Weekly first, even when session is also capped.
        let weekly = try nativeVerdict(
            model: "claude-fable-5",
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 95, weekly: 91)
            ])
        )
        XCTAssertFalse(weekly.available)
        XCTAssertTrue(weekly.why.contains("weekly 91% >= 85%"), weekly.why)

        let session = try nativeVerdict(
            model: "claude-fable-5",
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 95, weekly: 20)
            ])
        )
        XCTAssertFalse(session.available)
        XCTAssertTrue(session.why.contains("session 95% >= 90%"), session.why)

        let sonnet = try nativeVerdict(
            model: "claude-sonnet-5",
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 10, weekly: 20, sonnet: 95)
            ])
        )
        XCTAssertFalse(sonnet.available)
        XCTAssertTrue(sonnet.why.contains("sonnet pool 95% >= 90%"), sonnet.why)

        // Like the fable gate, the sonnet pool matches the family prefix so a
        // future dotted release (e.g. claude-sonnet-5-1) stays capped.
        let dottedSonnet = try nativeVerdict(
            model: "claude-sonnet-5-1",
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 10, weekly: 20, sonnet: 95)
            ])
        )
        XCTAssertFalse(dottedSonnet.available)
        XCTAssertTrue(dottedSonnet.why.contains("sonnet pool 95% >= 90%"), dottedSonnet.why)

        let fable = try nativeVerdict(
            model: "claude-fable-5-1",
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 10, weekly: 20, fable: 95)
            ])
        )
        XCTAssertFalse(fable.available)
        XCTAssertTrue(fable.why.contains("fable pool 95% >= 80%"), fable.why)

        // Pre-upgrade installs keep `claude-fable-5` in their saved policies;
        // the gate matches the family prefix so the legacy id stays capped.
        let legacyFable = try nativeVerdict(
            model: "claude-fable-5",
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 10, weekly: 20, fable: 95)
            ])
        )
        XCTAssertFalse(legacyFable.available)
        XCTAssertTrue(legacyFable.why.contains("fable pool 95% >= 80%"), legacyFable.why)
    }

    func test_perModelPools_gateOnlyTheirOwnModelAndOnlyWhenTheDatumIsPresent() throws {
        // A capped sonnet pool must not gate a fable model, and vice versa.
        let fableUnderCappedSonnet = try nativeVerdict(
            model: "claude-fable-5",
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 10, weekly: 20, sonnet: 99, fable: 5)
            ])
        )
        XCTAssertTrue(fableUnderCappedSonnet.available, fableUnderCappedSonnet.why)

        let sonnetUnderCappedFable = try nativeVerdict(
            model: "claude-sonnet-5",
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 10, weekly: 20, sonnet: 5, fable: 99)
            ])
        )
        XCTAssertTrue(sonnetUnderCappedFable.available, sonnetUnderCappedFable.why)

        // Datum absent: the pool gate cannot fire at all.
        let noDatum = try nativeVerdict(
            model: "claude-sonnet-5",
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 10, weekly: 20, sonnet: nil)
            ])
        )
        XCTAssertTrue(noDatum.available, noDatum.why)
    }

    // MARK: Test 2: native fails OPEN

    func test_nativeFailsOpenOnAbsentStaleOrIncompleteOracle_flaggingDegraded() throws {
        let policy = BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]])

        let cases: [(name: String, oracle: OracleSnapshot?)] = [
            ("absent oracle", nil),
            (
                "stale oracle",
                BrokerFixture.oracle(accounts: [BrokerFixture.account(age: 1500)])
            ),
            (
                "non-fresh row state",
                BrokerFixture.oracle(accounts: [BrokerFixture.account(state: .error)])
            ),
            (
                "missing session datum",
                BrokerFixture.oracle(accounts: [BrokerFixture.account(session: nil)])
            ),
            (
                "missing weekly datum",
                BrokerFixture.oracle(accounts: [BrokerFixture.account(weekly: nil)])
            ),
            (
                "future-dated row",
                BrokerFixture.oracle(accounts: [BrokerFixture.account(age: -1)])
            ),
        ]

        for testCase in cases {
            let decision = try decide(policy: policy, oracle: testCase.oracle)
            XCTAssertEqual(decision.model, "native/claude-fable-5", testCase.name)
            XCTAssertEqual(decision.source, .policy, "\(testCase.name): fail-open is not forced")
            XCTAssertTrue(decision.degraded, "\(testCase.name): a quota-blind pick is degraded")
        }
    }

    func test_nativeOracleSeparatesStalenessFromNonFreshRowState() throws {
        let policy = BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]])
        let cases: [(
            name: String,
            state: BrokerQuotaState,
            age: TimeInterval,
            stale: Bool,
            degraded: Bool,
            reason: String
        )] = [
            ("fresh", .fresh, 535, false, false, "native weekly 20% < 85% ok"),
            ("fresh-aged error", .error, 535, false, true, "oracle row state error"),
            ("stale by age", .fresh, 1_201, true, true, "oracle stale (age 1201s > 1200s)"),
            ("invalid future timestamp", .fresh, -1, true, true, "oracle timestamp missing or invalid"),
        ]

        for testCase in cases {
            let decision = try decide(
                policy: policy,
                oracle: BrokerFixture.oracle(accounts: [
                    BrokerFixture.account(age: testCase.age, state: testCase.state)
                ])
            )

            XCTAssertEqual(decision.oracle.stale, testCase.stale, testCase.name)
            XCTAssertEqual(decision.oracle.ageSeconds, testCase.age >= 0 ? testCase.age : nil, testCase.name)
            XCTAssertEqual(decision.degraded, testCase.degraded, testCase.name)
            XCTAssertTrue(decision.reason.contains(testCase.reason), "\(testCase.name): \(decision.reason)")
        }
    }

    // MARK: Test 3: t3 fails CLOSED

    func test_t3WithoutAReachableSignal_isUnavailableEvenWhenEverythingElseIsCapped() throws {
        // The native fallback keeps the decision resolvable; without it the
        // role would have nothing invocable at all (pinned separately).
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3/claude-fable-5", "native/claude-opus-5"]]
        )
        let cappedOracle = BrokerFixture.oracle(accounts: [
            BrokerFixture.account(session: 99, weekly: 99)
        ])

        // No entry at all for the resolved instance.
        let absent = try decide(policy: policy, oracle: cappedOracle, t3: [:])
        let absentEntry = try tried(absent, "t3/claude-fable-5")
        XCTAssertFalse(absentEntry.available, "no signal means fail closed, never fail open")
        XCTAssertFalse(absentEntry.callerFiltered, "reachability is a live gate, not a structural filter")
        XCTAssertTrue(absent.degraded, "nothing had headroom, so the pick cannot be clean")

        // Present but unreachable — the liveness why must survive into the audit trail.
        let unreachable = try decide(
            policy: policy,
            oracle: cappedOracle,
            t3: ["claudeAgent": T3Liveness(reachable: false, why: "connect failed: refused")]
        )
        let entry = try tried(unreachable, "t3/claude-fable-5")
        XCTAssertFalse(entry.available)
        XCTAssertTrue(entry.why.contains("connect failed: refused"), entry.why)
    }

    // MARK: Test 4: claude-account lane oracle

    func test_mappedQuotaGuidanceUsesOnlyTheBoundAccount() throws {
        let now = BrokerFixture.now
        let id = "t3:secondary/custom-sonnet"
        let policy = BrokerFixture.policy(
            roles: ["planning": [id]],
            t3Instances: [T3InstanceConfig(id: "secondary", name: "Secondary", boundAccountId: "bound")],
            usageLanes: [id: .claudeAccount(accountId: "other", labelContains: nil, isPrimary: nil)]
        )
        let other = BrokerFixture.account(
            id: "other", weekly: 100, sonnet: 100,
            weeklyResetAt: now.addingTimeInterval(800), sonnetResetAt: now.addingTimeInterval(900)
        )
        func evaluate(reset: Date?, age: TimeInterval = 60) -> BrokerEngine.Evaluation? {
            let bound = BrokerFixture.account(
                id: "bound", label: "Bound", isPrimary: false, age: age, weekly: 100, sonnet: 100,
                weeklyResetAt: now.addingTimeInterval(60), sonnetResetAt: reset
            )
            return BrokerEngine.laneVerdict(for: BrokerFixture.candidates([id])[0], policy: policy,
                                            oracle: BrokerFixture.oracle(accounts: [other, bound]), now: now)
        }
        let reset = now.addingTimeInterval(120)
        let blocked = try XCTUnwrap(evaluate(reset: reset))
        XCTAssertFalse(blocked.available)
        XCTAssertEqual(blocked.why, "t3:secondary/custom-sonnet account \"Bound\" weekly 100% >= 85%")
        XCTAssertEqual(blocked.resolution, .retryAt(reset))
        XCTAssertNil(evaluate(reset: nil)?.resolution)
        XCTAssertNil(evaluate(reset: reset, age: 1201))
    }

    func test_reachableT3MappedToAClaudeAccountLane_gatesOnThatAccountsFreshRow() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3:claude_secondary/claude-fable-5", "native/claude-opus-5"]],
            t3Instances: [
                T3InstanceConfig(id: "claude_secondary", name: "Claude (second account)", boundAccountId: "acct-secondary")
            ],
            usageLanes: [
                "t3:claude_secondary/claude-fable-5": .claudeAccount(
                    accountId: nil, labelContains: nil, isPrimary: nil
                )
            ]
        )
        let signal = BrokerFixture.reachable("claude_secondary")

        func laneVerdict(
            session: Double?, weekly: Double?, fable: Double?
        ) throws -> BrokerCandidateTried {
            let decision = try decide(
                policy: policy,
                oracle: BrokerFixture.oracle(accounts: [
                    BrokerFixture.account(),
                    BrokerFixture.account(
                        id: "acct-secondary", label: "Second account", isPrimary: false,
                        session: session, weekly: weekly, fable: fable
                    ),
                ]),
                t3: signal
            )
            return try tried(decision, "t3:claude_secondary/claude-fable-5")
        }

        let ok = try laneVerdict(session: 10, weekly: 20, fable: 30)
        XCTAssertTrue(ok.available, ok.why)

        let cappedWeekly = try laneVerdict(session: 10, weekly: 90, fable: 30)
        XCTAssertFalse(cappedWeekly.available)
        XCTAssertTrue(cappedWeekly.why.contains("weekly 90% >= 85%"), cappedWeekly.why)

        let cappedSession = try laneVerdict(session: 95, weekly: 20, fable: 30)
        XCTAssertFalse(cappedSession.available)
        XCTAssertTrue(cappedSession.why.contains("session 95% >= 90%"), cappedSession.why)

        // The fable pool gates because the MODEL NAME contains "fable".
        let cappedFable = try laneVerdict(session: 10, weekly: 20, fable: 95)
        XCTAssertFalse(cappedFable.available)
        XCTAssertTrue(cappedFable.why.contains("fable pool 95% >= 80%"), cappedFable.why)
    }

    func test_claudeAccountLaneWithNoFreshRow_isAvailableButDegraded() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3:claude_secondary/claude-fable-5"]],
            t3Instances: [
                T3InstanceConfig(id: "claude_secondary", name: "Claude (second account)", boundAccountId: "acct-secondary")
            ],
            usageLanes: [
                "t3:claude_secondary/claude-fable-5": .claudeAccount(
                    accountId: nil, labelContains: nil, isPrimary: nil
                )
            ]
        )

        let decision = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(),
                BrokerFixture.account(
                    id: "acct-secondary", label: "Second account", isPrimary: false, state: .stale
                ),
            ]),
            t3: BrokerFixture.reachable("claude_secondary")
        )

        XCTAssertEqual(decision.model, "t3:claude_secondary/claude-fable-5")
        XCTAssertEqual(decision.source, .policy)
        XCTAssertTrue(decision.degraded, "a mapped claude lane with no fresh row fails OPEN")
    }

    func test_claudeAccountLaneWithMissingSharedMetric_isAvailableButDegraded() throws {
        let candidate = "t3:claude_secondary/claude-fable-5"
        let policy = BrokerFixture.policy(
            roles: ["planning": [candidate]],
            t3Instances: [
                T3InstanceConfig(id: "claude_secondary", name: "Claude (second account)", boundAccountId: "acct-secondary")
            ],
            usageLanes: [
                candidate: .claudeAccount(accountId: nil, labelContains: nil, isPrimary: nil)
            ]
        )

        for account in [
            BrokerFixture.account(id: "acct-secondary", isPrimary: false, session: nil),
            BrokerFixture.account(id: "acct-secondary", isPrimary: false, weekly: nil),
        ] {
            let decision = try decide(
                policy: policy,
                oracle: BrokerFixture.oracle(accounts: [account]),
                t3: BrokerFixture.reachable("claude_secondary")
            )
            let evaluation = try tried(decision, candidate)
            XCTAssertTrue(evaluation.available)
            XCTAssertTrue(evaluation.why.contains("session/weekly utilization missing"), evaluation.why)
            XCTAssertTrue(decision.degraded)
        }
    }

    func test_ambiguousClaudeLabelLaneDoesNotDependOnAccountOrder() throws {
        let candidate = "t3/claude-fable-5"
        let policy = BrokerFixture.policy(
            roles: ["planning": [candidate]],
            usageLanes: [
                candidate: .claudeAccount(accountId: nil, labelContains: "team", isPrimary: nil)
            ]
        )
        let accounts = [
            BrokerFixture.account(id: "capped", label: "Team Capped", weekly: 99),
            BrokerFixture.account(id: "available", label: "Team Available", weekly: 10),
        ]

        for orderedAccounts in [accounts, Array(accounts.reversed())] {
            let decision = try decide(
                policy: policy,
                oracle: BrokerFixture.oracle(accounts: orderedAccounts),
                t3: BrokerFixture.reachable("claudeAgent")
            )
            XCTAssertEqual(decision.source, .policy)
            XCTAssertTrue(decision.degraded)
            XCTAssertTrue(decision.reason.contains("no fresh data"), decision.reason)
        }
    }

    func test_staleProviderDataDoesNotGateNonNativeLanes() throws {
        let claudeCandidate = "t3:claude_secondary/claude-fable-5"
        let claudePolicy = BrokerFixture.policy(
            roles: ["planning": [claudeCandidate]],
            t3Instances: [
                T3InstanceConfig(id: "claude_secondary", name: "Claude (second account)", boundAccountId: "acct-secondary")
            ],
            usageLanes: [
                claudeCandidate: .claudeAccount(accountId: nil, labelContains: nil, isPrimary: nil)
            ]
        )
        for (index, oracle) in [
            BrokerFixture.oracle(accounts: [
                BrokerFixture.account(
                    id: "acct-secondary", label: "Second account", isPrimary: false,
                    age: -1, weekly: 99, fable: 99
                )
            ]),
            BrokerFixture.oracle(accounts: [
                BrokerFixture.account(
                    id: "acct-secondary", label: "Second account", isPrimary: false,
                    age: 1_201, weekly: 99, fable: 99
                )
            ]),
        ].enumerated() {
            let decision = try decide(
                policy: claudePolicy,
                oracle: oracle,
                t3: BrokerFixture.reachable("claude_secondary")
            )
            XCTAssertEqual(decision.model, claudeCandidate)
            XCTAssertTrue(decision.degraded)
            XCTAssertEqual(try tried(decision, claudeCandidate).resolution, index == 0 ? nil : .refresh)
        }

        let codexCandidate = "codex/gpt-5.6-sol"
        let codexDecision = try decide(
            role: "execution",
            policy: BrokerFixture.policy(
                roles: ["execution": [codexCandidate]],
                usageLanes: [codexCandidate: .chatGPT(labelContains: "codex weekly")]
            ),
            oracle: BrokerFixture.oracle(
                generatedAt: BrokerFixture.now,
                chatGPTRows: [OracleSnapshot.ChatGPTRow(label: "Codex Weekly", usedPercent: 99)],
                chatGPTLastUpdated: BrokerFixture.now.addingTimeInterval(-1_201)
            )
        )
        XCTAssertEqual(codexDecision.model, codexCandidate)
        XCTAssertFalse(try tried(codexDecision, codexCandidate).why.contains("99%"))
        XCTAssertEqual(try tried(codexDecision, codexCandidate).resolution, .refresh)
    }

    // MARK: Test 5: chatgpt lane oracle

    func test_chatGPTLane_gatesOnTheWorstMatchingRow() throws {
        let policy = BrokerFixture.policy(
            roles: ["execution": ["codex/gpt-5.6-sol", "native/claude-sonnet-5"]],
            usageLanes: ["codex/gpt-5.6-sol": .chatGPT(labelContains: "codex weekly")]
        )

        func verdict(_ rows: [OracleSnapshot.ChatGPTRow], state: BrokerQuotaState = .fresh) throws
            -> BrokerCandidateTried
        {
            let decision = try decide(
                role: "execution",
                policy: policy,
                oracle: BrokerFixture.oracle(chatGPTState: state, chatGPTRows: rows)
            )
            return try tried(decision, "codex/gpt-5.6-sol")
        }

        let worstCapped = try verdict([
            OracleSnapshot.ChatGPTRow(label: "Codex Weekly", usedPercent: 40),
            OracleSnapshot.ChatGPTRow(label: "codex weekly tasks", usedPercent: 96),
        ])
        XCTAssertFalse(worstCapped.available, "if any shared window is capped, the lane is capped")
        XCTAssertTrue(worstCapped.why.contains("96% >= 90%"), worstCapped.why)

        let underLimit = try verdict([
            OracleSnapshot.ChatGPTRow(label: "Codex Weekly", usedPercent: 40)
        ])
        XCTAssertTrue(underLimit.available, underLimit.why)

        let errored = try verdict([
            OracleSnapshot.ChatGPTRow(label: "Codex Weekly", usedPercent: 99)
        ], state: .error)
        XCTAssertTrue(errored.available, "an error state must never route from last-good rows")

        // Rows that do not match the label are ignored entirely.
        let unmatched = try verdict([
            OracleSnapshot.ChatGPTRow(label: "GPT-5 weekly", usedPercent: 99)
        ])
        XCTAssertTrue(unmatched.available, unmatched.why)
    }

    func test_chatGPTLaneWithNoData_isAvailableButDegraded() throws {
        let policy = BrokerFixture.policy(
            roles: ["execution": ["codex/gpt-5.6-sol"]],
            usageLanes: ["codex/gpt-5.6-sol": .chatGPT(labelContains: "codex weekly")]
        )

        let decision = try decide(
            role: "execution",
            policy: policy,
            oracle: BrokerFixture.oracle(chatGPTState: .stale, chatGPTRows: [])
        )

        XCTAssertEqual(
            decision.model, "codex/gpt-5.6-sol",
            "a lane with no data still stays available: absent quota never blocks"
        )
        XCTAssertTrue(
            decision.degraded,
            "but it is flagged, like every other quota-blind pick. This test "
                + "previously asserted the opposite as a deliberate asymmetry; "
                + "an unflagged fail-open reports a blind pick as a verified one."
        )
    }

    /// Regression for pinemeter-private#126/#127: a Codex weekly reading
    /// taken from the wrong ChatGPT workspace (the server's ambient/default
    /// one, not the workspace Codex CLI actually uses) could read 100% while
    /// Codex's own workspace was really at 60% -- gating a lane away that
    /// was genuinely available. Once `ChatGPTUsageService` resolves and
    /// sends the Codex-workspace `chatgpt-account-id` header, the single
    /// "Codex weekly" row the broker sees reflects that workspace's real
    /// reading, so the lane stays available.
    ///
    /// This test only pins the gate's own behavior at the oracle-row level
    /// (given a correct 60% reading, the lane is available) -- it does not
    /// exercise `ChatGPTUsageService`, `CodexCLIWorkspaceResolver`, or
    /// `AppModel`'s precedence logic that produces that 60% reading in the
    /// first place. Those are covered separately: the header actually
    /// reaching the wire in `ChatGPTUsageServiceTests`
    /// (`test_httpClient_setsChatgptAccountIdHeaderOnTheWireWhenProvided`,
    /// `test_fetchUsageAndIdentity_sendsChatgptAccountIdHeaderOnlyOnWhamUsageRequest`),
    /// and the override/auth.json/primary-only/no-header precedence chain in
    /// `ChatGPTAppModelTests`' `test_refreshChatGPTUsage_*` and
    /// `test_refreshAdditionalChatGPTAccounts_*` cases.
    func test_chatGPTLane_availableWhenCodexWorkspaceReadingIsUnderThreshold() throws {
        let policy = BrokerFixture.policy(
            roles: ["execution": ["codex/gpt-5.6-sol"]],
            usageLanes: ["codex/gpt-5.6-sol": .chatGPT(labelContains: "codex weekly")]
        )

        let decision = try decide(
            role: "execution",
            policy: policy,
            oracle: BrokerFixture.oracle(chatGPTRows: [
                // The Codex workspace's own reading (60%, as sent via the
                // resolved chatgpt-account-id header) -- not the ambient
                // default workspace's unrelated, higher reading, which the
                // fix never lets leak into this single row.
                OracleSnapshot.ChatGPTRow(label: "Codex weekly", usedPercent: 60),
            ])
        )

        XCTAssertEqual(decision.model, "codex/gpt-5.6-sol")
        let verdict = try tried(decision, "codex/gpt-5.6-sol")
        XCTAssertTrue(verdict.available, verdict.why)
        XCTAssertTrue(verdict.why.contains("60%"), verdict.why)
    }

    // MARK: Test 6 & 7: codex and unmapped candidates

    func test_codexWithNoLaneVerdict_isAvailable() throws {
        let policy = BrokerFixture.policy(roles: ["execution": ["codex/gpt-5.6-sol"]])

        let decision = try decide(role: "execution", policy: policy, oracle: BrokerFixture.oracle())

        XCTAssertEqual(decision.model, "codex/gpt-5.6-sol")
        XCTAssertEqual(decision.source, .policy)
        XCTAssertFalse(decision.degraded)
    }

    func test_unmappedCandidate_fallsThroughWithNoVerdict() throws {
        // No usage_lanes entry at all: lane matching is a pure tightening, so
        // its absence must never block what cooldowns would allow.
        let policy = BrokerFixture.policy(roles: ["execution": ["t3/gpt-5.6-sol"]])

        let available = try decide(
            role: "execution",
            policy: policy,
            oracle: BrokerFixture.oracle(
                chatGPTState: .fresh,
                chatGPTRows: [OracleSnapshot.ChatGPTRow(label: "Codex weekly", usedPercent: 99)]
            ),
            t3: BrokerFixture.reachable("claudeAgent")
        )
        XCTAssertEqual(available.model, "t3/gpt-5.6-sol")
        XCTAssertFalse(available.degraded)

        let cooled = try decide(
            role: "execution",
            policy: policy,
            cooldowns: BrokerFixture.cooldowns(["t3/gpt-5.6-sol": 600]),
            t3: BrokerFixture.reachable("claudeAgent")
        )
        XCTAssertFalse(try tried(cooled, "t3/gpt-5.6-sol").available)
    }

    // MARK: - Pitfall 3: degraded has two distinct sources

    func test_degradedMatrix_separatesFailOpenFromForcedDegraded() throws {
        struct Row {
            let name: String
            let role: String
            let policy: BrokerPolicy
            let oracle: OracleSnapshot?
            let t3: [String: T3Liveness]
            let model: String
            let source: BrokerDecisionSource
            let degraded: Bool
        }

        let nativeThenT3 = BrokerFixture.policy(
            roles: ["planning": ["native/claude-fable-5", "t3:claude_secondary/claude-fable-5"]],
            t3Instances: [
                T3InstanceConfig(id: "claude_secondary", name: "Claude (second account)", boundAccountId: "acct-secondary")
            ],
            usageLanes: [
                "t3:claude_secondary/claude-fable-5": .claudeAccount(
                    accountId: nil, labelContains: nil, isPrimary: nil
                )
            ]
        )
        let cappedPrimary = BrokerFixture.account(session: 10, weekly: 99)
        let staleSecondary = BrokerFixture.account(
            id: "acct-secondary", label: "Second account", isPrimary: false, state: .stale
        )

        let rows: [Row] = [
            Row(
                name: "fresh oracle in budget",
                role: "planning",
                policy: nativeThenT3,
                oracle: BrokerFixture.oracle(accounts: [BrokerFixture.account()]),
                t3: [:],
                model: "native/claude-fable-5",
                source: .policy,
                degraded: false
            ),
            Row(
                name: "stale oracle fails open",
                role: "planning",
                policy: nativeThenT3,
                oracle: BrokerFixture.oracle(accounts: [BrokerFixture.account(age: 5000)]),
                t3: [:],
                model: "native/claude-fable-5",
                source: .policy,
                degraded: true
            ),
            Row(
                name: "missing oracle fails open",
                role: "planning",
                policy: nativeThenT3,
                oracle: nil,
                t3: [:],
                model: "native/claude-fable-5",
                source: .policy,
                degraded: true
            ),
            Row(
                name: "lane-mapped t3 without a fresh row fails open",
                role: "planning",
                policy: nativeThenT3,
                oracle: BrokerFixture.oracle(accounts: [cappedPrimary, staleSecondary]),
                t3: BrokerFixture.reachable("claude_secondary"),
                model: "t3:claude_secondary/claude-fable-5",
                source: .policy,
                degraded: true
            ),
            Row(
                name: "everything capped forces the top invocable candidate",
                role: "planning",
                policy: nativeThenT3,
                oracle: BrokerFixture.oracle(accounts: [cappedPrimary, staleSecondary]),
                t3: [:],
                model: "native/claude-fable-5",
                source: .forcedDegraded,
                degraded: true
            ),
        ]

        for row in rows {
            let decision = try decide(
                role: row.role,
                policy: row.policy,
                oracle: row.oracle,
                t3: row.t3
            )
            XCTAssertEqual(decision.model, row.model, row.name)
            XCTAssertEqual(decision.source, row.source, row.name)
            XCTAssertEqual(decision.degraded, row.degraded, row.name)
        }
    }

    func test_everyDecisionCarriesAPopulatedOracleBlock() throws {
        let policy = BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]])

        let populated = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(age: 120, session: 12.5, weekly: 61.5, sonnet: 3, fable: 7.25)
            ])
        )
        XCTAssertTrue(populated.oracle.present)
        XCTAssertFalse(populated.oracle.stale)
        XCTAssertEqual(populated.oracle.ageSeconds, 120)
        XCTAssertEqual(populated.oracle.session, 12.5)
        XCTAssertEqual(populated.oracle.weekly, 61.5)
        XCTAssertEqual(populated.oracle.sonnet, 3)
        XCTAssertEqual(populated.oracle.fable, 7.25)

        let absent = try decide(policy: policy, oracle: nil)
        XCTAssertEqual(absent.oracle, .absent)
    }

    // MARK: - Forced-degraded

    /// An oracle that caps every routed quota pool, so nothing has headroom.
    private var cappedOracle: OracleSnapshot {
        BrokerFixture.oracle(
            accounts: [BrokerFixture.account(session: 99, weekly: 99)],
            chatGPTRows: [.init(label: "Codex weekly", usedPercent: 99)],
            chatGPTConfigured: true
        )
    }

    func test_whenNothingHasHeadroom_theTopRankedInvocableCandidateIsForced() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["native/claude-fable-5", "native/claude-opus-5"]]
        )

        let decision = try decide(policy: policy, oracle: cappedOracle)

        XCTAssertEqual(decision.model, "native/claude-fable-5", "the forced pick is rank-ordered")
        XCTAssertEqual(decision.source, .forcedDegraded)
        XCTAssertTrue(decision.degraded)
        XCTAssertTrue(decision.candidatesTried.allSatisfy { !$0.available })
    }

    func test_codexCaller_usesReachableT3WhenWeeklyPaceIsAhead() throws {
        let candidates = ["t3/gpt-5.6-sol", "codex/gpt-5.6-sol"]
        let policy = BrokerFixture.policy(
            roles: ["execution": candidates],
            callers: ["codex": BrokerCallerPolicy(routes: [.codex, .t3])],
            t3: BrokerT3Config(instanceByModel: ["gpt-5.6-sol": "codex"], defaultInstance: "claudeAgent"),
            usageLanes: Dictionary(uniqueKeysWithValues: candidates.map {
                ($0, BrokerUsageLane.chatGPT(labelContains: "codex weekly"))
            })
        )
        let healthy = try decide(
            role: "execution",
            caller: "codex",
            policy: policy,
            oracle: BrokerFixture.oracle(chatGPTRows: [
                .init(label: "Codex weekly", usedPercent: 10),
            ]),
            t3: BrokerFixture.reachable("codex")
        )
        XCTAssertEqual(healthy.model, "t3/gpt-5.6-sol")

        let decision = try decide(
            role: "execution",
            caller: "codex",
            policy: policy,
            oracle: BrokerFixture.oracle(chatGPTRows: [
                .init(
                    label: "Codex weekly",
                    usedPercent: 31,
                    resetAt: BrokerFixture.now.addingTimeInterval(5.25 * 24 * 60 * 60),
                    windowRole: .chatGPTWeekly
                ),
            ]),
            t3: BrokerFixture.reachable("codex")
        )

        XCTAssertEqual(decision.source, .policy)
        XCTAssertEqual(decision.model, "t3/gpt-5.6-sol")
        XCTAssertEqual(decision.invocation, .t3Dispatch(model: "gpt-5.6-sol", instanceId: "codex"))
        XCTAssertTrue(decision.candidatesTried.allSatisfy(\.available))
        XCTAssertTrue(decision.candidatesTried.allSatisfy { !$0.why.contains("pacing") })
    }

    func test_forcedDegraded_neverForcesAnUninvocableCandidate() throws {
        // An unreachable t3 lane outranks the native fallback, but forcing it
        // would hand back a pick the caller cannot execute.
        let unreachableTop = BrokerFixture.policy(
            roles: ["planning": ["t3/claude-fable-5", "native/claude-opus-5"]]
        )
        let forcedPastT3 = try decide(policy: unreachableTop, oracle: cappedOracle, t3: [:])
        XCTAssertEqual(forcedPastT3.model, "native/claude-opus-5", "fail-closed holds in the fallback")
        XCTAssertEqual(forcedPastT3.source, .forcedDegraded)

        // Same for a structurally filtered candidate.
        let filteredTop = BrokerFixture.policy(
            roles: ["planning": ["native/claude-fable-5", "t3/claude-fable-5"]],
            callers: ["codex": BrokerCallerPolicy(routes: [.t3])]
        )
        let forcedPastFilter = try decide(
            caller: "codex",
            policy: filteredTop,
            oracle: cappedOracle,
            cooldowns: BrokerFixture.cooldowns(["t3/claude-fable-5": 600]),
            t3: BrokerFixture.reachable("claudeAgent")
        )
        XCTAssertEqual(forcedPastFilter.model, "t3/claude-fable-5")

        // Nothing survives at all: fail loud rather than return an unactionable pick.
        let nothingInvocable = BrokerFixture.policy(
            roles: ["planning": ["native/claude-fable-5", "t3/claude-fable-5"]],
            callers: ["codex": BrokerCallerPolicy(routes: [.t3])]
        )
        XCTAssertThrowsError(
            try decide(caller: "codex", policy: nothingInvocable, oracle: cappedOracle, t3: [:])
        ) { error in
            guard case BrokerError.configError(let message) = error else {
                return XCTFail("expected configError, got \(error)")
            }
            XCTAssertTrue(message.contains("codex"), "the error must name the caller: \(message)")
            XCTAssertTrue(message.contains("invocable"), message)
        }
    }

    func test_roleWithForcedDegradedDisabled_surfacesTheNoHeadroomErrorInstead() {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["native/claude-fable-5", "native/claude-opus-5"]],
            allowForcedDegraded: ["planning": false]
        )

        XCTAssertThrowsError(try decide(policy: policy, oracle: cappedOracle)) { error in
            guard case BrokerError.noHeadroom(let role, let tried, let oracle) = error else {
                return XCTFail("expected noHeadroom, got \(error)")
            }
            XCTAssertEqual(role, "planning")
            // The dead end is diagnosable from the error alone: every
            // rejection reason and the snapshot they were computed from.
            XCTAssertEqual(
                tried.map(\.candidate), ["native/claude-fable-5", "native/claude-opus-5"]
            )
            XCTAssertTrue(tried.allSatisfy { !$0.available && !$0.why.isEmpty })
            XCTAssertEqual(oracle.session, 99)

            // The wire text is unchanged from the `configError` this case was
            // split out of — agents match on it.
            XCTAssertEqual(
                (error as? BrokerError)?.errorDescription,
                "Broker policy error: role \'planning\' has no candidate with headroom "
                    + "and forced-degraded is disabled for it"
            )
        }
    }

    /// The incident this case exists for: Max Quality dead-ended every capped
    /// `review` pick. It now returns a decision the harness can put in front of
    /// the user instead.
    func test_maxQualityReview_withEveryPoolCapped_returnsADegradedPickRatherThanThrowing() throws {
        var policy = GoldenFrozenTables.bundledDefault
        policy.apply(BrokerAgentProfile.maxQuality.rules)
        policy.scoring = try GoldenFrozenTables.scoring(presetName: "Max Quality")

        let decision = try decide(role: "review", policy: policy, oracle: cappedOracle)

        XCTAssertTrue(decision.degraded)
        XCTAssertEqual(decision.source, .forcedDegraded)
        XCTAssertFalse(
            (decision.degradedReason ?? "").isEmpty,
            "a degraded pick must say why, so the confirmation prompt can quote it"
        )
        XCTAssertTrue(decision.candidatesTried.allSatisfy { !$0.available })
    }

    func test_maxQualityPlanning_withEveryPoolCapped_stillThrowsTheNoHeadroomError() {
        var policy = GoldenFrozenTables.bundledDefault
        policy.apply(BrokerAgentProfile.maxQuality.rules)
        policy.scoring = try! GoldenFrozenTables.scoring(presetName: "Max Quality")

        XCTAssertThrowsError(try decide(role: "planning", policy: policy, oracle: cappedOracle)) { error in
            guard case BrokerError.noHeadroom(let role, _, _) = error else {
                return XCTFail("expected noHeadroom, got \(error)")
            }
            XCTAssertEqual(role, "planning")
            XCTAssertEqual(
                (error as? BrokerError)?.errorDescription,
                "Broker policy error: role \'planning\' has no candidate with headroom "
                    + "and forced-degraded is disabled for it"
            )
        }
    }

    func test_shippedMaxQualityDesignAndResearchUseCodexWhenClaudeIsCapped() throws {
        let manifest = try GoldenFrozenTables.manifest()
        let preset = try XCTUnwrap(
            manifest.presets.first { $0.id == BrokerAgentProfile.maxQualityID }
        )
        var policy = GoldenFrozenTables.bundledDefault
        policy.apply(preset.rules)
        let oracle = BrokerFixture.oracle(
            accounts: [BrokerFixture.account(session: 97, weekly: 95, sonnet: 97, fable: 97)],
            chatGPTRows: [.init(label: "Codex weekly", usedPercent: 10)],
            chatGPTConfigured: true
        )

        for role in ["design", "research"] {
            let decision = try decide(
                role: role,
                caller: BrokerPolicy.defaultCaller,
                policy: policy,
                oracle: oracle
            )

            XCTAssertEqual(decision.model, "codex/gpt-6.1-sol", role)
            XCTAssertEqual(decision.source, .policy, role)
            XCTAssertFalse(decision.degraded, role)
        }
    }

    func test_architectureAlias_usesPlanningForcedDegradedSetting() {
        var policy = GoldenFrozenTables.bundledDefault
        policy.apply(BrokerAgentProfile.maxQuality.rules)
        policy.scoring = try! GoldenFrozenTables.scoring(presetName: "Max Quality")

        XCTAssertThrowsError(
            try decide(role: "architecture", policy: policy, oracle: cappedOracle)
        ) { error in
            guard case BrokerError.noHeadroom = error else {
                return XCTFail("expected noHeadroom, got \(error)")
            }
            let message = (error as? BrokerError)?.errorDescription ?? ""
            XCTAssertTrue(message.contains("forced-degraded"), message)
        }
    }

    // MARK: - Reason construction

    func test_forcedReason_distinguishesNoHeadroomFromNoReachableHeadroom() throws {
        let plain = BrokerFixture.policy(
            roles: ["planning": ["native/claude-fable-5", "native/claude-opus-5"]]
        )
        let plainReason = try decide(policy: plain, oracle: cappedOracle).reason
        XCTAssertTrue(plainReason.contains("no candidate had headroom"), plainReason)
        XCTAssertTrue(plainReason.contains("native/claude-fable-5"), plainReason)
        XCTAssertTrue(plainReason.contains("(degraded)"), plainReason)

        let filtered = BrokerFixture.policy(
            roles: ["planning": ["t3/claude-fable-5", "native/claude-fable-5"]],
            callers: ["restricted": BrokerCallerPolicy(routes: [.native])]
        )
        let filteredReason = try decide(
            caller: "restricted", policy: filtered, oracle: cappedOracle
        ).reason
        XCTAssertTrue(
            filteredReason.contains("no reachable candidate had headroom"),
            "a structurally filtered entry changes which claim the reason can make: \(filteredReason)"
        )
    }

    func test_nativeFailOpenPick_marksItsReasonDegraded() throws {
        let policy = BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]])

        let decision = try decide(policy: policy, oracle: nil)

        XCTAssertTrue(decision.degraded)
        XCTAssertTrue(decision.reason.hasSuffix("(degraded)"), decision.reason)
    }

    func test_nonNativeFailOpenReasonReportsWinningLaneInsteadOfCallerFilter() throws {
        let candidate = "t3:claude_secondary/claude-opus-5"
        let policy = BrokerFixture.policy(
            roles: ["heavy": ["native/claude-opus-5", candidate]],
            callers: ["codex": BrokerCallerPolicy(routes: [.t3])],
            t3Instances: [
                T3InstanceConfig(id: "claude_secondary", name: "Claude", boundAccountId: "secondary")
            ],
            usageLanes: [
                candidate: .claudeAccount(accountId: nil, labelContains: nil, isPrimary: nil)
            ]
        )

        let decision = try decide(
            role: "heavy",
            caller: "codex",
            policy: policy,
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(),
                BrokerFixture.account(id: "secondary", isPrimary: false, state: .stale),
            ]),
            t3: BrokerFixture.reachable("claude_secondary")
        )

        XCTAssertTrue(decision.degraded)
        XCTAssertTrue(decision.reason.contains("lane oracle has no fresh data"), decision.reason)
        XCTAssertFalse(decision.reason.contains("not invocable by caller"), decision.reason)
    }

    func test_nonNativeReason_prefersTheQuotaSkipOverTheCallerFilterSkip() throws {
        let policy = BrokerFixture.policy(
            roles: [
                "planning": [
                    "codex/gpt-5.6-sol",
                    "native/claude-fable-5",
                    "t3/claude-fable-5",
                ]
            ],
            callers: ["restricted": BrokerCallerPolicy(routes: [.native, .t3])]
        )

        let decision = try decide(
            caller: "restricted",
            policy: policy,
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 10, weekly: 20, fable: 95)
            ]),
            t3: BrokerFixture.reachable("claudeAgent")
        )

        XCTAssertEqual(decision.model, "t3/claude-fable-5")
        XCTAssertTrue(
            decision.reason.contains("fable pool"),
            "the structural filter must not mask the real quota event: \(decision.reason)"
        )
        XCTAssertTrue(decision.reason.contains("routing to t3"), decision.reason)
    }

    // MARK: - Aliases and invocations

    func test_agentModelAliasesApplyToNativePicksOnly() throws {
        let aliases = [
            "claude-fable-5": "fable",
            "claude-opus-5": "opus",
            "claude-sonnet-5": "sonnet",
            "claude-haiku-4-5-20251001": "haiku",
        ]
        // Sorted, not raw dictionary order: Swift dictionary iteration is
        // hash-seeded per process, and each pass records a golden fixture
        // whose name carries a per-test call counter. Unsorted iteration
        // shuffles which case gets which number, so the corpus would churn
        // between exports without any behaviour change.
        for (model, alias) in aliases.sorted(by: { $0.key < $1.key }) {
            let policy = BrokerFixture.policy(
                roles: ["planning": ["native/\(model)"]],
                agentModelAliases: aliases
            )
            let decision = try decide(policy: policy, oracle: BrokerFixture.oracle())
            XCTAssertEqual(decision.agentModel, alias)
            XCTAssertEqual(decision.invocation, .agent(model: alias))
        }

        let t3Policy = BrokerFixture.policy(
            roles: ["planning": ["t3:claude_secondary/claude-fable-5"]],
            agentModelAliases: aliases
        )
        let t3Decision = try decide(
            policy: t3Policy,
            oracle: BrokerFixture.oracle(),
            t3: BrokerFixture.reachable("claude_secondary")
        )
        XCTAssertNil(t3Decision.agentModel, "only native picks carry an agent alias")
        XCTAssertEqual(
            t3Decision.invocation,
            .t3Dispatch(model: "claude-fable-5", instanceId: "claude_secondary")
        )

        let codexPolicy = BrokerFixture.policy(
            roles: ["execution": ["codex/gpt-5.6-sol"]],
            agentModelAliases: aliases
        )
        let codexDecision = try decide(
            role: "execution", policy: codexPolicy, oracle: BrokerFixture.oracle()
        )
        XCTAssertNil(codexDecision.agentModel)
        XCTAssertEqual(codexDecision.invocation, .codexExec(model: "gpt-5.6-sol"))

        let nativeChildDecision = try decide(
            role: "execution",
            caller: "codex",
            policy: BrokerFixture.policy(
                roles: ["execution": ["codex/gpt-5.6-sol"]],
                callers: ["codex": BrokerCallerPolicy(routes: [.codex])]
            ),
            oracle: BrokerFixture.oracle()
        )
        XCTAssertEqual(nativeChildDecision.invocation, .agent(model: "gpt-5.6-sol"))
    }

    func test_t3InvocationCarriesTheResolvedInstanceEvenWithoutAnInlineQualifier() throws {
        let policy = BrokerFixture.policy(
            roles: ["execution": ["t3/gpt-5.6-sol"]],
            t3: BrokerT3Config(
                instanceByModel: ["gpt-5.6-sol": "codex"], defaultInstance: "claudeAgent"
            )
        )

        let decision = try decide(
            role: "execution",
            policy: policy,
            oracle: BrokerFixture.oracle(),
            t3: BrokerFixture.reachable("codex")
        )

        XCTAssertEqual(
            decision.invocation, .t3Dispatch(model: "gpt-5.6-sol", instanceId: "codex")
        )
    }

    func test_gpt61Sol_resolvesToCodexWeeklyQuotaLane() throws {
        let policy = BrokerFixture.policy(
            roles: ["execution": ["codex/gpt-6.1-sol"]],
            callers: ["codex": BrokerCallerPolicy(routes: [.codex])],
            models: ["gpt-6.1-sol": BrokerModelSpec(quota: .chatGPT(labelContains: "codex weekly"))]
        )

        func verdict(usedPercent: Double) throws -> BrokerCandidateTried {
            let decision = try decide(
                role: "execution",
                caller: "codex",
                policy: policy,
                oracle: BrokerFixture.oracle(
                    chatGPTRows: [.init(label: "Codex weekly", usedPercent: usedPercent)]
                )
            )
            return try tried(decision, "codex/gpt-6.1-sol")
        }

        let ok = try verdict(usedPercent: 10)
        XCTAssertTrue(ok.available, ok.why)

        let capped = try verdict(usedPercent: 95)
        XCTAssertFalse(capped.available)
        XCTAssertTrue(capped.why.contains("chatgpt \"Codex weekly\" 95% >= 90%"), capped.why)
    }

    func test_gpt61Sol_t3RouteMapsToCodexInstance() throws {
        let policy = BrokerFixture.policy(
            roles: ["execution": ["t3/gpt-6.1-sol"]],
            t3: BrokerT3Config(
                instanceByModel: ["gpt-6.1-sol": "codex"], defaultInstance: "claudeAgent"
            )
        )

        let decision = try decide(
            role: "execution",
            policy: policy,
            oracle: BrokerFixture.oracle(),
            t3: BrokerFixture.reachable("codex")
        )

        XCTAssertEqual(
            decision.invocation, .t3Dispatch(model: "gpt-6.1-sol", instanceId: "codex")
        )
    }

    // MARK: - Bundled policy seed

    func test_bundledSeed_carriesTheDistilledRoleChains() {
        let seed = BrokerPolicy.bundledDefault
        let planningChain = [
            "auto/claude-opus-5-6",
            "auto/gpt-6.3-astra",
            "auto/claude-fable-5-2",
            "auto/gpt-6.2-sol",
            "auto/claude-sonnet-5-6",
        ]

        XCTAssertEqual(seed.roles["planning"]?.map(\.id), planningChain)
        XCTAssertNil(seed.roles["architecture"])
        XCTAssertEqual(seed.roles["design"]?.map(\.id), [
            "auto/claude-opus-5-6",
            "auto/gpt-6.3-astra",
            "auto/gpt-6.2-sol",
            "auto/claude-sonnet-5-6",
        ])
        XCTAssertEqual(seed.roles["research"]?.map(\.id), [
            "auto/claude-opus-5-6",
            "auto/claude-fable-5-2",
            "auto/gpt-6.2-sol",
            "auto/gpt-6.3-astra",
            "auto/claude-sonnet-5-6",
        ])
        // Review leads with Opus 5.6 because it is the highest-volume judgment
        // role. High effort limits quota burn. Astra takes over when Claude runs
        // ahead of pace, and Fable remains ahead of Sonnet.
        XCTAssertEqual(seed.roles["review"]?.map(\.id), planningChain)
        XCTAssertEqual(seed.roles["explore"]?.map(\.id), [
            "auto/gpt-6-luna",
            "auto/claude-sonnet-5-6",
        ])
        // Opus leads coding work. Sol is next, so it takes over when Claude runs ahead of pace.
        XCTAssertEqual(seed.roles["execution"]?.map(\.id), [
            "auto/claude-opus-5-6",
            "auto/gpt-6.2-sol",
            "auto/gpt-6.3-astra",
            "auto/claude-sonnet-5-6",
            "t3:pi/default",
        ])
        XCTAssertEqual(seed.roles["heavy"]?.map(\.id), [
            "auto/claude-opus-5-6",
            "auto/gpt-6.2-sol",
            "auto/gpt-6.3-astra",
            "auto/claude-sonnet-5-6",
        ])
        XCTAssertEqual(seed.roles["standard"]?.map(\.id), [
            "auto/claude-sonnet-5-6",
            "auto/gpt-6.2-sol",
            "auto/gpt-6.3-astra",
            "auto/claude-opus-5-6",
        ])
        XCTAssertEqual(seed.roles["verification"]?.map(\.id), [
            "auto/claude-sonnet-5-6",
            "auto/gpt-6.2-sol",
            "auto/gpt-6.3-astra",
            "auto/claude-opus-5-6",
        ])
        XCTAssertEqual(seed.thresholds, .default)
    }

    func test_bundledSeed_carriesTheResearchBackedEffortMatrix() {
        let seed = BrokerPolicy.bundledDefault

        XCTAssertEqual(seed.roles["planning"]?.map(\.effort), [.high, .medium, nil, .high, .high])
        XCTAssertEqual(seed.roles["design"]?.map(\.effort), [.medium, .medium, .high, .high])
        XCTAssertEqual(seed.roles["explore"]?.map(\.effort), [.medium, .low])
        XCTAssertEqual(seed.roles["research"]?.map(\.effort), [.high, nil, .medium, .medium, .high])
        XCTAssertEqual(
            seed.roles["review"]?.map(\.effort),
            [.high, .medium, nil, .high, .high],
            "review: Opus and Sonnet use high, while Fable stays adaptive"
        )
        XCTAssertEqual(seed.roles["execution"]?.map(\.effort), [.medium, .high, .medium, .high, nil])
        XCTAssertEqual(seed.roles["heavy"]?.map(\.effort), [.medium, .high, .high, .high])
        XCTAssertEqual(seed.roles["standard"]?.map(\.effort), [.high, .medium, .medium, .medium])
        XCTAssertEqual(seed.roles["verification"]?.map(\.effort), [.high, .medium, .medium, .medium])

        let candidates = seed.roles.values.flatMap { $0 }
        XCTAssertTrue(
            candidates.filter { $0.model.contains("fable") }.allSatisfy { $0.effort == nil },
            "Fable's thinking is adaptive; the seed leaves every Fable candidate unset"
        )
        XCTAssertFalse(candidates.contains { $0.model.contains("haiku") })
    }

    func test_legalReview_usesOnlyJudgmentModelsForBothCallers() throws {
        let seed = GoldenFrozenTables.bundledDefault
        XCTAssertEqual(seed.roles["legal-review"]?.map(\.model), [
            "claude-opus-5-6", "gpt-6.3-astra", "claude-fable-5-2",
        ])
        for caller in ["claude-code", "codex"] {
            let decision = try decide(role: "legal-review", caller: caller, policy: seed,
                                      t3: BrokerFixture.reachable("codex"))
            XCTAssertEqual(decision.model, caller == "codex" ? "codex/gpt-6.3-astra" : "native/claude-opus-5-6")
        }
    }

    func test_legalReview_profilesKeepQualityChainWhenAllPoolsAreCapped() throws {
        let manifest = try GoldenFrozenTables.manifest()
        let profiles = BrokerAgentProfile.builtIns.map { ($0, false) } + manifest.presets.map { ($0, true) }
        for (profile, frozen) in profiles {
            var policy = GoldenFrozenTables.bundledDefault
            policy.apply(profile.rules)
            policy.scoring = try GoldenFrozenTables.scoring(presetName: profile.name)
            var eligible = Set(BrokerPolicy.bundledDefault.roles["legal-review", default: []].map(\.model))
            var allowed: Set = ["native/claude-opus-5-6", "codex/gpt-6.3-astra", "native/claude-fable-5-2"]
            // The frozen manifest predates the current models, so only its chains
            // may still name the ones they replaced.
            if frozen {
                eligible.formUnion(["claude-opus-5-5", "gpt-6-astra", "claude-fable-5-1"])
                allowed.formUnion(["native/claude-opus-5-5", "codex/gpt-6-astra", "native/claude-fable-5-1"])
            }
            let chain = try XCTUnwrap(policy.roles["legal-review"])
            XCTAssertFalse(chain.isEmpty, profile.name)
            XCTAssertTrue(chain.allSatisfy { eligible.contains($0.model) }, profile.name)
            let decision = try decide(role: "legal-review", policy: policy, oracle: cappedOracle)
            XCTAssertTrue(decision.degraded)
            XCTAssertTrue(allowed.contains(decision.model), profile.name)
        }
    }

    func test_bundledHeavyRole_isInvocableByCodex() throws {
        let decision = try decide(
            role: "heavy",
            caller: "codex",
            policy: GoldenFrozenTables.bundledDefault,
            t3: BrokerFixture.reachable("codex")
        )

        XCTAssertEqual(decision.model, "codex/gpt-6.2-sol")
        XCTAssertEqual(decision.invocation, .agent(model: "gpt-6.2-sol", effort: .high))
    }

    func test_bundledSeed_carriesTheCallerRouteSetsT3WiringAndUnboundLanes() throws {
        let seed = BrokerPolicy.bundledDefault

        XCTAssertEqual(seed.callers["claude-code"]?.routes, [.native, .codex, .t3])
        XCTAssertEqual(
            seed.callers["codex"]?.routes, [.codex, .t3],
            "a Codex caller can keep execution in its current harness"
        )

        XCTAssertEqual(seed.t3.instanceByModel["gpt-5.6-sol"], "codex")
        XCTAssertEqual(seed.t3.instanceByModel["gpt-5.6-terra"], "codex")
        XCTAssertEqual(seed.t3.instanceByModel["gpt-5.6-luna"], "codex")
        XCTAssertEqual(seed.t3.instanceByModel["gpt-6-astra"], "codex")
        XCTAssertEqual(seed.t3.instanceByModel["gpt-6-sol"], "codex")
        XCTAssertEqual(seed.t3.instanceByModel["gpt-6.1-sol"], "codex")
        XCTAssertEqual(seed.t3.instanceByModel["gpt-6-luna"], "codex")
        XCTAssertEqual(seed.t3.defaultInstance, "claudeAgent")
        XCTAssertEqual(seed.t3Instances.map(\.id), ["claudeAgent", "codex"])
        XCTAssertEqual(seed.roles["pm"]?.map(\.id), ["t3:claudeAgent/claude-opus-5-6"])
        XCTAssertTrue(
            seed.roles.filter { !BrokerPolicy.exactRouteRoles.contains($0.key) }.values.flatMap { $0 }.allSatisfy {
                $0.instance == nil || $0.isAnyInstance || $0.id == "t3:pi/default"
            },
            "only the qualified local model may name a T3 instance in a shipped chain"
        )
        XCTAssertTrue(
            seed.t3Instances.allSatisfy { $0.boundAccountId == nil },
            "a shipped seed must not assume this machine's account ids"
        )

        XCTAssertEqual(
            seed.usageLanes["t3/claude-fable-5-2"],
            .claudeAccount(accountId: nil, labelContains: nil, isPrimary: true)
        )
        XCTAssertTrue(
            seed.usageLanes.keys.allSatisfy { !$0.contains(":") },
            "a lane keyed on an instance id would assume a row this Mac may not have"
        )
        for model in [
            "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna",
            "gpt-6-astra", "gpt-6-sol", "gpt-6.1-sol", "gpt-6-luna",
        ] {
            XCTAssertEqual(
                seed.models[model]?.quota,
                .chatGPT(labelContains: "codex weekly"),
                model
            )
            for lane in ["t3/\(model)", "codex/\(model)"] {
                XCTAssertNil(seed.usageLanes[lane], lane)
            }
        }

        // The seed must survive a persistence round-trip unchanged.
        let data = try JSONEncoder().encode(BrokerPolicy.bundledDefault)
        XCTAssertEqual(try JSONDecoder().decode(BrokerPolicy.self, from: data), seed)
    }

    func test_seedEndToEnd_designUsesOpusDespiteACappedFablePool() throws {
        let decision = try decide(
            role: "design",
            caller: "claude-code",
            policy: GoldenFrozenTables.bundledDefault,
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 10, weekly: 20, sonnet: 5, fable: 95)
            ], chatGPTRows: [.init(label: "Codex weekly", usedPercent: 10)]),
            t3: BrokerFixture.reachable("claudeAgent")
        )

        XCTAssertEqual(decision.model, "native/claude-opus-5-6")
        XCTAssertEqual(decision.route, .native)
        XCTAssertEqual(decision.source, .policy)
        XCTAssertFalse(decision.degraded)
        XCTAssertEqual(
            decision.invocation,
            .agent(model: "opus", effort: .medium)
        )
    }

    // MARK: - Any-instance expansion

    func test_bundledTerraModelChoice_expandsToCodex() {
        var policy = BrokerPolicy.bundledDefault
        policy.usageLanes = [:]
        let expanded = BrokerEngine.expandingModelChoices(
            [BrokerCandidate(route: .auto, model: "gpt-5.6-terra", effort: .medium)],
            policy: policy,
            oracle: nil,
            now: BrokerFixture.now
        )

        XCTAssertTrue(expanded.contains { $0.id == "codex/gpt-5.6-terra" })
    }

    func test_manifestOnlyModelSuppliesCodexRouteQuotaAndFutureEffort() throws {
        let presetID = UUID(uuidString: "77000000-0000-4000-A000-000000000001")!
        let json = """
        {
          "schema_version": 1,
          "presets": [{
            "id": "\(presetID.uuidString)",
            "name": "Future Model",
            "rules": {
              "roles": {"standard": [
                {"id":"auto/gpt-7-nova","effort":"ultra"},
                "auto/claude-sonnet-5"
              ]},
              "callers": {"claude-code":{"routes":["native","codex","t3"]}},
              "instance_by_model": {"gpt-7-nova":"codex"},
              "agent_model_aliases": {"claude-sonnet-5":"sonnet"},
              "models": {"gpt-7-nova": {
                "quota":{"provider":"chatgpt","label_contains":"codex weekly"},
                "effort":{"levels":["low","ultra"],"default_label":"Default (ultra)"}
              }}
            }
          }]
        }
        """
        let manifest = try BrokerPresetManifest.decode(from: Data(json.utf8))
        var settings = BrokerSettings.default
        settings.updateRemotePresets(manifest.presets)
        settings.applyProfile(id: presetID)
        let oracle = BrokerFixture.oracle(
            chatGPTRows: [.init(label: "Codex Weekly", usedPercent: 20)],
            chatGPTConfigured: true
        )

        let decision = try decide(role: "standard", caller: "claude-code", policy: settings.policy, oracle: oracle)

        XCTAssertEqual(decision.model, "codex/gpt-7-nova")
        XCTAssertEqual(decision.invocation, .codexExec(model: "gpt-7-nova", effort: BrokerEffort(rawValue: "ultra")))
        XCTAssertFalse(decision.degraded)
        XCTAssertEqual(
            BrokerEffort.support(forModel: "gpt-7-nova", in: settings.policy.models).selectableLevels,
            [.low, BrokerEffort(rawValue: "ultra")!]
        )
        XCTAssertEqual(BrokerEffort.support(forModel: "gpt-7-nova").nilLabel, "Provider default")

        settings.policy.roles["standard"]?[0] = BrokerCandidate(
            route: .auto, model: "gpt-7-nova", effort: .xhigh
        )
        let clamped = try decide(
            role: "standard", caller: "claude-code", policy: settings.policy, oracle: oracle
        )
        XCTAssertNil(clamped.effort)

        let capped = try decide(
            role: "standard",
            caller: "claude-code",
            policy: settings.policy,
            oracle: BrokerFixture.oracle(
                chatGPTRows: [.init(label: "Codex Weekly", usedPercent: 95)],
                chatGPTConfigured: true
            )
        )
        XCTAssertEqual(capped.model, "native/claude-sonnet-5")
        XCTAssertTrue(try tried(capped, "codex/gpt-7-nova").why.contains("chatgpt"))

        settings.policy.models = [:]
        let withoutCatalog = BrokerEngine.expandingModelChoices(
            settings.policy.roles["standard", default: []],
            policy: settings.policy,
            oracle: oracle,
            now: BrokerFixture.now
        )
        XCTAssertFalse(withoutCatalog.contains { $0.id == "codex/gpt-7-nova" })
    }

    func test_modelChoiceRoutesToDetectedAccountWithMostHeadroomWithoutRouteRows() throws {
        let model = "claude-sonnet-5"
        let policy = BrokerFixture.policy(
            roles: ["heavy": ["auto/\(model)"]],
            callers: ["claude-code": BrokerCallerPolicy(routes: [.native, .t3])],
            t3Instances: [
                T3InstanceConfig(
                    id: "secondary",
                    name: "Secondary",
                    boundAccountId: "acct-secondary",
                    detectedModels: [model]
                )
            ]
        )
        let decision = try decide(
            role: "heavy",
            policy: policy,
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 60, weekly: 70, sonnet: 70),
                BrokerFixture.account(
                    id: "acct-secondary",
                    label: "Secondary",
                    isPrimary: false,
                    session: 10,
                    weekly: 10,
                    sonnet: 10
                ),
            ]),
            t3: BrokerFixture.reachable("secondary")
        )

        XCTAssertEqual(policy.roles["heavy"]?.map(\.id), ["auto/\(model)"])
        XCTAssertEqual(decision.model, "t3:secondary/\(model)")
        XCTAssertEqual(
            decision.invocation,
            .t3Dispatch(model: model, instanceId: "secondary")
        )
    }

    func test_piDefaultForcedPickRequiresCandidateHealth() throws {
        var policy = BrokerFixture.policy(roles: ["execution": ["t3:pi/default"]])
        policy.allowForcedDegraded["execution"] = true
        for signal in [nil, T3Liveness(reachable: false, why: "infer unhealthy")] as [T3Liveness?] {
            var live = ["pi": T3Liveness(reachable: true, why: "t3 http 200")]
            live["t3:pi/default"] = signal
            XCTAssertThrowsError(try recordedDecide(role: "execution", caller: nil, policy: policy,
                oracle: nil, cooldowns: [:], now: BrokerFixture.now, t3: live))
        }
    }

    func test_localDefaultModelPicksPiAndUsesT3Dispatch() throws {
        let policy = BrokerFixture.policy(
            roles: ["execution": ["t3:pi/default", "codex/gpt-6.1-sol"]],
            callers: ["codex": BrokerCallerPolicy(routes: [.codex, .t3])],
            t3Instances: [T3InstanceConfig(id: "pi", name: "omp", detectedModels: ["default"])]
        )
        let decision = try decide(
            role: "execution", caller: "codex", policy: policy,
            t3: [
                "pi": T3Liveness(reachable: true, why: "t3 http 200"),
                "t3:pi/default": T3Liveness(reachable: true, why: "infer http 200"),
            ]
        )
        XCTAssertEqual(decision.model, "t3:pi/default")
        XCTAssertEqual(decision.invocation, .t3Dispatch(model: "default", instanceId: "pi"))

        let override = try recordedDecideOverride(
            role: "execution", caller: "codex", overrideCandidate: "t3:pi/default",
            policy: policy, oracle: nil, cooldowns: [:], now: BrokerFixture.now,
            t3: [
                "pi": T3Liveness(reachable: true, why: "t3 http 200"),
                "t3:pi/default": T3Liveness(reachable: true, why: "infer http 200"),
            ]
        )
        XCTAssertEqual(override.invocation, .t3Dispatch(model: "default", instanceId: "pi"))

        let offline = try decide(
            role: "execution", caller: "codex", policy: policy,
            t3: [
                "pi": T3Liveness(reachable: true, why: "t3 http 200"),
                "t3:pi/default": T3Liveness(reachable: false, why: "infer unhealthy: connect failed"),
            ]
        )
        XCTAssertEqual(offline.model, "codex/gpt-6.1-sol")
        XCTAssertFalse(try tried(offline, "t3:pi/default").available)
        XCTAssertThrowsError(try recordedDecideOverride(
            role: "execution", caller: "codex", overrideCandidate: "t3:pi/default",
            policy: policy, oracle: nil, cooldowns: [:], now: BrokerFixture.now,
            t3: [
                "pi": T3Liveness(reachable: true, why: "t3 http 200"),
                "t3:pi/default": T3Liveness(reachable: false, why: "infer unhealthy"),
            ]
        ))

        let noInferSignal = try decide(
            role: "execution", caller: "codex", policy: policy,
            t3: ["pi": T3Liveness(reachable: true, why: "t3 http 200")]
        )
        XCTAssertEqual(noInferSignal.model, "codex/gpt-6.1-sol")
        XCTAssertTrue(try tried(noInferSignal, "t3:pi/default").why.contains("infer health signal absent"))
        XCTAssertEqual(try tried(noInferSignal, "t3:pi/default").resolution, .configuration)

        let otherPolicy = BrokerFixture.policy(
            roles: ["execution": ["t3:pi/other"]],
            callers: ["codex": BrokerCallerPolicy(routes: [.t3])],
            t3Instances: [T3InstanceConfig(id: "pi", name: "omp", detectedModels: ["other"])]
        )
        let other = try decide(
            role: "execution", caller: "codex", policy: otherPolicy,
            t3: [
                "pi": T3Liveness(reachable: true, why: "t3 http 200"),
                "t3:pi/default": T3Liveness(reachable: false, why: "infer unhealthy"),
            ]
        )
        XCTAssertEqual(other.model, "t3:pi/other")
    }

    /// Two bound instances, both healthy: the one with more headroom is the one
    /// the walk reaches first, so the other is never even evaluated.
    func test_anyInstance_ranksTheInstanceWithTheMostHeadroomFirst() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3:*/claude-fable-5"]],
            t3Instances: [
                T3InstanceConfig(
                    id: "alpha", name: "Alpha", boundAccountId: "acct-a",
                    detectedModels: ["claude-fable-5"]
                ),
                T3InstanceConfig(
                    id: "beta", name: "Beta", boundAccountId: "acct-b",
                    detectedModels: ["claude-fable-5"]
                ),
                T3InstanceConfig(
                    id: "gamma", name: "Codex", detectedModels: ["gpt-5.6-sol"]
                ),
            ]
        )

        let decision = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(id: "acct-a", label: "A", session: 10, weekly: 60),
                BrokerFixture.account(
                    id: "acct-b", label: "B", isPrimary: false, session: 10, weekly: 10
                ),
            ]),
            t3: BrokerFixture.reachable("alpha", "beta", "gamma")
        )

        XCTAssertEqual(decision.model, "t3:beta/claude-fable-5")
        XCTAssertEqual(
            decision.candidatesTried.map(\.candidate), ["t3:beta/claude-fable-5"],
            "the roomier lane ranks first, so nothing below it is reached"
        )
        XCTAssertFalse(decision.degraded, "a bound instance's headroom is verified, not guessed")
    }

    func test_equivalentRoutesUseTheAccountWithTheMostHeadroomForEveryClaudeModel() throws {
        for model in ["claude-fable-5", "claude-sonnet-5", "claude-opus-5"] {
            let policy = BrokerFixture.policy(
                roles: [
                    "planning": [
                        "native/\(model)",
                        "native/claude-haiku-4-5-20251001",
                        "t3:*/\(model)",
                    ]
                ],
                callers: ["claude-code": BrokerCallerPolicy(routes: [.native, .t3])],
                t3Instances: [
                    T3InstanceConfig(
                        id: "primary", name: "Primary", boundAccountId: "acct-primary",
                        detectedModels: [model]
                    ),
                    T3InstanceConfig(
                        id: "secondary", name: "Secondary", boundAccountId: "acct-secondary",
                        detectedModels: [model]
                    ),
                ]
            )
            let oracle = BrokerFixture.oracle(accounts: [
                BrokerFixture.account(
                    id: "acct-primary", weekly: 60, sonnet: 75, fable: 80
                ),
                BrokerFixture.account(
                    id: "acct-secondary", label: "Secondary", isPrimary: false,
                    weekly: 10, sonnet: 30, fable: 40
                ),
            ])

            let decision = try decide(
                caller: "claude-code",
                policy: policy,
                oracle: oracle,
                t3: BrokerFixture.reachable("primary", "secondary")
            )

            XCTAssertEqual(decision.model, "t3:secondary/\(model)", model)
            XCTAssertEqual(
                decision.candidatesTried.map(\.candidate), ["t3:secondary/\(model)"], model
            )
        }
    }

    /// A non-adjacent second row for a model is another ROUTE to that model,
    /// not a rank below the model in between: it joins the first occurrence's
    /// group and is ranked with it by headroom. Pinned here at the ranking
    /// function itself; `test_equivalentRoutesUseTheAccountWithTheMostHeadroomForEveryClaudeModel`
    /// pins the same rule end to end through `decide`.
    func test_equivalentRoutes_coalesceEveryOccurrenceOfAModel() {
        let ids = [
            "native/claude-fable-5",
            "codex/gpt-5.6-sol",
            "t3:secondary/claude-fable-5",
        ]
        let policy = BrokerFixture.policy(
            roles: ["planning": ids],
            t3Instances: [
                T3InstanceConfig(
                    id: "secondary", name: "Secondary", boundAccountId: "acct-secondary"
                )
            ]
        )
        let oracle = BrokerFixture.oracle(accounts: [
            BrokerFixture.account(weekly: 60),
            BrokerFixture.account(
                id: "acct-secondary", label: "Secondary", isPrimary: false, weekly: 10
            ),
        ])

        let ranked = BrokerEngine.rankingEquivalentCandidatesByHeadroom(
            BrokerFixture.candidates(ids),
            policy: policy,
            oracle: oracle,
            now: BrokerFixture.now
        )

        XCTAssertEqual(
            ranked.map(\.id),
            [
                "t3:secondary/claude-fable-5",
                "native/claude-fable-5",
                "codex/gpt-5.6-sol",
            ],
            "the second Fable row joins the first one's group; gpt stays the second DISTINCT model"
        )
    }

    func test_equivalentRoutes_rankAdjacentSameModelRowsByHeadroom() {
        let ids = [
            "native/claude-fable-5",
            "t3:secondary/claude-fable-5",
            "codex/gpt-5.6-sol",
        ]
        let policy = BrokerFixture.policy(
            roles: ["planning": ids],
            t3Instances: [
                T3InstanceConfig(
                    id: "secondary", name: "Secondary", boundAccountId: "acct-secondary"
                )
            ]
        )
        let oracle = BrokerFixture.oracle(accounts: [
            BrokerFixture.account(weekly: 60),
            BrokerFixture.account(
                id: "acct-secondary", label: "Secondary", isPrimary: false, weekly: 10
            ),
        ])

        let ranked = BrokerEngine.rankingEquivalentCandidatesByHeadroom(
            BrokerFixture.candidates(ids),
            policy: policy,
            oracle: oracle,
            now: BrokerFixture.now
        )

        XCTAssertEqual(
            ranked.map(\.id),
            ["t3:secondary/claude-fable-5", "native/claude-fable-5", "codex/gpt-5.6-sol"]
        )
    }

    func test_equivalentRoutes_rankKnownHeadroomAheadOfUnknown() {
        let ids = ["t3:unknown/claude-fable-5", "native/claude-fable-5"]
        let policy = BrokerFixture.policy(roles: ["planning": ids])

        let ranked = BrokerEngine.rankingEquivalentCandidatesByHeadroom(
            BrokerFixture.candidates(ids),
            policy: policy,
            oracle: BrokerFixture.oracle(),
            now: BrokerFixture.now
        )

        XCTAssertEqual(
            ranked.map(\.id),
            ["native/claude-fable-5", "t3:unknown/claude-fable-5"]
        )
    }

    func test_equivalentRoutes_preserveConfiguredOrderWhenHeadroomIsEqual() {
        let ids = ["t3:secondary/claude-fable-5", "native/claude-fable-5"]
        let policy = BrokerFixture.policy(
            roles: ["planning": ids],
            t3Instances: [
                T3InstanceConfig(
                    id: "secondary", name: "Secondary", boundAccountId: "acct-secondary"
                )
            ]
        )
        let oracle = BrokerFixture.oracle(accounts: [
            BrokerFixture.account(weekly: 20),
            BrokerFixture.account(
                id: "acct-secondary", label: "Secondary", isPrimary: false, weekly: 20
            ),
        ])

        let ranked = BrokerEngine.rankingEquivalentCandidatesByHeadroom(
            BrokerFixture.candidates(ids),
            policy: policy,
            oracle: oracle,
            now: BrokerFixture.now
        )

        XCTAssertEqual(ranked.map(\.id), ids)
    }

    func test_distinctModelsPreserveConfiguredOrderWhenLowerRankHasMoreHeadroom() {
        let ids = ["native/claude-opus-5", "t3:secondary/claude-sonnet-5"]
        let policy = BrokerFixture.policy(
            roles: ["planning": ids],
            t3Instances: [
                T3InstanceConfig(
                    id: "secondary", name: "Secondary", boundAccountId: "acct-secondary"
                )
            ]
        )
        let oracle = BrokerFixture.oracle(accounts: [
            BrokerFixture.account(weekly: 80),
            BrokerFixture.account(
                id: "acct-secondary", label: "Secondary", isPrimary: false, weekly: 10
            ),
        ])

        let ranked = BrokerEngine.rankingEquivalentCandidatesByHeadroom(
            BrokerFixture.candidates(ids),
            policy: policy,
            oracle: oracle,
            now: BrokerFixture.now
        )

        XCTAssertEqual(ranked.map(\.id), ids)
    }

    func test_nativeRefreshGuidanceRequiresKnownAgeAndFreshRowState() {
        func evaluate(age: Double?, state: BrokerQuotaState?) -> BrokerEngine.Evaluation {
            BrokerEngine.evaluateNativePools(
                model: "claude-opus-5", thresholds: .default,
                block: BrokerOracleBlock(present: true, stale: true, ageSeconds: age),
                rowState: state, now: BrokerFixture.now
            )
        }

        let stale = evaluate(age: 9999, state: .fresh)
        XCTAssertTrue(stale.available)
        XCTAssertTrue(stale.failOpen)
        XCTAssertEqual(stale.resolution, .refresh)
        XCTAssertNil(evaluate(age: 9999, state: .error).resolution)
        XCTAssertNil(evaluate(age: nil, state: .fresh).resolution)
    }

    func test_nativeQuotaGuidanceUsesEveryApplicableBlockingReset() {
        let now = BrokerFixture.now
        func evaluate(_ model: String, sessionReset: Date?) -> BrokerEngine.Evaluation {
            BrokerEngine.evaluateNativePools(
                model: model, thresholds: .default,
                block: BrokerOracleBlock(
                    present: true, stale: false, session: 100, weekly: 100, sonnet: 100, fable: 100,
                    sessionResetAt: sessionReset, weeklyResetAt: now.addingTimeInterval(60),
                    sonnetResetAt: now.addingTimeInterval(120.25)
                ),
                rowState: .fresh, now: now
            )
        }
        let sessionReset = now.addingTimeInterval(90)
        let shared = evaluate("claude-opus-5", sessionReset: sessionReset)
        XCTAssertFalse(shared.available)
        XCTAssertEqual(shared.why, "native weekly 100% >= 85%")
        XCTAssertEqual(shared.resolution, .retryAt(sessionReset))
        let pooled = evaluate("claude-sonnet-5", sessionReset: sessionReset)
        XCTAssertEqual(pooled.why, shared.why)
        XCTAssertEqual(pooled.resolution, .retryAt(now.addingTimeInterval(121)))
        XCTAssertNil(evaluate("claude-fable-5", sessionReset: sessionReset).resolution)
        for reset in [nil, now, now.addingTimeInterval(-0.25)] {
            XCTAssertNil(evaluate("claude-opus-5", sessionReset: reset).resolution)
        }
    }

    func test_weeklyCeilingUsesExactUnroundedComparison() {
        let available = [84.999_999, 85, 85.000_001].map { weekly in
            BrokerEngine.evaluateNativePools(
                model: "claude-opus-5",
                thresholds: .default,
                block: BrokerOracleBlock(
                    present: true,
                    stale: false,
                    session: 0,
                    weekly: weekly
                ),
                rowState: .fresh,
                now: BrokerFixture.now
            ).available
        }

        XCTAssertEqual(available, [true, false, false])
    }

    // MARK: - Expiring quota

    /// Quota is use-it-or-lose-it. An account holding less headroom for 14 more
    /// hours is holding stock that is about to be thrown away; the account with
    /// more headroom for six more days is not. Spend the perishable one first.
    func test_equivalentRoutes_prefersTheAccountWhoseQuotaExpiresSoonest() {
        let ids = ["native/claude-opus-5", "t3:secondary/claude-opus-5"]
        let policy = BrokerFixture.policy(
            roles: ["planning": ids],
            t3Instances: [
                T3InstanceConfig(
                    id: "secondary", name: "Secondary", boundAccountId: "acct-secondary"
                )
            ]
        )
        let oracle = BrokerFixture.oracle(accounts: [
            BrokerFixture.account(
                weekly: 5,
                weeklyResetAt: BrokerFixture.now.addingTimeInterval(6 * 24 * 60 * 60)
            ),
            BrokerFixture.account(
                id: "acct-secondary", label: "Secondary", isPrimary: false, weekly: 40,
                weeklyResetAt: BrokerFixture.now.addingTimeInterval(14 * 60 * 60)
            ),
        ])

        let ranked = BrokerEngine.rankingEquivalentCandidatesByHeadroom(
            BrokerFixture.candidates(ids),
            policy: policy,
            oracle: oracle,
            now: BrokerFixture.now
        )

        XCTAssertEqual(
            ranked.map(\.id),
            ["t3:secondary/claude-opus-5", "native/claude-opus-5"],
            "60 points expiring in 14h outrank 90 points that live another six days"
        )
    }

    /// Self-limiting: the expiring account only wins while it still holds
    /// enough to be worth spending. Once it is nearly done the durable account
    /// takes the lead again, so ranking never pins traffic to an empty lane.
    func test_equivalentRoutes_stopPreferringAnExpiringAccountOnceItIsSpent() {
        let ids = ["native/claude-opus-5", "t3:secondary/claude-opus-5"]
        let policy = BrokerFixture.policy(
            roles: ["planning": ids],
            t3Instances: [
                T3InstanceConfig(
                    id: "secondary", name: "Secondary", boundAccountId: "acct-secondary"
                )
            ]
        )
        let oracle = BrokerFixture.oracle(accounts: [
            BrokerFixture.account(
                weekly: 5,
                weeklyResetAt: BrokerFixture.now.addingTimeInterval(6 * 24 * 60 * 60)
            ),
            BrokerFixture.account(
                id: "acct-secondary", label: "Secondary", isPrimary: false, weekly: 95,
                weeklyResetAt: BrokerFixture.now.addingTimeInterval(14 * 60 * 60)
            ),
        ])

        let ranked = BrokerEngine.rankingEquivalentCandidatesByHeadroom(
            BrokerFixture.candidates(ids),
            policy: policy,
            oracle: oracle,
            now: BrokerFixture.now
        )

        XCTAssertEqual(
            ranked.map(\.id),
            ["native/claude-opus-5", "t3:secondary/claude-opus-5"]
        )
    }

    /// The 5-hour session window is not durable quota: it recycles several
    /// times a day, so an imminent session reset must not make a lane look
    /// urgent when its weekly window is as far off as everyone else's.
    func test_equivalentRoutes_ignoreTheSessionWindowWhenRankingOnExpiry() {
        let ids = ["native/claude-opus-5", "t3:secondary/claude-opus-5"]
        let policy = BrokerFixture.policy(
            roles: ["planning": ids],
            t3Instances: [
                T3InstanceConfig(
                    id: "secondary", name: "Secondary", boundAccountId: "acct-secondary"
                )
            ]
        )
        let weeklyReset = BrokerFixture.now.addingTimeInterval(6 * 24 * 60 * 60)
        let oracle = BrokerFixture.oracle(accounts: [
            BrokerFixture.account(weekly: 5, weeklyResetAt: weeklyReset),
            BrokerFixture.account(
                id: "acct-secondary", label: "Secondary", isPrimary: false, weekly: 40,
                sessionResetAt: BrokerFixture.now.addingTimeInterval(60 * 60),
                weeklyResetAt: weeklyReset
            ),
        ])

        let ranked = BrokerEngine.rankingEquivalentCandidatesByHeadroom(
            BrokerFixture.candidates(ids),
            policy: policy,
            oracle: oracle,
            now: BrokerFixture.now
        )

        XCTAssertEqual(
            ranked.map(\.id),
            ["native/claude-opus-5", "t3:secondary/claude-opus-5"],
            "equal weekly expiry falls back to headroom; the session reset is not inventory"
        )
    }

    /// A missing reset is least urgent, never most: absent data can gate a
    /// lane out of the ranking but must never promote one.
    func test_equivalentRoutes_treatAnUnknownResetAsTheLeastUrgentQuota() {
        let ids = ["native/claude-opus-5", "t3:secondary/claude-opus-5"]
        let policy = BrokerFixture.policy(
            roles: ["planning": ids],
            t3Instances: [
                T3InstanceConfig(
                    id: "secondary", name: "Secondary", boundAccountId: "acct-secondary"
                )
            ]
        )
        let oracle = BrokerFixture.oracle(accounts: [
            BrokerFixture.account(session: 0, weekly: 0),
            BrokerFixture.account(
                id: "acct-secondary", label: "Secondary", isPrimary: false, weekly: 40,
                weeklyResetAt: BrokerFixture.now.addingTimeInterval(14 * 60 * 60)
            ),
        ])

        let ranked = BrokerEngine.rankingEquivalentCandidatesByHeadroom(
            BrokerFixture.candidates(ids),
            policy: policy,
            oracle: oracle,
            now: BrokerFixture.now
        )

        XCTAssertEqual(
            ranked.map(\.id),
            ["t3:secondary/claude-opus-5", "native/claude-opus-5"],
            "an untimed full account does not outrank one whose points expire today"
        )
    }

    /// A ChatGPT row whose window length the server omitted is NOT durable
    /// quota. The 5-hour row is precisely the one that arrives without a
    /// length, and a window two hours from recycling must never divide the
    /// score and win the ranking.
    func test_equivalentRoutes_ignoreAChatGPTWindowOfUnstatedLength() {
        let ids = ["codex/gpt-5.6-sol", "t3:secondary/gpt-5.6-sol"]
        let policy = BrokerFixture.policy(
            roles: ["planning": ids],
            t3Instances: [T3InstanceConfig(id: "secondary", name: "Secondary")],
            usageLanes: [
                "codex/gpt-5.6-sol": .chatGPT(labelContains: "alpha"),
                "t3:secondary/gpt-5.6-sol": .chatGPT(labelContains: "beta"),
            ]
        )
        let oracle = BrokerFixture.oracle(chatGPTRows: [
            OracleSnapshot.ChatGPTRow(
                label: "alpha weekly", usedPercent: 5,
                resetAt: BrokerFixture.now.addingTimeInterval(6 * 24 * 60 * 60),
                windowSeconds: 7 * 24 * 60 * 60
            ),
            OracleSnapshot.ChatGPTRow(
                label: "beta 5h", usedPercent: 40,
                resetAt: BrokerFixture.now.addingTimeInterval(2 * 60 * 60),
                windowRole: .chatGPT5h
            ),
            OracleSnapshot.ChatGPTRow(
                label: "beta weekly", usedPercent: 40,
                resetAt: BrokerFixture.now.addingTimeInterval(6 * 24 * 60 * 60),
                windowSeconds: 7 * 24 * 60 * 60
            ),
        ])

        let ranked = BrokerEngine.rankingEquivalentCandidatesByHeadroom(
            BrokerFixture.candidates(ids),
            policy: policy,
            oracle: oracle,
            now: BrokerFixture.now
        )

        XCTAssertEqual(
            ranked.map(\.id),
            ["codex/gpt-5.6-sol", "t3:secondary/gpt-5.6-sol"],
            "a 5-hour window of unstated length is not quota that expires unspent"
        )
    }

    /// The ChatGPT branch does rank on a durable window when the row states one.
    func test_equivalentRoutes_prefersTheChatGPTAccountWhoseWeeklyExpiresSoonest() {
        let ids = ["codex/gpt-5.6-sol", "t3:secondary/gpt-5.6-sol"]
        let policy = BrokerFixture.policy(
            roles: ["planning": ids],
            t3Instances: [T3InstanceConfig(id: "secondary", name: "Secondary")],
            usageLanes: [
                "codex/gpt-5.6-sol": .chatGPT(labelContains: "alpha"),
                "t3:secondary/gpt-5.6-sol": .chatGPT(labelContains: "beta"),
            ]
        )
        let oracle = BrokerFixture.oracle(chatGPTRows: [
            OracleSnapshot.ChatGPTRow(
                label: "alpha weekly", usedPercent: 5,
                resetAt: BrokerFixture.now.addingTimeInterval(6 * 24 * 60 * 60),
                windowSeconds: 7 * 24 * 60 * 60
            ),
            OracleSnapshot.ChatGPTRow(
                label: "beta weekly", usedPercent: 40,
                resetAt: BrokerFixture.now.addingTimeInterval(14 * 60 * 60),
                windowSeconds: 7 * 24 * 60 * 60
            ),
        ])

        let ranked = BrokerEngine.rankingEquivalentCandidatesByHeadroom(
            BrokerFixture.candidates(ids),
            policy: policy,
            oracle: oracle,
            now: BrokerFixture.now
        )

        XCTAssertEqual(
            ranked.map(\.id),
            ["t3:secondary/gpt-5.6-sol", "codex/gpt-5.6-sol"]
        )
    }

    /// A reset already in the past is a reading about to be replaced, not the
    /// most urgent quota on the machine: it falls back to the full horizon.
    func test_equivalentRoutes_treatAPastResetAsTheLeastUrgentQuota() {
        let ids = ["native/claude-opus-5", "t3:secondary/claude-opus-5"]
        let policy = BrokerFixture.policy(
            roles: ["planning": ids],
            t3Instances: [
                T3InstanceConfig(
                    id: "secondary", name: "Secondary", boundAccountId: "acct-secondary"
                )
            ]
        )
        let oracle = BrokerFixture.oracle(accounts: [
            BrokerFixture.account(
                weekly: 5,
                weeklyResetAt: BrokerFixture.now.addingTimeInterval(-60 * 60)
            ),
            BrokerFixture.account(
                id: "acct-secondary", label: "Secondary", isPrimary: false, weekly: 40,
                weeklyResetAt: BrokerFixture.now.addingTimeInterval(14 * 60 * 60)
            ),
        ])

        let ranked = BrokerEngine.rankingEquivalentCandidatesByHeadroom(
            BrokerFixture.candidates(ids),
            policy: policy,
            oracle: oracle,
            now: BrokerFixture.now
        )

        XCTAssertEqual(
            ranked.map(\.id),
            ["t3:secondary/claude-opus-5", "native/claude-opus-5"],
            "a stale reset must not promote the lane it belongs to"
        )
    }

    /// Turning the preference off restores the historical ordering exactly.
    func test_equivalentRoutes_rankOnHeadroomAloneWhenExpiryPreferenceIsOff() {
        var thresholds = BrokerThresholds.default
        thresholds.preferExpiringQuota = false
        let ids = ["native/claude-opus-5", "t3:secondary/claude-opus-5"]
        let policy = BrokerFixture.policy(
            roles: ["planning": ids],
            thresholds: thresholds,
            t3Instances: [
                T3InstanceConfig(
                    id: "secondary", name: "Secondary", boundAccountId: "acct-secondary"
                )
            ]
        )
        let oracle = BrokerFixture.oracle(accounts: [
            BrokerFixture.account(
                weekly: 5,
                weeklyResetAt: BrokerFixture.now.addingTimeInterval(6 * 24 * 60 * 60)
            ),
            BrokerFixture.account(
                id: "acct-secondary", label: "Secondary", isPrimary: false, weekly: 40,
                weeklyResetAt: BrokerFixture.now.addingTimeInterval(14 * 60 * 60)
            ),
        ])

        let ranked = BrokerEngine.rankingEquivalentCandidatesByHeadroom(
            BrokerFixture.candidates(ids),
            policy: policy,
            oracle: oracle,
            now: BrokerFixture.now
        )

        XCTAssertEqual(
            ranked.map(\.id),
            ["native/claude-opus-5", "t3:secondary/claude-opus-5"]
        )
    }

    /// End to end through `decide`: the expiring account is the one dispatched.
    func test_decide_dispatchesTheExpiringAccountBeforeTheDurableOne() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["native/claude-opus-5", "t3:secondary/claude-opus-5"]],
            callers: ["claude-code": BrokerCallerPolicy(routes: [.native, .t3])],
            t3Instances: [
                T3InstanceConfig(
                    id: "secondary", name: "Secondary", boundAccountId: "acct-secondary",
                    detectedModels: ["claude-opus-5"]
                )
            ]
        )
        let oracle = BrokerFixture.oracle(accounts: [
            BrokerFixture.account(
                weekly: 5,
                weeklyResetAt: BrokerFixture.now.addingTimeInterval(6 * 24 * 60 * 60)
            ),
            BrokerFixture.account(
                id: "acct-secondary", label: "Secondary", isPrimary: false, weekly: 40,
                weeklyResetAt: BrokerFixture.now.addingTimeInterval(14 * 60 * 60)
            ),
        ])

        let decision = try decide(
            caller: "claude-code",
            policy: policy,
            oracle: oracle,
            t3: BrokerFixture.reachable("secondary")
        )

        XCTAssertEqual(decision.model, "t3:secondary/claude-opus-5")
    }

    /// Settings saved before this preference existed decode with it on: the
    /// broker adopts the better default rather than pinning old behaviour.
    func test_thresholds_decodeExpiryPreferenceOnWhenTheKeyIsAbsent() throws {
        let json = Data(#"{"session_pct": 90, "weekly_pct": 85}"#.utf8)
        let decoded = try JSONDecoder().decode(BrokerThresholds.self, from: json)
        XCTAssertTrue(decoded.preferExpiringQuota)
    }

    func test_thresholds_roundTripTheExpiryPreference() throws {
        var thresholds = BrokerThresholds.default
        thresholds.preferExpiringQuota = false
        let data = try JSONEncoder().encode(thresholds)
        let decoded = try JSONDecoder().decode(BrokerThresholds.self, from: data)
        XCTAssertFalse(decoded.preferExpiringQuota)
    }

    /// An instance whose model list does not carry the candidate's model is not
    /// a lane at all — expansion must not invent one.
    func test_anyInstance_skipsInstancesThatDoNotServeTheModel() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3:*/claude-fable-5", "native/claude-opus-5"]],
            t3Instances: [
                T3InstanceConfig(id: "gamma", name: "Codex", detectedModels: ["gpt-5.6-sol"])
            ]
        )

        let decision = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(),
            t3: BrokerFixture.reachable("gamma")
        )

        XCTAssertEqual(decision.model, "native/claude-opus-5")
        XCTAssertEqual(
            decision.candidatesTried.map(\.candidate), ["native/claude-opus-5"],
            "no t3 candidate exists to try once the sentinel expands to nothing"
        )
    }

    /// A row no scan has inspected keeps its chance: `detected_models` is empty
    /// because nothing looked, not because the instance serves nothing.
    func test_anyInstance_includesAnInstanceWithNoDetectedModels() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3:*/claude-fable-5"]],
            t3Instances: [T3InstanceConfig(id: "alpha", name: "Alpha")]
        )

        let decision = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(),
            t3: BrokerFixture.reachable("alpha")
        )

        XCTAssertEqual(decision.model, "t3:alpha/claude-fable-5")
    }

    /// Unknown headroom sorts last but is never dropped, and the pick it
    /// produces is flagged: nothing here can see what that lane spends.
    func test_anyInstance_unknownHeadroomRanksLastAndItsPickIsQuotaBlind() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3:*/claude-fable-5"]],
            t3Instances: [
                T3InstanceConfig(
                    id: "alpha", name: "Alpha", boundAccountId: "acct-a",
                    detectedModels: ["claude-fable-5"]
                ),
                T3InstanceConfig(id: "beta", name: "Beta", detectedModels: ["claude-fable-5"]),
            ]
        )

        let decision = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(id: "acct-a", label: "A", session: 10, weekly: 90)
            ]),
            t3: BrokerFixture.reachable("alpha", "beta")
        )

        XCTAssertEqual(
            decision.candidatesTried.map(\.candidate),
            ["t3:alpha/claude-fable-5", "t3:beta/claude-fable-5"],
            "the lane with data ranks above the lane without, even when it is capped"
        )
        XCTAssertEqual(decision.model, "t3:beta/claude-fable-5")
        XCTAssertTrue(decision.degraded)
        let won = try tried(decision, "t3:beta/claude-fable-5")
        XCTAssertTrue(won.why.contains("has no bound account"), won.why)
    }

    /// A quota-blind expansion must not beat a later lane whose headroom was
    /// measured: it is held back like an unconfigured lane and offered as an
    /// unverified backup instead.
    func test_anyInstance_unknownHeadroomYieldsToALaterVerifiedLane() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3:*/claude-fable-5", "native/claude-sonnet-5"]],
            t3Instances: [
                T3InstanceConfig(id: "beta", name: "Beta", detectedModels: ["claude-fable-5"]),
            ]
        )

        let decision = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(session: 10, weekly: 20)
            ]),
            t3: BrokerFixture.reachable("beta")
        )

        XCTAssertEqual(decision.model, "native/claude-sonnet-5")
        XCTAssertFalse(decision.degraded, "a measured lane is not a blind pick")
        XCTAssertTrue(try tried(decision, "t3:beta/claude-fable-5").why.contains("has no bound account"))
        let backup = try XCTUnwrap(decision.backups.first { $0.candidate == "t3:beta/claude-fable-5" })
        XCTAssertTrue(backup.why.hasPrefix("headroom unverified"), backup.why)
    }

    /// A later fail-open lane is no better verified than a held quota-blind
    /// expansion, so it must not displace it: rank decides between them.
    func test_anyInstance_unknownHeadroomIsNotDisplacedByALaterFailOpenLane() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3:*/claude-fable-5", "native/claude-sonnet-5"]],
            t3Instances: [
                T3InstanceConfig(id: "beta", name: "Beta", detectedModels: ["claude-fable-5"]),
            ]
        )

        let decision = try decide(policy: policy, oracle: nil, t3: BrokerFixture.reachable("beta"))

        XCTAssertEqual(decision.model, "t3:beta/claude-fable-5")
        XCTAssertTrue(decision.degraded)
    }

    /// After a quota-blind expansion is held, a later fail-open lane is passed
    /// over and the walk goes on to a lane with measured headroom.
    func test_anyInstance_heldBlindLaneSkipsAFailOpenLaneForALaterMeasuredOne() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3:*/claude-fable-5", "native/claude-sonnet-5", "t3:alpha/claude-opus-5"]],
            t3Instances: [
                T3InstanceConfig(id: "beta", name: "Beta", detectedModels: ["claude-fable-5"]),
                T3InstanceConfig(
                    id: "alpha", name: "Alpha", boundAccountId: "acct-a",
                    detectedModels: ["claude-opus-5"]
                ),
            ]
        )

        let decision = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(accounts: [
                // The primary account has no session or weekly reading, so the
                // native lane fails open.
                BrokerFixture.account(session: nil, weekly: nil),
                BrokerFixture.account(id: "acct-a", label: "A", isPrimary: false, session: 10, weekly: 20),
            ]),
            t3: BrokerFixture.reachable("alpha", "beta")
        )

        XCTAssertEqual(decision.model, "t3:alpha/claude-opus-5")
        XCTAssertFalse(decision.degraded, "a measured lane is not a blind pick")
        XCTAssertTrue(try tried(decision, "native/claude-sonnet-5").available, "the skipped lane was available")
    }

    /// Expanding onto an instance the chain also names explicitly must rank it
    /// once, at the earlier position.
    func test_anyInstance_dedupesAgainstAnExplicitCandidateForTheSameInstance() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3:*/claude-fable-5", "t3:alpha/claude-fable-5"]],
            t3Instances: [
                T3InstanceConfig(id: "alpha", name: "Alpha", detectedModels: ["claude-fable-5"])
            ]
        )

        let decision = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(),
            t3: BrokerFixture.reachable("alpha")
        )

        XCTAssertEqual(decision.candidatesTried.map(\.candidate), ["t3:alpha/claude-fable-5"])
    }

    /// A chain that is nothing but a sentinel with nothing to expand onto fails
    /// loud: silently returning no pick would read as a quota event.
    func test_anyInstance_withNothingToExpandOnto_throwsConfigError() {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3:*/claude-fable-5"]],
            t3Instances: []
        )

        XCTAssertThrowsError(try decide(policy: policy, oracle: BrokerFixture.oracle())) { error in
            guard case BrokerError.configError(let message) = error else {
                return XCTFail("expected configError, got \(error)")
            }
            XCTAssertTrue(message.contains("no confirmed execution route"), message)
        }
    }

    /// Rank is not availability: the roomiest lane still loses to its own
    /// cooldown, and the walk falls to the next expanded instance.
    func test_anyInstance_topRankedLaneStillLosesToItsCooldown() throws {
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3:*/claude-fable-5"]],
            t3Instances: [
                T3InstanceConfig(
                    id: "alpha", name: "Alpha", boundAccountId: "acct-a",
                    detectedModels: ["claude-fable-5"]
                ),
                T3InstanceConfig(
                    id: "beta", name: "Beta", boundAccountId: "acct-b",
                    detectedModels: ["claude-fable-5"]
                ),
            ]
        )

        let decision = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(accounts: [
                BrokerFixture.account(id: "acct-a", label: "A", session: 10, weekly: 60),
                BrokerFixture.account(
                    id: "acct-b", label: "B", isPrimary: false, session: 10, weekly: 10
                ),
            ]),
            cooldowns: BrokerFixture.cooldowns(["t3:beta/claude-fable-5": 600]),
            t3: BrokerFixture.reachable("alpha", "beta")
        )

        XCTAssertEqual(decision.model, "t3:alpha/claude-fable-5")
        XCTAssertFalse(try tried(decision, "t3:beta/claude-fable-5").available)
    }

    // MARK: - Effort pass-through

    /// A one-role policy declared with explicit candidates, so a case can vary
    /// the effort each candidate recommends.
    private func effortPolicy(_ chain: [BrokerCandidate]) -> BrokerPolicy {
        BrokerPolicy(
            roles: ["planning": chain],
            t3: BrokerT3Config(instanceByModel: [:], defaultInstance: "claudeAgent"),
            agentModelAliases: ["claude-fable-5": "fable", "claude-opus-5": "opus"]
        )
    }

    func test_winnersEffort_reachesBothTheDecisionAndTheInvocation() throws {
        let native = try decide(
            policy: effortPolicy([
                BrokerCandidate(route: .native, model: "claude-fable-5", effort: .xhigh)
            ]),
            oracle: BrokerFixture.oracle()
        )
        XCTAssertEqual(native.effort, .xhigh)
        XCTAssertEqual(native.invocation, .agent(model: "fable", effort: .xhigh))

        let t3 = try decide(
            policy: effortPolicy([
                BrokerCandidate(
                    route: .t3, instance: "claude_secondary", model: "claude-fable-5", effort: .medium
                )
            ]),
            oracle: BrokerFixture.oracle(),
            t3: BrokerFixture.reachable("claude_secondary")
        )
        XCTAssertEqual(t3.effort, .medium)
        XCTAssertEqual(
            t3.invocation,
            .t3Dispatch(model: "claude-fable-5", instanceId: "claude_secondary", effort: .medium)
        )

        let codex = try decide(
            policy: effortPolicy([
                BrokerCandidate(route: .codex, model: "gpt-5.6-sol", effort: .low)
            ]),
            oracle: BrokerFixture.oracle()
        )
        XCTAssertEqual(codex.effort, .low)
        XCTAssertEqual(codex.invocation, .codexExec(model: "gpt-5.6-sol", effort: .low))

        let codexNativeChild = try decide(
            caller: "codex",
            policy: effortPolicy([
                BrokerCandidate(route: .codex, model: "gpt-5.6-sol", effort: .low)
            ]),
            oracle: BrokerFixture.oracle()
        )
        XCTAssertEqual(codexNativeChild.invocation, .agent(model: "gpt-5.6-sol", effort: .low))
    }

    func test_onlyTheWinnersEffortSurfaces_andAnUnsetEffortStaysNil() throws {
        let policy = effortPolicy([
            BrokerCandidate(route: .native, model: "claude-fable-5", effort: .low),
            BrokerCandidate(route: .native, model: "claude-opus-5", effort: .high),
        ])

        let decision = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(accounts: [BrokerFixture.account(fable: 95)])
        )

        XCTAssertEqual(decision.model, "native/claude-opus-5")
        XCTAssertEqual(decision.effort, .high, "the skipped candidate's effort must not leak")

        let unset = try decide(
            policy: effortPolicy([BrokerCandidate(route: .native, model: "claude-opus-5")]),
            oracle: BrokerFixture.oracle()
        )
        XCTAssertNil(unset.effort)
        XCTAssertNil(unset.invocation.effort)
    }

    func test_effortOnAModelWithNoEffortParameter_isDroppedAtTheDispatchBoundary() throws {
        // A policy the editor never wrote — hand-edited JSON, an import, or a
        // build from before the editor clamped — can hand-carry an effort on
        // Haiku, which has no effort parameter. Nothing unactionable may reach
        // a provider, so the decision and its invocation both come back bare.
        let policy = effortPolicy([
            BrokerCandidate(route: .native, model: "claude-haiku-4-5-20251001", effort: .high)
        ])

        let decision = try decide(policy: policy, oracle: BrokerFixture.oracle())

        XCTAssertEqual(decision.model, "native/claude-haiku-4-5-20251001")
        XCTAssertNil(decision.effort)
        XCTAssertNil(decision.invocation.effort)
        XCTAssertEqual(decision.invocation, .agent(model: "claude-haiku-4-5-20251001"))

        // Fail soft in the other direction: an unrecognised model keeps its
        // effort, because the broker must never guess a model's capabilities.
        let unknown = try decide(
            policy: effortPolicy([BrokerCandidate(route: .codex, model: "vendor/mystery-model", effort: .low)]),
            oracle: BrokerFixture.oracle()
        )
        XCTAssertEqual(unknown.effort, .low)
        XCTAssertEqual(unknown.invocation, .codexExec(model: "vendor/mystery-model", effort: .low))
    }

    func test_forcedDegradedPick_carriesTheForcedCandidatesEffort() throws {
        let policy = effortPolicy([
            BrokerCandidate(route: .native, model: "claude-fable-5", effort: .xhigh),
            BrokerCandidate(route: .native, model: "claude-opus-5", effort: .low),
        ])

        let decision = try decide(policy: policy, oracle: cappedOracle)

        XCTAssertEqual(decision.source, .forcedDegraded)
        XCTAssertEqual(decision.model, "native/claude-fable-5")
        XCTAssertEqual(decision.effort, .xhigh)
        XCTAssertEqual(decision.invocation, .agent(model: "fable", effort: .xhigh))
        XCTAssertFalse(decision.reason.contains("xhigh"), "no reason string reads effort")
    }

    func test_effortNeverChangesAvailabilityOrCooldownKeying() throws {
        // Two entries for the same candidate id differing only in effort are
        // one lane: the cooldown keyed on that id cools both, so the chain
        // falls through to the third candidate.
        let policy = effortPolicy([
            BrokerCandidate(route: .t3, model: "claude-fable-5", effort: .low),
            BrokerCandidate(route: .t3, model: "claude-fable-5", effort: .xhigh),
            BrokerCandidate(route: .native, model: "claude-opus-5"),
        ])

        let cooled = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(),
            cooldowns: BrokerFixture.cooldowns(["t3/claude-fable-5": 600]),
            t3: BrokerFixture.reachable("claudeAgent")
        )

        XCTAssertEqual(cooled.model, "native/claude-opus-5")
        XCTAssertNil(cooled.effort)
        XCTAssertEqual(
            cooled.candidatesTried.filter { $0.candidate == "t3/claude-fable-5" }.count,
            2,
            "both entries are tried, and both are keyed on the effort-free id"
        )
        XCTAssertTrue(
            cooled.candidatesTried.filter { $0.candidate == "t3/claude-fable-5" }
                .allSatisfy { !$0.available && $0.why.contains("in cooldown") },
            "the cooldown gate is blind to effort"
        )

        // Same chain, no cooldown: the top entry wins with its own effort and
        // the same availability verdict it would have had without one.
        let warm = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(),
            t3: BrokerFixture.reachable("claudeAgent")
        )
        XCTAssertEqual(warm.model, "t3/claude-fable-5")
        XCTAssertEqual(warm.effort, .low)
    }

    // MARK: - Unconfigured lanes rank below verified candidates

    /// The shipped `execution` chain, minus the t3 entry that already fails
    /// closed off a T3 host. This is the fresh-install shape.
    private func executionPolicy() -> BrokerPolicy {
        BrokerFixture.policy(
            roles: ["execution": ["codex/gpt-5.6-sol", "native/claude-sonnet-5"]],
            usageLanes: ["codex/gpt-5.6-sol": .chatGPT(labelContains: "codex weekly")]
        )
    }

    func test_codexLaneWithNoChatGPTAccount_losesToTheVerifiedNativeCandidate() throws {
        // The regression this whole change exists for: on a machine that has
        // never connected a ChatGPT account, the codex candidate used to
        // evaluate plainly available and win, handing back a `/codex-exec`
        // invocation for a CLI the user does not have.
        let decision = try decide(
            role: "execution",
            policy: executionPolicy(),
            oracle: BrokerFixture.oracle(chatGPTState: .unavailable)
        )

        XCTAssertEqual(decision.model, "native/claude-sonnet-5")
        XCTAssertEqual(decision.route, .native)
        XCTAssertFalse(decision.degraded, "the winner's own quota was verified")
        let codex = try tried(decision, "codex/gpt-5.6-sol")
        XCTAssertTrue(codex.available, "it stays available — it is demoted, not excluded")
        XCTAssertTrue(codex.why.contains("no configured quota source"))
        XCTAssertTrue(
            codex.why.contains("held back for a source-verified candidate"),
            "the audit row must explain why an available candidate was passed over"
        )
    }

    func test_unconfiguredLaneStillWins_whenNothingVerifiedCanServeTheRole() throws {
        // Demotion, not exclusion: with the native tail capped, the codex
        // candidate is still the answer rather than a forced-degraded pick.
        let decision = try decide(
            role: "execution",
            policy: executionPolicy(),
            oracle: BrokerFixture.oracle(
                accounts: [BrokerFixture.account(session: 99, weekly: 99)],
                chatGPTState: .unavailable
            )
        )

        XCTAssertEqual(decision.model, "codex/gpt-5.6-sol")
        XCTAssertEqual(decision.source, .policy, "a demoted candidate is not a forced pick")
        XCTAssertTrue(decision.degraded, "but it is quota-blind, so it is flagged")
    }

    func test_staleChatGPTOracle_isNotTreatedAsUnconfigured() throws {
        // The narrowness that keeps a configured machine byte-identical: a poll
        // that merely aged out must not migrate execution work onto Claude
        // quota. `.stale` and `.error` both mean the account exists.
        //
        // They are no longer worded alike. Both still keep the rank-1
        // candidate and both are still degraded, but only `.stale` resolves on
        // its own, so only `.stale` reads as missing data; `.error` names the
        // failing poll, because the caller has to act on it rather than wait.
        // Neither may ever read as an account this machine does not have.
        for state in [BrokerQuotaState.stale, .error] {
            let decision = try decide(
                role: "execution",
                policy: executionPolicy(),
                oracle: BrokerFixture.oracle(chatGPTState: state)
            )

            XCTAssertEqual(
                decision.model, "codex/gpt-5.6-sol",
                "\(state) must keep the rank-1 candidate"
            )
            XCTAssertTrue(decision.degraded, "\(state) is still a quota-blind pick")

            let why = try tried(decision, "codex/gpt-5.6-sol").why
            XCTAssertFalse(
                why.contains("no configured quota source"),
                "\(state) proves the account exists and must never read as an absent one"
            )
            switch state {
            case .stale:
                XCTAssertTrue(
                    why.contains("no fresh data"),
                    "stale data resolves on the next poll, so it reads as missing data"
                )
            case .error:
                XCTAssertTrue(
                    why.contains("ChatGPT usage poll is failing"),
                    "a failed poll needs a human, so it must name the fault instead of the symptom"
                )
                XCTAssertFalse(
                    why.contains("no fresh data"),
                    "reporting a failed poll as missing data is the conflation this test now guards"
                )
            default:
                XCTFail("unexpected state \(state) in this fixture")
            }
        }
    }

    func test_freshChatGPTVerdict_isUnaffected() throws {
        // A real verdict still decides the lane in both directions.
        let rows = [OracleSnapshot.ChatGPTRow(label: "Codex weekly", usedPercent: 10)]
        let healthy = try decide(
            role: "execution",
            policy: executionPolicy(),
            oracle: BrokerFixture.oracle(chatGPTRows: rows)
        )
        XCTAssertEqual(healthy.model, "codex/gpt-5.6-sol")
        XCTAssertFalse(healthy.degraded, "a verified lane is not degraded")

        let capped = try decide(
            role: "execution",
            policy: executionPolicy(),
            oracle: BrokerFixture.oracle(
                chatGPTRows: [OracleSnapshot.ChatGPTRow(label: "Codex weekly", usedPercent: 99)]
            )
        )
        XCTAssertEqual(capped.model, "native/claude-sonnet-5")
        XCTAssertFalse(try tried(capped, "codex/gpt-5.6-sol").available)
    }

    func test_chatGPTConfiguredButNotYetPolled_isNotDemoted() throws {
        // The launch window. ChatGPT usage is never restored from cache, so a
        // fully configured machine reports `.unavailable` from launch until its
        // first fetch lands. Demoting there would reroute execution work onto
        // Claude quota once per launch, on the very machines that do have Codex.
        let decision = try decide(
            role: "execution",
            policy: executionPolicy(),
            oracle: BrokerFixture.oracle(chatGPTState: .unavailable, chatGPTConfigured: true)
        )

        XCTAssertEqual(decision.model, "codex/gpt-5.6-sol")
        XCTAssertTrue(decision.degraded, "still quota-blind, just not unconfigured")
    }

    func test_absentOracle_isIgnoranceNotEvidence() throws {
        // No snapshot at all must not demote anything: that is the same mistake
        // as gating a route on a probe that cannot see it. Only a snapshot that
        // positively reports no source demotes.
        let decision = try decide(
            role: "execution",
            policy: executionPolicy(),
            oracle: nil
        )

        XCTAssertEqual(decision.model, "codex/gpt-5.6-sol")
        XCTAssertFalse(
            BrokerEngine.laneSourceUnconfigured(
                for: try XCTUnwrap(BrokerCandidate(id: "codex/gpt-5.6-sol")),
                policy: executionPolicy(),
                oracle: nil
            )
        )
    }

    func test_demotedLoser_isVisibleInTheDecisionNotJustTheTriedRow() throws {
        // `reason` is what RecentPick and the popover surface, so a permanent
        // routing change must be legible there too.
        let decision = try decide(
            role: "execution",
            policy: executionPolicy(),
            oracle: BrokerFixture.oracle(chatGPTState: .unavailable)
        )

        XCTAssertEqual(decision.model, "native/claude-sonnet-5")
        XCTAssertEqual(
            decision.candidatesTried.map(\.candidate),
            ["codex/gpt-5.6-sol", "native/claude-sonnet-5"],
            "the passed-over candidate stays in the audit trail"
        )
        XCTAssertTrue(
            try tried(decision, "codex/gpt-5.6-sol").why.contains("held back"),
            "and its row says it was held back rather than rejected"
        )
    }

    func test_nativeCandidate_isNeverDemotedEvenWhenMappedToAnAbsentLane() throws {
        // `native` is invocable by construction, so a user-authored lane
        // mapping must not demote it — in the walk or in the forced fallback,
        // which is route-blind and would otherwise disagree with the walk.
        let policy = BrokerFixture.policy(
            roles: ["execution": ["native/claude-sonnet-5", "native/claude-opus-5"]],
            usageLanes: ["native/claude-sonnet-5": .chatGPT(labelContains: "codex weekly")]
        )
        let oracle = BrokerFixture.oracle(chatGPTState: .unavailable)

        XCTAssertFalse(
            BrokerEngine.laneSourceUnconfigured(
                for: try XCTUnwrap(BrokerCandidate(id: "native/claude-sonnet-5")),
                policy: policy,
                oracle: oracle
            )
        )
        let decision = try decide(role: "execution", policy: policy, oracle: oracle)
        XCTAssertEqual(decision.model, "native/claude-sonnet-5", "rank 1 keeps its rank")

        // Same answer on the forced path, with every native pool capped.
        let forced = try decide(
            role: "execution",
            policy: policy,
            oracle: BrokerFixture.oracle(
                accounts: [BrokerFixture.account(session: 99, weekly: 99)],
                chatGPTState: .unavailable
            )
        )
        XCTAssertEqual(forced.source, .forcedDegraded)
        XCTAssertEqual(forced.model, "native/claude-sonnet-5")
    }

    func test_unmappedCandidate_isNotDemoted() throws {
        // Absence of a `usage_lanes` entry is a policy gap, not a quota event:
        // an unmapped codex candidate keeps winning on rank alone.
        let unmapped = BrokerFixture.policy(
            roles: ["execution": ["codex/gpt-5.6-sol", "native/claude-sonnet-5"]]
        )
        let decision = try decide(
            role: "execution",
            policy: unmapped,
            oracle: BrokerFixture.oracle(chatGPTState: .unavailable)
        )

        XCTAssertEqual(decision.model, "codex/gpt-5.6-sol")
        XCTAssertFalse(decision.degraded)
    }

    func test_mappedT3LaneWithNoVerdict_isFlaggedFailOpen() throws {
        // Previously only `.claudeAccount` lanes were flagged; a ChatGPT-mapped
        // t3 lane reported a quota-blind pick as if it were verified.
        let policy = BrokerFixture.policy(
            roles: ["execution": ["t3/gpt-5.6-sol"]],
            usageLanes: ["t3/gpt-5.6-sol": .chatGPT(labelContains: "codex weekly")]
        )
        let decision = try decide(
            role: "execution",
            policy: policy,
            oracle: BrokerFixture.oracle(chatGPTState: .stale),
            t3: BrokerFixture.reachable("claudeAgent")
        )

        XCTAssertEqual(decision.model, "t3/gpt-5.6-sol")
        XCTAssertTrue(decision.degraded, "reachable is not the same as verified")
    }

    func test_forcedDegraded_prefersACandidateWithAConfiguredQuotaSource() throws {
        // Nothing is available, so the fallback runs: the rank-1 lane is cooled
        // AND has no configured quota source, while the rank-2 candidate is
        // merely capped. Forcing the cooled ChatGPT lane on a machine with no
        // ChatGPT account hands back an unactionable pick; the capped native
        // candidate is the better thing to force.
        let policy = executionPolicy()
        let decision = try decide(
            role: "execution",
            policy: policy,
            oracle: BrokerFixture.oracle(
                accounts: [BrokerFixture.account(session: 99, weekly: 99)],
                chatGPTState: .unavailable
            ),
            cooldowns: BrokerFixture.cooldowns(["codex/gpt-5.6-sol": 600])
        )

        XCTAssertEqual(decision.source, .forcedDegraded)
        XCTAssertEqual(decision.model, "native/claude-sonnet-5")
        XCTAssertTrue(decision.degraded)
    }

    func test_forcedDegraded_stillFallsBackToAnUnconfiguredCandidate() throws {
        // The preference is a preference, not a filter: when the unconfigured
        // lane is the only invocable candidate, it is still forced.
        let policy = BrokerFixture.policy(
            roles: ["execution": ["codex/gpt-5.6-sol"]],
            usageLanes: ["codex/gpt-5.6-sol": .chatGPT(labelContains: "codex weekly")]
        )
        let decision = try decide(
            role: "execution",
            policy: policy,
            oracle: BrokerFixture.oracle(chatGPTState: .unavailable),
            cooldowns: BrokerFixture.cooldowns(["codex/gpt-5.6-sol": 600])
        )

        XCTAssertEqual(decision.source, .forcedDegraded)
        XCTAssertEqual(decision.model, "codex/gpt-5.6-sol")
    }

    func test_claudeLaneWithAccountsPresent_isNeverUnconfigured() throws {
        // An unresolvable matcher is a misconfiguration, not an absent source:
        // an unbound `claude_secondary` keeps its rank rather than being
        // demoted behind the rest of the chain.
        let policy = BrokerFixture.policy(
            roles: ["planning": ["t3:claude_secondary/claude-fable-5", "native/claude-opus-5"]],
            t3Instances: [T3InstanceConfig(id: "claude_secondary", name: "Claude (second account)")],
            usageLanes: [
                "t3:claude_secondary/claude-fable-5": .claudeAccount(
                    accountId: nil, labelContains: nil, isPrimary: nil
                )
            ]
        )
        let decision = try decide(
            policy: policy,
            oracle: BrokerFixture.oracle(),
            t3: BrokerFixture.reachable("claude_secondary")
        )

        XCTAssertEqual(decision.model, "t3:claude_secondary/claude-fable-5")
        XCTAssertTrue(decision.degraded, "unresolvable still means quota-blind")
    }

    // MARK: - Caller intake validation

    func test_malformedCaller_isRejectedBeforeItReachesAnySink() {
        // The broker port is loopback but unauthenticated, and the resolved
        // caller is echoed into the decision, rendered, and persisted.
        let policy = BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]])
        let malformed = [
            "claude code",                        // whitespace
            "claude/code",                        // splits a candidate id
            "claude:code",                        // splits a route qualifier
            "claude\u{202E}edoc",                 // bidi override
            "claude\ncode",                       // newline
            String(repeating: "a", count: 65),    // over the length cap
        ]

        for caller in malformed {
            XCTAssertThrowsError(
                try decide(caller: caller, policy: policy, oracle: BrokerFixture.oracle()),
                "'\(caller)' must be rejected"
            ) { error in
                guard case BrokerError.malformedCaller = error else {
                    return XCTFail("expected malformedCaller for '\(caller)', got \(error)")
                }
            }
        }
    }

    func test_malformedCallerMessage_neverEchoesRawControlCharacters() {
        let policy = BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]])

        XCTAssertThrowsError(
            try decide(caller: "evil\u{202E}\u{0007}", policy: policy, oracle: BrokerFixture.oracle())
        ) { error in
            let message = (error as? BrokerError)?.errorDescription ?? ""
            XCTAssertTrue(message.contains("evil??"), "unsafe scalars are replaced, got: \(message)")
            XCTAssertFalse(message.unicodeScalars.contains { $0.properties.isDefaultIgnorableCodePoint })
            XCTAssertFalse(message.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })
        }
    }

    func test_redactedCaller_boundsCombiningMarksNotJustGraphemes() {
        // A grapheme-counted prefix would bound the visible length while
        // letting one Character carry unbounded combining marks — none of which
        // are control, newline, or default-ignorable, so none get replaced.
        let zalgo = "a" + String(repeating: "\u{0301}", count: 5_000)
        let redacted = BrokerPolicy.redactedCaller(zalgo)

        XCTAssertLessThanOrEqual(
            redacted.unicodeScalars.count,
            BrokerPolicy.maxCallerLength,
            "truncation must count scalars, not Characters"
        )
    }

    func test_policyDeclaredCaller_survivesIntakeEvenIfUnusual() throws {
        // Hand-authored policy is user config, at the same trust level as an
        // instance name — the charset rule exists for unauthenticated port
        // input, and there is no callers editor to author ids through yet.
        let declared = "my harness"
        let policy = BrokerFixture.policy(
            roles: ["planning": ["native/claude-fable-5"]],
            callers: [declared: BrokerCallerPolicy(routes: [.native])]
        )

        let decision = try decide(caller: declared, policy: policy, oracle: BrokerFixture.oracle())
        XCTAssertEqual(decision.caller, declared)

        // An undeclared id with the same shape is still rejected.
        XCTAssertThrowsError(
            try decide(caller: "other harness", policy: policy, oracle: BrokerFixture.oracle())
        ) { error in
            guard case BrokerError.malformedCaller = error else {
                return XCTFail("expected malformedCaller, got \(error)")
            }
        }
    }

    func test_wellFormedCallers_stillResolve() throws {
        let policy = BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]])

        // Both contract callers, the omitted default, and a plausible
        // third-party id all survive intake.
        for caller in [nil, "claude-code", "codex", "some_other.harness-3"] as [String?] {
            let decision = try decide(
                caller: caller,
                policy: policy,
                oracle: BrokerFixture.oracle()
            )
            XCTAssertEqual(decision.caller, caller ?? BrokerPolicy.defaultCaller)
        }
    }
}

/// Ranking must read the same text the gates read. `laneVerdict` matches a
/// lane's needle against `ChatGPTRow.matchText` so an account-scoped lane can
/// name its account; `headroom` matched the bare row label, so such a lane
/// gated correctly but ranked as "unknown" and sorted below every instance
/// with a number, even one at full quota.
@MainActor
final class BrokerChatGPTHeadroomTests: XCTestCase {
    private func candidate(_ id: String) -> BrokerCandidate {
        BrokerFixture.candidates([id])[0]
    }

    func test_headroom_matchesTheAccountScopedNeedleTheGatesMatch() throws {
        let lane = BrokerUsageLane.chatGPT(labelContains: "work-account")
        let policy = BrokerFixture.policy(
            roles: ["execution": ["codex/gpt-5.6-sol"]],
            usageLanes: ["codex/gpt-5.6-sol": lane]
        )
        let oracle = BrokerFixture.oracle(chatGPTRows: [
            .init(label: "Codex weekly", usedPercent: 30, windowRole: .chatGPTWeekly, account: "work-account"),
            .init(label: "Codex weekly", usedPercent: 90, windowRole: .chatGPTWeekly, account: "personal-account"),
        ])

        let headroom = BrokerEngine.headroom(
            for: candidate("codex/gpt-5.6-sol"),
            policy: policy,
            oracle: oracle,
            now: BrokerFixture.now
        )

        XCTAssertEqual(headroom, 70, "Only the named account's rows may set the rank")
    }

    func test_headroom_withoutANeedleStillTakesTheWorstRowAcrossAccounts() throws {
        let policy = BrokerFixture.policy(
            roles: ["execution": ["codex/gpt-5.6-sol"]],
            usageLanes: ["codex/gpt-5.6-sol": .chatGPT(labelContains: nil)]
        )
        let oracle = BrokerFixture.oracle(chatGPTRows: [
            .init(label: "Codex weekly", usedPercent: 30, account: "work-account"),
            .init(label: "Codex weekly", usedPercent: 90, account: "personal-account"),
        ])

        XCTAssertEqual(
            BrokerEngine.headroom(
                for: candidate("codex/gpt-5.6-sol"),
                policy: policy,
                oracle: oracle,
                now: BrokerFixture.now
            ),
            10
        )
    }

    /// A row from a snapshot written before ChatGPT became multi-account has no
    /// account, so its bare label must still match.
    func test_headroom_matchesRowsWithoutAnAccount() throws {
        let policy = BrokerFixture.policy(
            roles: ["execution": ["codex/gpt-5.6-sol"]],
            usageLanes: ["codex/gpt-5.6-sol": .chatGPT(labelContains: "codex weekly")]
        )
        let oracle = BrokerFixture.oracle(chatGPTRows: [
            .init(label: "Codex weekly", usedPercent: 40)
        ])

        XCTAssertEqual(
            BrokerEngine.headroom(
                for: candidate("codex/gpt-5.6-sol"),
                policy: policy,
                oracle: oracle,
                now: BrokerFixture.now
            ),
            60
        )
    }
}
