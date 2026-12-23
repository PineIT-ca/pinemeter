//
//  BrokerT3ProviderStatusTests.swift
//  PinemeterTests
//
//  The T3 provider status gate: reachability says a T3 server answers, the
//  provider snapshot says whether the instance behind a route can run a task
//  and lists the model. Disabled, not installed, error, not authenticated and
//  model-not-listed refuse a lane with guidance; an absent, unknown-time, stale
//  or future-dated snapshot changes nothing. The Go engine has the same gate and
//  the five `BrokerT3ProviderStatusTests` golden worlds pin the two together.
//

import XCTest
@testable import Pinemeter

final class BrokerT3ProviderStatusTests: XCTestCase {
    private let now = BrokerFixture.now

    // MARK: - Helpers

    private func provider(
        enabled: Bool = true,
        installed: Bool = true,
        status: String = "ready",
        auth: String = "authenticated",
        models: [String] = ["model-a"],
        checkedAt: Date? = BrokerFixture.now.addingTimeInterval(-30 * 60)
    ) -> T3Provider {
        T3Provider(
            enabled: enabled, installed: installed, status: status, auth: auth,
            models: models, checkedAt: checkedAt
        )
    }

    private func live(
        _ provider: T3Provider?, reachable: Bool = true, why: String = "http 200"
    ) -> T3Liveness {
        T3Liveness(reachable: reachable, why: why, provider: provider)
    }

    private func lane(_ instance: String) -> String { "t3:\(instance)/model-a" }

    private func makePolicy(_ instances: [String], chain: [String]? = nil) -> BrokerPolicy {
        BrokerFixture.policy(
            roles: ["review": chain ?? instances.map(lane)],
            t3: BrokerT3Config(instanceByModel: [:], defaultInstance: instances[0]),
            t3Instances: instances.map { T3InstanceConfig(id: $0, name: $0) },
            agentModelAliases: [:]
        )
    }

    private func pick(_ policy: BrokerPolicy, _ t3: [String: T3Liveness]) throws -> BrokerDecision {
        try recordedDecide(
            role: "review", caller: nil, policy: policy, oracle: nil,
            cooldowns: [:], now: now, t3: t3
        )
    }

    private func tried(_ decision: BrokerDecision, _ candidate: String) throws -> BrokerCandidateTried {
        try XCTUnwrap(
            decision.candidatesTried.first { $0.candidate == candidate },
            "no candidatesTried row for \(candidate)"
        )
    }

    // MARK: - Refusals

    func test_refusedProviderLanesAreSkippedAndNeverBackups() throws {
        let names = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta"]
        let decision = try pick(makePolicy(names), [
            "alpha": live(provider(enabled: false, installed: false, status: "disabled", auth: "unknown")),
            "beta": live(provider(installed: false)),
            "gamma": live(provider(status: "error")),
            "delta": live(provider(auth: "unauthenticated")),
            "epsilon": live(provider(models: ["model-b", "model-c"])),
            "zeta": live(provider()),
            "eta": live(provider(models: ["model-a", "model-d"])),
        ])

        XCTAssertEqual(decision.model, "t3:zeta/model-a")
        XCTAssertFalse(decision.degraded)
        let expectations: [(String, String, BrokerCandidateResolution)] = [
            ("alpha", "t3 provider disabled: instance \"alpha\" is disabled in T3 Code", .operatorAction),
            ("beta", "t3 provider not installed: instance \"beta\" has no executable in T3 Code", .operatorAction),
            ("gamma", "t3 provider error: instance \"gamma\" reports an error status in T3 Code", .operatorAction),
            ("delta", "t3 provider unauthenticated: instance \"delta\" is not authenticated in T3 Code", .operatorAction),
            ("epsilon", "t3 model not listed: instance \"epsilon\" does not list model \"model-a\" in T3 Code", .configuration),
        ]
        for (instance, why, resolution) in expectations {
            let row = try tried(decision, lane(instance))
            XCTAssertFalse(row.available, instance)
            XCTAssertEqual(row.why, why, instance)
            XCTAssertEqual(row.resolution, resolution, instance)
        }
        XCTAssertEqual(decision.backups.map(\.candidate), [lane("eta")], "a refused lane is never offered as a backup")
    }

    func test_aRefusedLaneIsNeverForced() throws {
        XCTAssertThrowsError(try pick(
            makePolicy(["alpha"]), ["alpha": live(provider(models: ["model-b"]))]
        )) { error in
            guard case BrokerError.configError(let message) = error else {
                return XCTFail("expected configError, got \(error)")
            }
            XCTAssertTrue(message.contains("has no candidates invocable by caller"), message)
        }
    }

    func test_overrideOntoARefusedLaneIsUnavailable() throws {
        let policy = makePolicy(["alpha", "beta"])
        let t3 = ["alpha": live(provider(auth: "unauthenticated")), "beta": live(provider())]
        XCTAssertThrowsError(try recordedDecideOverride(
            role: "review", caller: nil, overrideCandidate: lane("alpha"), policy: policy,
            oracle: nil, cooldowns: [:], now: now, t3: t3
        )) { error in
            guard case BrokerError.overrideUnavailable(_, let reasons, _) = error else {
                return XCTFail("expected overrideUnavailable, got \(error)")
            }
            XCTAssertEqual(reasons, ["t3 provider unauthenticated: instance \"alpha\" is not authenticated in T3 Code"])
            XCTAssertTrue(
                error.localizedDescription.hasSuffix(
                    "Fix the instance in T3 Code, then choose Refresh in Pinemeter and retry, "
                        + "or omit override_candidate to use a route available here."
                ),
                error.localizedDescription
            )
        }
    }

    func test_overrideActions_forProviderRefusals() {
        func action(_ details: String) -> String {
            BrokerError.overrideUnavailable(candidate: "t3:alpha/model-a", reasons: [details], recoveryAttempted: false)
                .localizedDescription
        }
        XCTAssertTrue(action("t3 provider disabled: instance \"alpha\" is disabled in T3 Code")
            .contains("Fix the instance in T3 Code, then choose Refresh in Pinemeter and retry"))
        XCTAssertTrue(action("t3 model not listed: instance \"alpha\" does not list model \"m\" in T3 Code")
            .contains("Name a model the instance lists in T3 Code"))
        XCTAssertTrue(action("t3 unreachable: connect failed; t3 provider disabled: instance \"alpha\" is disabled in T3 Code")
            .contains("Open T3 Code, then retry."))
    }

    // MARK: - Fail open

    func test_unknownStaleOrFutureSnapshotsFailOpen() throws {
        let policy = makePolicy(["alpha", "beta", "gamma", "delta"])
        let decision = try pick(policy, [
            "alpha": live(provider(enabled: false, installed: false, status: "disabled", auth: "unknown", checkedAt: nil)),
            "beta": live(provider(
                enabled: false, installed: false, status: "disabled", auth: "unknown",
                checkedAt: now.addingTimeInterval(-4 * 24 * 3600)
            )),
            "gamma": live(provider(auth: "unauthenticated", checkedAt: now.addingTimeInterval(600))),
            "delta": live(provider()),
        ])
        XCTAssertEqual(decision.model, "t3:alpha/model-a")
        XCTAssertEqual(try tried(decision, lane("alpha")).why, "t3 reachable (http 200)")
        XCTAssertEqual(decision.backups.map(\.candidate), [lane("beta"), lane("gamma")])
        XCTAssertEqual(decision.backups.map(\.why), ["next in chain", "next in chain"])
    }

    func test_snapshotStalenessBoundaries() {
        func stale(_ offset: TimeInterval?) -> Bool {
            provider(checkedAt: offset.map { now.addingTimeInterval($0) }).isStale(now: now)
        }
        XCTAssertTrue(stale(nil), "an unknown time is stale")
        XCTAssertFalse(stale(-60))
        XCTAssertFalse(stale(-T3Provider.maxAge), "exactly at the maximum age is still fresh")
        XCTAssertTrue(stale(-T3Provider.maxAge - 1))
        XCTAssertFalse(stale(T3Provider.futureSkew), "within the clock skew is fresh")
        XCTAssertTrue(stale(T3Provider.futureSkew + 1))
        XCTAssertEqual(T3Provider.maxAge, 86_400)
        XCTAssertEqual(T3Provider.futureSkew, 300)
    }

    func test_modelListIsUnknownWhenEmptyAndExactWhenPresent() throws {
        let policy = makePolicy(["alpha"])
        let c = try XCTUnwrap(BrokerCandidate(id: lane("alpha")))
        func available(_ models: [String]) -> Bool {
            BrokerEngine.evaluate(
                candidate: c, policy: policy, oracle: nil,
                block: BrokerOracleBlock.absent, cooldowns: [:], now: now,
                t3: ["alpha": live(provider(models: models))]
            ).available
        }
        XCTAssertTrue(available([]), "an empty model list is unknown, not 'serves nothing'")
        XCTAssertTrue(available(["model-b", "model-a"]))
        XCTAssertFalse(available(["model-b"]))
        XCTAssertFalse(available(["model-a-pro"]), "a prefix is not a listing")
    }

    // MARK: - Ordering against the other T3 gates

    func test_reachabilityGuidanceIsUnchangedByASnapshot() throws {
        let policy = makePolicy(["alpha", "beta", "gamma", "delta", "epsilon"])
        let decision = try pick(policy, [
            "alpha": live(
                provider(enabled: false, installed: false, status: "disabled", auth: "unknown"),
                reachable: false, why: "connect failed"
            ),
            "gamma": live(provider()),
            "delta": live(provider()),
            "epsilon": live(provider()),
        ])
        XCTAssertEqual(decision.model, "t3:gamma/model-a")
        let down = try tried(decision, lane("alpha"))
        XCTAssertEqual(down.why, "t3 unreachable: connect failed")
        XCTAssertEqual(down.resolution, .operatorAction)
        let unprobed = try tried(decision, lane("beta"))
        XCTAssertTrue(unprobed.why.hasPrefix("t3 signal absent for instance \"beta\""), unprobed.why)
        XCTAssertNil(unprobed.resolution, "a configured instance that has not been probed yet gives no resolution")
        XCTAssertEqual(decision.backups.map(\.candidate), [lane("delta"), lane("epsilon")])
    }

    func test_providerRefusalPrecedesInferHealth() {
        let c = BrokerCandidate(route: .t3, instance: "pi", model: "default")
        let policy = BrokerFixture.policy(
            roles: ["review": [c.id]],
            t3Instances: [T3InstanceConfig(id: "pi", name: "pi")],
            agentModelAliases: [:]
        )
        let evaluation = BrokerEngine.evaluate(
            candidate: c, policy: policy, oracle: nil, block: BrokerOracleBlock.absent,
            cooldowns: [:], now: now,
            t3: ["pi": live(provider(auth: "unauthenticated", models: ["default"]))]
        )
        XCTAssertFalse(evaluation.available)
        XCTAssertTrue(evaluation.providerRefused)
        XCTAssertTrue(evaluation.why.hasPrefix("t3 provider unauthenticated"), evaluation.why)
    }

    func test_attachingAProviderKeepsTheProbeResult() {
        let base = T3Liveness(reachable: true, why: "http 200")
        XCTAssertNil(base.provider)
        let attached = base.attaching(provider())
        XCTAssertEqual(attached.reachable, true)
        XCTAssertEqual(attached.why, "http 200")
        XCTAssertEqual(attached.provider, provider())
        XCTAssertNil(attached.attaching(nil).provider)
    }
}
