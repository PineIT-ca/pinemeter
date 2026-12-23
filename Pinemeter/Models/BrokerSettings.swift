//
//  BrokerSettings.swift
//  Pinemeter
//
//  Persisted broker configuration (D-04, D-07). Follows the AppSettings
//  decode-safety convention exactly: an explicit snake_case `CodingKeys`, a
//  `static let default`, a custom `init(from:)` that falls back per key, and
//  a full `encode(to:)`. Synthesized Codable is deliberately avoided.
//

import Foundation

/// Which interface the broker's MCP server binds to.
///
/// `loopback` is the default and the historical behaviour: the listener is
/// pinned to `127.0.0.1`, so only agents on this Mac can reach it. `network`
/// is an explicit opt-in that binds every interface so other machines (T3
/// servers and clients) can call the same endpoint.
enum BrokerNetworkAccess: String, Codable, Sendable, CaseIterable {
    case loopback
    case network
}

/// When a caller must present the broker's API key.
///
/// `nonLoopback` is the default because it is the safe pairing with
/// ``BrokerNetworkAccess``: local agents keep working with no configuration,
/// and the moment network access is turned on, remote callers need a key.
enum BrokerAPIKeyMode: String, Codable, Sendable, CaseIterable {
    case none
    case nonLoopback = "non_loopback"
    case all
}

enum InstructionDispatchHarness: String, Codable, Sendable, CaseIterable {
    case t3
}

struct InstructionDispatchProvenance: Codable, Equatable, Sendable {
    let version: String
    let setupRevision: Int

    private enum CodingKeys: String, CodingKey {
        case version
        case setupRevision = "setup_revision"
    }
}

struct BrokerInstructionDispatchSettings: Codable, Equatable, Sendable {
    var harness: InstructionDispatchHarness
    var t3ProjectID: String?
    var t3ProjectTitle: String?
    var isAutomaticDispatchEnabled: Bool
    var fullAccessForAllRuns: Bool
    var lastDispatchedAt: Date?
    var lastDispatchThreadID: String?
    var lastAutomaticDispatchAt: Date?
    var lastDispatchFailure: String?
    var lastDispatchProvenance: InstructionDispatchProvenance?
    var lastAutomaticDispatchProvenance: InstructionDispatchProvenance?

    static let `default` = BrokerInstructionDispatchSettings()

    init(
        harness: InstructionDispatchHarness = .t3,
        t3ProjectID: String? = nil,
        t3ProjectTitle: String? = nil,
        isAutomaticDispatchEnabled: Bool = false,
        fullAccessForAllRuns: Bool = false,
        lastDispatchedAt: Date? = nil,
        lastDispatchThreadID: String? = nil,
        lastAutomaticDispatchAt: Date? = nil,
        lastDispatchFailure: String? = nil,
        lastDispatchProvenance: InstructionDispatchProvenance? = nil,
        lastAutomaticDispatchProvenance: InstructionDispatchProvenance? = nil
    ) {
        self.harness = harness
        self.t3ProjectID = t3ProjectID
        self.t3ProjectTitle = t3ProjectTitle
        self.isAutomaticDispatchEnabled = isAutomaticDispatchEnabled
        self.fullAccessForAllRuns = fullAccessForAllRuns
        self.lastDispatchedAt = lastDispatchedAt
        self.lastDispatchThreadID = lastDispatchThreadID
        self.lastAutomaticDispatchAt = lastAutomaticDispatchAt
        self.lastDispatchFailure = lastDispatchFailure
        self.lastDispatchProvenance = lastDispatchProvenance
        self.lastAutomaticDispatchProvenance = lastAutomaticDispatchProvenance
    }

    private enum CodingKeys: String, CodingKey {
        case harness
        case t3ProjectID = "t3_project_id"
        case t3ProjectTitle = "t3_project_title"
        case isAutomaticDispatchEnabled = "automatic_dispatch_enabled"
        case fullAccessForAllRuns = "full_access_for_all_runs"
        case lastDispatchedAt = "last_dispatched_at"
        case lastDispatchThreadID = "last_dispatch_thread_id"
        case lastAutomaticDispatchAt = "last_automatic_dispatch_at"
        case lastDispatchFailure = "last_dispatch_failure"
        case lastDispatchProvenance = "last_dispatch_provenance"
        case lastAutomaticDispatchProvenance = "last_automatic_dispatch_provenance"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self.default
        harness = (try container.decodeIfPresent(String.self, forKey: .harness))
            .flatMap(InstructionDispatchHarness.init(rawValue:)) ?? defaults.harness
        t3ProjectID = try container.decodeIfPresent(String.self, forKey: .t3ProjectID)
        t3ProjectTitle = try container.decodeIfPresent(String.self, forKey: .t3ProjectTitle)
        isAutomaticDispatchEnabled = try container.decodeIfPresent(
            Bool.self,
            forKey: .isAutomaticDispatchEnabled
        ) ?? defaults.isAutomaticDispatchEnabled
        fullAccessForAllRuns = try container.decodeIfPresent(
            Bool.self,
            forKey: .fullAccessForAllRuns
        ) ?? defaults.fullAccessForAllRuns
        lastDispatchedAt = try container.decodeIfPresent(Date.self, forKey: .lastDispatchedAt)
        lastDispatchThreadID = try container.decodeIfPresent(String.self, forKey: .lastDispatchThreadID)
        lastAutomaticDispatchAt = try container.decodeIfPresent(Date.self, forKey: .lastAutomaticDispatchAt)
        lastDispatchFailure = try container.decodeIfPresent(String.self, forKey: .lastDispatchFailure)
        lastDispatchProvenance = try container.decodeIfPresent(InstructionDispatchProvenance.self, forKey: .lastDispatchProvenance)
        lastAutomaticDispatchProvenance = try container.decodeIfPresent(InstructionDispatchProvenance.self, forKey: .lastAutomaticDispatchProvenance)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(harness, forKey: .harness)
        try container.encodeIfPresent(t3ProjectID, forKey: .t3ProjectID)
        try container.encodeIfPresent(t3ProjectTitle, forKey: .t3ProjectTitle)
        try container.encode(isAutomaticDispatchEnabled, forKey: .isAutomaticDispatchEnabled)
        try container.encode(fullAccessForAllRuns, forKey: .fullAccessForAllRuns)
        try container.encodeIfPresent(lastDispatchedAt, forKey: .lastDispatchedAt)
        try container.encodeIfPresent(lastDispatchThreadID, forKey: .lastDispatchThreadID)
        try container.encodeIfPresent(lastAutomaticDispatchAt, forKey: .lastAutomaticDispatchAt)
        try container.encodeIfPresent(lastDispatchFailure, forKey: .lastDispatchFailure)
        try container.encodeIfPresent(lastDispatchProvenance, forKey: .lastDispatchProvenance)
        try container.encodeIfPresent(lastAutomaticDispatchProvenance, forKey: .lastAutomaticDispatchProvenance)
    }
}

/// One remote broker preset manifest and its fetch bookkeeping.
struct BrokerPresetManifestSource: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var urlString: String
    var lastCheckedAt: Date?
    var etag: String?
    var lastError: String?
    /// Last validated presets from this source. Keeping them per source is
    /// what lets a 304 or one failed fetch coexist with another source's update.
    var cachedPresets: [BrokerAgentProfile]
    var cachedAgentSetup: BrokerAgentSetupNotice?

    init(
        id: UUID = UUID(),
        urlString: String,
        lastCheckedAt: Date? = nil,
        etag: String? = nil,
        lastError: String? = nil,
        cachedPresets: [BrokerAgentProfile] = [],
        cachedAgentSetup: BrokerAgentSetupNotice? = nil
    ) {
        self.id = id
        self.urlString = urlString
        self.lastCheckedAt = lastCheckedAt
        self.etag = etag
        self.lastError = lastError
        self.cachedPresets = cachedPresets
        self.cachedAgentSetup = cachedAgentSetup
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case urlString = "url_string"
        case lastCheckedAt = "last_checked_at"
        case etag
        case lastError = "last_error"
        case cachedPresets = "cached_presets"
        case cachedAgentSetup = "cached_agent_setup"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        urlString = try container.decodeIfPresent(String.self, forKey: .urlString) ?? ""
        lastCheckedAt = try container.decodeIfPresent(Date.self, forKey: .lastCheckedAt)
        etag = try container.decodeIfPresent(String.self, forKey: .etag)
        lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
        cachedPresets = try container.decodeIfPresent(
            [BrokerAgentProfile].self, forKey: .cachedPresets
        ) ?? []
        cachedAgentSetup = try container.decodeIfPresent(
            BrokerAgentSetupNotice.self, forKey: .cachedAgentSetup
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(urlString, forKey: .urlString)
        try container.encodeIfPresent(lastCheckedAt, forKey: .lastCheckedAt)
        try container.encodeIfPresent(etag, forKey: .etag)
        try container.encodeIfPresent(lastError, forKey: .lastError)
        try container.encode(cachedPresets, forKey: .cachedPresets)
        try container.encodeIfPresent(cachedAgentSetup, forKey: .cachedAgentSetup)
    }
}

/// Settings for remote broker preset manifests: small GitHub-hosted JSON
/// files (``BrokerPresetManifest``) offering extra named rule profiles the
/// user may apply. Fetching stores presets in ``BrokerSettings/remotePresets``;
/// the optional official-update setting can apply an unedited active built-in.
///
/// Follows the same decode-safety convention as everything else here.
struct BrokerPresetManifestConfig: Codable, Equatable, Sendable {
    /// Whether Pinemeter fetches the manifest at all. On by default: the
    /// feature is opt-out, while automatic application is opt-in.
    var isEnabled: Bool
    /// Fetch order is also merge precedence: the first occurrence of an id wins.
    var sources: [BrokerPresetManifestSource]

    static let defaultURLString =
        "https://raw.githubusercontent.com/PineIT-ca/pinemeter/main/Pinemeter/Resources/broker-presets.json"

    static let `default` = BrokerPresetManifestConfig(
        isEnabled: true,
        sources: [BrokerPresetManifestSource(urlString: defaultURLString)]
    )

    init(
        isEnabled: Bool = true,
        sources: [BrokerPresetManifestSource] = [
            BrokerPresetManifestSource(urlString: defaultURLString)
        ]
    ) {
        self.isEnabled = isEnabled
        self.sources = sources
    }

    /// Source-compatible initializer for callers constructing the old shape.
    init(
        isEnabled: Bool = true,
        urlString: String,
        lastCheckedAt: Date? = nil,
        etag: String? = nil,
        lastError: String? = nil
    ) {
        self.isEnabled = isEnabled
        sources = [BrokerPresetManifestSource(
            urlString: urlString,
            lastCheckedAt: lastCheckedAt,
            etag: etag,
            lastError: lastError
        )]
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled = "is_enabled"
        case sources
        case legacyURL = "url"
        case legacyURLString = "url_string"
        case lastCheckedAt = "last_checked_at"
        case etag
        case lastError = "last_error"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = BrokerPresetManifestConfig.default
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? defaults.isEnabled
        if let decodedSources = try container.decodeIfPresent(
            [BrokerPresetManifestSource].self, forKey: .sources
        ) {
            // First occurrence of an id wins. A hand-edited or merged save can
            // carry the same id twice, and every lookup here is `firstIndex(by
            // id)`: the second row would never be fetched, never show its own
            // error, and hand `ForEach` a duplicate `Identifiable` id.
            var seen = Set<UUID>()
            sources = decodedSources.filter { seen.insert($0.id).inserted }
            return
        }

        // Saves before multi-source support stored one URL and its state at
        // this level. Preserve every value in exactly one migrated source.
        let decodedURLString = try container.decodeIfPresent(String.self, forKey: .legacyURLString)
            ?? container.decodeIfPresent(String.self, forKey: .legacyURL)
        sources = [BrokerPresetManifestSource(
            urlString: (decodedURLString?.isEmpty == false) ? decodedURLString! : Self.defaultURLString,
            lastCheckedAt: try container.decodeIfPresent(Date.self, forKey: .lastCheckedAt),
            etag: try container.decodeIfPresent(String.self, forKey: .etag),
            lastError: try container.decodeIfPresent(String.self, forKey: .lastError)
        )]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(sources, forKey: .sources)
    }

    // Keep source compatibility while concurrent callers move to `sources`.
    var urlString: String {
        get { sources.first?.urlString ?? "" }
        set { updateFirstSource { $0.urlString = newValue } }
    }

    var lastCheckedAt: Date? {
        get { sources.first?.lastCheckedAt }
        set { updateFirstSource { $0.lastCheckedAt = newValue } }
    }

    var etag: String? {
        get { sources.first?.etag }
        set { updateFirstSource { $0.etag = newValue } }
    }

    var lastError: String? {
        get { sources.first?.lastError }
        set { updateFirstSource { $0.lastError = newValue } }
    }

    private mutating func updateFirstSource(_ update: (inout BrokerPresetManifestSource) -> Void) {
        if sources.isEmpty {
            sources.append(BrokerPresetManifestSource(urlString: Self.defaultURLString))
        }
        update(&sources[0])
    }
}

/// One durable recovery point for the most recently applied routing update.
struct BrokerRoutingRecovery: Codable, Equatable, Sendable {
    let profileID: UUID
    let profileName: String
    var previousRules: BrokerRuleSet
    var previousBaseline: BrokerRuleSet
    var appliedRules: BrokerRuleSet
    var origin: String? = nil
    var source: BrokerManifestHistoryNamespace? = nil
    var revisionFingerprint: String? = nil

    private enum CodingKeys: String, CodingKey {
        case profileID, profileName, previousRules, previousBaseline, appliedRules
        case origin, source, revisionFingerprint
    }

    init(profileID: UUID, profileName: String, previousRules: BrokerRuleSet,
         previousBaseline: BrokerRuleSet, appliedRules: BrokerRuleSet,
         origin: String? = nil, source: BrokerManifestHistoryNamespace? = nil,
         revisionFingerprint: String? = nil) {
        self.profileID = profileID
        self.profileName = profileName
        self.previousRules = previousRules
        self.previousBaseline = previousBaseline
        self.appliedRules = appliedRules
        self.origin = origin
        self.source = source
        self.revisionFingerprint = revisionFingerprint
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        profileID = try container.decode(UUID.self, forKey: .profileID)
        profileName = try container.decode(String.self, forKey: .profileName)
        previousRules = try container.decode(BrokerRuleSet.self, forKey: .previousRules)
        previousBaseline = try container.decode(BrokerRuleSet.self, forKey: .previousBaseline)
        appliedRules = try container.decode(BrokerRuleSet.self, forKey: .appliedRules)
        // Presentation metadata must never invalidate otherwise usable settings.
        origin = try? container.decode(String.self, forKey: .origin)
        source = try? container.decode(BrokerManifestHistoryNamespace.self, forKey: .source)
        revisionFingerprint = try? container.decode(String.self, forKey: .revisionFingerprint)
    }
}

/// Broker configuration: whether the MCP server runs, which port and
/// interface it binds to, how callers authenticate, and the routing policy it
/// serves picks from.
struct BrokerSettings: Codable, Equatable, Sendable {
    /// The server is opt-in — `false` until the user turns it on (D-07).
    var isEnabled: Bool

    /// Port the MCP server binds to.
    var port: Int

    /// Which interface the server binds to. Loopback-only unless the user
    /// opts in to network exposure.
    var networkAccess: BrokerNetworkAccess

    /// When callers must present the API key. The key itself is never stored
    /// here — it lives in the Keychain only (``BrokerAccessPolicy/keychainAccount``).
    var apiKeyMode: BrokerAPIKeyMode

    /// Valid loopback port range (review WR-02), mirroring the Broker
    /// Broker window's `portFormatter` bounds (`BrokerNetworkPane.swift`).
    /// Ports below 1024 are typically privileged and ports above 65535
    /// don't exist.
    static let portRange: ClosedRange<Int> = 1024...65535

    private static func clampedPort(_ port: Int) -> Int {
        min(max(port, portRange.lowerBound), portRange.upperBound)
    }

    /// Routing policy. Defaults to the bundled seed (D-04): any pre-phase
    /// save or fresh install decodes with no `policy` key, which falls back
    /// to `BrokerPolicy.bundledDefault` below — the effective first-launch
    /// policy without any dedicated seeding step.
    var policy: BrokerPolicy

    // Keep the portable policy and its edit baseline intact. Only the runtime
    // policy sent to the broker and remote hosts includes local limits.
    private var localQuotaLimits: [String: [String: Double]] = [:]

    // A removed source may return later. Its retained limits must never
    // attach to a custom profile imported while the source is absent.
    var presetIDsWithLocalLimits: Set<UUID> {
        Set(localQuotaLimits.keys.compactMap { UUID(uuidString: $0) })
    }

    enum QuotaLimit: String, CaseIterable {
        case session, weekly, sonnetWeekly, fableWeekly, chatgptWeekly, creditReserve

        var path: WritableKeyPath<BrokerThresholds, Double> {
            switch self {
            case .session: return \.sessionPct
            case .weekly: return \.weeklyPct
            case .sonnetWeekly: return \.sonnetWeeklyPct
            case .fableWeekly: return \.fableWeeklyPct
            case .chatgptWeekly: return \.chatgptWeeklyPct
            case .creditReserve: return \.chatgptCreditReservePct
            }
        }

        var range: ClosedRange<Double> { self == .creditReserve ? 0...100 : 50...100 }
    }

    var usesPresetLimits: Bool {
        guard let id = activeProfileID else { return false }
        return BrokerAgentProfile.builtIn(id: id) != nil || isRemotePreset(id: id)
    }

    func localLimit(_ field: QuotaLimit) -> Double? {
        guard let id = activeProfileID,
              let value = localQuotaLimits[id.uuidString]?[field.rawValue],
              field.range.contains(value) else { return nil }
        return value
    }

    var effectivePolicy: BrokerPolicy {
        guard !localQuotaLimits.isEmpty else { return policy }
        var result = policy
        for field in QuotaLimit.allCases {
            if let value = localLimit(field) {
                result.thresholds[keyPath: field.path] = value
            }
        }
        return result
    }

    mutating func setQuotaLimit(_ field: QuotaLimit, to value: Double) {
        guard field.range.contains(value) else { return }
        guard let id = activeProfileID, usesPresetLimits || localLimit(field) != nil else {
            policy.thresholds[keyPath: field.path] = value
            return
        }
        // A pre-upgrade slider edit lived in the rule set. Move just this
        // field back to its loaded value, leaving other unsaved edits alone.
        if let baseline = activeProfileRules {
            policy.thresholds[keyPath: field.path] = baseline.thresholds[keyPath: field.path]
        }
        localQuotaLimits[id.uuidString, default: [:]][field.rawValue] = value
    }

    mutating func resetQuotaLimit(_ field: QuotaLimit) {
        guard let id = activeProfileID else { return }
        localQuotaLimits[id.uuidString]?[field.rawValue] = nil
        if localQuotaLimits[id.uuidString]?.isEmpty == true {
            localQuotaLimits[id.uuidString] = nil
        }
    }
    var fableCampaign: FableCampaign? = nil
    var fableResets: [String: FableResetInventory] = [:]
    var fableResetLoadWarning = false

    /// Remote SSH destinations. Identity and host-key bytes live in Keychain;
    /// these rows contain display and status metadata only.
    var remoteHosts: [RemoteHost]

    /// Last generation reserved for a remote push. Zero means none reserved.
    var pushGeneration: UInt64

    /// The user's saved agent rule profiles. Built-in profiles are NOT stored
    /// here — they ship with the app (``BrokerAgentProfile/builtIns``) so an
    /// app update can improve them, and so a saved settings file never pins a
    /// stale copy of one.
    var profiles: [BrokerAgentProfile]

    /// Which profile ``policy``'s rules were last loaded from, or `nil` for
    /// rules that belong to no profile (the profile bar reads "Custom").
    /// Local quota limits are scoped to this ID, independent of the rule pin.
    var activeProfileID: UUID?

    /// The rules exactly as they were the moment ``activeProfileID`` was
    /// applied or saved.
    ///
    /// This exists because built-in profiles ship with the app and an update
    /// can change them. Comparing the live policy against a built-in's
    /// CURRENT rules would make an app update look like the user's own edit:
    /// they would see an "Edited" badge on rules they never touched, and
    /// "Revert" — which promises to discard *their* edits — would instead
    /// swap their routing to the newly shipped rules. Pinned, "Edited" means
    /// only what the user changed, and adopting an updated profile is an
    /// explicit re-pick.
    var activeProfileRules: BrokerRuleSet?
    var routingRecovery: BrokerRoutingRecovery? = nil

    /// Whether the user dismissed the current undo notice. Reset when a new
    /// recovery point is recorded. Undo remains available in Routing actions.
    var isRoutingRecoveryDismissedInPopover: Bool = false

    /// Published rules whose update notice the user dismissed.
    var dismissedRoutingUpdateFingerprint: String? = nil

    /// Extra named rule profiles fetched from the remote preset manifest, in
    /// manifest order. A third profile category alongside built-ins and the
    /// user's own ``profiles``: applicable and duplicable like a built-in,
    /// but never renamed, saved into, or deleted, and wholesale-replaced by
    /// every successful refresh (``updateRemotePresets(_:)``) rather than
    /// edited in place.
    var remotePresets: [BrokerAgentProfile]

    /// Settings for fetching ``remotePresets``: whether to, from where, and
    /// the last-fetch bookkeeping the settings UI shows.
    var presetManifest: BrokerPresetManifestConfig

    /// Whether Pinemeter may notify when the recorded instruction check is due
    /// to be re-run. On by default: a stale check is silent by nature, and the
    /// Instructions pane only says so to someone already looking at it.
    var recheckReminderEnabled: Bool

    var instructionDispatch: BrokerInstructionDispatchSettings

    /// Whether a manifest refresh may announce new or updated routing rules.
    var routingUpdateNotificationsEnabled: Bool

    /// Apply official published rules to the active built-in preset when its
    /// live policy still matches the pinned baseline. On unless explicitly disabled.
    var autoApplyPublishedRoutingUpdates: Bool

    /// Published revision the user explicitly undid or replaced with history.
    var suppressedAutomaticRoutingUpdateFingerprint: String?

    /// Remote preset ids already observed by a completed manifest refresh.
    var seenRemotePresetIDs: Set<UUID>

    /// Last routing-update notification payload successfully delivered.
    var lastRoutingUpdateNotifiedFingerprint: String?

    var effectiveAgentSetup: BrokerAgentSetupNotice? {
        presetManifest.sources.compactMap(\.cachedAgentSetup).max {
            $0.revision < $1.revision
        }
    }

    /// Identifiers of the one-time routing migrations already applied to
    /// ``policy``.
    ///
    /// A routing migration rewrites live routing in place, which is the one
    /// thing the rest of this type is built to never do (see
    /// ``activeProfileRules``). Recording which ones have run is what keeps
    /// "one-time" true: without this the rewrite would re-fire on every
    /// decode and discard any later edit the user made to the same role,
    /// turning a single migration into a permanent override.
    var appliedRoutingMigrations: Set<String>

    /// Moves the `review` role onto the Opus-led chain for installs that
    /// already have a saved policy, not just fresh ones.
    ///
    /// This is a deliberate exception to the no-silent-change rule on
    /// ``activeProfileRules``, taken because the reviewer completion gate is
    /// the highest-volume judgment role and its old Fable-led chain spent the
    /// reasoning tier faster than every other caller combined. It is scoped
    /// to the one role it names and leaves saved profiles in ``profiles``
    /// untouched — those are user-authored objects, not shipped routing.
    static let reviewOpusMigrationID = "review-opus-5"
    static let codexSelfRouteMigrationID = "codex-self-route"
    static let standardCodexRouteMigrationID = "standard-codex-route"
    static let legalReviewMigrationID = "legal-review-role"
    static let newRolesMigrationID = "new-roles"
    static let automaticModelRoutingMigrationID = "automatic-model-routing"
    static let heavyCodexRouteMigrationID = "heavy-codex-route"
    static let pmRoleMigrationID = "pm-role"

    /// The one-time move of the shipped `pm` row from Opus 5.5 to Opus 5.6,
    /// recorded in ``appliedRoutingMigrations``. It is deliberately not in
    /// ``knownRoutingMigrations``: it waits for T3 to report the model, so
    /// decoding settings must neither make the move nor record it.
    static let pmOpus56MoveID = "pm-opus-5-6"

    /// Every routing migration this build knows about. A fresh install starts
    /// with all of them recorded: ``BrokerPolicy/bundledDefault`` already ships
    /// their result, so replaying one would be pure churn.
    static let knownRoutingMigrations: Set<String> = [
        reviewOpusMigrationID,
        codexSelfRouteMigrationID,
        standardCodexRouteMigrationID,
        newRolesMigrationID,
        legalReviewMigrationID,
        automaticModelRoutingMigrationID,
        heavyCodexRouteMigrationID,
        pmRoleMigrationID,
    ]

    static let `default` = BrokerSettings(
        isEnabled: false,
        port: 43117,
        networkAccess: .loopback,
        apiKeyMode: .nonLoopback,
        policy: .bundledDefault,
        profiles: [],
        // The bundled policy IS the Balanced profile's rule set, so a fresh
        // install starts on a named profile rather than on "Custom".
        activeProfileID: BrokerAgentProfile.balancedID,
        activeProfileRules: BrokerAgentProfile.balanced.rules,
        recheckReminderEnabled: true,
        routingUpdateNotificationsEnabled: true,
        autoApplyPublishedRoutingUpdates: true,
        seenRemotePresetIDs: [],
        lastRoutingUpdateNotifiedFingerprint: nil,
        remoteHosts: [],
        pushGeneration: 0,
        appliedRoutingMigrations: BrokerSettings.knownRoutingMigrations
    )

    init(
        isEnabled: Bool,
        port: Int,
        networkAccess: BrokerNetworkAccess = .loopback,
        apiKeyMode: BrokerAPIKeyMode = .nonLoopback,
        policy: BrokerPolicy,
        profiles: [BrokerAgentProfile] = [],
        activeProfileID: UUID? = BrokerAgentProfile.balancedID,
        activeProfileRules: BrokerRuleSet? = nil,
        recheckReminderEnabled: Bool = true,
        routingUpdateNotificationsEnabled: Bool = true,
        autoApplyPublishedRoutingUpdates: Bool = true,
        suppressedAutomaticRoutingUpdateFingerprint: String? = nil,
        seenRemotePresetIDs: Set<UUID> = [],
        lastRoutingUpdateNotifiedFingerprint: String? = nil,
        remoteHosts: [RemoteHost] = [],
        pushGeneration: UInt64 = 0,
        remotePresets: [BrokerAgentProfile] = [],
        presetManifest: BrokerPresetManifestConfig = .default,
        instructionDispatch: BrokerInstructionDispatchSettings = .default,
        appliedRoutingMigrations: Set<String> = BrokerSettings.knownRoutingMigrations
    ) {
        self.isEnabled = isEnabled
        self.recheckReminderEnabled = recheckReminderEnabled
        self.routingUpdateNotificationsEnabled = routingUpdateNotificationsEnabled
        self.autoApplyPublishedRoutingUpdates = autoApplyPublishedRoutingUpdates
        self.suppressedAutomaticRoutingUpdateFingerprint = suppressedAutomaticRoutingUpdateFingerprint
        self.seenRemotePresetIDs = seenRemotePresetIDs
        self.lastRoutingUpdateNotifiedFingerprint = lastRoutingUpdateNotifiedFingerprint
        self.remoteHosts = remoteHosts
        self.pushGeneration = pushGeneration
        self.appliedRoutingMigrations = appliedRoutingMigrations
        self.port = BrokerSettings.clampedPort(port)
        self.networkAccess = networkAccess
        self.apiKeyMode = apiKeyMode
        self.policy = policy
        self.profiles = profiles
        self.remotePresets = remotePresets
        self.presetManifest = presetManifest
        self.instructionDispatch = instructionDispatch
        self.activeProfileID = activeProfileID
        // Derived rather than defaulted to nil: `activeProfileID` defaults to
        // Balanced, so a caller building settings from parts would otherwise
        // claim a profile is active while leaving its baseline unpinned, which
        // reads as an edit the caller never made. Claiming a profile is active
        // and pinning that profile's rules is the only self-consistent pair.
        self.activeProfileRules = activeProfileRules
            ?? activeProfileID.flatMap { id in
                BrokerAgentProfile.builtIn(id: id) ?? profiles.first { $0.id == id }
            }?.rules
    }

    static var ownedKeyNames: Set<String> { Set(CodingKeys.allCases.map(\.rawValue)) }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case isEnabled = "is_enabled"
        case port
        case networkAccess = "network_access"
        case apiKeyMode = "api_key_mode"
        case policy
        case localQuotaLimits = "local_quota_limits"
        case fableCampaign = "fable_campaign"
        case fableResets = "fable_resets"
        case profiles
        case activeProfileID = "active_profile_id"
        case activeProfileRules = "active_profile_rules"
        case routingRecovery = "routing_recovery"
        case isRoutingRecoveryDismissedInPopover = "routing_recovery_dismissed_in_popover"
        case dismissedRoutingUpdateFingerprint = "dismissed_routing_update_fingerprint"
        case recheckReminderEnabled = "recheck_reminder_enabled"
        case routingUpdateNotificationsEnabled = "routing_update_notifications_enabled"
        case autoApplyPublishedRoutingUpdates = "auto_apply_published_routing_updates"
        case suppressedAutomaticRoutingUpdateFingerprint = "suppressed_automatic_routing_update_fingerprint"
        case seenRemotePresetIDs = "seen_remote_preset_ids"
        case lastRoutingUpdateNotifiedFingerprint = "last_routing_update_notified_fingerprint"
        case remoteHosts = "remote_hosts"
        case pushGeneration = "push_generation"
        case remotePresets = "remote_presets"
        case presetManifest = "preset_manifest"
        case instructionDispatch = "instruction_dispatch"
        case appliedRoutingMigrations = "applied_routing_migrations"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = BrokerSettings.default
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? defaults.isEnabled
        let decodedPort = try container.decodeIfPresent(Int.self, forKey: .port) ?? defaults.port
        port = BrokerSettings.clampedPort(decodedPort)
        // Decoded as a raw `String` rather than as the enum, so a value this
        // build doesn't know (a settings file written by a newer Pinemeter,
        // or one edited by hand) falls back to the default instead of
        // throwing and discarding every other broker setting with it.
        networkAccess = (try container.decodeIfPresent(String.self, forKey: .networkAccess))
            .flatMap(BrokerNetworkAccess.init(rawValue:)) ?? defaults.networkAccess
        apiKeyMode = (try container.decodeIfPresent(String.self, forKey: .apiKeyMode))
            .flatMap(BrokerAPIKeyMode.init(rawValue:)) ?? defaults.apiKeyMode
        let decodedResets = try? container.decodeIfPresent([String: FableResetDecodedEntry].self, forKey: .fableResets)
        fableResets = decodedResets?.compactMapValues(\.value) ?? [:]
        fableResetLoadWarning = (decodedResets?.values.contains { $0.value == nil } ?? false)
            || (container.contains(.fableResets) && decodedResets == nil)
        fableCampaign = try? container.decodeIfPresent(FableCampaign.self, forKey: .fableCampaign)
        policy = try container.decodeIfPresent(BrokerPolicy.self, forKey: .policy) ?? defaults.policy
        localQuotaLimits = try container.decodeIfPresent(
            [String: [String: Double]].self, forKey: .localQuotaLimits
        ) ?? [:]
        profiles = try container.decodeIfPresent([BrokerAgentProfile].self, forKey: .profiles) ?? []
        remotePresets = try container.decodeIfPresent(
            [BrokerAgentProfile].self, forKey: .remotePresets
        ) ?? []
        presetManifest = try container.decodeIfPresent(
            BrokerPresetManifestConfig.self, forKey: .presetManifest
        ) ?? .default
        instructionDispatch = try container.decodeIfPresent(
            BrokerInstructionDispatchSettings.self,
            forKey: .instructionDispatch
        ) ?? .default
        recheckReminderEnabled = try container.decodeIfPresent(
            Bool.self, forKey: .recheckReminderEnabled
        ) ?? true
        routingUpdateNotificationsEnabled = try container.decodeIfPresent(
            Bool.self, forKey: .routingUpdateNotificationsEnabled
        ) ?? true
        autoApplyPublishedRoutingUpdates = try container.decodeIfPresent(
            Bool.self, forKey: .autoApplyPublishedRoutingUpdates
        ) ?? true
        suppressedAutomaticRoutingUpdateFingerprint = try container.decodeIfPresent(
            String.self, forKey: .suppressedAutomaticRoutingUpdateFingerprint
        )
        // Absent means a save written before routing-update notifications
        // existed. The presets already on disk were seen long ago, so seed
        // from them; an empty set would announce every cached preset as new
        // on the first refresh after the upgrade.
        if let decodedSeen = try container.decodeIfPresent(
            Set<UUID>.self, forKey: .seenRemotePresetIDs
        ) {
            seenRemotePresetIDs = decodedSeen
        } else {
            seenRemotePresetIDs = Set(remotePresets.map(\.id))
        }
        lastRoutingUpdateNotifiedFingerprint = try container.decodeIfPresent(
            String.self, forKey: .lastRoutingUpdateNotifiedFingerprint
        )
        remoteHosts = try container.decodeIfPresent([RemoteHost].self, forKey: .remoteHosts) ?? []
        pushGeneration = try container.decodeIfPresent(UInt64.self, forKey: .pushGeneration) ?? 0
        // Absent means a save written before routing migrations existed, so
        // nothing has run yet. Empty is the correct answer there, not
        // `knownRoutingMigrations` — that default belongs to a fresh install,
        // whose policy already ships every migration's result.
        appliedRoutingMigrations = try container.decodeIfPresent(
            Set<String>.self, forKey: .appliedRoutingMigrations
        ) ?? []
        if container.contains(.activeProfileID) {
            activeProfileID = try container.decodeIfPresent(UUID.self, forKey: .activeProfileID)
        } else {
            // A save written before profiles existed carries rules the user may
            // have edited by hand. Associate it with a shipped profile only
            // when the rules match one exactly — otherwise the bar would show
            // an Edited badge on rules that were never loaded from a profile,
            // and Revert would silently overwrite them.
            let storedRules = policy.ruleSet.modelRouted
            activeProfileID = BrokerAgentProfile.builtIns.first { $0.rules == storedRules }?.id
        }
        activeProfileRules = try container.decodeIfPresent(
            BrokerRuleSet.self, forKey: .activeProfileRules
        )
        routingRecovery = try container.decodeIfPresent(BrokerRoutingRecovery.self, forKey: .routingRecovery)
        isRoutingRecoveryDismissedInPopover = try container.decodeIfPresent(
            Bool.self, forKey: .isRoutingRecoveryDismissedInPopover
        ) ?? false
        dismissedRoutingUpdateFingerprint = try container.decodeIfPresent(
            String.self, forKey: .dismissedRoutingUpdateFingerprint
        )
        // Attach a pin now for any save written before pinning existed.
        //
        // Without this the fallback in `pinnedProfileRules` is not a
        // one-decode bridge but a permanent state: `encodeIfPresent` re-omits
        // the key on every save, so a user who never touches the profile bar
        // stays unpinned forever. The first app update that changes a
        // built-in's rules would then show them an "Edited" badge for an edit
        // they never made, with no "Updated" chip (that needs a pin) and a
        // Revert that swaps their routing to the newly shipped rules — the
        // exact failure the pin exists to prevent, re-armed for precisely the
        // migrated users who never opted into any of this.
        if activeProfileRules == nil {
            // Compiled built-ins only, deliberately not `activeProfile`: that
            // resolves a built-in through the manifest, so a save with remote
            // presets and no pin would pin manifest-supplied rules with no
            // click behind them. No such save can exist today (pinning shipped
            // before remote presets did), and this keeps it that way by
            // construction rather than by chronology.
            activeProfileRules = activeProfileID.flatMap { id in
                BrokerAgentProfile.builtIn(id: id) ?? profiles.first { $0.id == id }
            }?.rules
        }
        // Last, so a migration sees the fully-resolved policy and pin rather
        // than a half-decoded one.
        applyPendingRoutingMigrations()
    }

    /// Applies any routing migration this build knows about that has not run
    /// on these settings yet, then records it so it never runs again.
    private mutating func applyPendingRoutingMigrations() {
        defer { appliedRoutingMigrations.formUnion(BrokerSettings.knownRoutingMigrations) }

        // Models a migration below may put into a chain that did not name
        // them before. Recorded generously; `backfillDefinitions(for:)` scopes
        // each store to the models its own chains actually name. A save old enough to still need a migration also predates
        // the newer models that migration injects, so its `agent_model_aliases`
        // and `models` maps can be missing entries the injected chain depends
        // on. `BrokerEngine` grants the native route only to a model with an
        // alias, so without this the injected candidate would route nowhere on
        // the native lane. Backfilled once, at the end, from the shipped
        // defaults — see `backfillDefinitions(for:)`.
        var injectedModels: Set<String> = []

        // Rewrites the `review` chain, but never creates one. The policy
        // editor can delete a role outright, so an absent `review` is a choice
        // someone made; re-adding it here would resurrect routing they removed,
        // which is a different change than the one this migration is for.
        if !appliedRoutingMigrations.contains(BrokerSettings.reviewOpusMigrationID),
           policy.roles["review"] != nil,
           let shippedReviewChain = BrokerPolicy.bundledDefault.roles["review"] {
            injectedModels.formUnion(shippedReviewChain.map(\.model))
            policy.roles["review"] = shippedReviewChain
            // Move the pin with the policy. The pin records what the active
            // profile looked like when it was applied, so leaving it behind
            // would make the profile bar show an "Edited" badge — and offer a
            // Revert — for a change the user never made.
            activeProfileRules?.roles["review"] = shippedReviewChain
        }

        if !appliedRoutingMigrations.contains(BrokerSettings.codexSelfRouteMigrationID),
           var codexCaller = policy.callers["codex"],
           !codexCaller.routes.contains(.codex) {
            codexCaller.routes.insert(.codex, at: 0)
            policy.callers["codex"] = codexCaller
            if var pinnedCaller = activeProfileRules?.callers["codex"],
               !pinnedCaller.routes.contains(.codex) {
                pinnedCaller.routes.insert(.codex, at: 0)
                activeProfileRules?.callers["codex"] = pinnedCaller
            }
        }

        if !appliedRoutingMigrations.contains(BrokerSettings.standardCodexRouteMigrationID),
           let codexRoutes = policy.callers["codex"]?.routes,
           var standardChain = policy.roles["standard"],
           !standardChain.contains(where: { codexRoutes.contains($0.route) }) {
            // Appends the current Sol tier, so on a bundled seed it collapses
            // into the chain's own gpt-6.2-sol entry instead of adding a row.
            let codexCandidates = [
                BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .medium),
            ]
            injectedModels.formUnion(codexCandidates.map(\.model))
            standardChain.append(contentsOf: codexCandidates)
            policy.roles["standard"] = BrokerPolicy.automaticModelChoices(in: standardChain)
            if var pinnedChain = activeProfileRules?.roles["standard"],
               !pinnedChain.contains(where: { codexRoutes.contains($0.route) }) {
                pinnedChain.append(contentsOf: codexCandidates)
                activeProfileRules?.roles["standard"] = BrokerPolicy.automaticModelChoices(in: pinnedChain)
            }
        }

        for (migration, roles) in [
            (BrokerSettings.newRolesMigrationID, ["explore", "verification"]),
            (BrokerSettings.legalReviewMigrationID, ["legal-review"]),
        ] where !appliedRoutingMigrations.contains(migration) {
            for role in roles {
                guard let shippedChain = BrokerPolicy.bundledDefault.roles[role] else { continue }
                injectedModels.formUnion(shippedChain.map(\.model))
                if policy.roles[role] == nil {
                    policy.roles[role] = migration == BrokerSettings.legalReviewMigrationID
                        ? policy.ruleSet.allowedMigrationCandidates(shippedChain) : shippedChain
                }
                if var pinned = activeProfileRules, pinned.roles[role] == nil {
                    pinned.roles[role] = migration == BrokerSettings.legalReviewMigrationID
                        ? pinned.allowedMigrationCandidates(shippedChain) : shippedChain
                    activeProfileRules = pinned
                }
                // User-authored profiles are applied wholesale, so a saved
                // profile that predates these roles would delete them from the
                // live policy on its next pick. Seed them there too.
                for index in profiles.indices where profiles[index].rules.roles[role] == nil {
                    profiles[index].rules.roles[role] = migration == BrokerSettings.legalReviewMigrationID
                        ? profiles[index].rules.allowedMigrationCandidates(shippedChain) : shippedChain
                }
            }
        }

        if !appliedRoutingMigrations.contains(BrokerSettings.automaticModelRoutingMigrationID) {
            policy.roles = Dictionary(uniqueKeysWithValues: policy.roles.map {
                ($0.key, BrokerPolicy.automaticModelChoices(for: $0.key, in: $0.value))
            })
            if var pinned = activeProfileRules {
                pinned.roles = Dictionary(uniqueKeysWithValues: pinned.roles.map {
                    ($0.key, BrokerPolicy.automaticModelChoices(for: $0.key, in: $0.value))
                })
                activeProfileRules = pinned
            }
        }

        if !appliedRoutingMigrations.contains(BrokerSettings.heavyCodexRouteMigrationID),
           let codexRoutes = policy.callers["codex"]?.routes,
           var heavyChain = policy.roles["heavy"],
           !heavyChain.contains(where: { codexRoutes.contains($0.route) }) {
            let codexCandidates = [
                BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .high),
            ]
            injectedModels.formUnion(codexCandidates.map(\.model))
            heavyChain.append(contentsOf: codexCandidates)
            policy.roles["heavy"] = BrokerPolicy.automaticModelChoices(in: heavyChain)
            if var pinnedChain = activeProfileRules?.roles["heavy"],
               !pinnedChain.contains(where: { codexRoutes.contains($0.route) }) {
                pinnedChain.append(contentsOf: codexCandidates)
                activeProfileRules?.roles["heavy"] = BrokerPolicy.automaticModelChoices(in: pinnedChain)
            }
        }

        // pm-role runs after automatic-model-routing on purpose: its chain is
        // an explicit `t3:<instance>/<model>` row and must never be collapsed
        // to an `auto` row. It is unfiltered, so no exclusion preset can narrow
        // it to another model, and additive only: a chain the operator already
        // has (customised or not) is never touched, and a role deleted after
        // this id is recorded is not resurrected. It records no injected
        // model, so the alias and model maps are left exactly as they were.
        if !appliedRoutingMigrations.contains(BrokerSettings.pmRoleMigrationID),
           let shippedPMChain = BrokerPolicy.bundledDefault.roles["pm"] {
            if policy.roles["pm"] == nil {
                policy.roles["pm"] = shippedPMChain
            }
            if var pinned = activeProfileRules, pinned.roles["pm"] == nil {
                pinned.roles["pm"] = shippedPMChain
                activeProfileRules = pinned
            }
            for index in profiles.indices where profiles[index].rules.roles["pm"] == nil {
                profiles[index].rules.roles["pm"] = shippedPMChain
            }
        }

        backfillDefinitions(for: injectedModels)
    }

    /// Moves every stored `pm` chain that is exactly the row `pm-role` shipped
    /// on Opus 5.5 to Opus 5.6. A chain with another lane, instance or effort is
    /// the operator's own and stays.
    ///
    /// `pm` has no fallback, so a move waits until a current T3 status snapshot
    /// lists Opus 5.6 on that instance, and the model is neither switched off
    /// there nor denied to a caller; until then nothing is recorded and the next discovery scan asks again.
    /// The move is recorded once the rows move, or once no stored chain is the
    /// shipped one, so a row set back to Opus 5.5 later stays there.
    ///
    /// The Go daemon has no counterpart: it never writes its policy, so it could
    /// not record the move, and it receives this Mac's rows by push.
    ///
    /// Returns whether any row moved.
    @discardableResult
    mutating func moveShippedPMRowToOpus56(discovered: [DiscoveredT3Instance], now: Date) -> Bool {
        guard !appliedRoutingMigrations.contains(Self.pmOpus56MoveID) else { return false }
        let instance = "claudeAgent"
        let old = BrokerCandidate(route: .t3, instance: instance, model: "claude-opus-5-5", effort: .high)
        let new = BrokerCandidate(route: .t3, instance: instance, model: "claude-opus-5-6", effort: .high)
        func moved(_ rules: BrokerRuleSet) -> BrokerRuleSet {
            guard rules.roles["pm"] == [old] else { return rules }
            var rules = rules
            rules.roles["pm"] = [new]
            return rules
        }

        var next = self
        if policy.roles["pm"] == [old] {
            next.policy.roles["pm"] = [new]
            // A lane the operator keyed on the old row keeps gating the new one.
            if policy.usageLanes[new.id] == nil, let lane = policy.usageLanes[old.id] {
                next.policy.usageLanes[new.id] = lane
            }
        }
        next.activeProfileRules = activeProfileRules.map(moved)
        for index in next.profiles.indices {
            next.profiles[index].rules = moved(next.profiles[index].rules)
        }
        // The undo point moves too: Undo is offered only while its applied
        // rules equal the pin, and it must not bring the old row back.
        if let recovery = routingRecovery {
            next.routingRecovery?.previousRules = moved(recovery.previousRules)
            next.routingRecovery?.previousBaseline = moved(recovery.previousBaseline)
            next.routingRecovery?.appliedRules = moved(recovery.appliedRules)
        }

        let movesARow = next != self
        if movesARow {
            let listsNewModel = discovered.contains { found in
                guard found.instanceId == instance, found.installed,
                      found.modelSlugs.contains(new.model),
                      let checkedAt = found.checkedAt else { return false }
                let age = now.timeIntervalSince(checkedAt)
                return age <= T3Provider.maxAge && age >= -T3Provider.futureSkew
            }
            let denied = policy.callers.values.contains { $0.denyCandidates.contains { $0.id == new.id } }
            guard listsNewModel, !denied, !policy.isT3ModelDisabled(new.model, on: instance) else { return false }
            self = next
        }
        appliedRoutingMigrations.insert(Self.pmOpus56MoveID)
        return movesARow
    }

    /// Adds the shipped alias and model spec for a model a migration just put
    /// into a chain, wherever that map does not define it yet.
    ///
    /// Only additive, and only for models the shipped defaults define: an
    /// entry the user already has is never overwritten, so a deliberately
    /// retuned effort range or quota lane survives. A model the shipped
    /// defaults do not know is left alone rather than invented.
    ///
    /// Scoped per store: a model is backfilled into a store only when that
    /// store's chains name it after the migrations ran. A migration can record
    /// a model it did not end up injecting everywhere (a role the store
    /// already had, or a `legal-review` candidate `allowedMigrationCandidates`
    /// filtered out), and a store whose chains never name the model must not
    /// gain a catalog entry for it.
    ///
    /// This runs against the policy, the pin, and every saved profile, because
    /// each is applied wholesale and any one of them can be the map a later
    /// pick reads. `remotePresets` is deliberately left alone: no migration
    /// injects into it, and the next manifest refresh replaces it wholesale.
    private mutating func backfillDefinitions(for models: Set<String>) {
        guard !models.isEmpty else { return }
        let shipped = BrokerPolicy.bundledDefault

        // Returns the filled maps rather than taking two `inout` parameters:
        // the alias map and the spec map are stored properties of the same
        // value, so passing both at once would be overlapping exclusive
        // access to their parent.
        func backfilled(
            _ roles: [String: [BrokerCandidate]],
            _ aliases: [String: String], _ specs: [String: BrokerModelSpec]
        ) -> ([String: String], [String: BrokerModelSpec]) {
            var aliases = aliases
            var specs = specs
            let referenced = Set(roles.values.flatMap { $0 }.map(\.model))
            for model in models.intersection(referenced) {
                if aliases[model] == nil, let alias = shipped.agentModelAliases[model] {
                    aliases[model] = alias
                }
                if specs[model] == nil, let spec = shipped.models[model] {
                    specs[model] = spec
                }
            }
            return (aliases, specs)
        }

        (policy.agentModelAliases, policy.models) = backfilled(
            policy.roles, policy.agentModelAliases, policy.models
        )
        if var pinned = activeProfileRules {
            (pinned.agentModelAliases, pinned.models) = backfilled(
                pinned.roles, pinned.agentModelAliases, pinned.models
            )
            activeProfileRules = pinned
        }
        for index in profiles.indices {
            var rules = profiles[index].rules
            (rules.agentModelAliases, rules.models) = backfilled(
                rules.roles, rules.agentModelAliases, rules.models
            )
            profiles[index].rules = rules
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(port, forKey: .port)
        try container.encode(networkAccess, forKey: .networkAccess)
        try container.encode(apiKeyMode, forKey: .apiKeyMode)
        try container.encode(fableResets, forKey: .fableResets)
        try container.encodeIfPresent(fableCampaign, forKey: .fableCampaign)
        try container.encode(policy, forKey: .policy)
        if !localQuotaLimits.isEmpty {
            try container.encode(localQuotaLimits, forKey: .localQuotaLimits)
        }
        try container.encode(profiles, forKey: .profiles)
        try container.encode(remotePresets, forKey: .remotePresets)
        try container.encode(presetManifest, forKey: .presetManifest)
        try container.encode(instructionDispatch, forKey: .instructionDispatch)
        try container.encode(recheckReminderEnabled, forKey: .recheckReminderEnabled)
        try container.encode(routingUpdateNotificationsEnabled, forKey: .routingUpdateNotificationsEnabled)
        try container.encode(autoApplyPublishedRoutingUpdates, forKey: .autoApplyPublishedRoutingUpdates)
        try container.encodeIfPresent(
            suppressedAutomaticRoutingUpdateFingerprint,
            forKey: .suppressedAutomaticRoutingUpdateFingerprint
        )
        try container.encode(seenRemotePresetIDs, forKey: .seenRemotePresetIDs)
        try container.encodeIfPresent(
            lastRoutingUpdateNotifiedFingerprint,
            forKey: .lastRoutingUpdateNotifiedFingerprint
        )
        try container.encode(remoteHosts, forKey: .remoteHosts)
        try container.encode(pushGeneration, forKey: .pushGeneration)
        try container.encode(appliedRoutingMigrations.sorted(), forKey: .appliedRoutingMigrations)
        // Written even when nil, as an explicit null. The decoder
        // distinguishes "key absent" (a pre-profiles save, which may deserve
        // migration) from "key present and null" (the user severed the
        // association on purpose); `encodeIfPresent` collapses both and the
        // migration would silently restore a profile they had just left.
        if let activeProfileID {
            try container.encode(activeProfileID, forKey: .activeProfileID)
        } else {
            try container.encodeNil(forKey: .activeProfileID)
        }
        // Absent means "saved before pinning existed", which
        // `BrokerSettings.pinnedProfileRules` handles by falling back to the
        // profile's current rules. There is no third state to preserve here,
        // so this one stays `encodeIfPresent`.
        try container.encodeIfPresent(activeProfileRules, forKey: .activeProfileRules)
        try container.encodeIfPresent(routingRecovery, forKey: .routingRecovery)
        try container.encode(isRoutingRecoveryDismissedInPopover, forKey: .isRoutingRecoveryDismissedInPopover)
        try container.encodeIfPresent(dismissedRoutingUpdateFingerprint, forKey: .dismissedRoutingUpdateFingerprint)
    }
}
