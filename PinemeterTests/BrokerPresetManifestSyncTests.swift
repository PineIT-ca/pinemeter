//
//  BrokerPresetManifestSyncTests.swift
//  PinemeterTests
//
//  The bundled manifest is also the published one: the default manifest URL
//  points at this very file on `main`, so whatever ships here is what an
//  existing install fetches. That makes it the delivery path for a routing
//  change — an install already sitting on a built-in profile learns about new
//  rules from the manifest, not from an app update it may not have taken.
//
//  Published rules and compiled fallbacks are one contract. Keeping them equal
//  prevents a network failure from silently changing a built-in profile.
//

import XCTest
@testable import Pinemeter

final class BrokerPresetManifestSyncTests: XCTestCase {
    func test_bundledManifestCarriesAgentSetupRevision() throws {
        let notice = try XCTUnwrap(loadBundledManifest().agentSetup)

        XCTAssertEqual(notice.revision, 2)
        XCTAssertEqual(notice.changedAt, "2026-09-28")
        XCTAssertFalse(try XCTUnwrap(notice.summary).isEmpty)
    }

    func test_bundledManifest_publishesEveryBuiltInWithStableIdentityAndRules() throws {
        let manifest = try loadBundledManifest()
        for builtIn in BrokerAgentProfile.builtIns {
            let entry = try XCTUnwrap(
                manifest.presets.first { $0.id == builtIn.id },
                "\(builtIn.name) is missing: existing installations cannot update it."
            )
            XCTAssertEqual(entry.name, builtIn.name)
            XCTAssertEqual(entry.rules, builtIn.rules.omittingExactRouteRoles(missingFrom: entry.rules), builtIn.name)
        }
    }

    func test_everyMixedPresetSuppliesClaudeAndCodexForAllNineRoles() throws {
        for preset in try loadBundledManifest().presets {
            let roles = preset.rules.roles
            // pm is published only once an installed build keeps exact rows (#427);
            // a preset that carries it is checked for presence, not for fallbacks.
            let expectedRoles = Set(BrokerPolicy.bundledDefault.roles.keys)
                .subtracting(BrokerPolicy.exactRouteRoles.filter { roles[$0] == nil })
            XCTAssertEqual(Set(roles.keys), expectedRoles, preset.name)

            for role in expectedRoles.sorted() where !BrokerPolicy.exactRouteRoles.contains(role) {
                let chain = try XCTUnwrap(roles[role], "\(preset.name)/\(role)")
                XCTAssertFalse(chain.isEmpty, "\(preset.name)/\(role)")
                guard preset.name != "Claude Only" else { continue }
                XCTAssertTrue(
                    chain.contains { $0.model.hasPrefix("claude-") },
                    "\(preset.name)/\(role) has no Claude fallback"
                )
                XCTAssertTrue(
                    chain.contains { $0.model.hasPrefix("gpt-") },
                    "\(preset.name)/\(role) has no Codex fallback"
                )
            }
        }
    }

    func test_localPiModelIsLastExecutionChoiceInMixedPresets() throws {
        let local = BrokerCandidate(route: .t3, instance: "pi", model: "default")
        for preset in try loadBundledManifest().presets {
            let chain = try XCTUnwrap(preset.rules.roles["execution"], preset.name)
            if preset.name == "Max Quality" || preset.name == "Claude Only" {
                XCTAssertFalse(chain.contains(local), preset.name)
            } else {
                XCTAssertEqual(chain.last, local, preset.name)
            }
        }
    }

    func test_balancedUsesTheApprovedDesignAndResearchChains() throws {
        let balanced = try XCTUnwrap(
            loadBundledManifest().presets.first { $0.id == BrokerAgentProfile.balancedID }
        )

        XCTAssertEqual(balanced.rules.roles["design"], [
            choice("claude-opus-5-6", .medium),
            choice("gpt-6.3-astra", .medium),
            choice("gpt-6.2-sol", .high),
            choice("claude-sonnet-5-6", .high),
        ])
        XCTAssertEqual(balanced.rules.roles["research"], [
            choice("claude-opus-5-6", .high),
            choice("claude-fable-5-2"),
            choice("gpt-6.2-sol", .medium),
            choice("gpt-6.3-astra", .medium),
            choice("claude-sonnet-5-6", .high),
        ])
    }

    func test_claudeFable52KeepsItsApprovedSlots() throws {
        let expected = BrokerEffortCapability(levels: BrokerEffort.builtInLevels, nilLabel: "Adaptive (high)")
        let expectedSlots: [String: [String: Int]] = [
            "Balanced": ["legal-review": 2, "planning": 2, "research": 1, "review": 2],
            "Conserve Quota": ["design": 3, "legal-review": 2, "planning": 3, "research": 3, "review": 3],
            "Max Quality": ["design": 1, "heavy": 4, "legal-review": 2, "planning": 2, "research": 1, "review": 2],
            "Offload Execution": ["legal-review": 2, "planning": 2, "research": 1, "review": 2],
            "Balanced (No Opus)": ["design": 3, "heavy": 3, "legal-review": 1, "planning": 3, "research": 3, "review": 0, "standard": 3, "verification": 3],
            "Claude Only": ["design": 2, "legal-review": 1, "planning": 2, "research": 1, "review": 1],
            "Balanced (No Fable)": [:],
        ]
        let presets = try loadBundledManifest().presets
        XCTAssertEqual(Set(presets.map(\.name)), Set(expectedSlots.keys))
        for preset in presets {
            let slots = try XCTUnwrap(expectedSlots[preset.name])
            for (role, chain) in preset.rules.roles {
                let actual = chain.indices.filter { chain[$0].model == "claude-fable-5-2" }
                XCTAssertEqual(actual, slots[role].map { [$0] } ?? [], "\(preset.name)/\(role)")
                if let slot = slots[role], chain.indices.contains(slot) {
                    XCTAssertEqual(chain[slot], choice("claude-fable-5-2"), "\(preset.name)/\(role)")
                }
            }
            XCTAssertTrue(Set(slots.keys).isSubset(of: Set(preset.rules.roles.keys)), preset.name)
            let chainModels = Set(preset.rules.roles.values.flatMap { $0 }.map(\.model))
            XCTAssertFalse(chainModels.contains("claude-fable-5-1"), preset.name)
            // 5.1 stays in the catalog so saved settings and explicit 5.1 use keep working.
            for model in ["claude-fable-5-1", "claude-fable-5-2"] {
                XCTAssertEqual(preset.rules.agentModelAliases[model], "fable", preset.name)
                XCTAssertEqual(preset.rules.models[model]?.effort, expected, preset.name)
            }
        }
        let base = BrokerPolicy.bundledDefault
        let baseChainModels = Set(base.roles.values.flatMap { $0 }.map(\.model))
        XCTAssertTrue(baseChainModels.contains("claude-fable-5-2"))
        XCTAssertFalse(baseChainModels.contains("claude-fable-5-1"))
        for model in ["claude-fable-5-1", "claude-fable-5-2"] {
            XCTAssertEqual(base.agentModelAliases[model], "fable")
            XCTAssertEqual(base.models[model]?.effort, expected)
        }
    }

    func test_allPresetsRoute56ModelsAndKeepOlderOnesAvailableForSavedPolicies() throws {
        for preset in try loadBundledManifest().presets {
            let routed = Set(preset.rules.roles.values.flatMap { $0 }.map(\.model))
            XCTAssertTrue(routed.contains("claude-sonnet-5-6"), preset.name)
            for (alias, models) in [
                "opus": ["claude-opus-5-5", "claude-opus-5-6"],
                "sonnet": ["claude-sonnet-5", "claude-sonnet-5-5", "claude-sonnet-5-6"],
            ] {
                for model in models {
                    if !model.hasSuffix("-5-6") { XCTAssertFalse(routed.contains(model), "\(preset.name)/\(model)") }
                    XCTAssertEqual(preset.rules.agentModelAliases[model], alias, "\(preset.name)/\(model)")
                    XCTAssertNotNil(preset.rules.models[model], "\(preset.name)/\(model)")
                }
            }
        }
    }

    /// The exact published chains, as `model:effort`. A chain change is a live
    /// routing change for every install, so it must be edited here on purpose.
    func test_everyPresetCarriesTheApprovedChains() throws {
        let approved: [String: [String: String]] = [
            "Balanced": [
                "design": "claude-opus-5-6:medium gpt-6.3-astra:medium gpt-6.2-sol:high claude-sonnet-5-6:high",
                "execution": "claude-opus-5-6:medium gpt-6.2-sol:high gpt-6.3-astra:medium claude-sonnet-5-6:high t3:pi/default",
                "explore": "gpt-6-luna:medium claude-sonnet-5-6:low",
                "heavy": "claude-opus-5-6:medium gpt-6.2-sol:high gpt-6.3-astra:high claude-sonnet-5-6:high",
                "legal-review": "claude-opus-5-6:high gpt-6.3-astra:medium claude-fable-5-2",
                "planning": "claude-opus-5-6:high gpt-6.3-astra:medium claude-fable-5-2 gpt-6.2-sol:high claude-sonnet-5-6:high",
                "research": "claude-opus-5-6:high claude-fable-5-2 gpt-6.2-sol:medium gpt-6.3-astra:medium claude-sonnet-5-6:high",
                "review": "claude-opus-5-6:high gpt-6.3-astra:medium claude-fable-5-2 gpt-6.2-sol:high claude-sonnet-5-6:high",
                "standard": "claude-sonnet-5-6:high gpt-6.2-sol:medium gpt-6.3-astra:medium claude-opus-5-6:medium",
                "verification": "claude-sonnet-5-6:high gpt-6.2-sol:medium gpt-6.3-astra:medium claude-opus-5-6:medium",
            ],
            "Conserve Quota": [
                "design": "claude-sonnet-5-6:high claude-opus-5-6:medium gpt-6.2-sol:medium claude-fable-5-2",
                "execution": "gpt-6.2-sol:medium claude-sonnet-5-6:medium t3:pi/default",
                "explore": "gpt-6-luna:medium claude-sonnet-5-6:low",
                "heavy": "claude-sonnet-5-6:high gpt-6.2-sol:high claude-opus-5-6:medium",
                "legal-review": "claude-opus-5-6:high gpt-6.3-astra:medium claude-fable-5-2",
                "planning": "claude-sonnet-5-6:high claude-opus-5-6:medium gpt-6.2-sol:medium claude-fable-5-2",
                "research": "claude-sonnet-5-6:high claude-opus-5-6:medium gpt-6.2-sol:medium claude-fable-5-2",
                "review": "claude-sonnet-5-6:high claude-opus-5-6:medium gpt-6.2-sol:medium claude-fable-5-2",
                "standard": "claude-sonnet-5-6:medium gpt-6.2-sol:medium gpt-6-luna:high",
                "verification": "gpt-6.2-sol:low claude-sonnet-5-6:medium",
            ],
            "Max Quality": [
                "design": "claude-opus-5-6:high claude-fable-5-2 gpt-6.2-sol:medium gpt-6.3-astra:medium claude-sonnet-5-6:high",
                "execution": "claude-opus-5-6:high gpt-6.3-astra:high gpt-6.2-sol:high claude-sonnet-5-6:high",
                "explore": "claude-sonnet-5-6:medium gpt-6-luna:high",
                "heavy": "claude-opus-5-6:high gpt-6.3-astra:high gpt-6.2-sol:high claude-sonnet-5-6:high claude-fable-5-2",
                "legal-review": "claude-opus-5-6:high gpt-6.3-astra:medium claude-fable-5-2",
                "planning": "claude-opus-5-6:high gpt-6.3-astra:high claude-fable-5-2",
                "research": "claude-opus-5-6:high claude-fable-5-2 gpt-6.2-sol:medium gpt-6.3-astra:medium claude-sonnet-5-6:high",
                "review": "claude-opus-5-6:high gpt-6.3-astra:high claude-fable-5-2",
                "standard": "claude-opus-5-6:medium gpt-6.2-sol:high gpt-6.3-astra:high claude-sonnet-5-6:high",
                "verification": "claude-opus-5-6:high gpt-6.2-sol:medium gpt-6.3-astra:medium claude-sonnet-5-6:high",
            ],
            "Offload Execution": [
                "design": "claude-opus-5-6:medium gpt-6.3-astra:medium gpt-6.2-sol:high claude-sonnet-5-6:high",
                "execution": "gpt-6.2-sol:medium gpt-6.3-astra:medium claude-sonnet-5-6:high t3:pi/default",
                "explore": "gpt-6-luna:medium claude-sonnet-5-6:low",
                "heavy": "gpt-6.2-sol:high claude-opus-5-6:medium gpt-6.3-astra:medium claude-sonnet-5-6:high",
                "legal-review": "claude-opus-5-6:high gpt-6.3-astra:medium claude-fable-5-2",
                "planning": "claude-opus-5-6:high gpt-6.3-astra:medium claude-fable-5-2 gpt-6.2-sol:high claude-sonnet-5-6:high",
                "research": "claude-opus-5-6:high claude-fable-5-2 gpt-6.2-sol:medium gpt-6.3-astra:medium claude-sonnet-5-6:high",
                "review": "claude-opus-5-6:high gpt-6.3-astra:medium claude-fable-5-2 gpt-6.2-sol:high claude-sonnet-5-6:high",
                "standard": "gpt-6.2-sol:medium gpt-6.3-astra:medium claude-sonnet-5-6:medium",
                "verification": "gpt-6.2-sol:medium gpt-6.3-astra:medium claude-sonnet-5-6:high",
            ],
            "Balanced (No Opus)": [
                "design": "gpt-6.3-astra:medium claude-sonnet-5-6:xhigh gpt-6.2-sol:high claude-fable-5-2",
                "execution": "gpt-6.3-astra:medium gpt-6.2-sol:medium claude-sonnet-5-6:high t3:pi/default",
                "explore": "gpt-6-luna:medium claude-sonnet-5-6:low",
                "heavy": "gpt-6.3-astra:high gpt-6.2-sol:high claude-sonnet-5-6:xhigh claude-fable-5-2",
                "legal-review": "gpt-6.3-astra:medium claude-fable-5-2",
                "planning": "gpt-6.3-astra:medium claude-sonnet-5-6:xhigh gpt-6.2-sol:high claude-fable-5-2",
                "research": "gpt-6.2-sol:medium gpt-6.3-astra:medium claude-sonnet-5-6:xhigh claude-fable-5-2",
                "review": "claude-fable-5-2 gpt-6.3-astra:medium gpt-6.2-sol:high claude-sonnet-5-6:high",
                "standard": "claude-sonnet-5-6:high gpt-6.2-sol:medium gpt-6.3-astra:medium claude-fable-5-2",
                "verification": "claude-sonnet-5-6:high gpt-6.2-sol:medium gpt-6.3-astra:medium claude-fable-5-2",
            ],
            "Claude Only": [
                "design": "claude-opus-5-6:high claude-sonnet-5-6:high claude-fable-5-2",
                "execution": "claude-sonnet-5-6:high",
                "explore": "claude-sonnet-5-6:low",
                "heavy": "claude-opus-5-6:medium claude-sonnet-5-6:high",
                "legal-review": "claude-opus-5-6:high claude-fable-5-2",
                "planning": "claude-opus-5-6:high claude-sonnet-5-6:high claude-fable-5-2",
                "research": "claude-opus-5-6:high claude-fable-5-2 claude-sonnet-5-6:high",
                "review": "claude-opus-5-6:high claude-fable-5-2 claude-sonnet-5-6:high",
                "standard": "claude-sonnet-5-6:high",
                "verification": "claude-sonnet-5-6:high",
            ],
            "Balanced (No Fable)": [
                "design": "claude-opus-5-6:medium gpt-6.3-astra:medium gpt-6.2-sol:high claude-sonnet-5-6:high",
                "execution": "claude-opus-5-6:medium gpt-6.2-sol:high gpt-6.3-astra:medium claude-sonnet-5-6:high t3:pi/default",
                "explore": "gpt-6-luna:medium claude-sonnet-5-6:low",
                "heavy": "claude-opus-5-6:medium gpt-6.2-sol:high gpt-6.3-astra:high claude-sonnet-5-6:high",
                "legal-review": "claude-opus-5-6:high gpt-6.3-astra:medium claude-sonnet-5-6:high",
                "planning": "claude-opus-5-6:high gpt-6.3-astra:medium gpt-6.2-sol:high claude-sonnet-5-6:high",
                "research": "claude-opus-5-6:high gpt-6.2-sol:medium gpt-6.3-astra:medium claude-sonnet-5-6:high",
                "review": "claude-opus-5-6:high gpt-6.3-astra:medium gpt-6.2-sol:high claude-sonnet-5-6:high",
                "standard": "claude-sonnet-5-6:high gpt-6.2-sol:medium gpt-6.3-astra:medium claude-opus-5-6:medium",
                "verification": "claude-sonnet-5-6:high gpt-6.2-sol:medium gpt-6.3-astra:medium claude-opus-5-6:medium",
            ],
        ]
        let presets = try loadBundledManifest().presets
        XCTAssertEqual(Set(presets.map(\.name)), Set(approved.keys))
        for preset in presets {
            let expected = try XCTUnwrap(approved[preset.name])
            XCTAssertEqual(Set(preset.rules.roles.keys), Set(expected.keys), preset.name)
            for (role, chain) in preset.rules.roles {
                let actual = chain.map { candidate -> String in
                    let name = candidate.route == .auto ? candidate.model : candidate.id
                    return candidate.effort.map { "\(name):\($0.rawValue)" } ?? name
                }
                XCTAssertEqual(actual.joined(separator: " "), expected[role], "\(preset.name)/\(role)")
            }
        }
    }

    func test_publishedPresetsNeverRouteHaikuOrRunAstraAtLowEffort() throws {
        for preset in try loadBundledManifest().presets {
            for (role, chain) in preset.rules.roles {
                XCTAssertFalse(chain.contains { $0.model.contains("haiku") }, "\(preset.name)/\(role)")
                for candidate in chain where ["gpt-6-astra", "gpt-6.2-astra", "gpt-6.3-astra"].contains(candidate.model) {
                    XCTAssertNotEqual(candidate.effort, .low, "\(preset.name)/\(role)")
                }
            }
        }
    }

    func test_conserveJudgmentUsesSolAndReservesAstraForLegalReview() throws {
        let conserve = try XCTUnwrap(
            loadBundledManifest().presets.first { $0.id == BrokerAgentProfile.conserveID }
        )

        for role in BrokerAgentProfile.judgmentRoles {
            XCTAssertTrue(
                conserve.rules.roles[role, default: []].contains { $0.model == "gpt-6.2-sol" },
                role
            )
        }
        for model in ["gpt-6-astra", "gpt-6.2-astra", "gpt-6.3-astra"] {
            let astraRoles = conserve.rules.roles.filter { $0.value.contains { $0.model == model } }
            // The older Astra models stay in the catalog for saved policies only.
            XCTAssertEqual(Set(astraRoles.keys), model == "gpt-6.3-astra" ? ["legal-review"] : [], model)
            XCTAssertNotNil(conserve.rules.models[model], model)
        }
    }

    /// The published rules must survive the same decode the app applies to
    /// them, so a chain that only exists in the file is caught here rather
    /// than by a user whose routing quietly lost a candidate.
    func test_bundledManifest_publishedBuiltInsCarryAModelForEveryShippedRole() throws {
        let manifest = try loadBundledManifest()

        for builtIn in BrokerAgentProfile.builtIns {
            let entry = try XCTUnwrap(manifest.presets.first { $0.id == builtIn.id })
            for role in builtIn.rules.roles.keys
            where !BrokerPolicy.exactRouteRoles.contains(role) || entry.rules.roles[role] != nil {
                XCTAssertFalse(
                    entry.rules.roles[role]?.isEmpty ?? true,
                    "\(builtIn.name)/\(role) publishes no candidate"
                )
            }
        }
    }

    /// The manifest is how an install already sitting on Max Quality learns
    /// that `review` may now return a confirmable degraded pick instead of
    /// erroring, so the published rule is asserted directly rather than only
    /// through the compiled-vs-published comparison above.
    func test_bundledManifest_maxQualityAllowsForcedDegradedForReviewOnly() throws {
        let manifest = try loadBundledManifest()
        let maxQuality = try XCTUnwrap(
            manifest.presets.first { $0.id == BrokerAgentProfile.maxQualityID }
        )

        XCTAssertEqual(maxQuality.rules.allowForcedDegraded["review"], true)
        for role in ["design", "planning", "research"] {
            XCTAssertEqual(
                maxQuality.rules.allowForcedDegraded[role], false,
                "\(role) still hard-stops rather than downgrading"
            )
        }
    }

    /// Rewrites compiled built-in rules while preserving manifest display
    /// metadata and every manifest-only preset.
    ///
    /// Skipped unless asked for, because a test that writes to the checkout by
    /// default is a test that can hide the very drift the guard above exists
    /// to report. Run it with:
    ///
    /// ```sh
    /// TEST_RUNNER_PINEMETER_WRITE_PRESET_MANIFEST=1 \
    ///   TEST_RUNNER_PINEMETER_PRESET_MANIFEST_PATH=$PWD/Pinemeter/Resources/broker-presets.json \
    ///   xcodebuild test -project Pinemeter.xcodeproj -scheme Pinemeter \
    ///   -only-testing:PinemeterTests/BrokerPresetManifestSyncTests/test_regenerateBundledManifest
    /// ```
    ///
    /// The `TEST_RUNNER_` prefix is what carries a variable from the shell
    /// into the test process; `xcodebuild` drops anything else.
    func test_regenerateBundledManifest() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["PINEMETER_WRITE_PRESET_MANIFEST"] == "1" else {
            throw XCTSkip("set PINEMETER_WRITE_PRESET_MANIFEST=1 to rewrite the manifest")
        }
        let path = try XCTUnwrap(
            environment["PINEMETER_PRESET_MANIFEST_PATH"],
            "PINEMETER_PRESET_MANIFEST_PATH must name the file to rewrite"
        )
        let url = URL(fileURLWithPath: path)

        let existing = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        let existingObject = (existing as? [String: Any]) ?? [:]
        let existingPresets = (existingObject["presets"] as? [[String: Any]]) ?? []
        let builtInIDs = Set(BrokerAgentProfile.builtIns.map { $0.id.uuidString.lowercased() })
        let compiledBuiltIns = try BrokerAgentProfile.builtIns.map { builtIn in
            let existingEntry = existingPresets.first {
                ($0["id"] as? String)?.lowercased() == builtIn.id.uuidString.lowercased()
            }
            // pm stays out of the file until it is already in it (#427).
            let existingRoles = ((existingEntry?["rules"] as? [String: Any])?["roles"] as? [String: Any]) ?? [:]
            let compiled = try entryDictionary(
                for: builtIn,
                keepingExactRoles: Set(BrokerPolicy.exactRouteRoles.filter { existingRoles[$0] != nil })
            )
            var entry = existingEntry ?? compiled
            entry["rules"] = compiled["rules"]
            return entry
        }
        let manifestOnly = existingPresets.filter {
            guard let id = ($0["id"] as? String)?.lowercased() else { return true }
            return !builtInIDs.contains(id)
        }
        var regenerated = existingObject
        regenerated["schema_version"] = 2
        regenerated["presets"] = compiledBuiltIns + manifestOnly
        let data = try JSONSerialization.data(
            withJSONObject: regenerated,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try data.write(to: url)
    }

    private func entryDictionary(
        for profile: BrokerAgentProfile, keepingExactRoles: Set<String>
    ) throws -> [String: Any] {
        var published = profile.rules
        for role in BrokerPolicy.exactRouteRoles where !keepingExactRoles.contains(role) {
            published.roles.removeValue(forKey: role)
        }
        let rulesData = try JSONEncoder().encode(published)
        let rules = try XCTUnwrap(
            JSONSerialization.jsonObject(with: rulesData) as? [String: Any]
        )
        return [
            "id": profile.id.uuidString,
            "name": profile.name,
            "detail": profile.detail,
            "symbol_name": profile.symbolName,
            "rules": rules,
        ]
    }

    private func choice(_ model: String, _ effort: BrokerEffort? = nil) -> BrokerCandidate {
        BrokerCandidate(route: .auto, model: model, effort: effort)
    }

    private func loadBundledManifest() throws -> BrokerPresetManifest {
        let url = try XCTUnwrap(
            BrokerPresetManifestTests.bundledManifestURL(),
            "broker-presets.json must ship in the app bundle"
        )
        return try BrokerPresetManifest.decode(from: Data(contentsOf: url))
    }
}
