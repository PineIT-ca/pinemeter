//
//  BrokerPMRoleTests.swift
//  PinemeterTests
//
//  The `pm` role is for project-PM thread starts and rotations only. It ranks
//  Opus lanes on T3 and nothing else, so a pick either names one of those lanes
//  or fails. These tests pin the shipped chain, the no-fallback behaviour when
//  every lane is out of service, and the saved-policy migration that adds the
//  role without touching anything else a saved policy holds.
//

import XCTest
@testable import Pinemeter

final class BrokerPMRoleTests: XCTestCase {
    private let laneOne = "t3:claudeAgent/claude-opus-5-5"
    // A neutral second instance id. The operator's real second lane is a
    // per-machine policy edit and is deliberately not named in shipped code.
    private let laneTwo = "t3:claude_alt/claude-opus-5-5"
    private let now = BrokerFixture.now

    private var shippedChain: [BrokerCandidate] {
        [BrokerCandidate(route: .t3, instance: "claudeAgent", model: "claude-opus-5-5", effort: .high)]
    }

    private func twoLanePolicy() -> BrokerPolicy {
        var policy = BrokerPolicy.bundledDefault
        policy.t3Instances.append(T3InstanceConfig(id: "claude_alt", name: "Claude Alt"))
        policy.roles["pm"] = [
            BrokerCandidate(route: .t3, instance: "claudeAgent", model: "claude-opus-5-5", effort: .high),
            BrokerCandidate(route: .t3, instance: "claude_alt", model: "claude-opus-5-5", effort: .high),
        ]
        return policy
    }

    private func pick(
        _ policy: BrokerPolicy,
        caller: String? = nil,
        cooldowns: [String: Date] = [:],
        t3: [String: T3Liveness]
    ) throws -> BrokerDecision {
        try BrokerEngine.decide(
            role: "pm", caller: caller, policy: policy, oracle: nil,
            cooldowns: cooldowns, now: now, t3: t3
        )
    }

    // MARK: - Shipped chain and picks

    func test_shippedPMRole_isOneOpusLaneDispatchedThroughT3() throws {
        XCTAssertEqual(BrokerPolicy.bundledDefault.roles["pm"], shippedChain)

        let decision = try pick(BrokerPolicy.bundledDefault, t3: BrokerFixture.reachable("claudeAgent"))

        XCTAssertEqual(decision.model, laneOne)
        XCTAssertEqual(decision.route, .t3)
        XCTAssertEqual(decision.invocation, .t3Dispatch(
            model: "claude-opus-5-5", instanceId: "claudeAgent", effort: .high))
        XCTAssertEqual(decision.effort, .high)
        XCTAssertFalse(decision.degraded)
        XCTAssertTrue(decision.backups.isEmpty, "pm has no other candidate to back up with")
    }

    func test_pmRole_bothLanesUnavailable_neverReturnsAnotherModel() throws {
        let policy = twoLanePolicy()
        let cooling = [laneOne: now.addingTimeInterval(3600), laneTwo: now.addingTimeInterval(3600)]
        let routeCooling = ["t3": now.addingTimeInterval(3600)]
        let bothReachable = BrokerFixture.reachable("claudeAgent", "claude_alt")
        let unreachable = [
            "claudeAgent": T3Liveness(reachable: false, why: "connection refused"),
            "claude_alt": T3Liveness(reachable: false, why: "connection refused"),
        ]
        let noSignal: [String: T3Liveness] = [:]

        for caller in ["claude-code", "codex"] {
            // Cooling but reachable: only a degraded pick of a pm lane, which
            // the caller must confirm with the operator before dispatching.
            for cooldowns in [cooling, routeCooling] {
                let decision = try pick(policy, caller: caller, cooldowns: cooldowns, t3: bothReachable)
                XCTAssertTrue(decision.degraded, "\(caller)")
                XCTAssertEqual(decision.source, .forcedDegraded, "\(caller)")
                XCTAssertNotNil(decision.degradedReason, "\(caller)")
                XCTAssertTrue([laneOne, laneTwo].contains(decision.model), "\(caller): \(decision.model)")
                XCTAssertTrue(
                    decision.backups.allSatisfy { [laneOne, laneTwo].contains($0.candidate) },
                    "\(caller): a backup named a model outside the pm lanes")
            }
            // Unreachable or no signal: nothing is invocable, so the pick fails.
            for signal in [unreachable, noSignal] {
                XCTAssertThrowsError(try pick(policy, caller: caller, t3: signal), "\(caller)") { error in
                    XCTAssertTrue(error is BrokerError, "\(caller): \(error)")
                }
            }
        }
    }

    func test_pmRole_secondLaneIsUsedOnlyWhenTheFirstIsUnavailable() throws {
        let policy = twoLanePolicy()
        let live = BrokerFixture.reachable("claudeAgent", "claude_alt")

        let first = try pick(policy, t3: live)
        XCTAssertEqual(first.model, laneOne)
        XCTAssertFalse(first.degraded)
        XCTAssertEqual(first.backups.map(\.candidate), [laneTwo])

        let second = try pick(policy, cooldowns: [laneOne: now.addingTimeInterval(3600)], t3: live)
        XCTAssertEqual(second.model, laneTwo)
        XCTAssertFalse(second.degraded)
        XCTAssertEqual(second.invocation, .t3Dispatch(
            model: "claude-opus-5-5", instanceId: "claude_alt", effort: .high))
        XCTAssertEqual(second.effort, .high)
    }

    // MARK: - Saved-policy migration

    private func reload(_ value: BrokerSettings) throws -> BrokerSettings {
        try JSONDecoder().decode(BrokerSettings.self, from: JSONEncoder().encode(value))
    }

    private func canonicalBytes(_ value: BrokerSettings) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    /// The proof the issue asks for: a customised saved policy, with its pin and
    /// a saved profile, decodes to exactly the same bytes as the same document
    /// with the migration already recorded, apart from the added pm role.
    func test_pmMigration_addsOnlyPMAndLeavesEverythingElseByteForByteUnchanged() throws {
        var stored = BrokerSettings.default
        stored.policy.roles.removeValue(forKey: "pm")
        stored.policy.roles["planning"] = [
            BrokerCandidate(route: .native, model: "claude-fable-5"),
            BrokerCandidate(route: .codex, model: "gpt-6.1-sol", effort: .low),
        ]
        stored.policy.roles.removeValue(forKey: "review")
        stored.policy.roles["ops-custom"] = [BrokerCandidate(route: .auto, model: "custom-model")]
        stored.activeProfileRules = stored.policy.ruleSet
        stored.profiles = [BrokerAgentProfile(
            id: UUID(), name: "Saved", detail: "", symbolName: "leaf",
            isBuiltIn: false, rules: stored.policy.ruleSet
        )]

        var control = stored
        control.appliedRoutingMigrations.insert(BrokerSettings.pmRoleMigrationID)
        stored.appliedRoutingMigrations.remove(BrokerSettings.pmRoleMigrationID)

        let baseline = try reload(control)
        var migrated = try reload(stored)

        XCTAssertNil(baseline.policy.roles["pm"])
        XCTAssertEqual(migrated.policy.roles["pm"], shippedChain)
        XCTAssertEqual(migrated.activeProfileRules?.roles["pm"], shippedChain)
        XCTAssertEqual(migrated.profiles.first?.rules.roles["pm"], shippedChain)
        XCTAssertTrue(migrated.appliedRoutingMigrations.contains(BrokerSettings.pmRoleMigrationID))

        migrated.policy.roles.removeValue(forKey: "pm")
        migrated.activeProfileRules?.roles.removeValue(forKey: "pm")
        migrated.profiles[0].rules.roles.removeValue(forKey: "pm")
        XCTAssertEqual(try canonicalBytes(migrated), try canonicalBytes(baseline))
    }

    /// A policy whose chains name no Opus model still gets pm as shipped: the
    /// role is Opus on one lane or it is unavailable, so unlike the legal-review
    /// migration nothing narrows it to the models a policy already allows.
    func test_pmMigration_isNotFilteredByTheModelsAPolicyAllows() throws {
        var stored = BrokerSettings.default
        stored.policy.roles = ["review": [BrokerCandidate(route: .auto, model: "gpt-6-astra")]]
        stored.activeProfileRules = stored.policy.ruleSet
        stored.appliedRoutingMigrations.remove(BrokerSettings.pmRoleMigrationID)

        let migrated = try reload(stored)

        XCTAssertEqual(migrated.policy.roles["pm"], shippedChain)
        XCTAssertEqual(migrated.activeProfileRules?.roles["pm"], shippedChain)
        XCTAssertEqual(migrated.policy.roles["review"], [BrokerCandidate(route: .auto, model: "gpt-6-astra")])
    }

    func test_pmMigration_keepsACustomChainAndNeverResurrectsADeletedRole() throws {
        let twoLane = [
            BrokerCandidate(route: .t3, instance: "claudeAgent", model: "claude-opus-5-5", effort: .high),
            BrokerCandidate(route: .t3, instance: "claude_alt", model: "claude-opus-5-5", effort: .high),
        ]
        var stored = BrokerSettings.default
        stored.policy.roles["pm"] = twoLane
        stored.activeProfileRules = stored.policy.ruleSet
        stored.appliedRoutingMigrations.remove(BrokerSettings.pmRoleMigrationID)

        var kept = try reload(stored)
        XCTAssertEqual(kept.policy.roles["pm"], twoLane)
        XCTAssertEqual(kept.activeProfileRules?.roles["pm"], twoLane)

        kept.policy.roles.removeValue(forKey: "pm")
        XCTAssertNil(try reload(kept).policy.roles["pm"], "a recorded migration must not bring a deleted role back")
    }

    func test_stalePreset_preservesACustomPMChain() {
        let custom = [
            BrokerCandidate(route: .t3, instance: "claudeAgent", model: "claude-opus-5-5", effort: .high),
            BrokerCandidate(route: .t3, instance: "claude_alt", model: "claude-opus-5-5", effort: .high),
        ]
        var settings = BrokerSettings.default
        settings.policy.roles["pm"] = custom
        settings.activeProfileRules = settings.policy.ruleSet
        var stale = BrokerAgentProfile.balanced
        stale.rules = settings.policy.ruleSet
        stale.rules.roles.removeValue(forKey: "pm")
        settings.updateRemotePresets([stale])
        XCTAssertFalse(settings.activeProfileHasUpdatedRules)
        settings.applyProfile(id: stale.id)
        XCTAssertEqual(settings.policy.roles["pm"], custom)
    }

    func test_pmRole_isNotLedByTheFableCampaign() {
        var settings = BrokerSettings.default
        settings.fableCampaign = FableCampaign(expiresAt: now.addingTimeInterval(3600), accountDeadlines: [:])
        let effective = settings.effectivePolicy(now: now)
        XCTAssertEqual(effective.roles["pm"], shippedChain)
        XCTAssertEqual(effective.roles["review"]?.first?.id, "auto/claude-fable-5-2")
    }

    @MainActor
    func test_pmRole_isNotListedInTheModelOnlyPolicyEditor() {
        let roles = BrokerPolicyEditorView.visibleRoleNames(in: .bundledDefault)
        XCTAssertFalse(roles.contains("pm"))
        XCTAssertEqual(roles.count, BrokerPolicy.bundledDefault.roles.count - 1)
    }

    /// Profiles, presets and the policy editor collapse every other role to one
    /// `auto` row per model. pm must keep its exact T3 rows through all of them,
    /// or a pick would expand onto native and onto other instances.
    @MainActor
    func test_pmRole_keepsExactT3RowsThroughProfilesAndTheEditor() throws {
        let twoLane = [
            BrokerCandidate(route: .t3, instance: "claudeAgent", model: "claude-opus-5-5", effort: .high),
            BrokerCandidate(route: .t3, instance: "claude_alt", model: "claude-opus-5-5", effort: .high),
        ]
        XCTAssertEqual(BrokerAgentProfile.balanced.rules.roles["pm"], shippedChain)

        var rules = BrokerPolicy.bundledDefault.ruleSet
        rules.roles["pm"] = twoLane
        XCTAssertEqual(rules.modelRouted.roles["pm"], twoLane)

        var profile = BrokerAgentProfile.balanced
        profile.rules = rules
        let decoded = try JSONDecoder().decode(BrokerAgentProfile.self, from: JSONEncoder().encode(profile))
        XCTAssertEqual(decoded.rules.roles["pm"], twoLane)

        var settings = BrokerSettings.default
        settings.policy.apply(rules)
        XCTAssertEqual(settings.policy.roles["pm"], twoLane)

        XCTAssertEqual(BrokerPolicyEditorView.modelChoices(role: "pm", in: twoLane), twoLane)
        XCTAssertEqual(
            BrokerPolicyEditorView.modelChoices(role: "review", in: twoLane).map(\.id),
            ["auto/claude-opus-5-5"]
        )
    }

    /// pm has no fallback by design, so a Mac whose Claude instance does not
    /// detect Opus (or has no such instance) leaves pm unavailable. That must
    /// not block restoring unrelated rules, and the restore keeps the exact row.
    func test_pmRole_unservedLaneDoesNotBlockRestoringOtherRules() {
        let cases: [[T3InstanceConfig]] = [
            // The instance exists but detected only another model.
            [T3InstanceConfig(
                id: "claudeAgent", name: "Claude Agent", origin: .detected,
                driver: "claudeAgent", detectedModels: ["claude-fable-5"]
            )],
            // The Mac has no Claude instance at all.
            [],
        ]
        for instances in cases {
            var settings = BrokerSettings.default
            settings.applyProfile(id: BrokerAgentProfile.balancedID)
            settings.policy.t3Instances = instances
            var revision = settings.policy.ruleSet
            revision.thresholds.weeklyPct -= 1
            XCTAssertNil(settings.revisionRestoreError(id: BrokerAgentProfile.balancedID, rules: revision))
            XCTAssertTrue(settings.restoreProfileRules(id: BrokerAgentProfile.balancedID, rules: revision))
            XCTAssertEqual(settings.policy.roles["pm"], shippedChain)
        }
    }

    /// The published presets do not carry pm (an installed older build would
    /// collapse its exact row), so every manifest-supplied profile lacks it.
    /// Switching to one must keep the pm role the migration added, and must not
    /// make every built-in read as manifest-supplied.
    func test_pmRole_survivesSwitchingToEveryManifestSuppliedProfile() throws {
        let manifest = try BrokerPresetManifest.decode(
            from: Data(contentsOf: XCTUnwrap(BrokerPresetManifestTests.bundledManifestURL()))
        )
        XCTAssertTrue(manifest.presets.allSatisfy { $0.rules.roles["pm"] == nil })

        var settings = BrokerSettings.default
        settings.updateRemotePresets(manifest.presets)
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        XCTAssertEqual(settings.policy.roles["pm"], shippedChain)

        for preset in manifest.presets {
            settings.applyProfile(id: preset.id)
            XCTAssertEqual(settings.policy.roles["pm"], shippedChain, preset.name)
            XCTAssertEqual(settings.activeProfileRules?.roles["pm"], shippedChain, preset.name)
        }
        for builtIn in BrokerAgentProfile.builtIns {
            XCTAssertFalse(settings.manifestSuppliesRules(id: builtIn.id), builtIn.name)
        }
    }

    /// Once a later change publishes pm in the presets (#427), a manifest that
    /// carries it must not badge any built-in and must not add a pm row to the
    /// revision review. A manifest that omits it must not add one either.
    func test_publishedPM_isNeverBadgedAndNeverListedAsAChange() throws {
        var settings = BrokerSettings.default
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        let pin = try XCTUnwrap(settings.activeProfileRules)

        func pmRows(_ changes: [BrokerRoutingChange]) -> [BrokerRoutingChange] {
            changes.filter { if case .role(let change) = $0 { return change.role == "pm" } else { return false } }
        }

        // Every built-in published with pm, exactly as compiled.
        settings.updateRemotePresets(BrokerAgentProfile.builtIns.map {
            BrokerAgentProfile(id: $0.id, name: "Ignored", detail: "", symbolName: "leaf", rules: $0.rules)
        })
        XCTAssertTrue(BrokerAgentProfile.builtIns.allSatisfy { $0.rules.roles["pm"] != nil })
        for builtIn in BrokerAgentProfile.builtIns {
            XCTAssertFalse(settings.manifestSuppliesRules(id: builtIn.id), builtIn.name)
        }
        XCTAssertFalse(settings.activeProfileHasUpdatedRules)
        let published = try XCTUnwrap(settings.remotePresets.first { $0.id == BrokerAgentProfile.balancedID })
        let withPM = settings.routingChanges(
            from: pin, to: published.rules.fillingMissingRoles,
            defaultedRoles: BrokerSettings.defaultedRoles(storedRoles: Set(published.rules.roles.keys))
        )
        XCTAssertTrue(withPM.isEmpty)

        // A revision that omits pm leaves it to the live policy: still no pm row.
        var omitting = published.rules
        omitting.roles.removeValue(forKey: "pm")
        let withoutPM = settings.routingChanges(
            from: pin, to: omitting.fillingMissingRoles,
            defaultedRoles: BrokerSettings.defaultedRoles(storedRoles: Set(omitting.roles.keys))
        )
        XCTAssertTrue(pmRows(withoutPM).isEmpty)

        // A published pm that really differs is badged and listed.
        var different = published
        different.rules.roles["pm"] = [
            BrokerCandidate(route: .t3, instance: "claude_alt", model: "claude-opus-5-5", effort: .high),
        ]
        settings.updateRemotePresets([different])
        XCTAssertTrue(settings.manifestSuppliesRules(id: BrokerAgentProfile.balancedID))
        let changed = settings.routingChanges(
            from: pin, to: different.rules.fillingMissingRoles,
            defaultedRoles: BrokerSettings.defaultedRoles(storedRoles: Set(different.rules.roles.keys))
        )
        XCTAssertEqual(pmRows(changed).count, 1)
    }
}
