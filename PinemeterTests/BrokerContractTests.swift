//
//  BrokerContractTests.swift
//  PinemeterTests
//
//  Pins the broker's wire contract. The decision JSON field names are matched
//  by every consumer of the `pick` tool, so a rename here is a breaking change:
//  these tests exist to make that break loud and deliberate.
//

import XCTest
@testable import Pinemeter

final class BrokerContractTests: XCTestCase {

    func test_portableClaudeQuota_doesNotBindAnUnknownT3Account() {
        var policy = BrokerPolicy.default
        policy.t3Instances = [T3InstanceConfig(id: "secondary", name: "Secondary")]
        policy.models["claude-future"] = BrokerModelSpec(
            quota: .claudeAccount(accountId: nil, labelContains: nil, isPrimary: true)
        )
        let candidate = BrokerCandidate(route: .t3, instance: "secondary", model: "claude-future")

        XCTAssertNil(policy.usageLane(for: candidate))
        policy.t3Instances[0].boundAccountId = "local-account"
        XCTAssertEqual(
            policy.usageLane(for: candidate),
            .claudeAccount(accountId: "local-account", labelContains: nil, isPrimary: nil)
        )
    }

    // MARK: - Test 1: decision top-level key set

    func test_fullyPopulatedDecision_encodesExactlyTheContractKeys() throws {
        let json = try encodeToObject(Self.fullyPopulatedDecision)

        XCTAssertEqual(
            Set(json.keys),
            [
                "role", "caller", "model", "route", "agentModel", "invocation",
                "reason", "source", "oracle", "degraded", "candidatesTried", "effort",
                "decision_id", "backups", "degraded_reason", "retryable",
            ],
            "decision JSON gained/lost/renamed a top-level key"
        )
        XCTAssertEqual(json["role"] as? String, "planning")
        XCTAssertEqual(json["caller"] as? String, "codex")
        XCTAssertEqual(json["model"] as? String, "t3:claude_secondary/claude-fable-5")
        XCTAssertEqual(json["route"] as? String, "t3")
        XCTAssertEqual(json["agentModel"] as? String, "fable")
        XCTAssertEqual(json["source"] as? String, "forced-degraded")
        XCTAssertEqual(json["degraded"] as? Bool, true)
        XCTAssertEqual(json["degraded_reason"] as? String, Self.fullyPopulatedDecision.reason)
        XCTAssertEqual(json["retryable"] as? Bool, false)
        XCTAssertNil(json["suggested_action"])
        XCTAssertEqual(json["effort"] as? String, "high")
        let backups = try XCTUnwrap(json["backups"] as? [[String: Any]])
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(backups[0]["candidate"] as? String, "native/claude-fable-5")
    }

    func test_decisionWithoutAnEffort_omitsTheKeyEntirely() throws {
        // `effort` is additive: a decision that recommends none must encode
        // exactly the key set consumers saw before efforts existed.
        let json = try encodeToObject(Self.effortlessDecision)

        XCTAssertEqual(
            Set(json.keys),
            [
                "role", "caller", "model", "route", "agentModel", "invocation",
                "reason", "source", "oracle", "degraded", "candidatesTried", "backups",
            ],
            "an absent effort must be omitted, not encoded as null"
        )
        let invocation = try XCTUnwrap(json["invocation"] as? [String: Any])
        XCTAssertEqual(Set(invocation.keys), ["kind", "model"])
        let emptyBackups = try XCTUnwrap(json["backups"] as? [Any], "backups stays present even when empty")
        XCTAssertTrue(emptyBackups.isEmpty, "backups stays present even when empty")
        XCTAssertNil(json["degraded_reason"])
        XCTAssertNil(json["retryable"])
        XCTAssertNil(json["suggested_action"])
    }

    func test_retryableDegradedDecision_encodesRecoveryAction() throws {
        let decision = BrokerDecision(
            role: "execution", caller: "codex", model: "t3/gpt-5.6-sol", route: .t3,
            agentModel: nil, invocation: .t3Dispatch(model: "gpt-5.6-sol", instanceId: "codex"),
            reason: "t3 lane oracle has no fresh data; t3 reachable, failing open", source: .policy,
            oracle: .absent, degraded: true, retryable: true, candidatesTried: []
        )
        let json = try encodeToObject(decision)

        XCTAssertEqual(json["retryable"] as? Bool, true)
        XCTAssertEqual(
            json["suggested_action"] as? String,
            "For already authorized work, follow the caller retry contract. Retry only a valid initial degraded pick explicitly marked retryable: refresh once, repeat the identical request, record both decision IDs when returned, and validate the replacement. Otherwise, a valid degraded pick requires human confirmation."
        )
    }

    // MARK: - Test: backups wire shape and decode safety

    func test_backupOption_encodesExactlyTheContractKeysAndOmitsAnAbsentEffort() throws {
        let withEffort = try encodeToObject(
            BrokerBackupOption(
                candidate: "t3/gpt-5.6-sol",
                route: .t3,
                model: "gpt-5.6-sol",
                effort: .medium,
                invocation: .t3Dispatch(model: "gpt-5.6-sol", instanceId: "codex", effort: .medium),
                why: "next in chain"
            )
        )
        XCTAssertEqual(
            Set(withEffort.keys),
            ["candidate", "route", "model", "effort", "invocation", "why"]
        )
        XCTAssertEqual(withEffort["candidate"] as? String, "t3/gpt-5.6-sol")
        XCTAssertEqual(withEffort["route"] as? String, "t3")
        XCTAssertEqual(withEffort["why"] as? String, "next in chain")

        let withoutEffort = try encodeToObject(
            BrokerBackupOption(
                candidate: "native/claude-sonnet-5",
                route: .native,
                model: "claude-sonnet-5",
                invocation: .agent(model: "sonnet"),
                why: "headroom unverified: oracle missing, failing open to native claude"
            )
        )
        XCTAssertEqual(
            Set(withoutEffort.keys),
            ["candidate", "route", "model", "invocation", "why"],
            "an absent effort must be omitted, not encoded as null"
        )
    }

    func test_decisionBackups_decodeSafeWhenTheKeyIsAbsent() throws {
        // Legacy decision JSON, from a build that predates backups entirely.
        let data = try BrokerDecision.makeEncoder().encode(Self.effortlessDecision)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "backups")
        let legacyData = try JSONSerialization.data(withJSONObject: object)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(BrokerDecision.self, from: legacyData)

        XCTAssertEqual(decoded.backups, [])
    }

    func test_decisionBackups_capAtTwoOnConstructionAndOnDecode() throws {
        func option(_ n: Int) -> BrokerBackupOption {
            BrokerBackupOption(
                candidate: "native/model-\(n)",
                route: .native,
                model: "model-\(n)",
                invocation: .agent(model: "model-\(n)"),
                why: "next in chain"
            )
        }
        let overfilled = Self.effortlessDecision
        let constructed = BrokerDecision(
            role: overfilled.role,
            caller: overfilled.caller,
            model: overfilled.model,
            route: overfilled.route,
            agentModel: overfilled.agentModel,
            invocation: overfilled.invocation,
            reason: overfilled.reason,
            source: overfilled.source,
            oracle: overfilled.oracle,
            degraded: overfilled.degraded,
            candidatesTried: overfilled.candidatesTried,
            backups: [option(1), option(2), option(3)]
        )
        XCTAssertEqual(constructed.backups.map(\.candidate), ["native/model-1", "native/model-2"])

        let data = try BrokerDecision.makeEncoder().encode(constructed)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var rawBackups = try XCTUnwrap(object["backups"] as? [[String: Any]])
        rawBackups.append([
            "candidate": "native/model-4", "route": "native", "model": "model-4",
            "invocation": ["kind": "agent", "model": "model-4"], "why": "next in chain",
        ])
        object["backups"] = rawBackups
        let overstuffedData = try JSONSerialization.data(withJSONObject: object)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(BrokerDecision.self, from: overstuffedData)
        XCTAssertEqual(decoded.backups.count, 2, "decode must enforce the same cap as construction")
    }

    func test_wireEncoder_isByteDeterministicAndSortsKeys() throws {
        // Two encodes in the same process must agree, and must agree with a
        // hand-configured canonical encoder. Without `.sortedKeys` the first
        // assertion can hold within one process while the bytes still differ
        // between launches, which is why the third assertion pins the actual
        // key ORDER rather than only self-consistency.
        let first = try BrokerDecision.makeEncoder().encode(Self.fullyPopulatedDecision)
        let second = try BrokerDecision.makeEncoder().encode(Self.fullyPopulatedDecision)
        XCTAssertEqual(first, second, "the wire encoder must be byte-deterministic")

        let canonical = JSONEncoder()
        canonical.dateEncodingStrategy = .iso8601
        canonical.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        XCTAssertEqual(
            first,
            try canonical.encode(Self.fullyPopulatedDecision),
            "makeEncoder() must match the canonical corpus encoder byte for byte"
        )

        let text = String(decoding: first, as: UTF8.self)
        let ordered = ["agentModel", "backups", "caller", "candidatesTried", "degraded"]
        var offsets: [Int] = []
        for key in ordered {
            let range = try XCTUnwrap(
                text.range(of: "\"\(key)\""), "expected key \(key) in the wire form"
            )
            offsets.append(text.distance(from: text.startIndex, to: range.lowerBound))
        }
        for (index, offset) in offsets.enumerated().dropFirst() {
            XCTAssertGreaterThan(
                offset,
                offsets[index - 1],
                "keys must be emitted in UTF-8 byte order: "
                    + "\(ordered[index - 1]) must precede \(ordered[index]) (offsets \(offsets))"
            )
        }
    }

    func test_decisionEffort_roundTripsThroughTheWireForm() throws {
        let data = try BrokerDecision.makeEncoder().encode(Self.fullyPopulatedDecision)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(BrokerDecision.self, from: data)

        XCTAssertEqual(decoded.effort, .high)
        XCTAssertEqual(decoded.invocation.effort, .high)
        XCTAssertEqual(decoded, Self.fullyPopulatedDecision)
    }

    func testDecisionIDIsAdditiveAndLegacySafe() throws {
        let encoded = try encodeToObject(Self.fullyPopulatedDecision)
        XCTAssertEqual(encoded["decision_id"] as? String, "decision-123")

        let legacyData = try BrokerDecision.makeEncoder().encode(Self.effortlessDecision)
        let legacyObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: legacyData) as? [String: Any]
        )
        XCTAssertNil(legacyObject["decision_id"])

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(BrokerDecision.self, from: legacyData)
        XCTAssertNil(decoded.decisionID)
        XCTAssertEqual(decoded, Self.effortlessDecision)
    }

    func test_decisionSource_encodesStableSpellings() throws {
        XCTAssertEqual(BrokerDecisionSource.policy.rawValue, "policy")
        XCTAssertEqual(BrokerDecisionSource.humanOverride.rawValue, "human-override")
        XCTAssertEqual(BrokerDecisionSource.forcedDegraded.rawValue, "forced-degraded")
    }

    // MARK: - Test 2: oracle block and candidatesTried entries

    func test_oracleBlock_encodesEveryContractKey() throws {
        let json = try encodeToObject(Self.fullyPopulatedDecision)
        let oracle = try XCTUnwrap(json["oracle"] as? [String: Any])

        XCTAssertEqual(
            Set(oracle.keys),
            [
                "present", "stale", "ageSeconds", "session", "weekly", "sonnet", "fable",
                "sessionResetAt", "weeklyResetAt", "sonnetResetAt", "fableResetAt", "chatGPTRows",
            ]
        )
        XCTAssertEqual(oracle["present"] as? Bool, true)
        XCTAssertEqual(oracle["stale"] as? Bool, false)
        XCTAssertEqual(oracle["ageSeconds"] as? Double, 42)
        XCTAssertEqual(oracle["weekly"] as? Double, 61.5)
    }

    func test_absentOracle_stillEncodesEveryKeyWithNullValues() throws {
        let json = try encodeToObject(BrokerOracleBlock.absent)

        XCTAssertEqual(
            Set(json.keys),
            [
                "present", "stale", "ageSeconds", "session", "weekly", "sonnet", "fable",
                "sessionResetAt", "weeklyResetAt", "sonnetResetAt", "fableResetAt", "chatGPTRows",
            ]
        )
        XCTAssertEqual(json["present"] as? Bool, false)
        XCTAssertTrue(json["weekly"] is NSNull, "an absent value must encode as null, not be omitted")
    }

    func testOracleResetFieldsAreAdditiveAndLegacySafe() throws {
        let reset = Date(timeIntervalSince1970: 1_700_100_000)
        let block = BrokerOracleBlock(
            present: true,
            stale: false,
            session: 20,
            weekly: 30,
            sessionResetAt: reset,
            weeklyResetAt: reset,
            sonnetResetAt: reset,
            fableResetAt: reset,
            chatGPTRows: [
                OracleSnapshot.ChatGPTRow(
                    label: "Codex 5h",
                    usedPercent: 40,
                    resetAt: reset,
                    windowRole: .chatGPT5h
                )
            ]
        )
        let encoded = try encodeToObject(block)

        XCTAssertEqual(encoded["sessionResetAt"] as? String, "2023-11-16T02:00:00Z")
        let rows = try XCTUnwrap(encoded["chatGPTRows"] as? [[String: Any]])
        XCTAssertEqual(rows.first?["windowRole"] as? String, "chatGPT5h")

        let legacy = #"{"present":true,"stale":false,"ageSeconds":1,"session":2,"weekly":3,"sonnet":null,"fable":null}"#
        let decoded = try JSONDecoder().decode(BrokerOracleBlock.self, from: Data(legacy.utf8))
        XCTAssertNil(decoded.sessionResetAt)
        XCTAssertNil(decoded.weeklyResetAt)
        XCTAssertNil(decoded.sonnetResetAt)
        XCTAssertNil(decoded.fableResetAt)
        XCTAssertEqual(decoded.chatGPTRows, [])
    }

    func test_candidatesTried_encodesCallerFilteredOnlyWhenTrue() throws {
        let json = try encodeToObject(Self.fullyPopulatedDecision)
        let tried = try XCTUnwrap(json["candidatesTried"] as? [[String: Any]])
        XCTAssertEqual(tried.count, 2)

        XCTAssertEqual(Set(tried[0].keys), ["candidate", "available", "why"],
                       "a non-caller-filtered entry must omit callerFiltered")
        XCTAssertEqual(tried[0]["candidate"] as? String, "native/claude-fable-5")
        XCTAssertEqual(tried[0]["available"] as? Bool, false)

        XCTAssertEqual(Set(tried[1].keys), ["candidate", "available", "callerFiltered", "why"])
        XCTAssertEqual(tried[1]["callerFiltered"] as? Bool, true)
    }

    func test_candidateResolution_roundTripsCanonicalGuidance() throws {
        let timestamp = "2023-11-14T22:13:21Z"
        let cases: [(String, BrokerCandidateResolution, String?)] = [
            (#"{"kind":"configuration"}"#, .configuration, nil),
            (#"{"kind":"configuration","at":null}"#, .configuration, nil),
            (#"{"kind":"retry_at","at":"2023-11-14T22:13:21Z"}"#,
             .retryAt(Date(timeIntervalSince1970: 1_700_000_001)), timestamp),
        ]

        for (guidance, expected, expectedAt) in cases {
            let json = #"{"candidate":"native/test","available":false,"why":"reason","resolution":\#(guidance)}"#
            let row = try JSONDecoder().decode(BrokerCandidateTried.self, from: Data(json.utf8))
            XCTAssertEqual(row.resolution, expected)
            let encoded = try encodeToObject(row)
            let resolution = try XCTUnwrap(encoded["resolution"] as? [String: String])
            if let expectedAt {
                XCTAssertEqual(resolution, ["kind": "retry_at", "at": expectedAt])
            } else {
                XCTAssertEqual(resolution, ["kind": "configuration"])
            }
        }
    }

    func test_candidateResolution_untimedGuidanceHasNoRetryTime() throws {
        let legacy = #"{"candidate":"native/test","available":true,"why":"reason""#
        let decoder = JSONDecoder()
        let cases: [(String, BrokerCandidateResolution, String)] = [
            (#"{"kind":"paced"}"#, .paced, "paced"),
            (#"{"kind":"paced","at":null}"#, .paced, "paced"),
            (#"{"kind":"refresh"}"#, .refresh, "refresh"),
            (#"{"kind":"operator"}"#, .operatorAction, "operator"),
            (#"{"kind":"refresh","at":null}"#, .refresh, "refresh"),
        ]
        for (guidance, expected, kind) in cases {
            let json = legacy + #","resolution":\#(guidance)}"#
            let row = try decoder.decode(BrokerCandidateTried.self, from: Data(json.utf8))
            XCTAssertEqual(row.resolution, expected)
            let encoded = try encodeToObject(row)
            XCTAssertEqual(encoded["resolution"] as? [String: String], ["kind": kind])
        }
    }

    func test_candidateResolution_ignoresMalformedGuidanceAndKeepsTheLegacyRow() throws {
        let legacy = #"{"candidate":"native/test","available":false,"callerFiltered":true,"why":"reason"}"#
        let decoder = JSONDecoder()
        let expected = try decoder.decode(BrokerCandidateTried.self, from: Data(legacy.utf8))
        XCTAssertNil(expected.resolution)

        for guidance in [
            "null", "false", #"{}"#, #"{"kind":"future_kind"}"#,
            #"{"kind":"configuration","at":"2023-11-14T22:13:21Z"}"#,
            #"{"kind":"configuration","at":0}"#, #"{"kind":"retry_at"}"#,
            #"{"kind":"paced","at":"2023-11-14T22:13:21Z"}"#,
            #"{"kind":"refresh","at":"2023-11-14T22:13:21Z"}"#,
            #"{"kind":"operator","at":"2023-11-14T22:13:21Z"}"#,
            #"{"kind":"retry_at","at":null}"#, #"{"kind":"retry_at","at":0}"#,
            #"{"kind":"retry_at","at":"2023-11-14T22:13:21+00:00"}"#,
            #"{"kind":"retry_at","at":"2023-11-14T22:13:21.000Z"}"#,
            #"{"kind":"retry_at","at":"2023-02-30T22:13:21Z"}"#,
        ] {
            let json = String(legacy.dropLast()) + #","resolution":\#(guidance)}"#
            let row = try decoder.decode(BrokerCandidateTried.self, from: Data(json.utf8))
            XCTAssertEqual(row, expected, guidance)
            XCTAssertNil(try encodeToObject(row)["resolution"])
        }
    }

    // MARK: - Test 3: invocation shapes

    func test_nativeInvocation_encodesAgentKindWithTheAgentAlias() throws {
        let json = try encodeToObject(BrokerInvocation.agent(model: "fable"))

        XCTAssertEqual(Set(json.keys), ["kind", "model"])
        XCTAssertEqual(json["kind"] as? String, "agent")
        XCTAssertEqual(json["model"] as? String, "fable")
    }

    func test_codexInvocation_encodesCodexExecKindWithCommand() throws {
        let json = try encodeToObject(BrokerInvocation.codexExec(model: "gpt-5.6-sol"))

        XCTAssertEqual(Set(json.keys), ["kind", "command", "model"])
        XCTAssertEqual(json["kind"] as? String, "codex-exec")
        XCTAssertEqual(json["command"] as? String, "/codex-exec")
        XCTAssertEqual(json["model"] as? String, "gpt-5.6-sol")
    }

    func test_t3Invocation_encodesT3DispatchKindWithCommandAndInstance() throws {
        let json = try encodeToObject(
            BrokerInvocation.t3Dispatch(model: "claude-fable-5", instanceId: "claude_secondary")
        )

        XCTAssertEqual(Set(json.keys), ["kind", "command", "model", "instanceId"])
        XCTAssertEqual(json["kind"] as? String, "t3-dispatch")
        XCTAssertEqual(json["command"] as? String, "/t3-dispatch")
        XCTAssertEqual(json["model"] as? String, "claude-fable-5")
        XCTAssertEqual(json["instanceId"] as? String, "claude_secondary")
    }

    func test_invocationRoundTrips_forEveryVariant() throws {
        let variants: [BrokerInvocation] = [
            .agent(model: "opus"),
            .codexExec(model: "gpt-5.6-sol"),
            .t3Dispatch(model: "claude-fable-5", instanceId: "claudeAgent"),
            .agent(model: "opus", effort: .low),
            .codexExec(model: "gpt-5.6-sol", effort: .xhigh),
            .t3Dispatch(model: "claude-fable-5", instanceId: "claudeAgent", effort: .medium),
        ]
        for variant in variants {
            let data = try BrokerDecision.makeEncoder().encode(variant)
            let decoded = try JSONDecoder().decode(BrokerInvocation.self, from: data)
            XCTAssertEqual(decoded, variant)
        }
    }

    func test_invocationWithAnEffort_encodesItAlongsideTheExistingKeys() throws {
        let agent = try encodeToObject(BrokerInvocation.agent(model: "fable", effort: .high))
        XCTAssertEqual(Set(agent.keys), ["kind", "model", "effort"])
        XCTAssertEqual(agent["effort"] as? String, "high")

        let codex = try encodeToObject(BrokerInvocation.codexExec(model: "gpt-5.6-sol", effort: .xhigh))
        XCTAssertEqual(Set(codex.keys), ["kind", "command", "model", "effort"])
        XCTAssertEqual(codex["effort"] as? String, "xhigh")

        let t3 = try encodeToObject(
            BrokerInvocation.t3Dispatch(model: "claude-fable-5", instanceId: "claude_secondary", effort: .low)
        )
        XCTAssertEqual(Set(t3.keys), ["kind", "command", "model", "instanceId", "effort"])
        XCTAssertEqual(t3["effort"] as? String, "low")
    }

    func test_invocationWithoutAnEffort_omitsTheKeyForEveryVariant() throws {
        for variant in [
            BrokerInvocation.agent(model: "fable"),
            .codexExec(model: "gpt-5.6-sol"),
            .t3Dispatch(model: "claude-fable-5", instanceId: "claude_secondary"),
        ] {
            let json = try encodeToObject(variant)
            XCTAssertFalse(json.keys.contains("effort"), "\(variant.kind) encoded an absent effort")
            XCTAssertNil(variant.effort)
        }
    }

    // MARK: - Effort levels

    func test_effort_hasExactlyTheFourLevelsAndNoNoneCase() {
        XCTAssertEqual(BrokerEffort.builtInLevels, [.low, .medium, .high, .xhigh])
        XCTAssertEqual(BrokerEffort.builtInLevels.map(\.rawValue), ["low", "medium", "high", "xhigh"])
        XCTAssertNil(
            BrokerEffort(rawValue: "none"),
            "absence is expressed by a nil effort, never by a 'none' level"
        )
        XCTAssertEqual(BrokerEffort(rawValue: "ultra")?.displayLabel, "Ultra")
        XCTAssertNil(BrokerEffort(rawValue: "Ultra High"))
    }

    // MARK: - Test 4: candidate id parsing

    func test_candidateId_splitsAtTheFirstSlashSoModelsMayContainSlashes() throws {
        let candidate = try XCTUnwrap(BrokerCandidate(id: "codex/openai/gpt-5.6-sol"))

        XCTAssertEqual(candidate.route, .codex)
        XCTAssertNil(candidate.instance)
        XCTAssertEqual(candidate.model, "openai/gpt-5.6-sol")
        XCTAssertEqual(candidate.id, "codex/openai/gpt-5.6-sol")
    }

    func test_candidateId_splitsTheRoutePartAtItsFirstColon() throws {
        let candidate = try XCTUnwrap(BrokerCandidate(id: "t3:claude_secondary:extra/claude-fable-5"))

        XCTAssertEqual(candidate.route, .t3)
        XCTAssertEqual(candidate.instance, "claude_secondary:extra")
        XCTAssertEqual(candidate.model, "claude-fable-5")
        XCTAssertEqual(candidate.id, "t3:claude_secondary:extra/claude-fable-5")
    }

    func test_candidateId_emptyQualifierYieldsNoInstanceAndRoundTripsCanonically() throws {
        let candidate = try XCTUnwrap(BrokerCandidate(id: "t3:/m"))

        XCTAssertEqual(candidate.route, .t3)
        XCTAssertNil(candidate.instance)
        XCTAssertEqual(candidate.model, "m")
        XCTAssertEqual(candidate.id, "t3/m", "the canonical form drops an empty qualifier")
    }

    func test_candidateId_rejectsMalformedAndUnknownRoutes() {
        XCTAssertNil(BrokerCandidate(id: "native"), "no slash")
        XCTAssertNil(BrokerCandidate(id: "native/"), "empty model")
        XCTAssertNil(BrokerCandidate(id: "/model"), "empty route part")
        XCTAssertNil(BrokerCandidate(id: "llmproxy/claude-fable-5"), "dropped route")
    }

    func test_route_hasExactlyTheThreeSupportedCases() {
        XCTAssertEqual(BrokerPolicy.Route.allCases, [.native, .t3, .codex])
    }

    func test_candidateInit_dropsInstanceQualifierWhenRouteIsNotT3() {
        // Regression for CR-01: the policy editor's route picker carries the
        // prior `instance` forward when a candidate's route changes. A t3
        // candidate with an instance switched to `native` must yield the
        // bare "native/model" id, never a stale ":instance" qualifier.
        let switched = BrokerCandidate(
            route: .native, instance: "claude_secondary", model: "claude-sonnet-5"
        )

        XCTAssertNil(switched.instance)
        XCTAssertEqual(switched.id, "native/claude-sonnet-5")

        let codexCandidate = BrokerCandidate(
            route: .codex, instance: "claude_secondary", model: "gpt-5.6-sol"
        )
        XCTAssertNil(codexCandidate.instance)
        XCTAssertEqual(codexCandidate.id, "codex/gpt-5.6-sol")
    }

    func test_candidateId_decodingAMalformedNonT3QualifierNormalizesSafely() throws {
        // Regression for CR-01: a persisted malformed id (e.g. from a build
        // predating the instance-clearing fix) must decode to the
        // normalized, unqualified form rather than round-tripping the
        // corruption forever.
        let candidate = try XCTUnwrap(BrokerCandidate(id: "native:foo/model"))

        XCTAssertEqual(candidate.route, .native)
        XCTAssertNil(candidate.instance)
        XCTAssertEqual(candidate.model, "model")
        XCTAssertEqual(candidate.id, "native/model")
    }

    // MARK: - Candidate effort encoding

    func test_legacyBareStringCandidate_decodesWithNoEffort() throws {
        let decoded = try JSONDecoder().decode(
            [BrokerCandidate].self, from: Data(#"["native/claude-fable-5"]"#.utf8)
        )

        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded[0].id, "native/claude-fable-5")
        XCTAssertNil(decoded[0].effort)
    }

    func test_keyedCandidateForm_decodesTheEffortAndKeepsItOutOfTheId() throws {
        let json = #"[{ "id": "t3:claude_secondary/claude-fable-5", "effort": "xhigh" }]"#
        let decoded = try JSONDecoder().decode([BrokerCandidate].self, from: Data(json.utf8))

        XCTAssertEqual(decoded[0].id, "t3:claude_secondary/claude-fable-5")
        XCTAssertEqual(decoded[0].route, .t3)
        XCTAssertEqual(decoded[0].instance, "claude_secondary")
        XCTAssertEqual(decoded[0].effort, .xhigh)
    }

    func test_keyedCandidateFormWithoutAnEffortKey_decodesWithNoEffort() throws {
        let json = #"[{ "id": "codex/gpt-5.6-sol" }]"#
        let decoded = try JSONDecoder().decode([BrokerCandidate].self, from: Data(json.utf8))

        XCTAssertEqual(decoded[0].id, "codex/gpt-5.6-sol")
        XCTAssertNil(decoded[0].effort)
    }

    func test_unknownEffortString_failsDecodeLoudly() {
        // Same posture as an unknown route: a silently dropped level would
        // route work at the wrong effort forever.
        let json = #"[{ "id": "native/claude-fable-5", "effort": "Ultra High" }]"#
        XCTAssertThrowsError(
            try JSONDecoder().decode([BrokerCandidate].self, from: Data(json.utf8))
        )
    }

    func test_futureEffortString_decodesAndRoundTrips() throws {
        let json = #"[{ "id": "codex/gpt-future", "effort": "ultra" }]"#
        let decoded = try JSONDecoder().decode([BrokerCandidate].self, from: Data(json.utf8))

        XCTAssertEqual(decoded.first?.effort, BrokerEffort(rawValue: "ultra"))
        XCTAssertEqual(
            try JSONDecoder().decode([BrokerCandidate].self, from: JSONEncoder().encode(decoded)),
            decoded
        )
    }

    func test_keyedCandidateFormWithAMalformedId_failsDecodeLoudly() {
        let json = #"[{ "id": "llmproxy/claude-fable-5", "effort": "high" }]"#
        XCTAssertThrowsError(
            try JSONDecoder().decode([BrokerCandidate].self, from: Data(json.utf8))
        )
    }

    func test_candidateWithoutAnEffort_encodesAsTheBareIdString() throws {
        let data = try BrokerDecision.makeEncoder().encode(
            [BrokerCandidate(route: .native, model: "claude-fable-5")]
        )

        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"["native/claude-fable-5"]"#)
    }

    func test_candidateWithAnEffort_encodesTheKeyedForm() throws {
        let data = try BrokerDecision.makeEncoder().encode(
            [BrokerCandidate(route: .native, model: "claude-opus-5", effort: .high)]
        )
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        )

        XCTAssertEqual(Set(json[0].keys), ["id", "effort"])
        XCTAssertEqual(json[0]["id"] as? String, "native/claude-opus-5")
        XCTAssertEqual(json[0]["effort"] as? String, "high")
    }

    func test_chainMixingBothCandidateForms_decodes() throws {
        let json = """
        [
            "native/claude-fable-5",
            { "id": "t3/claude-fable-5", "effort": "medium" },
            "codex/gpt-5.6-sol"
        ]
        """
        let decoded = try JSONDecoder().decode([BrokerCandidate].self, from: Data(json.utf8))

        XCTAssertEqual(decoded.map(\.id), [
            "native/claude-fable-5", "t3/claude-fable-5", "codex/gpt-5.6-sol",
        ])
        XCTAssertEqual(decoded.map(\.effort), [nil, .medium, nil])
    }

    func test_policyCarryingEfforts_roundTripsThroughJSONUnchanged() throws {
        var policy = BrokerPolicy.default
        policy.roles["planning"] = [
            BrokerCandidate(route: .native, model: "claude-fable-5", effort: .xhigh),
            BrokerCandidate(route: .t3, instance: "claude_secondary", model: "claude-fable-5"),
            BrokerCandidate(route: .codex, model: "gpt-5.6-sol", effort: .low),
        ]

        let data = try JSONEncoder().encode(policy)
        let decoded = try JSONDecoder().decode(BrokerPolicy.self, from: data)

        XCTAssertEqual(decoded, policy)
        XCTAssertEqual(decoded.roles["planning"]?.map(\.effort), [.xhigh, nil, .low])
    }

    // MARK: - Test 5: threshold decode safety

    func test_policyMissingAnyThresholdKey_fallsBackToTheSeededDefault() throws {
        let defaults = BrokerThresholds.default
        let json = """
        {
            "roles": { "planning": ["native/claude-fable-5"] },
            "thresholds": { "weekly_pct": 70 }
        }
        """
        let policy = try JSONDecoder().decode(BrokerPolicy.self, from: Data(json.utf8))

        XCTAssertEqual(policy.thresholds.weeklyPct, 70, "an explicit key must win")
        XCTAssertEqual(policy.thresholds.sessionPct, defaults.sessionPct)
        XCTAssertEqual(policy.thresholds.sonnetWeeklyPct, defaults.sonnetWeeklyPct)
        XCTAssertEqual(policy.thresholds.fableWeeklyPct, defaults.fableWeeklyPct)
        XCTAssertEqual(policy.thresholds.chatgptWeeklyPct, defaults.chatgptWeeklyPct)
        XCTAssertEqual(policy.thresholds.stalenessSeconds, defaults.stalenessSeconds)
    }

    func test_policyWithNoThresholdsBlockAtAll_usesEverySeededDefault() throws {
        let json = #"{ "roles": { "planning": ["native/claude-fable-5"] } }"#
        let policy = try JSONDecoder().decode(BrokerPolicy.self, from: Data(json.utf8))

        XCTAssertEqual(policy.thresholds, .default)
        XCTAssertEqual(policy.thresholds.sessionPct, 90)
        XCTAssertEqual(policy.thresholds.weeklyPct, 85)
        XCTAssertEqual(policy.thresholds.fableWeeklyPct, 80)
        XCTAssertEqual(policy.thresholds.stalenessSeconds, 1200)
    }

    func test_policyWithNoCallersOrLanes_decodesToTheSeededDefaults() throws {
        let json = #"{ "roles": { "planning": ["native/claude-fable-5"] } }"#
        let policy = try JSONDecoder().decode(BrokerPolicy.self, from: Data(json.utf8))

        XCTAssertEqual(policy.callers, BrokerPolicy.default.callers)
        XCTAssertEqual(policy.usageLanes, BrokerPolicy.default.usageLanes)
        XCTAssertEqual(policy.t3, BrokerPolicy.default.t3)
        XCTAssertEqual(policy.agentModelAliases, BrokerPolicy.default.agentModelAliases)
        XCTAssertEqual(policy.agentModelAliases["claude-fable-5"], "fable")
        XCTAssertEqual(policy.agentModelAliases["claude-fable-5-1"], "fable")
    }

    func test_allowForcedDegraded_defaultsToTrueForAnUnlistedRole() {
        var policy = BrokerPolicy.default
        policy.allowForcedDegraded = ["execution": false]

        XCTAssertTrue(policy.allowsForcedDegraded(role: "planning"))
        XCTAssertFalse(policy.allowsForcedDegraded(role: "execution"))
    }

    func test_resolveRole_prefersAnExplicitChainThenAnAvailableAliasTarget() {
        var policy = BrokerPolicy(roles: [
            "architecture": [BrokerCandidate(route: .native, model: "explicit")],
            "planning": [BrokerCandidate(route: .native, model: "aliased")],
        ])

        XCTAssertEqual(policy.resolveRole("architecture"), "architecture")
        policy.roles.removeValue(forKey: "architecture")
        XCTAssertEqual(policy.resolveRole("architecture"), "planning")
        policy.roles.removeValue(forKey: "planning")
        XCTAssertEqual(policy.resolveRole("architecture"), "architecture")
    }

    // MARK: - Test 6: policy round-trip

    func test_defaultPolicy_roundTripsThroughJSONUnchanged() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let data = try encoder.encode(BrokerPolicy.default)
        let decoded = try decoder.decode(BrokerPolicy.self, from: data)

        XCTAssertEqual(decoded, BrokerPolicy.default)
    }

    func test_seededPolicy_carriesTheSurvivingRoutesAndT3Wiring() {
        let policy = BrokerPolicy.default

        let planning = try? XCTUnwrap(policy.roles["planning"])
        XCTAssertEqual(planning?.first?.id, "auto/claude-opus-5-5")
        XCTAssertEqual(policy.callers[BrokerPolicy.defaultCaller]?.routes, [.native, .codex, .t3])
        XCTAssertEqual(policy.callers["codex"]?.routes, [.codex, .t3])
        XCTAssertEqual(policy.t3.defaultInstance, "claudeAgent")
        XCTAssertEqual(policy.t3.instanceByModel["gpt-5.6-sol"], "codex")
        XCTAssertEqual(policy.t3.instanceByModel["gpt-5.6-terra"], "codex")
        XCTAssertEqual(policy.t3.instanceByModel["gpt-5.6-luna"], "codex")
        XCTAssertEqual(policy.t3.instanceByModel["gpt-6-astra"], "codex")
        XCTAssertEqual(policy.t3.instanceByModel["gpt-6-sol"], "codex")
        XCTAssertEqual(policy.t3.instanceByModel["gpt-6.1-sol"], "codex")
        XCTAssertEqual(policy.t3.instanceByModel["gpt-6-luna"], "codex")
        XCTAssertEqual(policy.t3Instances.map(\.id), ["claudeAgent", "codex"])
        // pm is the one exact-route role: Opus on one named T3 lane.
        XCTAssertEqual(policy.roles["pm"]?.map(\.id), ["t3:claudeAgent/claude-opus-5-5"])
        XCTAssertTrue(policy.roles.filter { !BrokerPolicy.exactRouteRoles.contains($0.key) }
            .values.flatMap { $0 }.allSatisfy {
                $0.route == .auto || $0.id == "t3:pi/default"
            })
        XCTAssertTrue(
            policy.t3Instances.allSatisfy { $0.boundAccountId == nil },
            "a shipped seed must not assume this machine's account ids"
        )
        // The seed's efforts are the research-backed matrix, not a blanket
        // default: Fable candidates stay unset by design.
        XCTAssertEqual(policy.roles["planning"]?.map(\.effort), [.high, .medium, .medium, .medium, nil, .high])
        XCTAssertEqual(policy.roles["explore"]?.map(\.effort), [.medium, .low])
        XCTAssertEqual(policy.roles["research"]?.map(\.effort), [.high, nil, .medium, .medium, .high])
        XCTAssertEqual(policy.roles["review"]?.map(\.effort), [.high, .medium, .medium, .medium, nil, .high])
        XCTAssertEqual(policy.roles["execution"]?.map(\.effort), [.medium, .high, .high, .high, nil])
        XCTAssertEqual(policy.roles["heavy"]?.map(\.effort), [.high, .high, .high, .xhigh, .xhigh, .medium, .medium])
        XCTAssertEqual(policy.roles["standard"]?.map(\.effort), [.high, .medium, .medium])
        XCTAssertEqual(policy.roles["verification"]?.map(\.effort), [.high, .medium, .medium])
    }

    func test_resolvedInstance_prefersTheInlineQualifierThenTheModelMapThenTheDefault() throws {
        let policy = BrokerPolicy.default

        let inline = try XCTUnwrap(BrokerCandidate(id: "t3:claude_secondary/claude-fable-5"))
        XCTAssertEqual(policy.resolvedInstance(for: inline), "claude_secondary")

        let byModel = try XCTUnwrap(BrokerCandidate(id: "t3/gpt-5.6-sol"))
        XCTAssertEqual(policy.resolvedInstance(for: byModel), "codex")

        let fallback = try XCTUnwrap(BrokerCandidate(id: "t3/claude-fable-5"))
        XCTAssertEqual(policy.resolvedInstance(for: fallback), "claudeAgent")
    }

    func test_usageLane_fallsBackToTheInstanceBindingWhenNoLaneRowNamesTheCandidate() throws {
        var policy = BrokerPolicy(
            roles: [:],
            t3Instances: [
                T3InstanceConfig(id: "alpha", name: "Alpha", boundAccountId: "acct-a"),
                T3InstanceConfig(id: "beta", name: "Beta"),
            ],
            usageLanes: [
                "t3:alpha/claude-opus-5": .claudeAccount(
                    accountId: "acct-explicit", labelContains: nil, isPrimary: nil
                ),
                "t3/claude-fable-5": .claudeAccount(
                    accountId: nil, labelContains: nil, isPrimary: true
                ),
                "t3/gpt-5.6-sol": .chatGPT(labelContains: "codex weekly"),
            ]
        )

        let bound = try XCTUnwrap(BrokerCandidate(id: "t3:alpha/claude-fable-5"))
        XCTAssertEqual(
            policy.usageLane(for: bound),
            .claudeAccount(accountId: "acct-a", labelContains: nil, isPrimary: nil),
            "a bound instance declares whose quota its lanes spend"
        )

        let explicit = try XCTUnwrap(BrokerCandidate(id: "t3:alpha/claude-opus-5"))
        XCTAssertEqual(
            policy.usageLane(for: explicit),
            .claudeAccount(accountId: "acct-explicit", labelContains: nil, isPrimary: nil),
            "an explicit lane row still wins over the binding"
        )

        let unbound = try XCTUnwrap(BrokerCandidate(id: "t3:beta/claude-fable-5"))
        XCTAssertNil(
            policy.usageLane(for: unbound),
            "an unbound Claude instance must not inherit another account's generic lane"
        )

        let sharedChatGPT = try XCTUnwrap(BrokerCandidate(id: "t3:beta/gpt-5.6-sol"))
        XCTAssertEqual(
            policy.usageLane(for: sharedChatGPT),
            .chatGPT(labelContains: "codex weekly")
        )

        let native = try XCTUnwrap(BrokerCandidate(id: "native/claude-fable-5"))
        XCTAssertNil(policy.usageLane(for: native), "the fallback is t3-only")

        policy.t3.defaultInstance = "alpha"
        let unqualified = try XCTUnwrap(BrokerCandidate(id: "t3/claude-sonnet-5"))
        XCTAssertEqual(
            policy.usageLane(for: unqualified),
            .claudeAccount(accountId: "acct-a", labelContains: nil, isPrimary: nil),
            "resolution runs first, so an unqualified candidate inherits its resolved binding"
        )
    }

    func test_instancesServing_keepsUnscannedRowsAndDropsRowsThatListOtherModels() {
        let policy = BrokerPolicy(
            roles: [:],
            t3Instances: [
                T3InstanceConfig(id: "alpha", name: "Alpha", detectedModels: ["claude-fable-5"]),
                T3InstanceConfig(id: "beta", name: "Beta", detectedModels: ["gpt-5.6-sol"]),
                T3InstanceConfig(id: "gamma", name: "Gamma"),
            ]
        )

        XCTAssertEqual(policy.instances(serving: "claude-fable-5").map(\.id), ["alpha", "gamma"])
    }

    func test_removeT3Instance_blocksEveryActiveReferenceWithoutMutatingPolicy() throws {
        var policy = BrokerPolicy(
            roles: [
                "zeta-role": [BrokerCandidate(route: .t3, instance: "shared", model: "inline-model")],
                "alpha-role": [BrokerCandidate(route: .t3, model: "z-model")],
                "beta-role": [BrokerCandidate(route: .t3, model: "fallback-model")],
            ],
            t3: BrokerT3Config(
                instanceByModel: ["z-model": "shared", "a-model": "shared"],
                defaultInstance: "shared"
            ),
            t3Instances: [
                T3InstanceConfig(id: "shared", name: "Shared"),
                T3InstanceConfig(id: "spare", name: "Spare"),
            ]
        )
        let before = policy

        let error = policy.removeT3Instance(id: "shared")

        XCTAssertEqual(
            error,
            "Cannot delete T3 instance \"shared\": roles: alpha-role, beta-role, zeta-role; "
                + "instance_by_model: a-model, z-model; default_instance. "
                + "Update these references before deleting."
        )
        XCTAssertEqual(policy, before)
    }

    func test_removeT3Instance_removesOnlyAnUnreferencedInstance() {
        var policy = BrokerPolicy(
            roles: ["planning": [BrokerCandidate(route: .t3, model: "model")]],
            t3: BrokerT3Config(instanceByModel: ["model": "shared"], defaultInstance: "shared"),
            t3Instances: [
                T3InstanceConfig(id: "shared", name: "Shared"),
                T3InstanceConfig(id: "spare", name: "Spare"),
            ]
        )
        var expected = policy
        expected.t3Instances.removeAll { $0.id == "spare" }
        expected.t3.ignoredInstances.append("spare")

        XCTAssertNil(policy.removeT3Instance(id: "spare"))
        XCTAssertEqual(policy, expected)
    }

    // MARK: - Frozen engine signature

    func test_decide_acceptsTheFrozenWorldInputsAndEchoesTheCaller() throws {
        let decision = try recordedDecide(
            role: "planning",
            caller: nil,
            policy: GoldenFrozenTables.bundledDefault,
            oracle: nil,
            cooldowns: [:],
            now: Date(timeIntervalSince1970: 1_700_000_000),
            t3: [:]
        )

        XCTAssertEqual(decision.caller, BrokerPolicy.defaultCaller)
        XCTAssertEqual(decision.role, "planning")
        XCTAssertEqual(decision.model, "native/claude-opus-5-5")
        XCTAssertEqual(decision.agentModel, "opus")
    }

    func test_decide_throwsUnknownRoleListingTheKnownRoles() {
        XCTAssertThrowsError(
            // Fixture instant, not the wall clock: this call records a golden
            // fixture, and `Date()` would rewrite the committed input on every
            // export. The role is rejected before the clock is read, so the
            // assertion below is unaffected.
            try recordedDecide(
                role: "nope",
                caller: "claude-code",
                policy: GoldenFrozenTables.bundledDefault,
                oracle: nil,
                cooldowns: [:],
                now: BrokerFixture.now,
                t3: [:]
            )
        ) { error in
            guard case BrokerError.unknownRole(let role, let known) = error else {
                return XCTFail("expected unknownRole, got \(error)")
            }
            XCTAssertEqual(role, "nope")
            XCTAssertTrue(known.contains("planning"))
        }
    }

    func test_oracleSnapshotAndT3Liveness_areValueTypesTheEngineCanTake() throws {
        let snapshot = OracleSnapshot(
            generatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            accounts: [
                OracleSnapshot.AccountRow(
                    id: "acct-1",
                    label: "primary",
                    isPrimary: true,
                    lastUpdated: Date(timeIntervalSince1970: 1_699_999_000),
                    state: .fresh,
                    session: 10,
                    weekly: 20,
                    sonnet: 30,
                    fable: 40
                )
            ],
            chatGPTState: .stale,
            chatGPTRows: [OracleSnapshot.ChatGPTRow(label: "Codex weekly", usedPercent: 55)]
        )

        let decision = try recordedDecide(
            role: "execution",
            caller: "codex",
            policy: GoldenFrozenTables.bundledDefault,
            oracle: snapshot,
            cooldowns: ["t3/gpt-5.6-sol": Date(timeIntervalSince1970: 1_800_000_000)],
            now: Date(timeIntervalSince1970: 1_700_000_000),
            t3: ["codex": T3Liveness(reachable: true, why: "http 200")]
        )

        XCTAssertEqual(decision.caller, "codex")
        XCTAssertEqual(snapshot.accounts.first?.state, .fresh)
    }

    // MARK: - Fixtures & helpers

    private static let fullyPopulatedDecision = BrokerDecision(
        role: "planning",
        caller: "codex",
        model: "t3:claude_secondary/claude-fable-5",
        route: .t3,
        agentModel: "fable",
        invocation: .t3Dispatch(
            model: "claude-fable-5", instanceId: "claude_secondary", effort: .high
        ),
        reason: "no candidate had headroom; forcing top choice (degraded)",
        source: .forcedDegraded,
        oracle: BrokerOracleBlock(
            present: true,
            stale: false,
            ageSeconds: 42,
            session: 12.5,
            weekly: 61.5,
            sonnet: 3,
            fable: 7.25,
            sessionResetAt: Date(timeIntervalSince1970: 1_700_100_000),
            weeklyResetAt: Date(timeIntervalSince1970: 1_700_200_000),
            sonnetResetAt: Date(timeIntervalSince1970: 1_700_300_000),
            fableResetAt: Date(timeIntervalSince1970: 1_700_400_000),
            chatGPTRows: [
                OracleSnapshot.ChatGPTRow(
                    label: "Codex weekly",
                    usedPercent: 55,
                    resetAt: Date(timeIntervalSince1970: 1_700_500_000),
                    windowRole: .chatGPTWeekly
                )
            ]
        ),
        degraded: true,
        candidatesTried: [
            BrokerCandidateTried(
                candidate: "native/claude-fable-5",
                available: false,
                why: "native weekly 91% >= 85%"
            ),
            BrokerCandidateTried(
                candidate: "codex/gpt-5.6-sol",
                available: false,
                callerFiltered: true,
                why: "route \"codex\" not invocable by caller \"codex\""
            ),
        ],
        effort: .high,
        backups: [
            BrokerBackupOption(
                candidate: "native/claude-fable-5",
                route: .native,
                model: "claude-fable-5",
                invocation: .agent(model: "fable"),
                why: "next in chain"
            )
        ],
        decisionID: "decision-123"
    )

    /// The same decision shape with no effort recommendation, pinning the
    /// pre-effort key set.
    private static let effortlessDecision = BrokerDecision(
        role: "planning",
        caller: "claude-code",
        model: "native/claude-fable-5",
        route: .native,
        agentModel: "fable",
        invocation: .agent(model: "fable"),
        reason: "native weekly 20% < 85% ok; session 10% ok",
        source: .policy,
        oracle: .absent,
        degraded: false,
        candidatesTried: [
            BrokerCandidateTried(
                candidate: "native/claude-fable-5",
                available: true,
                why: "native weekly 20% < 85% ok; session 10% ok"
            )
        ]
    )

    private func encodeToObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try BrokerDecision.makeEncoder().encode(value)
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any],
            "encoded value was not a JSON object"
        )
    }
}
