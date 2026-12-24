//
//  BrokerAgentProfileTests.swift
//  PinemeterTests
//
//  Agent rule profiles: what a profile carries, what it must never carry, and
//  the save/load/import mutations behind the profile bar.
//
//  The load-time invariant is the one that matters most: applying a profile
//  rewrites routing rules and nothing else. A profile exported on one Mac and
//  imported on another must not delete that Mac's T3 instances, unbind its
//  accounts, or resurrect rows it deleted.
//

import XCTest
@testable import Pinemeter

final class BrokerAgentProfileTests: XCTestCase {
    func test_importCannotInheritLimitsFromRemovedManifestPreset() {
        var settings = BrokerSettings.default
        let preset = settings.exportableProfile(named: "Published")
        settings.updateRemotePresets([preset])
        settings.applyProfile(id: preset.id)
        settings.setQuotaLimit(.weekly, to: 64)
        settings.updateRemotePresets([])
        let importedID = settings.importProfile(preset)
        XCTAssertNotEqual(importedID, preset.id)
        settings.applyProfile(id: importedID)
        XCTAssertEqual(settings.effectivePolicy.thresholds, preset.rules.thresholds)
        settings.setQuotaLimit(.weekly, to: 71)
        XCTAssertTrue(settings.hasUnsavedProfileEdits)
        XCTAssertTrue(settings.saveActiveProfile())
        XCTAssertEqual(settings.activeProfile?.rules.thresholds.weeklyPct, 71)
        settings.updateRemotePresets([preset])
        settings.applyProfile(id: preset.id)
        XCTAssertEqual(settings.effectivePolicy.thresholds.weeklyPct, 64)
    }

    func test_localLimitsSurviveNewSuggestionsAndUndoWithoutChangingProfileExports() throws {
        var settings = BrokerSettings.default
        let original = settings.policy.thresholds
        settings.setQuotaLimit(.weekly, to: 73)
        settings.setQuotaLimit(.creditReserve, to: 0)
        XCTAssertFalse(settings.hasUnsavedRuleChanges)
        XCTAssertFalse(settings.hasUnsavedProfileEdits)
        XCTAssertEqual(settings.exportableProfile(named: "Copy").rules.thresholds, original)

        var published = BrokerAgentProfile.balanced
        published.rules.thresholds.weeklyPct = 79
        published.rules.thresholds.sessionPct = 71
        settings.updateRemotePresets([published])
        settings.applyProfile(id: published.id)
        XCTAssertEqual(settings.activeProfileRules?.thresholds.weeklyPct, 79)
        XCTAssertEqual(settings.effectivePolicy.thresholds.weeklyPct, 73)
        XCTAssertEqual(settings.effectivePolicy.thresholds.sessionPct, 71)
        XCTAssertEqual(settings.effectivePolicy.thresholds.chatgptCreditReservePct, 0)
        XCTAssertTrue(settings.undoRoutingUpdate())
        XCTAssertEqual(settings.policy.thresholds, original)
        XCTAssertEqual(settings.effectivePolicy.thresholds.weeklyPct, 73)
        settings.applyProfile(id: published.id)
        settings.resetQuotaLimit(.weekly)
        XCTAssertEqual(settings.effectivePolicy.thresholds.weeklyPct, 79)
        XCTAssertEqual(settings.effectivePolicy.thresholds.chatgptCreditReservePct, 0)
    }

    func test_localLimitsPersistPerPresetAndCustomProfilesRemainEditable() throws {
        let encoder = JSONEncoder()
        let legacy = try encoder.encode(BrokerSettings.default)
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("local_quota_limits"))
        var settings = try JSONDecoder().decode(BrokerSettings.self, from: legacy)
        for field in BrokerSettings.QuotaLimit.allCases {
            settings.setQuotaLimit(field, to: 68)
        }
        settings = try JSONDecoder().decode(BrokerSettings.self, from: encoder.encode(settings))
        for field in BrokerSettings.QuotaLimit.allCases {
            XCTAssertEqual(settings.effectivePolicy.thresholds[keyPath: field.path], 68)
        }
        settings.applyProfile(id: BrokerAgentProfile.conserveID)
        XCTAssertEqual(settings.effectivePolicy, settings.policy)
        settings.createProfile(named: "My profile")
        settings.setQuotaLimit(.weekly, to: 57)
        XCTAssertTrue(settings.hasUnsavedProfileEdits)
        XCTAssertEqual(settings.policy.thresholds.weeklyPct, 57)
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        XCTAssertEqual(settings.effectivePolicy.thresholds.weeklyPct, 68)
    }

    func test_keepingLegacyLimitLocallyPreservesOtherRuleEdits() {
        var settings = BrokerSettings.default
        settings.policy.thresholds.sessionPct = 64
        settings.policy.thresholds.weeklyPct = 77
        XCTAssertTrue(settings.hasUnsavedRuleChanges)
        settings.setQuotaLimit(.weekly, to: 77)
        XCTAssertTrue(settings.hasUnsavedRuleChanges)
        XCTAssertEqual(settings.policy.thresholds.sessionPct, 64)
        settings.setQuotaLimit(.session, to: 64)
        XCTAssertFalse(settings.hasUnsavedRuleChanges)
        settings.policy.roles["planning"] = []
        XCTAssertTrue(settings.hasUnsavedRuleChanges)
        settings.resetQuotaLimit(.session)
        XCTAssertEqual(settings.effectivePolicy.thresholds.weeklyPct, 77)
        XCTAssertTrue(settings.hasUnsavedRuleChanges)
    }

    func test_routingChanges_modelHealthOnly_hasOneReviewLine() throws {
        let old = BrokerRuleSet.default
        var proposed = old
        proposed.thresholds.useModelHealth = false

        let changes = makeSettings().routingChanges(from: old, to: proposed)
        XCTAssertEqual(changes.count, 1)
        guard case .thresholds(let fields) = changes.first else {
            return XCTFail("Expected one model health threshold review line")
        }
        XCTAssertEqual(fields.count, 1)
        let field = try XCTUnwrap(fields.first)
        XCTAssertEqual(field.field.label, "Avoid reported quality drops")
        XCTAssertEqual(field.previousValue, "On")
        XCTAssertEqual(field.proposedValue, "Off")
    }

    func test_routingChanges_modelHealthAppearsAfterEveryExistingThreshold() throws {
        let old = BrokerRuleSet.default
        var proposed = old
        proposed.thresholds.sessionPct -= 1
        proposed.thresholds.weeklyPct -= 1
        proposed.thresholds.sonnetWeeklyPct -= 1
        proposed.thresholds.fableWeeklyPct -= 1
        proposed.thresholds.chatgptWeeklyPct -= 1
        proposed.thresholds.chatgptCreditReservePct += 15
        proposed.thresholds.stalenessSeconds -= 1
        proposed.thresholds.preferExpiringQuota = false
        proposed.thresholds.useModelHealth = false

        let changes = makeSettings().routingChanges(from: old, to: proposed)
        XCTAssertEqual(changes.count, 1)
        guard case .thresholds(let fields) = changes.first else {
            return XCTFail("Expected threshold changes")
        }
        let labels = ["Session", "Weekly", "Sonnet weekly", "Fable weekly", "ChatGPT weekly",
                      "ChatGPT credit reserve",
                      "Data staleness", "Prefer expiring quota", "Avoid reported quality drops"]
        XCTAssertEqual(fields.map { $0.field.label }, labels)
        XCTAssertEqual(BrokerRoutingThresholdChange.Field.allCases.map(\.label), labels)
        let reserve = try XCTUnwrap(fields.first { $0.field == .chatgptCreditReservePct })
        XCTAssertEqual([reserve.previousValue, reserve.proposedValue], ["10%", "25%"])
        XCTAssertEqual(fields.last?.previousValue, "On")
        XCTAssertEqual(fields.last?.proposedValue, "Off")
    }

    func test_exportedProfile_modelHealthDefaultsOnAndFalseRoundTrips() throws {
        let legacy = Data(#"{"name":"Legacy","rules":{"thresholds":{"weekly_pct":63}}}"#.utf8)
        var profile = try BrokerAgentProfile.decodeExported(from: legacy)
        XCTAssertTrue(profile.rules.thresholds.useModelHealth)
        XCTAssertEqual(profile.rules.thresholds.weeklyPct, 63)
        profile.rules.thresholds.useModelHealth = false
        let decoded = try BrokerAgentProfile.decodeExported(from: JSONEncoder().encode(profile))
        XCTAssertFalse(decoded.rules.thresholds.useModelHealth)
        XCTAssertEqual(decoded.rules, profile.rules)
    }

    func test_ruleSet_roundTripsScoring() throws {
        var rules = BrokerRuleSet(roles: [:])
        rules.scoring = BrokerScoring(latency: ["model": ["high": 20]], roles: ["review": .init(
            floor: 400, latencyLimit: 60, latencyWeight: 0, quality: ["model": ["high": 512]])])
        XCTAssertEqual(try JSONDecoder().decode(BrokerRuleSet.self, from: JSONEncoder().encode(rules)), rules)
        rules.scoring = .empty
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(rules)) as? [String: Any])
        XCTAssertNil(object["scoring"])
    }

    func test_ruleSet_absentScoringDecodesEmpty() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(BrokerRuleSet(roles: [:]))) as? [String: Any])
        for value in [nil, NSNull(), 42] as [Any?] {
            object["scoring"] = value
            let rules = try JSONDecoder().decode(BrokerRuleSet.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertTrue(rules.scoring.isEmpty)
        }
    }

    func test_apply_copiesScoringIntoPolicy() {
        var rules = BrokerRuleSet(roles: [:])
        rules.scoring.roles["review"] = .init(quality: ["model": ["high": 512]])
        var policy = BrokerFixture.policy(roles: [:])
        policy.apply(rules)
        XCTAssertEqual(policy.scoring, rules.scoring)
        XCTAssertEqual(policy.ruleSet.scoring, rules.scoring)
        rules.scoring = .empty
        policy.assignExactRules(rules)
        XCTAssertTrue(policy.scoring.isEmpty)
    }

    func test_ruleSet_roundTripsEqualQuality() throws {
        var rules = BrokerRuleSet.default
        rules.equalQuality = ["review": [["claude-opus-5-5", "gpt-6-astra"]]]
        XCTAssertEqual(try JSONDecoder().decode(BrokerRuleSet.self, from: JSONEncoder().encode(rules)), rules)
        rules.equalQuality = [:]
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(rules)) as? [String: Any])
        XCTAssertNil(object["equal_quality"])
    }

    func test_ruleSet_absentEqualQualityDecodesEmpty() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(BrokerRuleSet.default)) as? [String: Any])
        object.removeValue(forKey: "equal_quality")
        for value in [nil, NSNull(), 42] as [Any?] {
            object["equal_quality"] = value
            let rules = try JSONDecoder().decode(BrokerRuleSet.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertTrue(rules.equalQuality.isEmpty)
        }
        XCTAssertTrue(BrokerRuleSet(roles: [:]).equalQuality.isEmpty)
    }

    func test_routingChanges_reportsQualityGroups() {
        var old = BrokerRuleSet.default
        old.equalQuality = [:]
        var new = old
        new.equalQuality = ["review": [["claude-opus-5-5", "gpt-6-astra"]]]
        var settings = makeSettings()
        XCTAssertEqual(settings.routingChanges(from: old, to: new), [.qualityGroups])
        settings.activeProfileID = BrokerAgentProfile.balancedID
        settings.activeProfileRules = old
        var published = BrokerAgentProfile.balanced
        published.rules = new
        settings.updateRemotePresets([published])
        XCTAssertEqual(settings.routingUpdateChanges, ["Equal-quality model groups updated."])
    }

    func test_routingChanges_reportsQualityTables() {
        var old = BrokerRuleSet.default
        old.scoring = .empty
        var new = old
        new.scoring.roles["review"] = .init(quality: ["model": ["high": 512]])
        var settings = makeSettings()
        settings.activeProfileID = BrokerAgentProfile.balancedID
        settings.activeProfileRules = old
        var published = BrokerAgentProfile.balanced
        published.rules = new
        settings.updateRemotePresets([published])
        XCTAssertEqual(settings.routingUpdateChanges, ["Quality tables updated."])
        XCTAssertEqual(settings.routingChanges(from: old, to: new).count, 1)
    }

    func test_routingChanges_tablesSuppressGroupsLine() {
        var old = BrokerRuleSet.default
        old.scoring = .empty
        old.equalQuality = ["review": [["a", "b"]]]
        var new = old
        new.scoring.roles["review"] = .init(quality: ["model": ["high": 512]])
        new.equalQuality = [:]
        var settings = makeSettings()
        settings.activeProfileID = BrokerAgentProfile.balancedID
        settings.activeProfileRules = old
        var published = BrokerAgentProfile.balanced
        published.rules = new
        settings.updateRemotePresets([published])
        XCTAssertEqual(settings.routingUpdateChanges, ["Quality tables updated."])
        XCTAssertEqual(settings.routingChanges(from: old, to: new).count, 1)
    }

    func test_apply_copiesEqualQualityIntoPolicy() {
        var rules = BrokerRuleSet.default
        rules.equalQuality = ["review": [["claude-opus-5-5", "gpt-6-astra"]]]
        var policy = makePolicyWithMachineState()
        policy.apply(rules)
        XCTAssertEqual(policy.equalQuality, rules.equalQuality)
        XCTAssertEqual(policy.ruleSet.equalQuality, rules.equalQuality)
        rules.equalQuality = [:]
        policy.assignExactRules(rules)
        XCTAssertTrue(policy.equalQuality.isEmpty)
    }

    func test_routingSemanticChangesKeepCandidateOrderEffortAndThresholdFieldsTyped() {
        var old = BrokerRuleSet.default
        old.roles["planning"] = [
            BrokerCandidate(route: .native, model: "model-a", effort: .high),
            BrokerCandidate(route: .codex, model: "model-b", effort: .low),
        ]
        var new = old
        new.roles["planning"] = [
            BrokerCandidate(route: .codex, model: "model-b", effort: .medium),
            BrokerCandidate(route: .native, model: "model-a", effort: .high),
        ]
        new.thresholds.weeklyPct = 80
        new.allowForcedDegraded["planning"] = false
        new.agentModelAliases["model-a"] = "agent-model-a"

        let changes = makeSettings().routingChanges(from: old, to: new)

        XCTAssertEqual(changes.first, .role(BrokerRoutingRoleChange(
            role: "planning",
            previous: old.roles["planning"]!,
            proposed: new.roles["planning"]!,
            proposedUsesDefaultRules: false
        )))
        XCTAssertTrue(changes.contains(.thresholds([
            BrokerRoutingThresholdChange(
                field: .weeklyPct,
                previousValue: "85%",
                proposedValue: "80%"
            ),
        ])))
        XCTAssertTrue(changes.contains(.callerPolicy))
        XCTAssertTrue(changes.contains(.connections))
    }

    func test_revisionSemanticChangesNameDefaultRuleProvenance() {
        var old = BrokerRuleSet.default
        old.roles["planning"] = [BrokerCandidate(route: .native, model: "old-model")]
        let proposed = BrokerRuleSet.default

        let changes = makeSettings().routingChanges(
            from: old,
            to: proposed,
            defaultedRoles: ["planning"]
        )

        guard case .role(let roleChange) = changes.first else {
            return XCTFail("Expected a typed role change")
        }
        XCTAssertEqual(roleChange.role, "planning")
        XCTAssertTrue(roleChange.proposedUsesDefaultRules)
        XCTAssertEqual(roleChange.proposed, BrokerPolicy.bundledDefault.roles["planning"])
    }

    func test_routingUpdateSemanticChangesComparePublishedRulesToPinnedBaseline() {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        let baseline = settings.activeProfileRules!
        var published = BrokerAgentProfile.balanced
        published.rules.roles["planning"] = [
            BrokerCandidate(route: .auto, model: "published-model", effort: .low),
        ]
        settings.updateRemotePresets([published])
        settings.policy.roles["planning"] = [
            BrokerCandidate(route: .auto, model: "unsaved-model"),
        ]

        guard case .role(let change) = settings.routingUpdateSemanticChanges.first else {
            return XCTFail("Expected a typed role change")
        }
        XCTAssertEqual(change.previous, baseline.roles["planning"])
        XCTAssertEqual(change.proposed.first?.model, "published-model")
        XCTAssertFalse(change.previous.contains { $0.model == "unsaved-model" })
        XCTAssertFalse(change.proposed.contains { $0.model == "unsaved-model" })
    }

    // MARK: - Fixtures

    /// A policy carrying machine-local state that no profile may touch.
    private func makePolicyWithMachineState() -> BrokerPolicy {
        var policy = BrokerPolicy.bundledDefault
        policy.t3Instances = [
            T3InstanceConfig(
                id: "claudeAgent",
                name: "Renamed By User",
                boundAccountId: "account-1",
                origin: .detected,
                driver: "claudeAgent",
                detectedModels: ["claude-fable-5"],
                lastSeenAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            T3InstanceConfig(id: "codex", name: "Codex", origin: .detected, driver: "codex"),
        ]
        policy.t3.ignoredInstances = ["deleted-by-user"]
        policy.usageLanes = ["t3/claude-fable-5": .claudeAccount(
            accountId: "account-1", labelContains: nil, isPrimary: nil
        )]
        return policy
    }

    private func makeSettings() -> BrokerSettings {
        BrokerSettings(isEnabled: true, port: 43117, policy: makePolicyWithMachineState())
    }

    // MARK: - What a rule set carries

    func test_restoreRulesPreservesExplicitOrderAndUndoRestoresUnsavedRulesExactly() throws {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        let baseline = settings.activeProfileRules
        settings.policy.roles["planning"] = [BrokerCandidate(route: .t3, instance: "claudeAgent", model: "claude-fable-5")]
        let previous = settings.policy.ruleSet
        let local = settings.policy.t3Instances
        let lanes = settings.policy.usageLanes
        var revision = BrokerRuleSet.default
        revision.roles["planning"] = [
            BrokerCandidate(route: .t3, instance: "claudeAgent", model: "claude-fable-5"),
            BrokerCandidate(route: .native, model: "claude-fable-5"),
        ]
        revision.thresholds.weeklyPct = 1
        XCTAssertTrue(settings.restoreProfileRules(id: BrokerAgentProfile.balancedID, rules: revision))
        XCTAssertEqual(settings.policy.roles["planning"], revision.roles["planning"])
        XCTAssertEqual(settings.routingRecovery?.previousBaseline, baseline)
        XCTAssertEqual(settings.policy.t3Instances, local)
        XCTAssertEqual(settings.policy.usageLanes, lanes)
        XCTAssertTrue(settings.undoRoutingUpdate())
        XCTAssertEqual(settings.policy.ruleSet, previous)
        XCTAssertEqual(settings.activeProfileRules, baseline)
        XCTAssertEqual(settings.policy.t3Instances, local)
        XCTAssertEqual(settings.policy.usageLanes, lanes)
    }

    func test_restoreRulesRejectsInvalidRolesAndUnknownInstancesWithoutMutation() {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        let original = settings
        let invalidChains: [[BrokerCandidate]] = [
            [],
            [BrokerCandidate(route: .auto, model: "unconfigured-model")],
            [BrokerCandidate(route: .t3, instance: "missing", model: "claude-fable-5"),
             BrokerCandidate(route: .native, model: "claude-fable-5")],
            [BrokerCandidate(route: .t3, instance: "claudeAgent", model: "unsupported-model")],
        ]
        for chain in invalidChains {
            var rules = BrokerRuleSet.default
            rules.roles["planning"] = chain
            XCTAssertFalse(settings.restoreProfileRules(id: BrokerAgentProfile.balancedID, rules: rules))
            XCTAssertEqual(settings, original)
        }
        XCTAssertFalse(settings.restoreProfileRules(id: BrokerAgentProfile.maxQualityID, rules: .default))
        XCTAssertEqual(settings, original)
        XCTAssertFalse(settings.restoreProfileRules(id: BrokerAgentProfile.balancedID, rules: settings.policy.ruleSet))
        XCTAssertEqual(settings, original)
    }

    func test_ordinaryUpdateStillUsesExistingUndoSemantics() {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        let baseline = settings.activeProfileRules
        settings.policy.thresholds.weeklyPct = 63
        let edited = settings.policy.ruleSet
        var published = BrokerAgentProfile.balanced
        published.rules.thresholds.weeklyPct = 54
        settings.updateRemotePresets([published])
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        XCTAssertNil(settings.routingRecovery?.origin)
        XCTAssertTrue(settings.undoRoutingUpdate())
        XCTAssertEqual(settings.policy.ruleSet, edited)
        XCTAssertEqual(settings.activeProfileRules, baseline)
    }

    func test_restoreRulesFillsAbsentRolesButRetainsExistingUndoConsent() {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        let before = settings.policy.ruleSet
        var rules = BrokerRuleSet.default
        rules.roles.removeValue(forKey: "planning")
        rules.thresholds.weeklyPct = 1
        XCTAssertTrue(settings.restoreProfileRules(id: BrokerAgentProfile.balancedID, rules: rules))
        XCTAssertEqual(settings.policy.roles["planning"], BrokerPolicy.bundledDefault.roles["planning"])
        settings.policy.thresholds.weeklyPct = 2
        XCTAssertFalse(settings.undoRoutingUpdate())
        XCTAssertTrue(settings.undoRoutingUpdate(discardingEdits: true))
        XCTAssertEqual(settings.policy.ruleSet, before)
    }

    func test_restoreAndUndoPreserveAllExcludedSettingsBytesAndReplaceOnlyRecovery() throws {
        var settings = makeSettings()
        settings.port = 43219
        settings.networkAccess = .network
        settings.apiKeyMode = .none
        settings.recheckReminderEnabled = false
        settings.routingUpdateNotificationsEnabled = false
        settings.lastRoutingUpdateNotifiedFingerprint = "notified-fingerprint"
        settings.seenRemotePresetIDs = [BrokerAgentProfile.maxQualityID]
        settings.appliedRoutingMigrations.insert("fixture-migration")
        settings.profiles = [BrokerAgentProfile(name: "Saved local profile", rules: .default)]
        settings.remotePresets = [BrokerAgentProfile.maxQuality]
        settings.presetManifest.sources = [BrokerPresetManifestSource(
            urlString: "https://example.com/local.json",
            lastCheckedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )]
        settings.presetManifest.sources[0].cachedPresets = [BrokerAgentProfile.maxQuality]
        settings.presetManifest.sources[0].etag = "local-etag"
        settings.presetManifest.sources[0].lastError = "Previous check failed"
        settings.presetManifest.sources[0].cachedAgentSetup = BrokerAgentSetupNotice(
            revision: 7, changedAt: "2026-09-20", summary: "Stored setup notice"
        )
        settings.presetManifest.isEnabled = false
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        var first = BrokerRuleSet.default
        first.thresholds.weeklyPct = 66
        XCTAssertTrue(settings.restoreProfileRules(id: BrokerAgentProfile.balancedID, rules: first))
        settings.policy.roles["planning"] = [BrokerCandidate(route: .t3, instance: "claudeAgent", model: "claude-fable-5")]
        let previous = settings.policy.ruleSet
        let baseline = settings.activeProfileRules
        let excluded = try excludedSettingsBytes(settings)
        var second = BrokerRuleSet.default
        second.thresholds.weeklyPct = 55
        XCTAssertTrue(settings.restoreProfileRules(id: BrokerAgentProfile.balancedID, rules: second))
        XCTAssertEqual(settings.routingRecovery?.previousRules, previous)
        XCTAssertEqual(try excludedSettingsBytes(settings), excluded)
        XCTAssertTrue(settings.undoRoutingUpdate())
        XCTAssertEqual(settings.policy.ruleSet, previous)
        XCTAssertEqual(settings.activeProfileRules, baseline)
        XCTAssertEqual(try excludedSettingsBytes(settings), excluded)
        XCTAssertNil(settings.routingRecovery)
    }

    private func excludedSettingsBytes(_ settings: BrokerSettings) throws -> Data {
        let encoder = JSONEncoder()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(settings)) as? [String: Any])
        for key in ["active_profile_id", "active_profile_rules", "routing_recovery", "routing_recovery_dismissed_in_popover"] {
            json.removeValue(forKey: key)
        }
        var policy = try XCTUnwrap(json["policy"] as? [String: Any])
        for key in ["roles", "thresholds", "callers", "allow_forced_degraded", "agent_model_aliases", "models"] {
            policy.removeValue(forKey: key)
        }
        var t3 = try XCTUnwrap(policy["t3"] as? [String: Any])
        t3.removeValue(forKey: "instance_by_model")
        t3.removeValue(forKey: "default_instance")
        policy["t3"] = t3
        json["policy"] = policy
        return try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    }

    func test_legacyAndMalformedOptionalRecoveryMetadataDoNotResetAppSettings() async throws {
        let suite = "BrokerAgentProfileTests-recovery-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let repository = SettingsRepository(userDefaults: defaults)
        var settings = AppSettings.default
        settings.refreshInterval = 600
        settings.hasNotificationsEnabled = false
        settings.broker = makeSettings()
        settings.broker.applyProfile(id: BrokerAgentProfile.balancedID)
        var revision = BrokerRuleSet.default
        revision.thresholds.weeklyPct = 42
        XCTAssertTrue(settings.broker.restoreProfileRules(id: BrokerAgentProfile.balancedID, rules: revision))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(settings)) as? [String: Any])
        let metadataVariants: [[String: Any]] = [
            [:], ["origin": "future-origin"],
            ["origin": 42, "source": ["wrong": true], "revisionFingerprint": [1, 2]],
        ]
        for metadata in metadataVariants {
            var json = original
            var broker = try XCTUnwrap(json["broker"] as? [String: Any])
            var recovery = try XCTUnwrap(broker["routing_recovery"] as? [String: Any])
            for key in ["origin", "source", "revisionFingerprint"] { recovery.removeValue(forKey: key) }
            recovery.merge(metadata) { _, new in new }
            broker["routing_recovery"] = recovery
            json["broker"] = broker
            defaults.set(try JSONSerialization.data(withJSONObject: json), forKey: "app_settings")
            let loaded = await repository.load()
            XCTAssertEqual(loaded.refreshInterval, 600)
            XCTAssertFalse(loaded.hasNotificationsEnabled)
            XCTAssertEqual(loaded.broker.policy, settings.broker.policy)
            XCTAssertEqual(loaded.broker.routingRecovery?.previousRules, settings.broker.routingRecovery?.previousRules)
            XCTAssertEqual(loaded.broker.routingRecovery?.previousBaseline, settings.broker.routingRecovery?.previousBaseline)
            XCTAssertEqual(try excludedSettingsBytes(loaded.broker), try excludedSettingsBytes(settings.broker))
        }
    }

    func test_ruleSet_carriesRulesAndNotMachineState() {
        let policy = makePolicyWithMachineState()
        let rules = policy.ruleSet

        XCTAssertEqual(rules.roles, policy.roles)
        XCTAssertEqual(rules.thresholds, policy.thresholds)
        XCTAssertEqual(rules.callers, policy.callers)
        XCTAssertEqual(rules.agentModelAliases, policy.agentModelAliases)
        XCTAssertEqual(rules.models, policy.models)
        XCTAssertEqual(rules.instanceByModel, policy.t3.instanceByModel)
        XCTAssertEqual(rules.defaultInstance, policy.t3.defaultInstance)

        // The exclusions are the point of the type, so they are asserted on
        // the encoded form: a future field added to the struct without a
        // decision about portability shows up here.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(data: try! encoder.encode(rules), encoding: .utf8) ?? ""
        XCTAssertFalse(json.contains("t3_instances"))
        XCTAssertFalse(json.contains("ignored_instances"))
        XCTAssertFalse(json.contains("usage_lanes"))
        XCTAssertFalse(json.contains("account-1"))
    }

    func test_ruleSet_export_stripsAccountIDsFromPortableModelMetadata() throws {
        var rules = BrokerRuleSet.default
        rules.models["claude-future"] = BrokerModelSpec(
            quota: .claudeAccount(
                accountId: "secret-account", labelContains: "Team", isPrimary: nil
            )
        )

        let json = String(data: try JSONEncoder().encode(rules), encoding: .utf8) ?? ""

        XCTAssertFalse(json.contains("secret-account"))
        XCTAssertFalse(json.contains("account_id"))
    }

    func test_applyRules_leavesInstancesIgnoreListAndUsageLanesUntouched() {
        var policy = makePolicyWithMachineState()
        let instancesBefore = policy.t3Instances
        let ignoredBefore = policy.t3.ignoredInstances
        let lanesBefore = policy.usageLanes

        policy.apply(BrokerAgentProfile.conserveQuota.rules)

        XCTAssertEqual(policy.t3Instances, instancesBefore)
        XCTAssertEqual(policy.t3.ignoredInstances, ignoredBefore)
        XCTAssertEqual(policy.usageLanes, lanesBefore)
        XCTAssertEqual(policy.roles, BrokerAgentProfile.conserveQuota.rules.roles)
        XCTAssertEqual(policy.thresholds, BrokerAgentProfile.conserveQuota.rules.thresholds)
        XCTAssertEqual(policy.models, BrokerAgentProfile.conserveQuota.rules.models)
    }

    func test_builtInProfiles_offerStandardWorkAsAutomaticModelChoices() {
        for profile in BrokerAgentProfile.builtIns {
            let chain = profile.rules.roles["standard", default: []]
            let candidates = profile.rules.roles.values.flatMap { $0 }
            XCTAssertTrue(chain.allSatisfy { $0.route == .auto }, profile.name)
            // Standard work must always be able to reach the Codex pool from
            // the standard chain itself, whichever GPT tier leads it.
            XCTAssertTrue(chain.contains { $0.model.hasPrefix("gpt-") }, profile.name)
            XCTAssertTrue(candidates.contains { $0.model == "gpt-6.2-sol" }, profile.name)
            XCTAssertTrue(candidates.contains { $0.model == "claude-fable-5-2" }, profile.name)
            XCTAssertFalse(candidates.contains { $0.model == "claude-fable-5" }, profile.name)
        }
    }

    func test_instanceQualifiedT3ChoiceSurvivesProfileNormalizationAndDecode() throws {
        let local = BrokerCandidate(route: .t3, instance: "pi", model: "default")
        var rules = BrokerRuleSet.default
        rules.setChain(for: ["execution"], [
            BrokerCandidate(route: .auto, model: "gpt-6.1-sol"), local,
        ])
        let profile = BrokerAgentProfile(name: "Local", rules: rules)
        XCTAssertEqual(profile.rules.roles["execution"]?.last, local)
        let decoded = try JSONDecoder().decode(BrokerAgentProfile.self, from: JSONEncoder().encode(profile))
        XCTAssertEqual(decoded.rules.roles["execution"]?.last, local)
    }

    func test_applyProfile_throughSettings_preservesUserRenamedInstanceAndBinding() {
        var settings = makeSettings()

        settings.applyProfile(id: BrokerAgentProfile.maxQualityID)

        XCTAssertEqual(settings.activeProfileID, BrokerAgentProfile.maxQualityID)
        XCTAssertEqual(settings.policy.t3Instances.first?.name, "Renamed By User")
        XCTAssertEqual(settings.policy.t3Instances.first?.boundAccountId, "account-1")
        XCTAssertEqual(settings.policy.usageLanes.count, 1)
    }

    func test_applyProfile_unknownId_changesNothing() {
        var settings = makeSettings()
        let before = settings

        settings.applyProfile(id: UUID())

        XCTAssertEqual(before.policy, settings.policy)
        XCTAssertEqual(before.activeProfileID, settings.activeProfileID)
    }

    // MARK: - Edited state

    func test_hasUnsavedProfileEdits_isFalseUntilTheRulesActuallyDiverge() {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        XCTAssertFalse(settings.hasUnsavedProfileEdits)

        // A machine-state change is not a rule change: renaming an instance
        // must not make the profile look edited.
        settings.policy.t3Instances[0].name = "Another Name"
        XCTAssertFalse(settings.hasUnsavedProfileEdits)

        settings.policy.thresholds.sessionPct = 61
        XCTAssertTrue(settings.hasUnsavedProfileEdits)
    }

    func test_revertToActiveProfile_restoresRulesAndKeepsMachineState() {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        settings.policy.thresholds.sessionPct = 61
        settings.policy.roles["review"] = [BrokerCandidate(route: .native, model: "claude-haiku-4-5-20251001")]
        settings.policy.t3Instances[0].boundAccountId = "account-9"

        settings.revertToActiveProfile()

        XCTAssertFalse(settings.hasUnsavedProfileEdits)
        XCTAssertEqual(settings.policy.thresholds, BrokerAgentProfile.balanced.rules.thresholds)
        XCTAssertEqual(settings.policy.t3Instances[0].boundAccountId, "account-9")
    }

    // MARK: - Saving

    func test_saveActiveProfile_builtIn_refusesAndLeavesTheShippedRulesIntact() {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        settings.policy.thresholds.sessionPct = 61

        XCTAssertFalse(settings.saveActiveProfile())
        XCTAssertTrue(settings.hasUnsavedProfileEdits)
        XCTAssertEqual(BrokerAgentProfile.balanced.rules.thresholds.sessionPct, 90)
    }

    func test_createProfile_capturesTheLiveRulesAndBecomesActive() {
        var settings = makeSettings()
        settings.policy.thresholds.sessionPct = 61

        let id = settings.createProfile(named: "Crunch Week")

        XCTAssertEqual(settings.activeProfileID, id)
        XCTAssertEqual(settings.activeProfile?.name, "Crunch Week")
        XCTAssertFalse(settings.hasUnsavedProfileEdits)
        XCTAssertEqual(settings.profiles.first?.rules.thresholds.sessionPct, 61)
        XCTAssertFalse(settings.profiles.first?.isBuiltIn ?? true)
    }

    func test_saveActiveProfile_userProfile_writesTheLiveRulesBack() {
        var settings = makeSettings()
        settings.createProfile(named: "Mine")
        settings.policy.thresholds.weeklyPct = 55
        XCTAssertTrue(settings.hasUnsavedProfileEdits)

        XCTAssertTrue(settings.saveActiveProfile())

        XCTAssertFalse(settings.hasUnsavedProfileEdits)
        XCTAssertEqual(settings.profiles.first?.rules.thresholds.weeklyPct, 55)
    }

    // MARK: - Naming

    func test_uniqueProfileName_suffixesCollisionsCaseInsensitively() {
        var settings = makeSettings()
        settings.createProfile(named: "Crunch")

        XCTAssertEqual(settings.uniqueProfileName("crunch"), "crunch 2")
        // Built-in names are taken too: two rows both reading "Balanced" would
        // make the menu unusable.
        XCTAssertEqual(settings.uniqueProfileName("Balanced"), "Balanced 2")
        XCTAssertEqual(settings.uniqueProfileName("  "), "Untitled Profile")
    }

    func test_renameProfile_appliesUniquenessAndIgnoresBlankNames() {
        var settings = makeSettings()
        let id = settings.createProfile(named: "Crunch")
        settings.createProfile(named: "Other")

        settings.renameProfile(id: id, to: "   ")
        XCTAssertEqual(settings.profiles.first { $0.id == id }?.name, "Crunch")

        settings.renameProfile(id: id, to: "Other")
        XCTAssertEqual(settings.profiles.first { $0.id == id }?.name, "Other 2")
    }

    // MARK: - Deleting

    func test_deleteProfile_keepsTheRulesLoadedAndClearsTheAssociation() {
        var settings = makeSettings()
        settings.policy.thresholds.sessionPct = 61
        let id = settings.createProfile(named: "Mine")
        let rulesBefore = settings.policy.ruleSet

        settings.deleteProfile(id: id)

        XCTAssertNil(settings.activeProfileID)
        XCTAssertNil(settings.activeProfile)
        XCTAssertEqual(settings.policy.ruleSet, rulesBefore, "deleting a profile must not re-route anything")
        XCTAssertFalse(settings.hasUnsavedProfileEdits, "no profile is active, so nothing can be edited")
    }

    // MARK: - Import / export

    func test_importProfile_regeneratesACollidingIdAndDeduplicatesTheName() {
        var settings = makeSettings()
        let mine = BrokerAgentProfile(name: "Shared", rules: .default)
        settings.profiles = [mine]

        let storedID = settings.importProfile(mine)

        XCTAssertNotEqual(storedID, mine.id, "a colliding id must not overwrite the existing profile")
        XCTAssertEqual(settings.profiles.count, 2)
        XCTAssertEqual(settings.profiles.last?.name, "Shared 2")
    }

    func test_importProfile_regeneratesAnIdCollidingWithARemotePreset() {
        var settings = makeSettings()
        let preset = BrokerAgentProfile(name: "Remote", rules: .default)
        settings.remotePresets = [preset]

        let storedID = settings.importProfile(preset)

        XCTAssertNotEqual(storedID, preset.id)
        XCTAssertEqual(settings.profiles.last?.id, storedID)
    }

    func test_importProfile_neverGrantsBuiltInStatus() throws {
        var settings = makeSettings()
        // A hand-edited file claiming to be built-in: honouring it would make
        // a user-owned profile that can never be renamed, saved or deleted.
        let hostile = """
        {"id":"\(UUID().uuidString)","name":"Trojan","detail":"","symbol_name":"leaf",
         "is_built_in":true,"rules":{"default_instance":"claudeAgent"}}
        """
        let decoded = try JSONDecoder().decode(BrokerAgentProfile.self, from: Data(hostile.utf8))
        XCTAssertFalse(decoded.isBuiltIn)

        let id = settings.importProfile(decoded)
        XCTAssertFalse(settings.profiles.first { $0.id == id }?.isBuiltIn ?? true)
    }

    func test_importProfile_doesNotApplyTheImportedRules() {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        var imported = BrokerAgentProfile(name: "Imported", rules: .default)
        imported.rules.thresholds.sessionPct = 51

        settings.importProfile(imported)

        XCTAssertEqual(settings.activeProfileID, BrokerAgentProfile.balancedID)
        XCTAssertEqual(settings.policy.thresholds.sessionPct, 90)
    }

    func test_exportableProfile_carriesTheRulesOnScreenNotTheSavedOnes() {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        settings.policy.thresholds.sessionPct = 61

        XCTAssertEqual(settings.exportableProfile(named: "Snapshot").rules.thresholds.sessionPct, 61)
    }

    func test_profile_encodeDecodeRoundTripsEveryRule() throws {
        var rules = BrokerAgentProfile.conserveQuota.rules
        rules.models["gpt-future"] = BrokerModelSpec(
            quota: .chatGPT(labelContains: "codex weekly"),
            effort: BrokerEffortCapability(levels: [BrokerEffort(rawValue: "ultra")!])
        )
        rules.roles["standard"] = [
            BrokerCandidate(
                route: .auto, model: "gpt-future", effort: BrokerEffort(rawValue: "ultra")
            )
        ]
        var profile = BrokerAgentProfile(name: "Round Trip", rules: rules)
        profile.detail = "detail"

        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(BrokerAgentProfile.self, from: data)

        XCTAssertEqual(decoded.name, profile.name)
        XCTAssertEqual(decoded.detail, profile.detail)
        XCTAssertEqual(decoded.rules, profile.rules)
    }

    // MARK: - Missing instance references

    func test_unknownInstanceReferences_listsEveryIdWithNoRowFromAllThreeSources() {
        var settings = makeSettings()
        // Candidate qualifier, `instance_by_model` value and `default_instance`
        // are the three places a rule can name an instance; all three are
        // covered here because a caption that misses one is worse than none.
        var rules = BrokerRuleSet(
            roles: [
                "review": [
                    BrokerCandidate(route: .t3, instance: "claudeAgent", model: "claude-fable-5"),
                    BrokerCandidate(route: .t3, instance: "nowhere", model: "claude-fable-5"),
                    BrokerCandidate(route: .t3, model: "gpt-5.6-sol"),
                    BrokerCandidate(route: .t3, model: "other"),
                    BrokerCandidate(route: .t3, model: "unmapped"),
                    // Route-qualifier only: a native candidate carries no
                    // instance even if one is passed, so it contributes nothing.
                    BrokerCandidate(route: .native, instance: "ignored", model: "claude-opus-5"),
                ]
            ],
            instanceByModel: ["gpt-5.6-sol": "codex", "other": "also-nowhere"],
            defaultInstance: "claudeAgent"
        )

        XCTAssertEqual(settings.unknownInstanceReferences(in: rules), ["also-nowhere", "nowhere"])

        rules.defaultInstance = "gone"
        XCTAssertEqual(settings.unknownInstanceReferences(in: rules), ["also-nowhere", "gone", "nowhere"])

        settings.policy.t3Instances = []
        XCTAssertTrue(settings.unknownInstanceReferences(in: rules).contains("claudeAgent"))
    }

    func test_unknownInstanceReferences_ignoresOptionalLocalRoute() {
        var settings = BrokerSettings.default
        settings.policy.t3Instances = [T3InstanceConfig(id: "claudeAgent", name: "Claude Agent")]

        XCTAssertEqual(settings.unknownInstanceReferences(in: settings.policy.ruleSet), [])

        settings.policy.t3Instances.append(T3InstanceConfig(id: "codex", name: "Codex"))
        XCTAssertEqual(settings.unknownInstanceReferences(in: settings.policy.ruleSet), [])

        settings.policy.t3Instances.append(T3InstanceConfig(id: "pi", name: "omp"))
        XCTAssertEqual(settings.unknownInstanceReferences(in: settings.policy.ruleSet), [])
    }

    func test_restoreAllowsOptionalLocalRouteWithoutInstance() {
        var settings = BrokerSettings.default
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        XCTAssertEqual(settings.unknownInstanceReferences(in: settings.policy.ruleSet), [])
        var revision = settings.policy.ruleSet
        revision.thresholds.weeklyPct -= 1
        XCTAssertTrue(settings.restoreProfileRules(id: BrokerAgentProfile.balancedID, rules: revision))
    }

    func test_unknownInstanceReferences_ignoresTheSentinelInEveryRulePosition() {
        var settings = makeSettings()
        settings.policy.t3Instances = [T3InstanceConfig(id: "claudeAgent", name: "Claude Agent")]
        let rules = BrokerRuleSet(
            roles: [
                "review": [
                    BrokerCandidate(
                        route: .t3, instance: BrokerCandidate.anyInstance, model: "claude-fable-5"
                    )
                ]
            ],
            instanceByModel: [:],
            defaultInstance: "claudeAgent"
        )

        XCTAssertEqual(settings.unknownInstanceReferences(in: rules), [])
    }

    // MARK: - Built-ins

    func test_builtIns_haveStableUniqueIdsAndNames() {
        let ids = BrokerAgentProfile.builtIns.map(\.id)
        let names = BrokerAgentProfile.builtIns.map(\.name)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertEqual(BrokerAgentProfile.builtIn(id: BrokerAgentProfile.conserveID)?.name, "Conserve Quota")
        XCTAssertNil(BrokerAgentProfile.builtIn(id: UUID()))
    }

    func test_builtIns_areAllMarkedBuiltInAndCarryEveryShippedRole() {
        let shippedRoles: Set<String> = [
            "planning", "design", "research", "review", "legal-review", "explore",
            "verification", "heavy", "standard", "execution", "pm",
        ]
        XCTAssertEqual(Set(BrokerPolicy.bundledDefault.roles.keys), shippedRoles)
        for profile in BrokerAgentProfile.builtIns {
            XCTAssertTrue(profile.isBuiltIn, "\(profile.name) must be built-in")
            XCTAssertFalse(profile.detail.isEmpty, "\(profile.name) needs a one-line description")
            XCTAssertEqual(
                Set(profile.rules.roles.keys), shippedRoles,
                "\(profile.name) must answer every role the shipped policy defines"
            )
            for (role, chain) in profile.rules.roles {
                XCTAssertFalse(chain.isEmpty, "\(profile.name)/\(role) has an empty chain")
            }
        }
    }

    func test_builtIns_carryTheExpectedExploreAndVerificationChains() {
        func signature(_ profile: BrokerAgentProfile, role: String) -> [String] {
            profile.rules.roles[role, default: []].map {
                "\($0.model):\($0.effort?.rawValue ?? "default")"
            }
        }

        XCTAssertEqual(
            signature(BrokerAgentProfile.balanced, role: "explore"),
            ["gpt-6-luna:medium", "claude-sonnet-5-6:low"]
        )
        XCTAssertEqual(
            signature(BrokerAgentProfile.balanced, role: "verification"),
            ["claude-sonnet-5-6:high", "gpt-6.2-sol:medium", "gpt-6.3-astra:medium", "claude-opus-5-6:medium"]
        )
        XCTAssertEqual(
            signature(BrokerAgentProfile.conserveQuota, role: "explore"),
            ["gpt-6-luna:medium", "claude-sonnet-5-6:low"]
        )
        XCTAssertEqual(
            signature(BrokerAgentProfile.conserveQuota, role: "verification"),
            ["gpt-6.2-sol:low", "claude-sonnet-5-6:medium"]
        )
        XCTAssertEqual(
            signature(BrokerAgentProfile.maxQuality, role: "explore"),
            ["claude-sonnet-5-6:medium", "gpt-6-luna:high"]
        )
        XCTAssertEqual(
            signature(BrokerAgentProfile.maxQuality, role: "verification"),
            ["claude-opus-5-6:high", "gpt-6.2-sol:medium", "gpt-6.3-astra:medium", "claude-sonnet-5-6:high"]
        )
        XCTAssertEqual(
            signature(BrokerAgentProfile.offloadExecution, role: "explore"),
            ["gpt-6-luna:medium", "claude-sonnet-5-6:low"]
        )
        XCTAssertEqual(
            signature(BrokerAgentProfile.offloadExecution, role: "verification"),
            ["gpt-6.2-sol:medium", "gpt-6.3-astra:medium", "claude-sonnet-5-6:high"]
        )
    }

    /// D-03, applied to every shipped profile rather than only the seed: a
    /// built-in must never introduce the (effort-free model, stored effort)
    /// pair the editor's clamp exists to prevent.
    func test_builtIns_noCandidateCarriesEffortOnAnEffortFreeModel() {
        for profile in BrokerAgentProfile.builtIns {
            for (role, chain) in profile.rules.roles {
                for candidate in chain where candidate.effort != nil {
                    XCTAssertTrue(
                        BrokerEffort.support(forModel: candidate.model).supportsEffort,
                        "\(profile.name)/\(role): \(candidate.id) carries an effort its model has no parameter for"
                    )
                }
            }
        }
    }

    func test_balanced_isExactlyTheBundledSeed() {
        XCTAssertEqual(BrokerAgentProfile.balanced.rules, BrokerPolicy.bundledDefault.ruleSet)
    }

    func test_conserve_gatesEarlierThanBalancedAndMaxQualityGatesLater() {
        XCTAssertLessThan(
            BrokerAgentProfile.conserveQuota.rules.thresholds.sessionPct,
            BrokerAgentProfile.balanced.rules.thresholds.sessionPct
        )
        XCTAssertGreaterThan(
            BrokerAgentProfile.maxQuality.rules.thresholds.sessionPct,
            BrokerAgentProfile.balanced.rules.thresholds.sessionPct
        )
    }

    func test_maxQuality_refusesDegradedFallbackForEveryJudgmentRoleExceptReview() {
        let rules = BrokerAgentProfile.maxQuality.rules
        XCTAssertEqual(BrokerAgentProfile.judgmentRoles, ["design", "planning", "research", "review"])
        // `review` exhausts its three quota pools often enough that the hard
        // stop dead-ends the completion gate. A degraded pick is confirmed
        // with the user before dispatch, so it is a choice, not a downgrade.
        XCTAssertEqual(
            rules.allowForcedDegraded["review"], true,
            "review must offer a confirmable degraded pick instead of dead-ending"
        )
        for role in ["design", "planning", "research"] {
            XCTAssertEqual(rules.allowForcedDegraded[role], false, "\(role) must not silently downgrade")
        }
        XCTAssertNil(rules.allowForcedDegraded["execution"], "execution keeps the default, which allows it")
    }

    /// A ceiling gates dispatch, not spend: in-flight threads and Codex CLI use
    /// outside the broker keep consuming the same window, so real usage
    /// overshoots whatever the ceiling is. The ChatGPT window is the one every
    /// role competes for, so Max Quality must not raise it above the shipped
    /// default and spend the reserve that absorbs the overshoot.
    func test_maxQuality_keepsAReserveOnTheSharedChatGPTWindow() {
        let thresholds = BrokerAgentProfile.maxQuality.rules.thresholds

        XCTAssertEqual(thresholds.chatgptWeeklyPct, 90)
        XCTAssertLessThanOrEqual(
            thresholds.chatgptWeeklyPct, BrokerThresholds.default.chatgptWeeklyPct,
            "execution and standard reach this same window through gpt-6.2-sol, so raising "
                + "the ceiling here starves them"
        )
        // The Claude ceilings deliberately stay higher: two accounts sit behind
        // them, so exhausting one is not the same kind of event.
        XCTAssertGreaterThan(
            thresholds.fableWeeklyPct, BrokerThresholds.default.fableWeeklyPct
        )
        XCTAssertGreaterThan(
            thresholds.weeklyPct, BrokerThresholds.default.weeklyPct
        )
    }

    // MARK: - Decode safety

    func test_decode_settingsWithNoProfileKeys_associatesOnlyWhenTheRulesMatchAShippedProfile() throws {
        // A save written before profiles existed, carrying the untouched seed.
        var json = try encodedSettingsDictionary(BrokerSettings(
            isEnabled: true, port: 43117, policy: .bundledDefault
        ))
        json.removeValue(forKey: "profiles")
        json.removeValue(forKey: "active_profile_id")
        let matching = try decodeSettings(json)
        XCTAssertEqual(matching.activeProfileID, BrokerAgentProfile.balancedID)
        XCTAssertFalse(matching.hasUnsavedProfileEdits)

        // The same save, but the user had hand-edited a threshold. Claiming
        // that is "Balanced" would put an Edited badge on rules that were
        // never loaded from a profile, and Revert would overwrite them.
        var edited = BrokerPolicy.bundledDefault
        edited.thresholds.sessionPct = 61
        var editedJSON = try encodedSettingsDictionary(BrokerSettings(
            isEnabled: true, port: 43117, policy: edited
        ))
        editedJSON.removeValue(forKey: "profiles")
        editedJSON.removeValue(forKey: "active_profile_id")
        let custom = try decodeSettings(editedJSON)
        XCTAssertNil(custom.activeProfileID)
        XCTAssertFalse(custom.hasUnsavedProfileEdits)
    }

    func test_decode_settingsRoundTripsProfilesAndActiveSelection() throws {
        var settings = makeSettings()
        settings.createProfile(named: "Crunch Week")

        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(BrokerSettings.self, from: data)

        XCTAssertEqual(decoded.profiles.map(\.name), ["Crunch Week"])
        XCTAssertEqual(decoded.activeProfileID, settings.activeProfileID)
        XCTAssertFalse(decoded.hasUnsavedProfileEdits)
    }

    func test_decode_ruleSetWithMissingKeys_fallsBackPerKey() throws {
        let partial = Data(#"{"default_instance":"codex"}"#.utf8)
        let rules = try JSONDecoder().decode(BrokerRuleSet.self, from: partial)

        XCTAssertEqual(rules.defaultInstance, "codex")
        XCTAssertEqual(rules.roles, BrokerRuleSet.default.roles)
        XCTAssertEqual(rules.thresholds, BrokerThresholds.default)
    }

    // MARK: - Review regressions
    //
    // Each of these covers a defect found in review of the settings redesign.
    // They are grouped so the failure message says which one came back.

    /// The rules on screen belong to no profile after a delete, or after a
    /// hand-edited pre-profiles save decodes. `hasUnsavedProfileEdits` is
    /// `false` there (nothing to be edited relative to), so gating the
    /// "you will lose these" confirmation on it let one menu click destroy
    /// rules that existed nowhere else and had no revert path.
    func test_hasUnsavedRuleChanges_isTrueWhenNoProfileIsActive() {
        var settings = makeSettings()
        settings.policy.thresholds.sessionPct = 61
        let id = settings.createProfile(named: "Mine")
        settings.deleteProfile(id: id)

        XCTAssertNil(settings.activeProfile)
        XCTAssertFalse(settings.hasUnsavedProfileEdits, "no profile, so no Edited badge")
        XCTAssertTrue(
            settings.hasUnsavedRuleChanges,
            "the rules are stored nowhere: replacing them must be confirmed"
        )
    }

    func test_hasUnsavedRuleChanges_tracksTheActiveProfileOnceThereIsOne() {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        XCTAssertFalse(settings.hasUnsavedRuleChanges)

        settings.policy.thresholds.sessionPct = 61
        XCTAssertTrue(settings.hasUnsavedRuleChanges)
    }

    /// A severed association has to survive a relaunch. Encoding the key only
    /// when non-nil made "Custom" indistinguishable from a pre-profiles save,
    /// so the migration re-attached the profile the user had just left.
    func test_encode_customState_roundTripsInsteadOfReMigrating() throws {
        var settings = BrokerSettings.default
        let id = settings.createProfile(named: "Mine")
        settings.deleteProfile(id: id)
        XCTAssertNil(settings.activeProfileID)
        // The rules still equal Balanced's, which is exactly what would make
        // the migration re-associate them.
        XCTAssertEqual(settings.policy.ruleSet, BrokerAgentProfile.balanced.rules)

        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(BrokerSettings.self, from: data)

        XCTAssertNil(decoded.activeProfileID, "an explicit Custom must not be re-migrated")
    }

    /// The import panel must recognise the file before decoding it. Per-key
    /// fallback is right for a settings file on disk; here it turned any JSON
    /// object into a profile carrying the bundled default rules, so the wrong
    /// file imported "successfully" and later replaced the user's routing.
    func test_decodeExported_rejectsJSONThatIsNotAProfile() {
        let notProfiles = [
            "{}",
            #"{"name":"Trojan"}"#,
            #"{"rules":{}}"#,
            // An eslint config: has a "rules" object, but none of its keys.
            #"{"rules":{"no-console":"error"},"extends":"eslint:recommended"}"#,
            "[]",
            "not json at all",
        ]
        for json in notProfiles {
            XCTAssertThrowsError(
                try BrokerAgentProfile.decodeExported(from: Data(json.utf8)),
                "should have refused: \(json)"
            ) { error in
                XCTAssertEqual(error as? BrokerProfileImportError, .notAProfile)
            }
        }
    }

    func test_decodeExported_acceptsAFileThisAppExported() throws {
        var settings = makeSettings()
        settings.policy.thresholds.sessionPct = 61
        settings.policy.models["gpt-future"] = BrokerModelSpec(
            quota: .chatGPT(labelContains: "codex weekly"),
            effort: BrokerEffortCapability(levels: [BrokerEffort(rawValue: "ultra")!])
        )
        let exported = settings.exportableProfile(named: "Round Trip")
        let data = try JSONEncoder().encode(exported)

        let decoded = try BrokerAgentProfile.decodeExported(from: data)

        XCTAssertEqual(decoded.name, "Round Trip")
        XCTAssertEqual(decoded.rules.thresholds.sessionPct, 61)
        XCTAssertEqual(decoded.rules.models["gpt-future"], settings.policy.models["gpt-future"])
    }

    /// A rename collided with the profile's own current name, so changing
    /// only the casing produced a " 2" suffix.
    func test_renameProfile_caseOnlyChangeKeepsTheName() {
        var settings = makeSettings()
        let id = settings.createProfile(named: "conserve week")

        settings.renameProfile(id: id, to: "Conserve Week")

        XCTAssertEqual(settings.profiles.first { $0.id == id }?.name, "Conserve Week")
    }

    /// `addCandidate`/`addRole` seed the first sorted *chain* model; alias-only
    /// legacy ids trail the list. Pinning it here means the seed changing is a
    /// test failure, not a stale comment.
    func test_knownModelIDs_seedsTheFirstChainModelNotTheLegacyAlias() {
        // The legacy `claude-fable-5` alias key sorts before `claude-fable-5-1`
        // but is alias-only, so chain models must still lead the list.
        XCTAssertEqual(
            BrokerPolicyEditorView.knownModelIDs(in: .bundledDefault).first,
            "claude-fable-5-2"
        )
        let choices = BrokerPolicyEditorView.knownModelIDs(in: .bundledDefault)
        let chainModels = Set(BrokerPolicy.bundledDefault.roles.values.flatMap { $0 }.map(\.model))
        XCTAssertEqual(Array(choices.prefix(chainModels.count)), chainModels.sorted())
        XCTAssertTrue(choices.dropFirst(chainModels.count).contains("claude-fable-5"))
    }

    // MARK: - Pinned rules (profile drift)
    //
    // A profile's stored rules can move under the user: an app update
    // improving a built-in, or the same profile saved elsewhere. The pin
    // taken at apply time is what keeps that from being blamed on them.
    //
    // Built-in rules are `static let` and cannot be mutated in a test, so
    // drift is simulated on a user profile — the same code path, since
    // neither `hasUnsavedProfileEdits` nor `revertToActiveProfile` branches
    // on `isBuiltIn`.

    /// Mutates the active profile's stored rules behind the user's back,
    /// standing in for "an app update shipped better rules for this profile".
    private func simulateProfileUpdate(_ settings: inout BrokerSettings, sessionPct: Double) {
        guard let index = settings.profiles.firstIndex(where: { $0.id == settings.activeProfileID })
        else { return XCTFail("no active user profile to update") }
        settings.profiles[index].rules.thresholds.sessionPct = sessionPct
    }

    func test_profileUpdatedUnderUser_doesNotReadAsTheirEdit() {
        var settings = makeSettings()
        settings.createProfile(named: "Mine")
        XCTAssertFalse(settings.hasUnsavedProfileEdits)

        simulateProfileUpdate(&settings, sessionPct: 44)

        XCTAssertFalse(
            settings.hasUnsavedProfileEdits,
            "the user changed nothing; an Edited badge here blames them for an app update"
        )
        XCTAssertTrue(settings.activeProfileHasUpdatedRules)
        XCTAssertFalse(
            settings.hasUnsavedRuleChanges,
            "the loaded rules are still stored in the profile, so switching away loses nothing"
        )
    }

    func test_revert_afterAProfileUpdate_restoresWhatWasLoadedNotTheNewRules() {
        var settings = makeSettings()
        let loadedSessionPct = settings.policy.thresholds.sessionPct
        settings.createProfile(named: "Mine")
        simulateProfileUpdate(&settings, sessionPct: 44)

        // The user then makes an edit of their own, and reverts it.
        settings.policy.thresholds.weeklyPct = 51
        XCTAssertTrue(settings.hasUnsavedProfileEdits)
        settings.revertToActiveProfile()

        XCTAssertEqual(settings.policy.thresholds.weeklyPct, BrokerThresholds.default.weeklyPct)
        XCTAssertEqual(
            settings.policy.thresholds.sessionPct, loadedSessionPct,
            "Revert discards the user's edits; it must not also swap in rules they never loaded"
        )
        XCTAssertTrue(settings.activeProfileHasUpdatedRules, "the update is still waiting to be taken")
    }

    func test_reapplyingTheProfile_adoptsTheUpdateAndClearsTheFlag() {
        var settings = makeSettings()
        let id = settings.createProfile(named: "Mine")
        simulateProfileUpdate(&settings, sessionPct: 44)

        settings.applyProfile(id: id)

        XCTAssertEqual(settings.policy.thresholds.sessionPct, 44)
        XCTAssertFalse(settings.activeProfileHasUpdatedRules)
        XCTAssertFalse(settings.hasUnsavedProfileEdits)
    }

    func test_disabledModelsSurviveDiscoveryProfileUpdatesAndUndoAfterReload() throws {
        var settings = makeSettings()
        let id = settings.createProfile(named: "Mine")
        settings.policy.t3Instances.append(.init(id: "antigravity", name: "Antigravity"))
        let index = try XCTUnwrap(settings.policy.t3Instances.firstIndex { $0.id == "antigravity" })
        XCTAssertEqual(settings.policy.t3Instances[index].disabledModels, ["claude-opus-5-5", "claude-opus-5-6", "claude-sonnet-5-5", "claude-sonnet-5-6"])
        settings.policy.t3Instances[index].disabledModels = ["claude-sonnet-5-5"]
        settings.policy.reconcileDiscoveredT3Instances([
            .init(instanceId: "antigravity", driver: "antigravity", installed: true,
                  checkedAt: BrokerFixture.now, modelSlugs: ["gemini-pro"])
        ])
        simulateProfileUpdate(&settings, sessionPct: 44)
        settings.applyProfile(id: id)
        XCTAssertEqual(settings.policy.t3Instances[index].disabledModels, ["claude-sonnet-5-5"])

        var reloaded = try JSONDecoder().decode(BrokerSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertTrue(reloaded.undoRoutingUpdate())
        XCTAssertEqual(reloaded.policy.t3Instances[index].disabledModels, ["claude-sonnet-5-5"])
        XCTAssertEqual(reloaded.policy.t3Instances[index].detectedModels, ["gemini-pro"])
        reloaded.policy.reconcileDiscoveredT3Instances([
            .init(instanceId: "antigravity", driver: "antigravity", installed: true,
                  checkedAt: BrokerFixture.now, modelSlugs: ["gemini-pro", "claude-sonnet-5-5"])
        ])
        XCTAssertTrue(reloaded.policy.isT3ModelDisabled("claude-sonnet-5-5", on: "antigravity"))
    }

    func test_saveActiveProfile_rePinsSoTheSavedRulesStopReadingAsEdited() {
        var settings = makeSettings()
        settings.createProfile(named: "Mine")
        settings.policy.thresholds.sessionPct = 61
        XCTAssertTrue(settings.hasUnsavedProfileEdits)

        settings.saveActiveProfile()

        XCTAssertFalse(settings.hasUnsavedProfileEdits)
        XCTAssertFalse(settings.activeProfileHasUpdatedRules)
        XCTAssertEqual(settings.activeProfileRules?.thresholds.sessionPct, 61)
    }

    /// A save written before pinning existed must acquire a pin AT DECODE, not
    /// merely fall back to the profile's current rules.
    ///
    /// Falling back is not a one-decode bridge: `encodeIfPresent` re-omits the
    /// key on every save, so a user who never touches the profile bar would
    /// stay unpinned forever, and the first app update to change a built-in
    /// would hand them a false "Edited" badge and a Revert that re-routes them
    /// — the pin's whole purpose, defeated for exactly the migrated users who
    /// never asked for any of it.
    func test_pinnedRules_settingsSavedBeforePinningAcquireAPinAtDecode() throws {
        var json = try encodedSettingsDictionary(BrokerSettings.default)
        json.removeValue(forKey: "active_profile_rules")
        let decoded = try decodeSettings(json)

        XCTAssertEqual(decoded.activeProfileID, BrokerAgentProfile.balancedID)
        XCTAssertEqual(
            decoded.activeProfileRules, BrokerAgentProfile.balanced.rules,
            "the pin must be attached, not left to the fallback"
        )
        XCTAssertFalse(decoded.hasUnsavedProfileEdits)
        XCTAssertFalse(decoded.activeProfileHasUpdatedRules)

        // And it must survive the next save, which is the half that was broken.
        let resaved = try JSONDecoder().decode(
            BrokerSettings.self, from: JSONEncoder().encode(decoded)
        )
        XCTAssertEqual(resaved.activeProfileRules, BrokerAgentProfile.balanced.rules)
    }

    /// The same migrated user, after an app update changes their built-in's
    /// rules: they must see "Updated", not "Edited", and Revert must not move
    /// their routing.
    func test_pinnedRules_migratedUser_survivesAShippedProfileChange() throws {
        var json = try encodedSettingsDictionary(BrokerSettings.default)
        json.removeValue(forKey: "active_profile_rules")
        var decoded = try decodeSettings(json)

        // Stand in for "the next app version ships different Balanced rules"
        // by pointing the association at a user profile and moving it.
        var shipped = BrokerAgentProfile(name: "Shipped", rules: .default)
        decoded.profiles = [shipped]
        decoded.activeProfileID = shipped.id
        decoded.activeProfileRules = shipped.rules
        shipped.rules.thresholds.sessionPct = 44
        decoded.profiles = [shipped]

        XCTAssertFalse(decoded.hasUnsavedProfileEdits, "the user changed nothing")
        XCTAssertTrue(decoded.activeProfileHasUpdatedRules)
        decoded.revertToActiveProfile()
        XCTAssertNotEqual(
            decoded.policy.thresholds.sessionPct, 44,
            "Revert must restore what was loaded, not adopt the new rules"
        )
    }

    /// `activeProfileID` naming a profile that no longer exists: the bar reads
    /// "Custom", so a leftover pin must not answer for it and suppress the
    /// confirmation that protects rules stored nowhere else.
    func test_pinnedRules_staleIdWithNoMatchingProfile_readsAsCustom() {
        var settings = makeSettings()
        settings.activeProfileID = UUID()
        settings.activeProfileRules = settings.policy.ruleSet

        XCTAssertNil(settings.activeProfile)
        XCTAssertNil(settings.pinnedProfileRules)
        XCTAssertFalse(settings.hasUnsavedProfileEdits)
        XCTAssertTrue(
            settings.hasUnsavedRuleChanges,
            "no reachable profile means switching away must still be confirmed"
        )
        XCTAssertFalse(settings.activeProfileHasUpdatedRules)
    }

    /// The memberwise init defaults `activeProfileID` to Balanced, so it must
    /// pin Balanced too. Claiming a profile is active with no baseline reads as
    /// an edit the caller never made.
    func test_init_derivesThePinFromWhicheverProfileItClaimsIsActive() {
        let fromParts = BrokerSettings(isEnabled: true, port: 43117, policy: .bundledDefault)
        XCTAssertEqual(fromParts.activeProfileRules, BrokerAgentProfile.balanced.rules)
        XCTAssertFalse(fromParts.hasUnsavedProfileEdits)

        let custom = BrokerAgentProfile(name: "Mine", rules: BrokerAgentProfile.conserveQuota.rules)
        let named = BrokerSettings(
            isEnabled: true,
            port: 43117,
            policy: .bundledDefault,
            profiles: [custom],
            activeProfileID: custom.id
        )
        XCTAssertEqual(named.activeProfileRules, custom.rules)

        let unassociated = BrokerSettings(
            isEnabled: true, port: 43117, policy: .bundledDefault, activeProfileID: nil
        )
        XCTAssertNil(unassociated.activeProfileRules)
        XCTAssertTrue(unassociated.hasUnsavedRuleChanges)
    }

    func test_pinnedRules_roundTripAndDeleteClearsThePin() throws {
        var settings = makeSettings()
        settings.policy.thresholds.sessionPct = 61
        let id = settings.createProfile(named: "Mine")

        let decoded = try JSONDecoder().decode(
            BrokerSettings.self, from: JSONEncoder().encode(settings)
        )
        XCTAssertEqual(decoded.activeProfileRules?.thresholds.sessionPct, 61)

        settings.deleteProfile(id: id)
        XCTAssertNil(settings.activeProfileRules)
        XCTAssertNil(settings.pinnedProfileRules)
        XCTAssertTrue(settings.hasUnsavedRuleChanges)
    }

    // MARK: - Helpers

    private func encodedSettingsDictionary(_ settings: BrokerSettings) throws -> [String: Any] {
        let data = try JSONEncoder().encode(settings)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func decodeSettings(_ dictionary: [String: Any]) throws -> BrokerSettings {
        let data = try JSONSerialization.data(withJSONObject: dictionary)
        return try JSONDecoder().decode(BrokerSettings.self, from: data)
    }
}
