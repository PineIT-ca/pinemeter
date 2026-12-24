//
//  BrokerCodexLoginTests.swift
//  PinemeterTests
//
//  The Codex login gate (#493): a provider can revoke a login while T3 keeps
//  recording it as authenticated, so a confirmed `401` to the CLI token refuses
//  both Codex lanes. The Go engine has the same gate, and the golden worlds
//  recorded here pin the two together.
//

import XCTest
@testable import Pinemeter

final class BrokerCodexLoginTests: XCTestCase {
    private let now = BrokerFixture.now
    private let direct = "codex/model-a"
    private let viaT3 = "t3:codex/model-a"
    private let other = "t3:alpha/model-a"

    // MARK: - Helpers

    private func reading(
        _ state: CodexLoginReading.State = .refused,
        age: TimeInterval = 5 * 60,
        home: String? = nil
    ) -> CodexLoginReading {
        CodexLoginReading(state: state, checkedAt: now.addingTimeInterval(-age), home: home)
    }

    private func oracle(_ login: CodexLoginReading?) -> OracleSnapshot {
        OracleSnapshot(
            generatedAt: now, accounts: [], chatGPTState: .unavailable, chatGPTRows: [],
            codexLogin: login
        )
    }

    private func makePolicy(chain: [String]? = nil, driver: String? = nil) -> BrokerPolicy {
        BrokerFixture.policy(
            roles: ["review": chain ?? [direct, viaT3, other]],
            t3: BrokerT3Config(instanceByModel: [:], defaultInstance: "alpha"),
            t3Instances: [
                T3InstanceConfig(id: "codex", name: "codex", driver: driver),
                T3InstanceConfig(id: "alpha", name: "alpha"),
            ],
            agentModelAliases: [:]
        )
    }

    /// The world of the incident: T3 reachable, and its half-hour-old cache
    /// still says both instances are authenticated.
    private func liveness(codexHome: String? = nil, auth: String = "authenticated") -> [String: T3Liveness] {
        func entry(_ home: String?, _ auth: String) -> T3Liveness {
            T3Liveness(reachable: true, why: "http 200", provider: T3Provider(
                enabled: true, installed: true, status: "ready", auth: auth, models: ["model-a"],
                checkedAt: now.addingTimeInterval(-30 * 60), codexHome: home
            ))
        }
        return ["codex": entry(codexHome, auth), "alpha": entry(nil, "authenticated")]
    }

    private func decide(
        _ login: CodexLoginReading?,
        policy: BrokerPolicy? = nil,
        cooldowns: [String: Date] = [:],
        t3: [String: T3Liveness]? = nil
    ) throws -> BrokerDecision {
        try BrokerEngine.decide(
            role: "review", caller: nil, policy: policy ?? makePolicy(), oracle: oracle(login),
            cooldowns: cooldowns, now: now, t3: t3 ?? liveness()
        )
    }

    // MARK: - Routing

    func test_refusedLoginSkipsBothCodexLanesAndOffersNeitherAsABackup() throws {
        let decision = try recordedDecide(
            role: "review", caller: nil, policy: makePolicy(), oracle: oracle(reading()),
            cooldowns: [:], now: now, t3: liveness()
        )

        XCTAssertEqual(decision.model, other)
        XCTAssertEqual(decision.backups, [])
        for lane in [direct, viaT3] {
            let row = try XCTUnwrap(decision.candidatesTried.first { $0.candidate == lane })
            XCTAssertFalse(row.available)
            XCTAssertEqual(row.why, CodexLoginReading.refusalReason)
            XCTAssertEqual(row.resolution, .operatorAction)
        }
    }

    func test_noRefusalLeavesTheLanesAlone() throws {
        XCTAssertEqual(try decide(nil).model, direct)
        XCTAssertEqual(try decide(reading(.ok)).model, direct)
    }

    func test_aRefusalNothingConfirmedForADayLapses() throws {
        XCTAssertEqual(try decide(reading(age: CodexLoginReading.maxAge)).model, other)
        XCTAssertEqual(try decide(reading(age: CodexLoginReading.maxAge + 1)).model, direct)
        XCTAssertEqual(try decide(reading(age: -CodexLoginReading.futureSkew - 1)).model, direct)
    }

    func test_anInstanceOnAnotherHomeOrDriverIsNotGated() throws {
        let chain = makePolicy(chain: [viaT3, other])
        let refused = reading(home: "/home/dev/.codex")

        XCTAssertEqual(
            try decide(refused, policy: chain, t3: liveness(codexHome: "/home/dev/other-codex")).model, viaT3
        )
        XCTAssertEqual(
            try decide(refused, policy: chain, t3: liveness(codexHome: "/home/dev/.codex/")).model, other
        )
        // T3 naming no home, or the reading having none, leaves the gate on.
        XCTAssertEqual(try decide(refused, policy: chain).model, other)
        XCTAssertEqual(
            try decide(reading(), policy: chain, t3: liveness(codexHome: "/home/dev/other-codex")).model, other
        )
        XCTAssertEqual(
            try decide(refused, policy: makePolicy(chain: [viaT3, other], driver: "claudeAgent")).model, viaT3
        )
    }

    func test_aCooledRefusedLaneIsNotOfferedAsABackup() throws {
        let decision = try decide(reading(), cooldowns: [direct: now.addingTimeInterval(600)])

        XCTAssertEqual(decision.model, other)
        XCTAssertEqual(decision.backups, [])
        // Waiting out the cooldown would not help, so the row says sign in.
        XCTAssertEqual(
            decision.candidatesTried.first { $0.candidate == direct }?.why,
            CodexLoginReading.refusalReason
        )
    }

    func test_overrideOntoACooledRefusedLaneStillAsksForASignIn() {
        XCTAssertThrowsError(try recordedDecideOverride(
            role: "review", caller: nil, overrideCandidate: direct, policy: makePolicy(),
            oracle: oracle(reading()), cooldowns: [direct: now.addingTimeInterval(600)],
            now: now, t3: liveness()
        )) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("A person has to sign in to Codex again on this host"), message)
            XCTAssertFalse(message.contains("cooldown"), message)
        }
    }

    func test_recoveryBringsTheLaneBackAndLeavesAHandCooldownInPlace() throws {
        let cooled = [direct: now.addingTimeInterval(600)]

        for login in [reading(.ok), nil, reading(age: CodexLoginReading.maxAge + 1)] {
            let decision = try decide(login, cooldowns: cooled)
            XCTAssertEqual(decision.model, viaT3)
            let row = try XCTUnwrap(decision.candidatesTried.first { $0.candidate == direct })
            XCTAssertTrue(row.why.contains("cooldown"), row.why)
        }
    }

    func test_overrideOntoARefusedLaneAsksForASignIn() throws {
        for lane in [viaT3, direct] {
            XCTAssertThrowsError(try recordedDecideOverride(
                role: "review", caller: nil, overrideCandidate: lane, policy: makePolicy(),
                oracle: oracle(reading()), cooldowns: [:], now: now, t3: liveness()
            )) { error in
                let message = error.localizedDescription
                XCTAssertTrue(message.contains("codex sign-in needed"), message)
                XCTAssertTrue(message.contains("A person has to sign in to Codex again on this host"), message)
            }
        }
    }

    /// The sign-in also outranks reachability: starting T3 would not bring the
    /// lane back. These calls are not recorded, so they add no golden world;
    /// `TestOverrideOntoAnUnreachableRefusedLaneAsksForASignIn` is the Go side.
    func test_overrideOntoAnUnreachableRefusedLaneAsksForASignIn() {
        func message(_ login: CodexLoginReading?, _ t3: [String: T3Liveness]) -> String {
            var text = ""
            XCTAssertThrowsError(try BrokerEngine.decideOverride(
                role: "review", caller: nil, overrideCandidate: viaT3, policy: makePolicy(),
                oracle: oracle(login), cooldowns: [:], now: now, t3: t3
            )) { text = $0.localizedDescription }
            return text
        }

        let worlds: [(t3: [String: T3Liveness], why: String)] = [
            (["codex": T3Liveness(reachable: false, why: "connection refused")], "t3 unreachable"),
            ([:], "t3 signal absent"),
        ]
        for world in worlds {
            let refused = message(reading(), world.t3)
            XCTAssertTrue(refused.contains(CodexLoginReading.refusalReason), refused)
            XCTAssertFalse(refused.contains(world.why), refused)

            // Without the refusal the same world fails on reachability.
            let accepted = message(reading(.ok), world.t3)
            XCTAssertTrue(accepted.contains(world.why), accepted)
            XCTAssertFalse(accepted.contains("codex sign-in needed"), accepted)
        }
    }

    func test_aRefusedLaneIsNeverForced() {
        XCTAssertThrowsError(try recordedDecide(
            role: "review", caller: nil, policy: makePolicy(chain: [direct, viaT3]),
            oracle: oracle(reading()), cooldowns: [:], now: now, t3: liveness()
        )) { error in
            XCTAssertTrue(error.localizedDescription.hasSuffix(CodexLoginReading.refusalReason))
        }
    }

    // MARK: - Status

    func test_statusNamesTheReadingItRestsOn() {
        func status(_ login: CodexLoginReading?, t3: [String: T3Liveness], instance: String = "codex")
            -> BrokerLoginStatus {
            BrokerEngine.loginStatus(
                instance: instance, policy: makePolicy(), login: login,
                provider: t3[instance]?.provider, now: now
            )
        }

        let refused = status(reading(), t3: liveness())
        XCTAssertEqual(refused.state, .refused)
        XCTAssertEqual(refused.source, .cliTokenPoll)
        XCTAssertEqual(refused.ageSeconds, 300)

        // T3's `authenticated` is never enough for the polled login.
        XCTAssertEqual(status(nil, t3: liveness()), .unknown)
        XCTAssertEqual(status(reading(.ok), t3: liveness()).source, .cliTokenPoll)
        XCTAssertEqual(status(reading(.ok), t3: liveness()).state, .ok)

        let signedOut = status(reading(.ok), t3: liveness(auth: "unauthenticated"))
        XCTAssertEqual(signedOut.state, .refused)
        XCTAssertEqual(signedOut.source, .t3Cache)

        let cached = status(reading(), t3: liveness(), instance: "alpha")
        XCTAssertEqual(cached.state, .ok)
        XCTAssertEqual(cached.source, .t3Cache)

        XCTAssertEqual(BrokerEngine.codexLoginStatus(nil, now: now), .unknown)
        XCTAssertEqual(BrokerEngine.codexLoginStatus(reading(), now: now).state, .refused)
    }

    func test_downAndUpDoNotClearARefusal() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinemeter-codex-login-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = now
        let service = BrokerService(
            policy: BrokerFixture.policy(roles: ["review": [direct, "native/claude-sonnet-5"]]),
            cooldownStore: BrokerCooldownStore(
                storeDirectory: directory,
                cliCooldownsURL: directory.appendingPathComponent("cli.json"),
                now: { clock }
            ),
            auditStore: BrokerAuditStore(storeDirectory: directory),
            outcomeStore: BrokerOutcomeStore(storeDirectory: directory),
            instructionCheckStore: InstructionCheckStore(storeDirectory: directory),
            now: { clock }
        )
        await service.updateOracleSnapshot(oracle(reading()))

        try await service.down(target: direct, minutes: 5)
        _ = try await service.up(target: direct)

        let status = await service.status()
        XCTAssertEqual(status.codexLogin.state, .refused)
        let pick = try await service.pick(role: "review", caller: nil)
        XCTAssertEqual(pick.model, "native/claude-sonnet-5")
    }

    // MARK: - Tracker

    private func login(_ token: String, expiresIn: TimeInterval = 3600) -> CodexCLILogin {
        CodexCLILogin(
            accessToken: CLIAccessToken(token), accountId: "account-a", chatgptUserId: "user-a",
            planType: nil, email: nil, expiresAt: now.addingTimeInterval(expiresIn)
        )
    }

    func test_onlyADifferentUnexpiredTokenDropsARefusal() {
        var tracker = CodexLoginTracker()
        tracker.record(.refused(tokenDigest: login("first").accessToken.digest, home: nil), at: now)

        XCTAssertFalse(tracker.observe(nil, now: now))
        XCTAssertFalse(tracker.observe(login("first"), now: now))
        XCTAssertFalse(tracker.observe(login("second", expiresIn: -1), now: now))
        XCTAssertEqual(tracker.reading?.state, .refused)

        XCTAssertTrue(tracker.observe(login("second"), now: now))
        XCTAssertNil(tracker.reading)
    }

    func test_anAcceptedPollReplacesARefusal() {
        var tracker = CodexLoginTracker()
        let digest = login("first").accessToken.digest
        tracker.record(.refused(tokenDigest: digest, home: nil), at: now)
        tracker.record(.accepted(tokenDigest: digest, home: nil), at: now)

        XCTAssertEqual(tracker.reading?.state, .ok)
    }
}
