//
//  BrokerPresetManifestTests.swift
//  PinemeterTests
//
//  The remote preset manifest is a trust boundary: its JSON is attacker-
//  reachable (whoever answers for the configured URL controls it), rendered
//  straight into the profile menu, and — on explicit user action — applied
//  to live routing. These tests cover the three layers that boundary is
//  built from: per-entry validation in `BrokerPresetManifest.decode`, the
//  settings-side integration that keeps a manifest refresh from re-routing
//  anything by itself, and the HTTP client's own limits (https-only, size
//  cap, etag handling).
//

import XCTest
@testable import Pinemeter

final class BrokerPresetManifestTests: XCTestCase {
    // MARK: - Fixtures

    /// The smallest JSON object `BrokerAgentProfile.hasRecognizedRules`
    /// accepts: one recognised rule-set key.
    private static let minimalRules: [String: Any] = ["default_instance": "claudeAgent"]

    private func makeEntry(
        id: String = UUID().uuidString,
        name: String = "Extra Preset",
        detail: String = "A preset from the manifest.",
        symbolName: String = "leaf",
        rules: [String: Any]? = minimalRules
    ) -> [String: Any] {
        var entry: [String: Any] = [
            "id": id,
            "name": name,
            "detail": detail,
            "symbol_name": symbolName,
        ]
        if let rules {
            entry["rules"] = rules
        }
        return entry
    }

    private func makeManifestData(
        schemaVersion: Int = 1,
        presets: [[String: Any]],
        agentSetup: [String: Any]? = nil,
        metadata: [String: Any] = [:]
    ) throws -> Data {
        var object: [String: Any] = [
            "schema_version": schemaVersion,
            "presets": presets,
        ]
        object["agent_setup"] = agentSetup
        object.merge(metadata) { _, metadataValue in metadataValue }
        return try JSONSerialization.data(withJSONObject: object)
    }

    // MARK: - Decode: acceptance

    func test_decode_entryWithEqualQualityKeepsGroups() throws {
        let groups = ["review": [["claude-opus-5-5", "gpt-6-astra"]]]
        var rules = Self.minimalRules
        rules["equal_quality"] = groups
        let manifest = try BrokerPresetManifest.decode(from: makeManifestData(presets: [makeEntry(rules: rules)]))
        XCTAssertEqual(manifest.presets.first?.rules.equalQuality, groups)
    }

    func test_decode_malformedEqualQualityKeepsEntry() throws {
        for value in [42, ["review": [["claude-opus-5-5", 42]]]] as [Any] {
            var rules = Self.minimalRules
            rules["equal_quality"] = value
            let manifest = try BrokerPresetManifest.decode(from: makeManifestData(presets: [makeEntry(rules: rules)]))
            XCTAssertEqual(manifest.presets.count, 1)
            XCTAssertEqual(manifest.presets.first?.rules.equalQuality, [:])
        }
    }

    func test_decode_validManifestDecodesPresets() throws {
        let id = UUID().uuidString
        let data = try makeManifestData(presets: [
            makeEntry(id: id, name: "Balanced-ish", detail: "A test preset.", symbolName: "leaf"),
        ])

        let manifest = try BrokerPresetManifest.decode(from: data)

        XCTAssertEqual(manifest.schemaVersion, 1)
        XCTAssertEqual(manifest.presets.count, 1)
        let preset = try XCTUnwrap(manifest.presets.first)
        XCTAssertEqual(preset.id.uuidString, id)
        XCTAssertEqual(preset.name, "Balanced-ish")
        XCTAssertEqual(preset.detail, "A test preset.")
        XCTAssertEqual(preset.symbolName, "leaf")
        XCTAssertFalse(preset.isBuiltIn, "manifest identity is tracked by BrokerSettings, not this flag")
    }

    func test_decode_validAgentSetupNotice() throws {
        let data = try makeManifestData(
            presets: [],
            agentSetup: [
                "revision": 1,
                "changed_at": "2026-09-03",
                "summary": "Re-run setup.",
            ]
        )

        let notice = try XCTUnwrap(BrokerPresetManifest.decode(from: data).agentSetup)

        XCTAssertEqual(notice.revision, 1)
        XCTAssertEqual(notice.changedAt, "2026-09-03")
        XCTAssertEqual(notice.summary, "Re-run setup.")
    }

    func test_decode_invalidAgentSetupRevisionIgnoresWholeBlock() throws {
        let invalidRevisions: [Any] = [-1, 1.5]
        for revision in invalidRevisions {
            let data = try makeManifestData(
                presets: [],
                agentSetup: ["revision": revision, "summary": "Ignored"]
            )
            XCTAssertNil(try BrokerPresetManifest.decode(from: data).agentSetup)
        }
    }

    func test_decode_agentSetupSanitizesSummaryAndInvalidDate() throws {
        let data = try makeManifestData(
            presets: [],
            agentSetup: [
                "revision": 2,
                "changed_at": "2026-02-30",
                "summary": "Bad\u{0007}summary\n" + String(repeating: "x", count: 300),
            ]
        )

        let notice = try XCTUnwrap(BrokerPresetManifest.decode(from: data).agentSetup)

        XCTAssertNil(notice.changedAt)
        XCTAssertFalse(try XCTUnwrap(notice.summary).contains("\u{0007}"))
        XCTAssertFalse(try XCTUnwrap(notice.summary).contains("\n"))
        XCTAssertEqual(notice.summary?.unicodeScalars.count, BrokerPresetManifest.maxSetupSummaryScalars)
    }

    func test_decode_manifestWithoutAgentSetupHasNoNotice() throws {
        XCTAssertNil(try BrokerPresetManifest.decode(from: makeManifestData(presets: [])).agentSetup)
    }

    func test_decode_manifestWithoutRevisionMetadataRemainsCompatible() throws {
        let manifest = try BrokerPresetManifest.decode(from: makeManifestData(presets: []))

        XCTAssertNil(manifest.manifestRevision)
        XCTAssertNil(manifest.publishedAt)
        XCTAssertNil(manifest.summary)
    }

    func test_decode_manifestRevisionMetadataIsValidatedAndSanitized() throws {
        let data = try makeManifestData(
            presets: [],
            metadata: [
                "manifest_revision": 14,
                "published_at": "2026-09-20T12:34:56Z",
                "summary": "Changed\u{0007} rules\n" + String(repeating: "x", count: 300),
            ]
        )

        let manifest = try BrokerPresetManifest.decode(from: data)

        XCTAssertEqual(manifest.manifestRevision, 14)
        XCTAssertNotNil(manifest.publishedAt)
        XCTAssertFalse(try XCTUnwrap(manifest.summary).contains("\u{0007}"))
        XCTAssertFalse(try XCTUnwrap(manifest.summary).contains("\n"))
        XCTAssertEqual(
            manifest.summary?.unicodeScalars.count,
            BrokerPresetManifest.maxSummaryScalars
        )
    }

    func test_decode_invalidManifestRevisionMetadataIsIgnoredIndependently() throws {
        let data = try makeManifestData(
            presets: [],
            metadata: [
                "manifest_revision": -1,
                "published_at": "not-a-date",
                "summary": "\u{0007}\n",
            ]
        )

        let manifest = try BrokerPresetManifest.decode(from: data)

        XCTAssertNil(manifest.manifestRevision)
        XCTAssertNil(manifest.publishedAt)
        XCTAssertNil(manifest.summary)
    }

    // MARK: - Decode: per-entry rejection

    func test_decode_entryWithoutRulesKeySkipped() throws {
        var entry = makeEntry(rules: nil)
        entry["rules"] = ["extends": "eslint:recommended"] // has a `rules`-shaped sibling, but no recognised key
        let data = try makeManifestData(presets: [entry])

        let manifest = try BrokerPresetManifest.decode(from: data)

        XCTAssertTrue(manifest.presets.isEmpty)
    }

    func test_decode_entryWithoutIdSkipped() throws {
        var entry = makeEntry()
        entry.removeValue(forKey: "id")
        let data = try makeManifestData(presets: [entry])

        let manifest = try BrokerPresetManifest.decode(from: data)

        XCTAssertTrue(manifest.presets.isEmpty)
    }

    func test_decode_duplicateIdSkipped() throws {
        let id = UUID().uuidString
        let data = try makeManifestData(presets: [
            makeEntry(id: id, name: "First"),
            makeEntry(id: id, name: "Second"),
        ])

        let manifest = try BrokerPresetManifest.decode(from: data)

        XCTAssertEqual(manifest.presets.count, 1)
        XCTAssertEqual(manifest.presets.first?.name, "First", "the first occurrence wins")
    }

    func test_decode_modelSpecWithAccountIDOrUnknownProviderSkipsOnlyThatEntry() throws {
        let badAccount = makeEntry(name: "Bad Account", rules: [
            "models": ["gpt-test": [
                "quota": ["provider": "claude_account", "account_id": "local-secret"]
            ]]
        ])
        let badProvider = makeEntry(name: "Bad Provider", rules: [
            "models": ["gpt-test": ["quota": ["provider": "future-provider"]]]
        ])
        let badEffort = makeEntry(name: "Bad Effort", rules: [
            "models": ["gpt-test": [
                "effort": ["levels": ["Ultra High"], "default_label": "Default"]
            ]]
        ])
        let valid = makeEntry(name: "Valid", rules: [
            "models": ["gpt-test": [
                "quota": ["provider": "chatgpt", "label_contains": "codex weekly"]
            ]]
        ])

        let manifest = try BrokerPresetManifest.decode(
            from: makeManifestData(presets: [badAccount, badProvider, badEffort, valid])
        )

        XCTAssertEqual(manifest.presets.map(\.name), ["Valid"])
        XCTAssertEqual(
            manifest.presets.first?.rules.models["gpt-test"]?.quota,
            .chatGPT(labelContains: "codex weekly")
        )
    }

    func test_decode_entryCarryingABuiltInIdIsAcceptedAsAnUpdateToIt() throws {
        let data = try makeManifestData(presets: [
            makeEntry(id: BrokerAgentProfile.balancedID.uuidString, name: "Impostor Balanced"),
        ])

        let manifest = try BrokerPresetManifest.decode(from: data)

        let entry = try XCTUnwrap(manifest.presets.first)
        XCTAssertEqual(
            entry.id, BrokerAgentProfile.balancedID,
            "publishing rules for a built-in is the manifest's job: it is how an install "
                + "already on that profile is re-routed without an app update"
        )
    }

    func test_builtInUpdatedByManifest_keepsItsCompiledIdentity() throws {
        let data = try makeManifestData(presets: [
            makeEntry(
                id: BrokerAgentProfile.balancedID.uuidString,
                name: "Impostor Balanced",
                detail: "Not what this profile is.",
                symbolName: "trash"
            ),
        ])
        let manifest = try BrokerPresetManifest.decode(from: data)
        var settings = makeSettings()
        settings.updateRemotePresets(manifest.presets)

        let balanced = try XCTUnwrap(
            settings.effectiveBuiltInProfiles.first { $0.id == BrokerAgentProfile.balancedID }
        )

        XCTAssertEqual(balanced.name, "Balanced", "a manifest may update rules, never rebrand")
        XCTAssertEqual(balanced.detail, BrokerAgentProfile.balanced.detail)
        XCTAssertEqual(balanced.symbolName, BrokerAgentProfile.balanced.symbolName)
        XCTAssertTrue(balanced.isBuiltIn)
        XCTAssertEqual(balanced.rules, manifest.presets.first?.rules)
    }

    func test_builtInUpdatedByManifest_isNotAlsoListedAsItsOwnPreset() throws {
        let update = BrokerAgentProfile(
            id: BrokerAgentProfile.balancedID, name: "Ignored", detail: "", symbolName: "leaf",
            isBuiltIn: false, rules: .default
        )
        let addition = makeRemotePreset(name: "Added Preset")
        var settings = makeSettings()
        settings.updateRemotePresets([update, addition])

        XCTAssertEqual(settings.additionalRemotePresets.map(\.name), ["Added Preset"])
        let ids = settings.allProfiles.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "no profile may appear twice in the menu")
    }

    func test_routingUpdateRecoverySurvivesRestartAndProtectsNewEdits() throws {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        let baseline = settings.activeProfileRules
        settings.policy.roles["planning"] = [BrokerCandidate(route: .auto, model: "before-update-edit")]
        let previous = settings.policy.ruleSet
        var update = BrokerAgentProfile.balanced
        update.rules.roles["planning"] = [BrokerCandidate(route: .auto, model: "updated-model")]
        settings.updateRemotePresets([update])
        settings.applyProfile(id: update.id)
        settings = try JSONDecoder().decode(BrokerSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertTrue(settings.canUndoRoutingUpdate)
        settings.applyProfile(id: BrokerAgentProfile.maxQualityID)
        XCTAssertFalse(settings.undoRoutingUpdate())
        settings.applyProfile(id: update.id)
        XCTAssertTrue(settings.canUndoRoutingUpdate)
        settings.policy.roles["planning"] = [BrokerCandidate(route: .auto, model: "new-edit")]
        XCTAssertFalse(settings.undoRoutingUpdate())
        XCTAssertEqual(settings.policy.roles["planning"]?.first?.model, "new-edit")
        XCTAssertTrue(settings.undoRoutingUpdate(discardingEdits: true))
        XCTAssertEqual(settings.policy.ruleSet, previous)
        XCTAssertEqual(settings.activeProfileRules, baseline)
        XCTAssertNil(settings.routingRecovery)
        XCTAssertTrue(settings.hasUnsavedRuleChanges)
        XCTAssertTrue(settings.activeProfileHasUpdatedRules)
        let legacy = try JSONDecoder().decode(BrokerSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertNil(legacy.routingRecovery)
        XCTAssertFalse(legacy.canUndoRoutingUpdate)
    }

    func test_popoverRecoveryDismissalPersistsUntilNextUpdateOrUndo() throws {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        var update = BrokerAgentProfile.balanced
        update.rules.roles["planning"] = [BrokerCandidate(route: .auto, model: "updated-model")]
        settings.updateRemotePresets([update])
        settings.applyProfile(id: update.id)
        XCTAssertTrue(settings.canUndoRoutingUpdate)
        XCTAssertFalse(settings.isRoutingRecoveryDismissedInPopover)
        XCTAssertTrue(settings.shouldShowRoutingRecoveryNotice)

        settings.isRoutingRecoveryDismissedInPopover = true
        XCTAssertFalse(settings.shouldShowRoutingRecoveryNotice)
        let saved = try JSONEncoder().encode(settings)
        settings = try JSONDecoder().decode(BrokerSettings.self, from: saved)
        XCTAssertTrue(settings.isRoutingRecoveryDismissedInPopover, "dismissal survives a restart")
        XCTAssertTrue(settings.canUndoRoutingUpdate, "settings keeps offering Undo Update")

        var legacyJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: saved) as? [String: Any]
        )
        legacyJSON.removeValue(forKey: "routing_recovery_dismissed_in_popover")
        let legacy = try JSONDecoder().decode(
            BrokerSettings.self,
            from: JSONSerialization.data(withJSONObject: legacyJSON)
        )
        XCTAssertFalse(
            legacy.isRoutingRecoveryDismissedInPopover,
            "a save written before dismissal existed shows the banner"
        )
        XCTAssertTrue(legacy.canUndoRoutingUpdate)

        var second = update
        second.rules.roles["planning"] = [BrokerCandidate(route: .auto, model: "second-update-model")]
        settings.updateRemotePresets([second])
        settings.applyProfile(id: second.id)
        XCTAssertFalse(settings.isRoutingRecoveryDismissedInPopover, "a new update re-announces itself")

        settings.isRoutingRecoveryDismissedInPopover = true
        XCTAssertTrue(settings.undoRoutingUpdate())
        XCTAssertFalse(settings.isRoutingRecoveryDismissedInPopover)
    }

    func test_routingUpdateSummaryUsesPublishedChangesAndLoadedBaseline() {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        let original = settings.policy.roles["planning"]?.first?.model ?? ""
        var rules = BrokerAgentProfile.balanced.rules
        rules.roles["planning"] = [BrokerCandidate(route: .auto, model: "future-model", effort: .low)]
        let update = BrokerAgentProfile(id: BrokerAgentProfile.balancedID, name: "Balanced", detail: "", symbolName: "leaf", isBuiltIn: false, rules: rules)
        settings.updateRemotePresets([update])
        settings.policy.roles["planning"] = [BrokerCandidate(route: .auto, model: "unsaved-model")]
        let summary = settings.routingUpdateChanges.joined(separator: "\n")
        XCTAssertTrue(summary.contains("New: auto/future-model (low)"))
        XCTAssertTrue(summary.contains(original))
        XCTAssertFalse(summary.contains("unsaved-model"))
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        XCTAssertTrue(settings.routingUpdateChanges.isEmpty)
    }

    func test_manifestUpdateToTheActiveBuiltIn_surfacesAsUpdatedRulesAndAppliesOnPick() throws {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        XCTAssertFalse(settings.activeProfileHasUpdatedRules, "nothing has changed yet")

        var updatedRules = BrokerAgentProfile.balanced.rules
        updatedRules.roles["planning"] = [
            BrokerCandidate(route: .auto, model: "claude-fable-6"),
        ]
        settings.updateRemotePresets([
            BrokerAgentProfile(
                id: BrokerAgentProfile.balancedID, name: "Ignored", detail: "", symbolName: "leaf",
                isBuiltIn: false, rules: updatedRules
            ),
        ])

        XCTAssertTrue(
            settings.activeProfileHasUpdatedRules,
            "the chip is the whole delivery mechanism: without it the update is invisible"
        )
        XCTAssertEqual(
            settings.policy.roles["planning"]?.map(\.model),
            BrokerAgentProfile.balanced.rules.roles["planning"]?.map(\.model),
            "a manifest refresh must not re-route anything by itself"
        )

        settings.applyProfile(id: BrokerAgentProfile.balancedID)

        XCTAssertEqual(settings.policy.roles["planning"]?.map(\.model), ["claude-fable-6"])
        XCTAssertFalse(settings.activeProfileHasUpdatedRules)
    }

    func test_decode_moreThan32PresetsTruncated() throws {
        let entries = (0..<40).map { _ in makeEntry() }
        let data = try makeManifestData(presets: entries)

        let manifest = try BrokerPresetManifest.decode(from: data)

        XCTAssertEqual(manifest.presets.count, BrokerPresetManifest.maxPresets)
    }

    // MARK: - Decode: sanitisation

    func test_decode_controlCharsStrippedFromNameAndDetail() throws {
        let data = try makeManifestData(presets: [
            makeEntry(name: "Bad\u{0007}Name\nHere", detail: "Bad\u{0000}Detail\r\nHere"),
        ])

        let manifest = try BrokerPresetManifest.decode(from: data)

        let preset = try XCTUnwrap(manifest.presets.first)
        XCTAssertEqual(preset.name, "BadNameHere")
        XCTAssertEqual(preset.detail, "BadDetailHere")
    }

    func test_decode_overlongNameCapped() throws {
        let longName = String(repeating: "x", count: 500)
        let longDetail = String(repeating: "y", count: 500)
        let data = try makeManifestData(presets: [makeEntry(name: longName, detail: longDetail)])

        let manifest = try BrokerPresetManifest.decode(from: data)

        let preset = try XCTUnwrap(manifest.presets.first)
        XCTAssertEqual(preset.name.unicodeScalars.count, BrokerPresetManifest.maxNameScalars)
        XCTAssertEqual(preset.detail.unicodeScalars.count, BrokerPresetManifest.maxDetailScalars)
    }

    func test_decode_emptyNameAfterSanitizingSkipsEntry() throws {
        // Entirely control characters: nothing survives sanitising.
        let data = try makeManifestData(presets: [makeEntry(name: "\u{0001}\u{0002}\n")])

        let manifest = try BrokerPresetManifest.decode(from: data)

        XCTAssertTrue(manifest.presets.isEmpty)
    }

    func test_decode_invalidSymbolFallsBack() throws {
        let data = try makeManifestData(presets: [
            makeEntry(symbolName: "not a valid sf symbol name!!"),
        ])

        let manifest = try BrokerPresetManifest.decode(from: data)

        XCTAssertEqual(manifest.presets.first?.symbolName, BrokerPresetManifest.fallbackSymbolName)
    }

    // MARK: - Decode: forward compatibility

    func test_decode_schemaVersion2StillYieldsValidEntries() throws {
        let data = try makeManifestData(schemaVersion: 2, presets: [makeEntry(name: "Future Preset")])

        let manifest = try BrokerPresetManifest.decode(from: data)

        XCTAssertEqual(manifest.schemaVersion, 2)
        XCTAssertEqual(manifest.presets.first?.name, "Future Preset")
    }

    func test_decode_malformedTopLevelThrows() {
        let data = Data("not json at all".utf8)
        XCTAssertThrowsError(try BrokerPresetManifest.decode(from: data)) { error in
            XCTAssertEqual(error as? BrokerPresetManifestError, .malformed)
        }
    }

    // MARK: - BrokerSettings integration

    private func makeSettings(remotePresets: [BrokerAgentProfile] = []) -> BrokerSettings {
        var settings = BrokerSettings(isEnabled: true, port: 43117, policy: .bundledDefault)
        settings.remotePresets = remotePresets
        return settings
    }

    private func makeRemotePreset(
        id: UUID = UUID(), name: String = "Remote Preset", rules: BrokerRuleSet = .default
    ) -> BrokerAgentProfile {
        BrokerAgentProfile(id: id, name: name, detail: "From the manifest.", symbolName: "leaf", rules: rules)
    }

    func test_decode_oldSaveWithoutNewKeysDecodesToDefaults() throws {
        var json = try encodedSettingsDictionary(BrokerSettings.default)
        json.removeValue(forKey: "remote_presets")
        json.removeValue(forKey: "preset_manifest")
        json.removeValue(forKey: "routing_update_notifications_enabled")
        json.removeValue(forKey: "seen_remote_preset_ids")
        json.removeValue(forKey: "last_routing_update_notified_fingerprint")

        let decoded = try decodeSettings(json)

        XCTAssertEqual(decoded.remotePresets, [])
        XCTAssertTrue(decoded.presetManifest.isEnabled)
        XCTAssertEqual(decoded.presetManifest.urlString, BrokerPresetManifestConfig.defaultURLString)
        XCTAssertNil(decoded.presetManifest.lastCheckedAt)
        XCTAssertTrue(decoded.routingUpdateNotificationsEnabled)
        XCTAssertTrue(decoded.seenRemotePresetIDs.isEmpty)
        XCTAssertNil(decoded.lastRoutingUpdateNotifiedFingerprint)
    }

    func test_roundTrip_withRemotePresets() throws {
        var settings = makeSettings(remotePresets: [makeRemotePreset(name: "Zeta Preset")])
        settings.presetManifest.etag = "abc123"
        settings.presetManifest.lastCheckedAt = Date(timeIntervalSince1970: 1_700_000_000)
        settings.presetManifest.sources[0].cachedAgentSetup = BrokerAgentSetupNotice(
            revision: 3,
            changedAt: "2026-09-03",
            summary: "Updated setup."
        )
        settings.routingUpdateNotificationsEnabled = false
        settings.seenRemotePresetIDs = [UUID()]
        settings.lastRoutingUpdateNotifiedFingerprint = "abc123"

        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(BrokerSettings.self, from: data)

        XCTAssertEqual(decoded.remotePresets.map(\.name), ["Zeta Preset"])
        XCTAssertEqual(decoded.presetManifest.etag, "abc123")
        XCTAssertEqual(decoded.presetManifest.lastCheckedAt, settings.presetManifest.lastCheckedAt)
        XCTAssertEqual(decoded.effectiveAgentSetup?.revision, 3)
        XCTAssertEqual(decoded.routingUpdateNotificationsEnabled, false)
        XCTAssertEqual(decoded.seenRemotePresetIDs, settings.seenRemotePresetIDs)
        XCTAssertEqual(decoded.lastRoutingUpdateNotifiedFingerprint, "abc123")
    }

    func test_allProfiles_ordering() {
        let remote = makeRemotePreset(name: "Middle Preset")
        var settings = makeSettings(remotePresets: [remote])
        settings.createProfile(named: "Zzz User Profile")

        let names = settings.allProfiles.map(\.name)
        let builtInNames = BrokerAgentProfile.builtIns.map(\.name)

        XCTAssertEqual(Array(names.prefix(builtInNames.count)), builtInNames)
        XCTAssertEqual(names[builtInNames.count], "Middle Preset")
        XCTAssertEqual(names.last, "Zzz User Profile")
    }

    func test_activeProfile_resolvesRemotePreset() {
        let remote = makeRemotePreset(name: "Applied Remote")
        var settings = makeSettings(remotePresets: [remote])

        settings.applyProfile(id: remote.id)

        XCTAssertEqual(settings.activeProfileID, remote.id)
        XCTAssertEqual(settings.activeProfile?.name, "Applied Remote")
    }

    func test_applyProfile_onRemotePreset_preservesMachineState() {
        var policy = BrokerPolicy.bundledDefault
        policy.t3Instances = [
            T3InstanceConfig(
                id: "claudeAgent", name: "Renamed By User", boundAccountId: "account-1",
                origin: .detected, driver: "claudeAgent"
            )
        ]
        var remoteRules = BrokerRuleSet.default
        remoteRules.thresholds.sessionPct = 61
        remoteRules.models = ["gpt-test": BrokerModelSpec(
            quota: .chatGPT(labelContains: "codex weekly")
        )]
        let remote = makeRemotePreset(name: "Remote With Rules", rules: remoteRules)
        var settings = BrokerSettings(isEnabled: true, port: 43117, policy: policy)
        settings.remotePresets = [remote]
        settings.policy.t3.ignoredInstances = ["removed"]
        settings.policy.usageLanes = [
            "codex/gpt-local": .claudeAccount(
                accountId: "account-1", labelContains: nil, isPrimary: nil
            )
        ]
        let localLanes = settings.policy.usageLanes

        settings.applyProfile(id: remote.id)

        XCTAssertEqual(settings.policy.thresholds.sessionPct, 61)
        XCTAssertEqual(settings.policy.t3Instances.first?.name, "Renamed By User")
        XCTAssertEqual(settings.policy.t3Instances.first?.boundAccountId, "account-1")
        XCTAssertEqual(settings.policy.t3.ignoredInstances, ["removed"])
        XCTAssertEqual(settings.policy.usageLanes, localLanes)
        XCTAssertNotNil(settings.policy.models["gpt-test"])
    }

    func test_updateRemotePresets_neverTouchesPolicyOrPin() {
        var settings = makeSettings()
        settings.applyProfile(id: BrokerAgentProfile.balancedID)
        let policyBefore = settings.policy
        let activeIDBefore = settings.activeProfileID
        let activeRulesBefore = settings.activeProfileRules

        settings.updateRemotePresets([makeRemotePreset(name: "New Arrival")])

        XCTAssertEqual(settings.remotePresets.map(\.name), ["New Arrival"])
        XCTAssertEqual(settings.policy, policyBefore)
        XCTAssertEqual(settings.activeProfileID, activeIDBefore)
        XCTAssertEqual(settings.activeProfileRules, activeRulesBefore)
    }

    /// F3: a manifest preset whose id collides with a saved user profile must
    /// never be allowed in -- `activeProfile`/`applyProfile(id:)`/
    /// `isRemotePreset(id:)` all resolve `remotePresets` before `profiles`,
    /// so letting the collision through would shadow (and, through
    /// `applyProfile`, silently swap the rules behind) a profile the user
    /// saved themselves.
    func test_updateRemotePresets_dropsPresetCollidingWithUserProfileID() {
        var settings = makeSettings()
        let userProfileID = settings.createProfile(named: "My Own Profile")
        let colliding = makeRemotePreset(id: userProfileID, name: "Impostor")
        let harmless = makeRemotePreset(name: "Harmless")

        settings.updateRemotePresets([colliding, harmless])

        XCTAssertEqual(settings.remotePresets.map(\.name), ["Harmless"])
        XCTAssertFalse(settings.isRemotePreset(id: userProfileID))
    }

    /// F3: even with a manifest attempting the collision, the user's own
    /// profile must keep resolving through every profile-identity API.
    func test_updateRemotePresets_collidingID_userProfileStillResolvesEverywhere() {
        var settings = makeSettings()
        let userProfileID = settings.createProfile(named: "My Own Profile")
        let userProfileRules = settings.profiles.first { $0.id == userProfileID }!.rules
        let colliding = makeRemotePreset(id: userProfileID, name: "Impostor", rules: {
            var rules = BrokerRuleSet.default
            rules.thresholds.sessionPct = 12
            return rules
        }())

        settings.updateRemotePresets([colliding])

        XCTAssertEqual(settings.activeProfile?.id, userProfileID)
        XCTAssertEqual(settings.activeProfile?.rules, userProfileRules)
        settings.applyProfile(id: userProfileID)
        XCTAssertEqual(settings.policy.ruleSet, userProfileRules)
        XCTAssertNotEqual(settings.policy.thresholds.sessionPct, 12, "the impostor's rules must never apply")
    }

    func test_uniqueProfileName_collidesWithRemotePresetName() {
        let remote = makeRemotePreset(name: "Shared Name")
        let settings = makeSettings(remotePresets: [remote])

        XCTAssertEqual(settings.uniqueProfileName("Shared Name"), "Shared Name 2")
        XCTAssertEqual(settings.uniqueProfileName("shared name"), "shared name 2")
    }

    func test_isRemotePreset_trueOnlyForManifestEntries() {
        let remote = makeRemotePreset()
        let settings = makeSettings(remotePresets: [remote])

        XCTAssertTrue(settings.isRemotePreset(id: remote.id))
        XCTAssertFalse(settings.isRemotePreset(id: BrokerAgentProfile.balancedID))
        XCTAssertFalse(settings.isRemotePreset(id: UUID()))
    }

    // MARK: - Service: HTTP client

    /// Minimal `URLProtocol` stub: the test installs a handler closure per
    /// request, and this forwards the (data, response) it returns (or the
    /// error it throws) straight into the `URLSession` pipeline. No shared
    /// mutable state beyond the handler itself, since each test builds its
    /// own session/configuration.
    private final class StubURLProtocol: URLProtocol {
        static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let handler = StubURLProtocol.handler else {
                client?.urlProtocol(self, didFailWithError: TestError(message: "no handler installed"))
                return
            }
            do {
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private func makeStubbedSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func test_fetch_200WithETag_returnsUpdatedManifestAndETag() async throws {
        let manifestData = try makeManifestData(presets: [makeEntry(name: "Fetched Preset")])
        StubURLProtocol.handler = { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200,
                httpVersion: nil, headerFields: ["Etag": "\"v2\""]
            )!
            return (response, manifestData)
        }
        let service = PresetManifestService(session: makeStubbedSession())

        let outcome = try await service.fetch(from: URL(string: "https://example.com/presets.json")!, etag: nil)

        guard case .updated(let manifest, let etag) = outcome else {
            return XCTFail("expected .updated")
        }
        XCTAssertEqual(manifest.presets.first?.name, "Fetched Preset")
        XCTAssertEqual(etag, "\"v2\"")
    }

    func test_fetch_304_returnsNotModified() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "\"v1\"")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 304, httpVersion: nil, headerFields: nil
            )!
            return (response, Data())
        }
        let service = PresetManifestService(session: makeStubbedSession())

        let outcome = try await service.fetch(
            from: URL(string: "https://example.com/presets.json")!, etag: "\"v1\""
        )

        XCTAssertEqual(outcome, .notModified)
    }

    func test_fetch_nonHTTPSRejected() async throws {
        let service = PresetManifestService(session: makeStubbedSession())

        do {
            _ = try await service.fetch(from: URL(string: "http://example.com/presets.json")!, etag: nil)
            XCTFail("expected insecureScheme to be thrown")
        } catch let error as PresetManifestService.FetchError {
            XCTAssertEqual(error, .insecureScheme)
        }
    }

    func test_fetch_oversizedBodyRejected() async throws {
        let oversized = Data(repeating: 0x20, count: BrokerPresetManifest.maxPayloadBytes + 1)
        StubURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            return (response, oversized)
        }
        let service = PresetManifestService(session: makeStubbedSession())

        do {
            _ = try await service.fetch(from: URL(string: "https://example.com/presets.json")!, etag: nil)
            XCTFail("expected tooLarge to be thrown")
        } catch let error as PresetManifestService.FetchError {
            XCTAssertEqual(error, .tooLarge)
        }
    }

    /// F2: a server that admits up front (via `Content-Length`) that the body
    /// is too big must be rejected before any of that body is read, not just
    /// after it has all been buffered.
    func test_fetch_oversizedContentLengthRejectedBeforeReadingBody() async throws {
        let oversizedLength = BrokerPresetManifest.maxPayloadBytes + 1
        StubURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Length": "\(oversizedLength)"]
            )!
            // No body at all: if the service ever tried to read one before
            // checking `expectedContentLength`, this would still succeed
            // (empty body decodes to a malformed-but-not-oversized manifest),
            // so the only way this test can pass is the early check firing.
            return (response, Data())
        }
        let service = PresetManifestService(session: makeStubbedSession())

        do {
            _ = try await service.fetch(from: URL(string: "https://example.com/presets.json")!, etag: nil)
            XCTFail("expected tooLarge to be thrown")
        } catch let error as PresetManifestService.FetchError {
            XCTAssertEqual(error, .tooLarge)
        }
    }

    // MARK: - Bundled resource

    func test_shippedManifest_carriesAttributionForScoring() throws {
        let data = try Data(contentsOf: XCTUnwrap(Self.bundledManifestURL()))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let attribution = object["attribution"] as? [String] ?? []
        XCTAssertTrue(attribution.contains("Data: Artificial Analysis (https://artificialanalysis.ai/)"))
        let presets = try XCTUnwrap(object["presets"] as? [[String: Any]])
        XCTAssertTrue(presets.contains { ($0["rules"] as? [String: Any])?["scoring"] != nil })

        object.removeValue(forKey: "attribution")
        let withoutAttribution = try JSONSerialization.data(withJSONObject: object)
        XCTAssertEqual(
            try BrokerPresetManifest.decode(from: data),
            try BrokerPresetManifest.decode(from: withoutAttribution)
        )
    }

    func test_bundledModels_declareHaiku55EffortLevels() throws {
        let manifest = try loadBundledManifest()
        for models in [BrokerPolicy.bundledDefault.models] + manifest.presets.map(\.rules.models) {
            let spec = try XCTUnwrap(models["claude-haiku-5-5"])
            XCTAssertNil(spec.quota)
            let support = BrokerEffort.support(forModel: "claude-haiku-5-5", in: models)
            XCTAssertEqual(support.selectableLevels, [.low, .medium, .high, .xhigh])
            XCTAssertEqual(support.nilLabel, "Provider default")
        }
    }

    func test_bundledManifest_schemaVersionIsTwo() throws {
        let manifest = try loadBundledManifest()
        XCTAssertEqual(manifest.schemaVersion, 2)
        XCTAssertEqual(manifest.presets.count, 7)
    }

    func test_bundledManifest_withScoringStripped_matchesPhaseBaseRules() throws {
        let baseURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("TestSupport/broker-presets-phase27-base.json")
        let baseData = try Data(contentsOf: baseURL)
        let baseManifest = try BrokerPresetManifest.decode(from: baseData)
        let baseModels = Set(baseManifest.presets.flatMap { $0.rules.models.keys })
        var removedModels = Set<String>()
        func stripped(_ data: Data) throws -> BrokerPresetManifest {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var presets = try XCTUnwrap(object["presets"] as? [[String: Any]])
            for index in presets.indices {
                var rules = try XCTUnwrap(presets[index]["rules"] as? [String: Any])
                rules.removeValue(forKey: "scoring")
                rules.removeValue(forKey: "equal_quality")
                for key in ["models", "agent_model_aliases", "instance_by_model"] {
                    if var values = rules[key] as? [String: Any] {
                        for model in values.keys where !baseModels.contains(model) {
                            removedModels.insert(model)
                            values.removeValue(forKey: model)
                        }
                        rules[key] = values
                    }
                }
                if var roles = rules["roles"] as? [String: [Any]] {
                    for role in roles.keys {
                        // The operator-approved permanent swap (#279) put Fable 5.2 in every
                        // Fable 5.1 slot; compare each such entry as the model it replaced.
                        roles[role] = roles[role]?.map { entry -> Any in
                            func renamed(_ id: String) -> String {
                                id.hasSuffix("/claude-fable-5-2")
                                    ? String(id.dropLast("claude-fable-5-2".count)) + "claude-fable-5-1" : id
                            }
                            if let id = entry as? String { return renamed(id) }
                            if var object = entry as? [String: Any], let id = object["id"] as? String {
                                object["id"] = renamed(id)
                                return object
                            }
                            return entry
                        }
                        roles[role] = roles[role]?.filter { entry in
                            let id = (entry as? String) ?? (entry as? [String: Any])?["id"] as? String ?? ""
                            if id == "t3:pi/default" {
                                XCTAssertEqual(role, "execution")
                                XCTAssertEqual(roles[role]?.last as? String, id)
                            }
                            let model = id.split(separator: "/", maxSplits: 1).last.map(String.init) ?? id
                            if !baseModels.contains(model) { removedModels.insert(model); return false }
                            return true
                        }
                    }
                    rules["roles"] = roles
                }
                presets[index]["rules"] = rules
            }
            object["presets"] = presets
            return try BrokerPresetManifest.decode(from: JSONSerialization.data(withJSONObject: object))
        }
        let base = try stripped(baseData)
        let current = try stripped(Data(contentsOf: XCTUnwrap(Self.bundledManifestURL())))
        XCTAssertEqual(removedModels, ["claude-fable-5-2", "claude-haiku-5-5", "default", "gpt-6.1-terra", "gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.3-astra"])
        XCTAssertEqual(base.presets.count, 7)
        XCTAssertEqual(current.presets.count, 7)
        XCTAssertEqual(current.agentSetup, base.agentSetup)
        for preset in current.presets {
            let previous = try XCTUnwrap(base.presets.first { $0.id == preset.id }, preset.name)
            XCTAssertEqual(preset.rules, previous.rules, preset.name)
        }
    }

    func test_bundledManifest_loadsAndContainsBalancedNoOpus() throws {
        let url = try XCTUnwrap(
            Self.bundledManifestURL(),
            "broker-presets.json must ship in the app bundle"
        )
        let data = try Data(contentsOf: url)

        let manifest = try BrokerPresetManifest.decode(from: data)

        let preset = try XCTUnwrap(manifest.presets.first { $0.name == "Balanced (No Opus)" })
        XCTAssertEqual(preset.symbolName, "scalemass")
        XCTAssertNotNil(manifest.presets.first { $0.name == "Claude Only" })
        XCTAssertNotNil(manifest.presets.first { $0.name == "Balanced (No Fable)" })
        XCTAssertNil(manifest.presets.first { $0.name == "Astra" })
    }

    /// The broker contract tells an agent to pass one exact candidate id for an
    /// explicit Fable review. `decideOverride` matches that id literally against
    /// the configured role chains, so a preset that lists Fable under some other
    /// id makes every explicit Fable review fail "not configured" instead of
    /// running Fable. A preset with no Fable at all is allowed to fail closed.
    func test_bundledManifest_everyFablePresetConfiguresTheContractFableCandidate() throws {
        let manifest = try loadBundledManifest()
        let contractCandidate = "auto/claude-fable-5-2"
        XCTAssertTrue(
            BrokerSetupPrompt.text(port: 43117, origin: .pasteboard).contains("`\(contractCandidate)`"),
            "the setup prompt must name the same candidate the presets configure"
        )

        for preset in manifest.presets {
            let candidates = preset.rules.roles.values.flatMap { $0 }
            guard candidates.contains(where: { $0.model.contains("fable") }) else { continue }
            XCTAssertTrue(
                candidates.contains { $0.id == contractCandidate },
                "\(preset.name) lists Fable but not as \(contractCandidate), "
                    + "so an explicit Fable review override cannot resolve"
            )
        }
    }

    func test_bundledManifest_everyPresetDeclaresAModelSpecForEveryGPTCandidate() throws {
        let manifest = try loadBundledManifest()

        for preset in manifest.presets {
            let models = Set(
                preset.rules.roles.values.flatMap { $0 }.map(\.model).filter { $0.hasPrefix("gpt-") }
            )
            for model in models {
                XCTAssertEqual(preset.rules.instanceByModel[model], "codex", "\(preset.name)/\(model)")
                guard case .chatGPT = preset.rules.models[model]?.quota else {
                    XCTFail("\(preset.name)/\(model) has no portable ChatGPT quota")
                    continue
                }
            }
            let encoded = try JSONEncoder().encode(preset.rules)
            XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("account_id"))
            XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("bound_account_id"))
        }
    }

    func test_bundledManifest_everyPresetCarriesTheTargetRoleSet() throws {
        let manifest = try loadBundledManifest()
        let targetRoles: Set<String> = [
            "planning", "design", "research", "review", "legal-review", "explore",
            "verification", "heavy", "standard", "execution",
        ]

        for preset in manifest.presets {
            XCTAssertEqual(Set(preset.rules.roles.keys), targetRoles, preset.name)
            for role in targetRoles {
                XCTAssertFalse(preset.rules.roles[role, default: []].isEmpty, "\(preset.name)/\(role)")
            }
            XCTAssertNil(preset.rules.roles["architecture"], preset.name)
        }
    }

    func test_bundledManifest_noOpusInTheNoOpusPreset() throws {
        let manifest = try loadBundledManifest()
        let preset = try XCTUnwrap(manifest.presets.first { $0.name == "Balanced (No Opus)" })
        let fableModels = preset.rules.roles.values.flatMap { $0.map(\.model) }
            .filter { $0.hasPrefix("claude-fable") }

        for (role, chain) in preset.rules.roles {
            for candidate in chain {
                XCTAssertFalse(
                    candidate.model.lowercased().contains("opus"),
                    "\(role): \(candidate.id) must not name an Opus model"
                )
            }
        }
        XCTAssertEqual(Set(fableModels), ["claude-fable-5-2"])
        XCTAssertEqual(preset.rules.agentModelAliases["claude-fable-5"], "fable")
        XCTAssertEqual(preset.rules.agentModelAliases["claude-fable-5-1"], "fable")
    }

    func test_bundledManifest_thresholdsEqualDefault() throws {
        let manifest = try loadBundledManifest()
        let preset = try XCTUnwrap(manifest.presets.first { $0.name == "Balanced (No Opus)" })

        XCTAssertEqual(preset.rules.thresholds, BrokerThresholds.default)
    }

    /// Locates the bundled manifest without assuming how the test bundle is
    /// hosted.
    ///
    /// `xcodebuild test` hosts these tests inside Pinemeter.app, so
    /// `Bundle.main` is the app and finds the resource. CI builds with
    /// `build-for-testing` and runs the .xctest directly, leaving `Bundle.main`
    /// pointing at the xctest runner instead, so the same lookup returns nil
    /// and the resource looks absent when it shipped correctly. That asymmetry
    /// is why this failed on every CI run while passing locally every time.
    ///
    /// The third step covers the unhosted case: the test bundle is installed at
    /// `Pinemeter.app/Contents/PlugIns/PinemeterTests.xctest`, so walking three
    /// levels up from it reaches the app bundle either way.
    ///
    /// Every step reads a real built bundle on purpose. Falling back to reading
    /// the file from the checkout would make these tests pass even if the
    /// resource stopped shipping, which is the one regression they exist to
    /// catch.
    static func bundledManifestURL() -> URL? {
        let testBundle = Bundle(for: BrokerPresetManifestTests.self)
        if let url = testBundle.url(forResource: "broker-presets", withExtension: "json") {
            return url
        }
        if let url = Bundle.main.url(forResource: "broker-presets", withExtension: "json") {
            return url
        }
        let appBundleURL = testBundle.bundleURL
            .deletingLastPathComponent()  // PlugIns
            .deletingLastPathComponent()  // Contents
            .deletingLastPathComponent()  // Pinemeter.app
        return Bundle(url: appBundleURL)?.url(forResource: "broker-presets", withExtension: "json")
    }

    private func loadBundledManifest() throws -> BrokerPresetManifest {
        let url = try XCTUnwrap(
            Self.bundledManifestURL(),
            "broker-presets.json must ship in the app bundle"
        )
        return try BrokerPresetManifest.decode(from: try Data(contentsOf: url))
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

// MARK: - AppModel wiring

/// A scripted `PresetManifestServiceProtocol`: returns one canned outcome (or
/// throws) per `fetch`, and records every call so a test can assert the
/// throttle actually skipped the network rather than merely produced the
/// same result by coincidence.
private actor FakePresetManifestService: PresetManifestServiceProtocol {
    enum Script {
        case succeed(PresetManifestFetchOutcome)
        case fail(Error)
    }

    var script: Script
    private(set) var callCount = 0

    init(script: Script) {
        self.script = script
    }

    func fetch(from url: URL, etag: String?) async throws -> PresetManifestFetchOutcome {
        callCount += 1
        switch script {
        case .succeed(let outcome): return outcome
        case .fail(let error): throw error
        }
    }
}

@MainActor
final class BrokerPresetManifestAppModelTests: XCTestCase {
    private func makeAppModel(
        presetManifestService: (any PresetManifestServiceProtocol)?,
        historyStore: BrokerManifestHistoryStore? = nil
    ) -> AppModel {
        let model = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "not used"))),
            notificationService: NotificationServiceSpy(),
            presetManifestService: presetManifestService,
            presetManifestHistoryStore: historyStore,
            brokerService: nil
        )
        model.settings.broker.presetManifest.urlString = "https://example.com/presets.json"
        return model
    }

    private func makeUpdatedOutcome(name: String = "Fetched") -> PresetManifestFetchOutcome {
        let profile = BrokerAgentProfile(name: name, detail: "", symbolName: "leaf", rules: .default)
        return .updated(
            manifest: BrokerPresetManifest(schemaVersion: 1, presets: [profile]),
            etag: "\"etag-1\""
        )
    }

    func test_refreshPresetManifest_disabled_noOp() async {
        let fake = FakePresetManifestService(script: .succeed(makeUpdatedOutcome()))
        let appModel = makeAppModel(presetManifestService: fake)
        appModel.settings.broker.presetManifest.isEnabled = false

        await appModel.refreshPresetManifest(force: true)

        let calls = await fake.callCount
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(appModel.settings.broker.remotePresets.isEmpty)
    }

    func test_bootstrap_brokerDisabled_doesNotFetchManifest() async {
        let fake = FakePresetManifestService(script: .succeed(makeUpdatedOutcome()))
        let appModel = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "not configured"))),
            notificationService: NotificationServiceSpy(),
            runningBrowserSources: { [] },
            browserLoginPrompt: { _ in },
            presetManifestService: fake,
            brokerService: nil
        )

        await appModel.bootstrap()
        await Task.yield()

        let calls = await fake.callCount
        XCTAssertEqual(calls, 0)
    }

    func test_refreshPresetManifest_brokerEnabled_fetchesWithoutForce() async {
        let fake = FakePresetManifestService(script: .succeed(makeUpdatedOutcome()))
        let appModel = makeAppModel(presetManifestService: fake)
        appModel.settings.broker.isEnabled = true

        await appModel.refreshPresetManifest()

        let calls = await fake.callCount
        XCTAssertEqual(calls, 1)
    }

    func test_refreshPresetManifest_forceFetchesWithBrokerDisabled() async {
        let fake = FakePresetManifestService(script: .succeed(makeUpdatedOutcome()))
        let appModel = makeAppModel(presetManifestService: fake)

        await appModel.refreshPresetManifest(force: true)

        let calls = await fake.callCount
        XCTAssertEqual(calls, 1)
    }

    func test_refreshPresetManifest_invalidURL_noOp() async {
        let fake = FakePresetManifestService(script: .succeed(makeUpdatedOutcome()))
        let appModel = makeAppModel(presetManifestService: fake)
        appModel.settings.broker.presetManifest.urlString = "not a url"

        await appModel.refreshPresetManifest(force: true)

        let calls = await fake.callCount
        XCTAssertEqual(calls, 0)
    }

    func test_refreshPresetManifest_success_storesPresetsAndETagAndClearsError() async {
        let fake = FakePresetManifestService(script: .succeed(makeUpdatedOutcome(name: "Fresh Preset")))
        let appModel = makeAppModel(presetManifestService: fake)
        appModel.settings.broker.presetManifest.lastError = "stale error"
        let policyBefore = appModel.settings.broker.policy
        let activeProfileIDBefore = appModel.settings.broker.activeProfileID

        await appModel.refreshPresetManifest(force: true)

        XCTAssertEqual(appModel.settings.broker.remotePresets.map(\.name), ["Fresh Preset"])
        XCTAssertEqual(appModel.settings.broker.presetManifest.etag, "\"etag-1\"")
        XCTAssertNil(appModel.settings.broker.presetManifest.lastError)
        XCTAssertNotNil(appModel.settings.broker.presetManifest.lastCheckedAt)
        // A refresh must never touch routing by itself.
        XCTAssertEqual(appModel.settings.broker.policy, policyBefore)
        XCTAssertEqual(appModel.settings.broker.activeProfileID, activeProfileIDBefore)
    }

    func test_refreshPresetManifest_failure_keepsPreviousPresetsAndSetsSanitizedError() async {
        let existing = BrokerAgentProfile(name: "Still Here", detail: "", symbolName: "leaf", rules: .default)
        let fake = FakePresetManifestService(script: .fail(TestError(message: "boom\ncontrol\u{0007}chars")))
        let appModel = makeAppModel(presetManifestService: fake)
        appModel.settings.broker.remotePresets = [existing]

        await appModel.refreshPresetManifest(force: true)

        XCTAssertEqual(appModel.settings.broker.remotePresets, [existing], "stale-but-usable beats empty")
        let error = try? XCTUnwrap(appModel.settings.broker.presetManifest.lastError)
        XCTAssertNotNil(error)
        XCTAssertFalse(error?.contains("\n") ?? true, "the stored error must not carry a raw newline")
    }

    func test_refreshPresetManifest_notModified_updatesLastCheckedOnlyAndClearsError() async {
        let existing = BrokerAgentProfile(name: "Unchanged", detail: "", symbolName: "leaf", rules: .default)
        let fake = FakePresetManifestService(script: .succeed(.notModified))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrokerPresetManifestAppModelTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let historyStore = BrokerManifestHistoryStore(storeDirectory: directory)
        let appModel = makeAppModel(presetManifestService: fake, historyStore: historyStore)
        appModel.settings.broker.remotePresets = [existing]
        appModel.settings.broker.presetManifest.lastError = "stale error"
        let source = appModel.settings.broker.presetManifest.sources[0]
        let seeded = try? await historyStore.seedIfNeeded(
            sourceID: source.id,
            urlString: source.urlString,
            presets: [existing],
            agentSetup: nil,
            recordedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )

        await appModel.refreshPresetManifest(force: true)

        XCTAssertEqual(appModel.settings.broker.remotePresets, [existing])
        XCTAssertNil(appModel.settings.broker.presetManifest.lastError)
        XCTAssertNotNil(appModel.settings.broker.presetManifest.lastCheckedAt)
        let history = await historyStore.load(sourceID: source.id, urlString: source.urlString)
        XCTAssertEqual(history.revisions.map(\.id), seeded?.map(\.id), "a 304 must not append history")
    }

    func test_refreshPresetManifest_withinFreshnessWindow_skipsWithoutForce() async {
        let fake = FakePresetManifestService(script: .succeed(makeUpdatedOutcome()))
        let appModel = makeAppModel(presetManifestService: fake)
        appModel.settings.broker.isEnabled = true
        appModel.settings.broker.presetManifest.lastCheckedAt = Date()

        await appModel.refreshPresetManifest(force: false)

        let calls = await fake.callCount
        XCTAssertEqual(calls, 0)
    }

    func test_refreshPresetManifest_pastFreshnessWindow_fetchesWithoutForce() async {
        let fake = FakePresetManifestService(script: .succeed(makeUpdatedOutcome()))
        let appModel = makeAppModel(presetManifestService: fake)
        appModel.settings.broker.isEnabled = true
        appModel.settings.broker.presetManifest.lastCheckedAt = Date(timeIntervalSinceNow: -7 * 60 * 60)

        await appModel.refreshPresetManifest(force: false)

        let calls = await fake.callCount
        XCTAssertEqual(calls, 1)
    }
}

private extension BrokerManifestHistoryLoadResult {
    var revisions: [BrokerManifestHistorySnapshot] {
        guard case .loaded(let revisions) = self else { return [] }
        return revisions
    }
}
