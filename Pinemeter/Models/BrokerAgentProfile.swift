//
//  BrokerAgentProfile.swift
//  Pinemeter
//
//  Saveable/loadable agent rule profiles: a named snapshot of the *rules* a
//  BrokerPolicy applies, without any of the machine-local state that policy
//  also happens to carry.
//
//  The split is the whole point. `BrokerPolicy` mixes two kinds of data:
//  portable rules (which candidate serves which role, thresholds, caller
//  filters) and machine state (which T3 instances this Mac has, which
//  Pinemeter account each is bound to, which detected rows the user deleted).
//  Swapping a profile must never destroy the second kind — a profile you
//  exported on one Mac and imported on another has no business deleting the
//  instances it finds there.
//
//  Every type here follows the AppSettings decode-safety convention: explicit
//  snake_case `CodingKeys`, a `static let default`, a custom `init(from:)`
//  that falls back per key, and a full `encode(to:)`.
//

import Foundation

// MARK: - Rule set

/// The portable subset of a ``BrokerPolicy``: everything a profile carries.
///
/// Deliberately excluded, and why:
/// - `t3Instances` — this Mac's detected/registered provider instances.
/// - `t3.ignoredInstances` — this Mac's "don't resurrect that row" list.
/// - `usageLanes` — carries `ClaudeAccount.id` values, which are per-install.
struct BrokerRuleSet: Codable, Equatable, Sendable {
    /// Ordered candidate chain per role. Order is rank order.
    var roles: [String: [BrokerCandidate]]
    var scoring: BrokerScoring
    /// Adjacent models a preset declares equal in quality for each role.
    var equalQuality: [String: [[String]]]
    /// Utilization ceilings for the quota gates.
    var thresholds: BrokerThresholds
    /// Structural per-caller filters.
    var callers: [String: BrokerCallerPolicy]
    /// Per-role forced-degraded toggle. An unlisted role allows it.
    var allowForcedDegraded: [String: Bool]
    /// Native model name → agent alias used in `/agent` invocations.
    var agentModelAliases: [String: String]
    /// Portable quota and effort capabilities keyed by model slug.
    var models: [String: BrokerModelSpec]
    /// Model slug → T3 instance id.
    var instanceByModel: [String: String]
    /// T3 instance id used when neither the request nor `instanceByModel` names one.
    var defaultInstance: String

    static let `default` = BrokerRuleSet(policy: .bundledDefault)

    init(
        roles: [String: [BrokerCandidate]],
        thresholds: BrokerThresholds = .default,
        callers: [String: BrokerCallerPolicy] = [:],
        allowForcedDegraded: [String: Bool] = [:],
        agentModelAliases: [String: String] = [:],
        models: [String: BrokerModelSpec] = BrokerPolicy.default.models,
        instanceByModel: [String: String] = [:],
        defaultInstance: String = BrokerT3Config.default.defaultInstance,
        equalQuality: [String: [[String]]] = [:],
        scoring: BrokerScoring = .empty
    ) {
        self.roles = roles
        self.thresholds = thresholds
        self.callers = callers
        self.allowForcedDegraded = allowForcedDegraded
        self.agentModelAliases = agentModelAliases
        self.models = models
        self.instanceByModel = instanceByModel
        self.defaultInstance = defaultInstance
        self.equalQuality = equalQuality
        self.scoring = scoring
    }

    /// Extracts the portable rules out of a live policy.
    init(policy: BrokerPolicy) {
        self.init(
            roles: policy.roles,
            thresholds: policy.thresholds,
            callers: policy.callers,
            allowForcedDegraded: policy.allowForcedDegraded,
            agentModelAliases: policy.agentModelAliases,
            models: policy.models,
            instanceByModel: policy.t3.instanceByModel,
            defaultInstance: policy.t3.defaultInstance,
            equalQuality: policy.equalQuality,
            scoring: policy.scoring
        )
    }

    /// Every T3 instance an explicit T3 candidate resolves to. Automatic model
    /// choices do not use legacy model/default instance mappings.
    var referencedInstanceIDs: [String] {
        var ids = Set<String>()
        for chain in roles.values {
            for candidate in chain where candidate.route == .t3 {
                if let instance = candidate.instance {
                    ids.insert(instance)
                } else {
                    ids.insert(instanceByModel[candidate.model] ?? defaultInstance)
                }
            }
        }
        // `t3:*` names no instance — it asks for whichever one has headroom —
        // so it can never be an instance this Mac is missing.
        ids.remove(BrokerCandidate.anyInstance)
        return ids.sorted()
    }

    private enum CodingKeys: String, CodingKey {
        case roles
        case equalQuality = "equal_quality"
        case scoring
        case thresholds
        case callers
        case allowForcedDegraded = "allow_forced_degraded"
        case agentModelAliases = "agent_model_aliases"
        case models
        case instanceByModel = "instance_by_model"
        case defaultInstance = "default_instance"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = BrokerRuleSet.default
        scoring = ((try? container.decodeIfPresent(BrokerScoring.self, forKey: .scoring)) ?? .empty).normalized()
        equalQuality = BrokerPolicy.normalizedEqualQuality(
            (try? container.decodeIfPresent([String: [[String]]].self, forKey: .equalQuality)) ?? [:]
        )
        roles = try container.decodeIfPresent([String: [BrokerCandidate]].self, forKey: .roles)
            ?? defaults.roles
        thresholds = try container.decodeIfPresent(BrokerThresholds.self, forKey: .thresholds)
            ?? defaults.thresholds
        callers = try container.decodeIfPresent([String: BrokerCallerPolicy].self, forKey: .callers)
            ?? defaults.callers
        allowForcedDegraded = try container.decodeIfPresent(
            [String: Bool].self, forKey: .allowForcedDegraded
        ) ?? defaults.allowForcedDegraded
        agentModelAliases = try container.decodeIfPresent(
            [String: String].self, forKey: .agentModelAliases
        ) ?? defaults.agentModelAliases
        models = try container.decodeIfPresent([String: BrokerModelSpec].self, forKey: .models)
            ?? defaults.models
        guard BrokerModelSpec.hasValidKeys(models) else {
            throw DecodingError.dataCorruptedError(
                forKey: .models, in: container, debugDescription: "Invalid portable model catalog"
            )
        }
        instanceByModel = try container.decodeIfPresent(
            [String: String].self, forKey: .instanceByModel
        ) ?? defaults.instanceByModel
        defaultInstance = try container.decodeIfPresent(String.self, forKey: .defaultInstance)
            ?? defaults.defaultInstance
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(roles, forKey: .roles)
        if !scoring.isEmpty { try container.encode(scoring, forKey: .scoring) }
        if !equalQuality.isEmpty { try container.encode(equalQuality, forKey: .equalQuality) }
        try container.encode(thresholds, forKey: .thresholds)
        try container.encode(callers, forKey: .callers)
        try container.encode(allowForcedDegraded, forKey: .allowForcedDegraded)
        try container.encode(agentModelAliases, forKey: .agentModelAliases)
        try container.encode(models, forKey: .models)
        try container.encode(instanceByModel, forKey: .instanceByModel)
        try container.encode(defaultInstance, forKey: .defaultInstance)
    }
}

extension BrokerPolicy {
    /// This policy's portable rules.
    var ruleSet: BrokerRuleSet { BrokerRuleSet(policy: self) }

    /// Overwrites the rule half of this policy, leaving every machine-local
    /// field (`t3Instances`, `t3.ignoredInstances`, `usageLanes`) untouched.
    mutating func apply(_ rules: BrokerRuleSet) {
        assignExactRules(rules.modelRouted)
    }

    /// Restoration must preserve explicit routes, order, and captured edits.
    mutating func assignExactRules(_ rules: BrokerRuleSet) {
        roles = rules.roles
        equalQuality = rules.equalQuality
        scoring = rules.scoring
        thresholds = rules.thresholds
        callers = rules.callers
        allowForcedDegraded = rules.allowForcedDegraded
        agentModelAliases = rules.agentModelAliases
        models = rules.models
        t3.instanceByModel = rules.instanceByModel
        t3.defaultInstance = rules.defaultInstance
    }
}

// MARK: - Routing comparison

struct BrokerRoutingRoleChange: Equatable, Sendable {
    let role: String
    let previous: [BrokerCandidate]
    let proposed: [BrokerCandidate]
    let proposedUsesDefaultRules: Bool
}

struct BrokerRoutingThresholdChange: Equatable, Sendable {
    enum Field: CaseIterable, Equatable, Sendable {
        case sessionPct
        case weeklyPct
        case sonnetWeeklyPct
        case fableWeeklyPct
        case chatgptWeeklyPct
        case chatgptCreditReservePct
        case stalenessSeconds
        case preferExpiringQuota
        case useModelHealth

        var label: String {
            switch self {
            case .sessionPct: return "Session"
            case .weeklyPct: return "Weekly"
            case .sonnetWeeklyPct: return "Sonnet weekly"
            case .fableWeeklyPct: return "Fable weekly"
            case .chatgptWeeklyPct: return "ChatGPT weekly"
            case .chatgptCreditReservePct: return "ChatGPT credit reserve"
            case .stalenessSeconds: return "Data staleness"
            case .preferExpiringQuota: return "Prefer expiring quota"
            case .useModelHealth: return "Avoid reported quality drops"
            }
        }

        fileprivate func value(in thresholds: BrokerThresholds) -> String {
            switch self {
            case .sessionPct: return Self.percent(thresholds.sessionPct)
            case .weeklyPct: return Self.percent(thresholds.weeklyPct)
            case .sonnetWeeklyPct: return Self.percent(thresholds.sonnetWeeklyPct)
            case .fableWeeklyPct: return Self.percent(thresholds.fableWeeklyPct)
            case .chatgptWeeklyPct: return Self.percent(thresholds.chatgptWeeklyPct)
            case .chatgptCreditReservePct: return Self.percent(thresholds.chatgptCreditReservePct)
            case .stalenessSeconds: return "\(Self.number(thresholds.stalenessSeconds)) seconds"
            case .preferExpiringQuota: return thresholds.preferExpiringQuota ? "On" : "Off"
            case .useModelHealth: return thresholds.useModelHealth ? "On" : "Off"
            }
        }

        private static func percent(_ value: Double) -> String { "\(number(value))%" }

        private static func number(_ value: Double) -> String {
            value.rounded() == value ? String(Int(value)) : String(value)
        }
    }

    let field: Field
    let previousValue: String
    let proposedValue: String
}

enum BrokerRoutingChange: Equatable, Sendable {
    case role(BrokerRoutingRoleChange)
    case thresholds([BrokerRoutingThresholdChange])
    case modelCapabilities
    case callerPolicy
    case connections
    case qualityGroups
    case qualityTables

    fileprivate var ordinaryDescription: String {
        switch self {
        case .role(let change):
            return "\(change.role.capitalized)\nLast applied: \(Self.describe(change.previous))\nNew: \(Self.describe(change.proposed))"
        case .thresholds:
            return "Quota limits updated."
        case .modelCapabilities:
            return "Model availability, quota tracking, or reasoning options updated."
        case .callerPolicy:
            return "Agent access or fallback permissions updated."
        case .connections:
            return "Model connection preferences updated."
        case .qualityGroups:
            return "Equal-quality model groups updated."
        case .qualityTables:
            return "Quality tables updated."
        }
    }

    static func describe(_ chain: [BrokerCandidate], includesRoute: Bool = true) -> String {
        guard !chain.isEmpty else { return "No models" }
        return chain.map { candidate in
            (includesRoute ? candidate.id : candidate.model)
                + (candidate.effort.map { " (\($0.rawValue))" } ?? "")
        }.joined(separator: ", ")
    }
}

// MARK: - Profile

/// A named, saveable set of agent routing rules.
struct BrokerAgentProfile: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    var name: String
    /// One line describing what the profile optimizes for. Shown under the
    /// name in the profile menu.
    var detail: String
    /// SF Symbol shown beside the name.
    var symbolName: String
    /// Built-in profiles ship with the app: they can be applied and duplicated
    /// but never edited in place, renamed, or deleted.
    var isBuiltIn: Bool
    var rules: BrokerRuleSet

    init(
        id: UUID = UUID(),
        name: String,
        detail: String = "",
        symbolName: String = "slider.horizontal.3",
        isBuiltIn: Bool = false,
        rules: BrokerRuleSet
    ) {
        self.id = id
        self.name = name
        self.detail = detail
        self.symbolName = symbolName
        self.isBuiltIn = isBuiltIn
        self.rules = rules.modelRouted
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case detail
        case symbolName = "symbol_name"
        case isBuiltIn = "is_built_in"
        case rules
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "Untitled Profile"
        detail = try container.decodeIfPresent(String.self, forKey: .detail) ?? ""
        symbolName = try container.decodeIfPresent(String.self, forKey: .symbolName)
            ?? "slider.horizontal.3"
        // An imported file claiming built-in status must not become
        // uneditable-but-user-owned: built-in identity comes from the shipped
        // list, never from decoded data.
        isBuiltIn = false
        rules = (try container.decodeIfPresent(BrokerRuleSet.self, forKey: .rules) ?? .default).modelRouted
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(detail, forKey: .detail)
        try container.encode(symbolName, forKey: .symbolName)
        try container.encode(isBuiltIn, forKey: .isBuiltIn)
        try container.encode(rules, forKey: .rules)
    }
}

/// Why an imported file was refused.
enum BrokerProfileImportError: LocalizedError {
    case notAProfile

    var errorDescription: String? {
        switch self {
        case .notAProfile:
            return "That file is not a Pinemeter rule profile."
        }
    }
}

extension BrokerAgentProfile {
    /// The rule-set keys an exported profile is guaranteed to carry at least
    /// one of. Used only to recognise the file, never to decode it.
    ///
    /// Internal rather than private: `BrokerPresetManifest` reuses it at the
    /// remote-manifest trust boundary, and the two recognition rules must
    /// never drift apart.
    static let ruleSetKeys: Set<String> = [
        "roles", "thresholds", "callers", "allow_forced_degraded",
        "agent_model_aliases", "models", "instance_by_model", "default_instance",
    ]

    /// Whether an untyped JSON object recognisably carries a `BrokerRuleSet`
    /// under its `rules` key — the shared recognition check both import
    /// boundaries (single-profile import, remote manifest presets) run
    /// before trusting an entry enough to decode it.
    static func hasRecognizedRules(_ object: [String: Any]) -> Bool {
        guard let rules = object["rules"] as? [String: Any] else { return false }
        return !ruleSetKeys.isDisjoint(with: rules.keys)
    }

    /// Strict parse for the import boundary.
    ///
    /// `init(from:)` falls back per key, which is correct for settings read
    /// off disk — a partially-unreadable save must still load. At an import
    /// panel that same leniency is a trap: any JSON object at all decodes to
    /// a valid-looking profile carrying the BUNDLED DEFAULT rules, so picking
    /// the wrong file reports success and later replaces the user's routing
    /// with defaults they never chose. Recognise the file first, then decode.
    static func decodeExported(from data: Data) throws -> BrokerAgentProfile {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              hasRecognizedRules(object)
        else {
            throw BrokerProfileImportError.notAProfile
        }
        return try JSONDecoder().decode(BrokerAgentProfile.self, from: data)
    }
}

// MARK: - Built-in profiles

extension BrokerAgentProfile {
    /// Fixed ids so `activeProfileID` survives a relaunch and an app update.
    static let balancedID = UUID(uuidString: "B0A5E000-0000-4000-A000-000000000001")!
    static let conserveID = UUID(uuidString: "B0A5E000-0000-4000-A000-000000000002")!
    static let maxQualityID = UUID(uuidString: "B0A5E000-0000-4000-A000-000000000003")!
    static let offloadID = UUID(uuidString: "B0A5E000-0000-4000-A000-000000000004")!

    /// Role names the shipped policy defines for judgment work — the roles the
    /// broker contract routes to the reasoning tier.
    static let judgmentRoles = ["design", "planning", "research", "review"]

    /// The profiles that ship with the app, in menu order.
    static let builtIns: [BrokerAgentProfile] = [balanced, conserveQuota, maxQuality, offloadExecution]

    static func builtIn(id: UUID) -> BrokerAgentProfile? {
        builtIns.first { $0.id == id }
    }

    static let balanced = BrokerAgentProfile(
        id: balancedID,
        name: "Balanced",
        detail: "Best model for each job; GPT takes over when Claude runs ahead of pace.",
        symbolName: "scalemass",
        isBuiltIn: true,
        rules: .default
    )

    static let conserveQuota: BrokerAgentProfile = {
        var rules = BrokerRuleSet.default
        // Sonnet and Opus lead judgment work, and Fable comes last because it
        // has the highest token price of the Claude models. Sol 6.2 medium
        // leads execution. Sonnet 5.6 medium leads standard work: a cheaper
        // model that fails review and has to be redone costs more than it saves.
        rules.setChain(for: judgmentRoles, [
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .high),
            BrokerCandidate(route: .auto, model: "claude-opus-5-6", effort: .medium),
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .medium),
            BrokerCandidate(route: .auto, model: "claude-fable-5-2"),
        ])
        // Legal review retains Astra even when other roles conserve quota.
        rules.setChain(for: ["explore"], [
            BrokerCandidate(route: .auto, model: "gpt-6-luna", effort: .medium),
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .low),
        ])
        rules.setChain(for: ["verification"], [
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .low),
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .medium),
        ])
        rules.setChain(for: ["execution"], [
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .medium),
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .medium),
            BrokerCandidate(route: .t3, instance: "pi", model: "default"),
        ])
        rules.setChain(for: ["heavy"], [
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .high),
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .high),
            BrokerCandidate(route: .auto, model: "claude-opus-5-6", effort: .medium),
        ])
        rules.setChain(for: ["standard"], [
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .medium),
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .medium),
            BrokerCandidate(route: .auto, model: "gpt-6-luna", effort: .high),
        ])
        rules.thresholds = BrokerThresholds(
            sessionPct: 75,
            weeklyPct: 70,
            sonnetWeeklyPct: 80,
            fableWeeklyPct: 75,
            chatgptWeeklyPct: 85,
            stalenessSeconds: 1200,
            // Sonnet scores level with Sol here, so a price difference alone
            // would move code writing onto Claude.
            preferExpiringQuota: false
        )
        // Degraded fallback stays allowed everywhere: finishing the work on a
        // small model beats refusing to route when every lane is capped.
        rules.allowForcedDegraded = [:]
        rules.equalQuality = [:]
        rules.scoring = BrokerBuiltInScoring.builtInConserveQuota
        return BrokerAgentProfile(
            id: conserveID,
            name: "Conserve Quota",
            detail: "Cheapest lane that can do the job; ceilings gate early.",
            symbolName: "leaf",
            isBuiltIn: true,
            rules: rules
        )
    }()

    static let maxQuality: BrokerAgentProfile = {
        var rules = BrokerRuleSet.default
        // Opus 5.6 high leads: it has the best index of the efforts in use, and
        // xhigh adds one point for about 75% more wait.
        rules.setChain(for: ["design"], [
            BrokerCandidate(route: .auto, model: "claude-opus-5-6", effort: .high),
            BrokerCandidate(route: .auto, model: "claude-fable-5-2"),
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .medium),
            BrokerCandidate(route: .auto, model: "gpt-6.3-astra", effort: .medium),
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .high),
        ])
        rules.setChain(for: ["planning"], [
            BrokerCandidate(route: .auto, model: "claude-opus-5-6", effort: .high),
            BrokerCandidate(route: .auto, model: "gpt-6.3-astra", effort: .high),
            BrokerCandidate(route: .auto, model: "claude-fable-5-2"),
        ])
        rules.setChain(for: ["research"], [
            BrokerCandidate(route: .auto, model: "claude-opus-5-6", effort: .high),
            BrokerCandidate(route: .auto, model: "claude-fable-5-2"),
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .medium),
            BrokerCandidate(route: .auto, model: "gpt-6.3-astra", effort: .medium),
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .high),
        ])
        rules.setChain(for: ["review"], [
            BrokerCandidate(route: .auto, model: "claude-opus-5-6", effort: .high),
            BrokerCandidate(route: .auto, model: "gpt-6.3-astra", effort: .high),
            BrokerCandidate(route: .auto, model: "claude-fable-5-2"),
        ])
        rules.setChain(for: ["explore"], [
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .medium),
            BrokerCandidate(route: .auto, model: "gpt-6-luna", effort: .high),
        ])
        rules.setChain(for: ["verification"], [
            BrokerCandidate(route: .auto, model: "claude-opus-5-6", effort: .high),
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .medium),
            BrokerCandidate(route: .auto, model: "gpt-6.3-astra", effort: .medium),
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .high),
        ])
        rules.setChain(for: ["execution"], [
            BrokerCandidate(route: .auto, model: "claude-opus-5-6", effort: .high),
            BrokerCandidate(route: .auto, model: "gpt-6.3-astra", effort: .high),
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .high),
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .high),
        ])
        rules.setChain(for: ["heavy"], [
            BrokerCandidate(route: .auto, model: "claude-opus-5-6", effort: .high),
            BrokerCandidate(route: .auto, model: "gpt-6.3-astra", effort: .high),
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .high),
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .high),
            BrokerCandidate(route: .auto, model: "claude-fable-5-2"),
        ])
        rules.setChain(for: ["standard"], [
            BrokerCandidate(route: .auto, model: "claude-opus-5-6", effort: .medium),
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .high),
            BrokerCandidate(route: .auto, model: "gpt-6.3-astra", effort: .high),
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .high),
        ])
        // A ceiling gates what the broker DISPATCHES, not what gets spent:
        // threads already running keep consuming, and Codex CLI use outside the
        // broker consumes the same window. So the true usage overshoots the
        // ceiling by whatever is in flight, and a ceiling set at 97 leaves no
        // room to absorb that — on 2026-09-17 the ChatGPT lane stopped taking
        // picks at 97% and still reached 100%.
        //
        // The ChatGPT window is the one lane every other role competes for
        // (`execution` and `standard` reach it through gpt-6.2-sol), so it
        // returns to the shipped default of 90 and keeps a reserve. The Claude
        // ceilings stay high: there are two accounts behind them, so exhausting
        // one is not the same kind of event.
        rules.thresholds = BrokerThresholds(
            sessionPct: 97,
            weeklyPct: 95,
            sonnetWeeklyPct: 97,
            fableWeeklyPct: 97,
            chatgptWeeklyPct: 90,
            stalenessSeconds: 900
        )
        // A degraded pick is not a silent downgrade: the contract makes the
        // calling harness confirm one with the user before dispatching it, so
        // the only thing the hard stop buys is removing that choice. `review`
        // is the highest-volume judgment role and its chain draws on three
        // quota pools in total, so it is the one that actually reaches
        // exhaustion — and a downgrade the user agreed to beats dead-ending
        // the completion gate. The other judgment roles run rarely enough that
        // the hard stop still costs less than a quietly worse plan, so they
        // keep it.
        rules.allowForcedDegraded = Dictionary(
            uniqueKeysWithValues: judgmentRoles.map { ($0, $0 == "review") }
        )
        rules.equalQuality = [:]
        rules.scoring = BrokerBuiltInScoring.builtInMaxQuality
        return BrokerAgentProfile(
            id: maxQualityID,
            name: "Max Quality",
            detail: "Best available model per role; no silent downgrades.",
            symbolName: "sparkles",
            isBuiltIn: true,
            rules: rules
        )
    }()

    static let offloadExecution: BrokerAgentProfile = {
        var rules = BrokerRuleSet.default
        // Codex stays first for writing code. Luna leads explore as the
        // cheapest Codex lane.
        rules.setChain(for: ["execution"], [
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .medium),
            BrokerCandidate(route: .auto, model: "gpt-6.3-astra", effort: .medium),
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .high),
            BrokerCandidate(route: .t3, instance: "pi", model: "default"),
        ])
        rules.setChain(for: ["standard"], [
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .medium),
            BrokerCandidate(route: .auto, model: "gpt-6.3-astra", effort: .medium),
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .medium),
        ])
        rules.setChain(for: ["explore"], [
            BrokerCandidate(route: .auto, model: "gpt-6-luna", effort: .medium),
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .low),
        ])
        rules.setChain(for: ["verification"], [
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .medium),
            BrokerCandidate(route: .auto, model: "gpt-6.3-astra", effort: .medium),
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .high),
        ])
        rules.setChain(for: ["heavy"], [
            BrokerCandidate(route: .auto, model: "gpt-6.2-sol", effort: .high),
            BrokerCandidate(route: .auto, model: "claude-opus-5-6", effort: .medium),
            BrokerCandidate(route: .auto, model: "gpt-6.3-astra", effort: .medium),
            BrokerCandidate(route: .auto, model: "claude-sonnet-5-6", effort: .high),
        ])
        // Claude scores level with Sol here, so a price difference alone would
        // move code writing onto Claude. The chain order decides instead.
        rules.thresholds.preferExpiringQuota = false
        rules.equalQuality = [:]
        rules.scoring = BrokerBuiltInScoring.builtInOffloadExecution
        return BrokerAgentProfile(
            id: offloadID,
            name: "Offload Execution",
            detail: "Keep Claude quota for judgment; write code on GPT.",
            symbolName: "arrow.left.arrow.right",
            isBuiltIn: true,
            rules: rules
        )
    }()
}

extension BrokerRuleSet {
    /// The catalog describes capabilities, not permission: exclusion presets
    /// still carry entries for models they deliberately omit from every role.
    /// Rules that name a model's direct predecessor permit the replacement.
    func allowedMigrationCandidates(_ chain: [BrokerCandidate]) -> [BrokerCandidate] {
        let named = Set(roles.values.flatMap { $0 }.map(\.model))
        return chain.filter { candidate in
            named.contains(candidate.model)
                || !named.isDisjoint(with: Self.legalReviewPredecessors[candidate.model] ?? [])
        }
    }

    /// The models each current `legal-review` candidate replaced in the shipped
    /// chain. Older Fable versions are left out on purpose (#347).
    static let legalReviewPredecessors: [String: [String]] = [
        "claude-opus-5-6": ["claude-opus-5-5"],
        "gpt-6.3-astra": ["gpt-6.2-astra", "gpt-6-astra"],
    ]

    /// These rules without each exact-route role (pm) that `published` leaves
    /// out. The published presets do not carry `pm` until a build that keeps
    /// exact rows is installed; once one does, the role is compared as is.
    func omittingExactRouteRoles(missingFrom published: BrokerRuleSet) -> BrokerRuleSet {
        var copy = self
        for role in BrokerPolicy.exactRouteRoles where published.roles[role] == nil {
            copy.roles.removeValue(forKey: role)
        }
        return copy
    }

    var fillingMissingRoles: BrokerRuleSet {
        var rules = self
        for (role, chain) in BrokerPolicy.bundledDefault.roles where rules.roles[role] == nil {
            rules.roles[role] = chain
        }
        return rules
    }

    var modelRouted: BrokerRuleSet {
        var copy = self
        for (role, chain) in roles {
            copy.setChain(for: [role], chain)
        }
        return copy
    }

    /// Assigns one chain to several roles, clamping every candidate to its
    /// model's effort capability (D-03) so a shipped profile can never seed
    /// the invalid (effort-free model, stored effort) pair.
    mutating func setChain(for roleNames: [String], _ chain: [BrokerCandidate]) {
        for role in roleNames {
            roles[role] = BrokerPolicy.automaticModelChoices(for: role, in: chain)
                .map { $0.clampingEffortToModelSupport(in: models) }
        }
    }
}

// MARK: - Profile management

extension BrokerSettings {
    /// The built-ins in menu order, each carrying the manifest's rules for it
    /// when the manifest publishes an entry under its id.
    ///
    /// Rules only. Name, detail and symbol stay as compiled, so an updated
    /// built-in is still recognisably the profile the user picked and a
    /// manifest cannot rebrand one; and `isBuiltIn` stays true, so the
    /// "can't save into this" rules the bar already applies are unchanged.
    /// This is what lets shipped routing be corrected between app releases:
    /// the profile the user sits on gains updated rules, the existing pin
    /// comparison lights up "Updated", and adopting them stays one explicit
    /// click (``activeProfileHasUpdatedRules``).
    var effectiveBuiltInProfiles: [BrokerAgentProfile] {
        BrokerAgentProfile.builtIns.map { builtIn in
            guard let override = remotePresets.first(where: { $0.id == builtIn.id }) else {
                return builtIn
            }
            var updated = builtIn
            updated.rules = preservingMigratedLegalRole(in: override).rules
            return updated
        }
    }

    /// An older cached manifest cannot undo the role added by migration.
    /// Keep the pin, including custom or empty chains; current manifests that
    /// explicitly publish the role still participate in normal update review.
    ///
    /// `legal-review` is kept for the active profile only. `pm` is kept for
    /// every profile: the published presets do not carry it (an older build
    /// would collapse its exact row), so switching to any manifest-supplied
    /// profile must not delete the role the `pm-role` migration added.
    private func preservingMigratedLegalRole(in profile: BrokerAgentProfile) -> BrokerAgentProfile {
        var result = profile
        if profile.id == activeProfileID,
           result.rules.roles["legal-review"] == nil,
           appliedRoutingMigrations.contains(Self.legalReviewMigrationID),
           let chain = activeProfileRules?.roles["legal-review"] {
            result.rules.roles["legal-review"] = chain
        }
        if result.rules.roles["pm"] == nil,
           appliedRoutingMigrations.contains(Self.pmRoleMigrationID),
           let chain = activeProfileRules?.roles["pm"] ?? policy.roles["pm"] {
            result.rules.roles["pm"] = chain
        }
        return result
    }

    /// A profile with no `pm` row predates the role, or was saved by a Mac that
    /// had already lost it, so loading it as written would delete this Mac's.
    /// The missing rows are written into the profile once, never recomputed, so
    /// a later change to the live rows does not read as a routing update.
    private func lacksPMRow(_ rules: BrokerRuleSet) -> Bool {
        rules.roles["pm"] == nil && appliedRoutingMigrations.contains(Self.pmRoleMigrationID)
    }

    /// `rules` plus this Mac's live rows for the `roles` it lacks, with the
    /// model and alias entries those rows name.
    private func addingLiveRows(_ roles: [String], to rules: BrokerRuleSet) -> BrokerRuleSet {
        var result = rules
        for role in roles where result.roles[role] == nil {
            guard let chain = policy.roles[role] else { continue }
            result.roles[role] = chain
            for model in chain.map(\.model) {
                result.models[model] = result.models[model] ?? policy.models[model]
                result.agentModelAliases[model] =
                    result.agentModelAliases[model] ?? policy.agentModelAliases[model]
            }
        }
        return result
    }

    /// Manifest presets that add a profile of their own, i.e. everything the
    /// "From Manifest" section should list. An entry that updates a built-in
    /// is excluded: it already renders in its built-in slot, and listing it
    /// twice would offer the same id as two different-looking choices.
    var additionalRemotePresets: [BrokerAgentProfile] {
        let builtInIDs = Set(BrokerAgentProfile.builtIns.map(\.id))
        return remotePresets.filter { !builtInIDs.contains($0.id) }
    }

    /// Built-ins (manifest-updated where applicable), then the manifest's own
    /// presets in manifest order, then the user's profiles by name.
    var allProfiles: [BrokerAgentProfile] {
        effectiveBuiltInProfiles
            + additionalRemotePresets
            + profiles.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Roles a revision's review treats as defaulted: the shipped roles the
    /// revision does not store. An exact-route role (pm) is never defaulted,
    /// because a revision either carries it, and is compared as stored, or
    /// leaves it to the live policy.
    static func defaultedRoles(storedRoles: Set<String>) -> Set<String> {
        Set(BrokerPolicy.bundledDefault.roles.keys)
            .subtracting(storedRoles)
            .subtracting(BrokerPolicy.exactRouteRoles)
    }

    /// The profile the live rules were last loaded from, if it still exists.
    ///
    /// Built-ins resolve through ``effectiveBuiltInProfiles``, so an id the
    /// manifest publishes rules for answers with those rules — the whole
    /// mechanism behind an "Updated" chip on a built-in.
    var activeProfile: BrokerAgentProfile? {
        guard let activeProfileID else { return nil }
        return effectiveBuiltInProfiles.first { $0.id == activeProfileID }
            ?? remotePresets.first { $0.id == activeProfileID }.map(preservingMigratedLegalRole)
            ?? profiles.first { $0.id == activeProfileID }
    }

    /// Whether `id` names a profile that came from the remote preset
    /// manifest. The profile bar reads this the same way it reads
    /// `isBuiltIn` — applicable and duplicable, never renamed, saved into, or
    /// deleted — because a manifest refresh can replace `remotePresets`
    /// wholesale at any time and none of those edits would survive it.
    ///
    /// True for a built-in the manifest publishes rules for as well. Both
    /// answers already forbid the same edits, so the overlap costs nothing
    /// and the stricter one is the safe way round.
    func isRemotePreset(id: UUID) -> Bool {
        remotePresets.contains { $0.id == id }
    }

    /// Whether the manifest, not this app version, decides `id`'s rules.
    ///
    /// False for a built-in the manifest republishes unchanged: the manifest
    /// ships every built-in so that any of them CAN be corrected between
    /// releases, and badging all four "Manifest" in the common case where
    /// they match would make the badge mean nothing on the day one of them
    /// actually differs. True for every preset the manifest adds, which has
    /// no shipped rules to agree with.
    func manifestSuppliesRules(id: UUID) -> Bool {
        guard let published = remotePresets.first(where: { $0.id == id }) else { return false }
        guard let builtIn = BrokerAgentProfile.builtIn(id: id) else { return true }
        // The published presets do not carry the exact-route roles (pm) yet, so a role
        // the entry leaves out is not part of the comparison; otherwise every built-in
        // would read as manifest-supplied. An entry that does carry it is compared as is.
        return published.rules != builtIn.rules.omittingExactRouteRoles(missingFrom: published.rules)
    }

    /// The rules as of the last apply or save — the baseline every "has this
    /// changed" question is asked against.
    ///
    /// `nil` whenever no profile is active, which is what makes "these rules
    /// are stored nowhere" answerable. A stored pin is deliberately ignored in
    /// that case: `activeProfileID` naming a profile that no longer exists
    /// (a hand-edited or half-synced settings file) would otherwise leave a
    /// stale pin answering for a bar that reads "Custom", suppressing the
    /// confirmation that stops one click from destroying those rules.
    ///
    /// The fallback to the profile's current rules is defence in depth only.
    /// `BrokerSettings.init(from:)` attaches a pin at decode for saves written
    /// before pinning existed, so in practice an active profile always has one.
    var pinnedProfileRules: BrokerRuleSet? {
        guard let activeProfile else { return nil }
        return activeProfileRules ?? activeProfile.rules
    }

    /// True when the live policy's rules have drifted from the pinned
    /// baseline — the "Edited" state in the profile bar.
    ///
    /// Compared against the pin, never against the profile's current rules:
    /// otherwise shipping a better built-in in an app update would light this
    /// up for every user on that profile, blaming them for an edit they did
    /// not make.
    ///
    /// Deliberately `false` when no profile is active: with nothing to be
    /// edited *relative to*, an "Edited" badge would be meaningless. Use
    /// ``hasUnsavedRuleChanges`` to decide whether replacing the rules
    /// destroys something.
    var hasUnsavedProfileEdits: Bool {
        guard let pinnedProfileRules else { return false }
        return pinnedProfileRules != policy.ruleSet
    }

    /// True when the rules on screen are stored nowhere else, so loading a
    /// profile over them loses them for good.
    ///
    /// The no-active-profile case is the dangerous one and is exactly the
    /// case ``hasUnsavedProfileEdits`` reports `false` for: after deleting
    /// the active profile, or after decoding a hand-edited pre-profiles save,
    /// the rules belong to nothing and there is no revert path. Gating the
    /// confirmation on the badge alone let one click destroy them.
    var hasUnsavedRuleChanges: Bool {
        guard let pinnedProfileRules else { return true }
        return pinnedProfileRules != policy.ruleSet
    }

    /// True when the active profile's stored rules have moved on from what
    /// was loaded — an app update improving a built-in, or the same profile
    /// saved in another window. Surfaced as its own state rather than folded
    /// into "Edited", because the two call for opposite actions: this one is
    /// adopted by re-picking the profile, not by saving or reverting.
    var activeProfileHasUpdatedRules: Bool {
        guard let activeProfile, let activeProfileRules else { return false }
        return activeProfile.rules != activeProfileRules
    }

    /// Compare published rules with the loaded baseline, not unsaved edits.
    /// Model names and efforts come from the manifest, including future models.
    var routingUpdateSemanticChanges: [BrokerRoutingChange] {
        guard activeProfileHasUpdatedRules,
              let old = activeProfileRules, let new = activeProfile?.rules else { return [] }
        return routingChanges(from: old, to: new)
    }

    /// Compatibility text for notifications and non-review consumers.
    /// The review sheet consumes ``routingUpdateSemanticChanges`` directly.
    var routingUpdateChanges: [String] {
        routingUpdateSemanticChanges.map(\.ordinaryDescription)
    }

    func routingChanges(
        from old: BrokerRuleSet,
        to new: BrokerRuleSet,
        defaultedRoles: Set<String> = []
    ) -> [BrokerRoutingChange] {
        var changes = Set(old.roles.keys)
            .union(new.roles.keys)
            .union(defaultedRoles)
            .sorted()
            .compactMap { role -> BrokerRoutingChange? in
                guard old.roles[role] != new.roles[role] || defaultedRoles.contains(role) else {
                    return nil
                }
                return .role(BrokerRoutingRoleChange(
                    role: role,
                    previous: old.roles[role] ?? [],
                    proposed: new.roles[role] ?? [],
                    proposedUsesDefaultRules: defaultedRoles.contains(role)
                ))
            }
        let thresholdChanges = BrokerRoutingThresholdChange.Field.allCases.compactMap { field in
            let previous = field.value(in: old.thresholds)
            let proposed = field.value(in: new.thresholds)
            return previous == proposed ? nil : BrokerRoutingThresholdChange(
                field: field,
                previousValue: previous,
                proposedValue: proposed
            )
        }
        if !thresholdChanges.isEmpty { changes.append(.thresholds(thresholdChanges)) }
        if old.models != new.models { changes.append(.modelCapabilities) }
        if old.callers != new.callers || old.allowForcedDegraded != new.allowForcedDegraded {
            changes.append(.callerPolicy)
        }
        if old.instanceByModel != new.instanceByModel || old.defaultInstance != new.defaultInstance
            || old.agentModelAliases != new.agentModelAliases {
            changes.append(.connections)
        }
        if old.scoring != new.scoring {
            changes.append(.qualityTables)
        } else if old.equalQuality != new.equalQuality {
            changes.append(.qualityGroups)
        }
        return changes
    }

    /// Loads a profile's rules into the live policy. Machine-local policy
    /// state (instances, ignore list, usage lanes) is preserved. Resolves a
    /// remote preset id exactly like a built-in or user profile id — pin
    /// mechanics (`activeProfileRules`) work the same regardless of where the
    /// profile came from, which is what makes an upstream manifest change to
    /// the active preset surface through ``activeProfileHasUpdatedRules``.
    mutating func applyProfile(id: UUID) {
        let published = effectiveBuiltInProfiles.first(where: { $0.id == id })
            ?? remotePresets.first(where: { $0.id == id }).map(preservingMigratedLegalRole)
        guard var profile = published ?? profiles.first(where: { $0.id == id }) else { return }
        let previousRules = policy.ruleSet
        let previousBaseline = activeProfileRules
        let isUpdate = activeProfileID == id && activeProfileHasUpdatedRules
        // A saved profile an earlier build imported may still have no `pm` row.
        // Only that row is added: its missing `legal-review` cannot be told
        // apart from one the user deleted.
        if published == nil, lacksPMRow(profile.rules),
           let index = profiles.firstIndex(where: { $0.id == id }) {
            // Stored as `apply` loads it, so the pin compares equal.
            profile.rules = addingLiveRows(["pm"], to: profile.rules).modelRouted
            profiles[index] = profile
        }
        policy.apply(profile.rules)
        if isUpdate, let previousBaseline {
            routingRecovery = BrokerRoutingRecovery(
                profileID: id, profileName: profile.name,
                previousRules: previousRules, previousBaseline: previousBaseline,
                appliedRules: policy.ruleSet
            )
            // A new recovery point is a new offer, so the popover shows it
            // again even if the previous one was dismissed there.
            isRoutingRecoveryDismissedInPopover = false
        }
        activeProfileID = profile.id
        activeProfileRules = policy.ruleSet
    }

    var canUndoRoutingUpdate: Bool {
        guard let recovery = routingRecovery else { return false }
        return activeProfileID == recovery.profileID && activeProfileRules == recovery.appliedRules
    }

    var shouldShowRoutingRecoveryNotice: Bool {
        canUndoRoutingUpdate && !isRoutingRecoveryDismissedInPopover
    }

    /// Structural validation deliberately ignores current quotas and reachability.
    func revisionRestoreError(id: UUID, rules: BrokerRuleSet) -> String? {
        guard activeProfileID == id, activeProfile != nil else {
            return "The active profile has changed"
        }
        let rules = rules.fillingMissingRoles
        // An exact-route role (pm) has no fallback by design: a lane this Mac
        // cannot serve right now makes that role unavailable, which is a valid
        // outcome. It must not block restoring unrelated rules, so it is left
        // out of the instance and routable checks below.
        var checked = rules
        for role in BrokerPolicy.exactRouteRoles { checked.roles.removeValue(forKey: role) }
        if let unknown = unknownInstanceReferences(in: checked).first {
            return "It refers to an instance this Mac doesn't have (\(unknown))"
        }
        var proposed = policy
        proposed.assignExactRules(rules)
        for role in rules.roles.keys.sorted() where !BrokerPolicy.exactRouteRoles.contains(role) {
            let routes = BrokerEngine.expandingModelChoices(
                rules.roles[role] ?? [], policy: proposed, oracle: nil, now: Date(timeIntervalSince1970: 0)
            )
            let routable = routes.contains { candidate in
                switch candidate.route {
                case .auto: return false
                case .native: return proposed.agentModelAliases[candidate.model] != nil
                case .codex:
                    return proposed.usageLanes[candidate.id] != nil
                        || proposed.models[candidate.model]?.quota.map {
                            if case .chatGPT = $0 { return true }
                            return false
                        } == true
                case .t3:
                    return proposed.instances(serving: candidate.model).contains {
                        $0.id == proposed.resolvedInstance(for: candidate)
                    }
                }
            }
            if !routable { return "The \(role) role would have no model to route to" }
        }
        return nil
    }

    /// Applies only validated rules to the active profile, replacing the existing undo point.
    @discardableResult
    mutating func restoreProfileRules(id: UUID, rules: BrokerRuleSet) -> Bool {
        guard revisionRestoreError(id: id, rules: rules) == nil,
              let profile = activeProfile, let baseline = activeProfileRules else { return false }
        let rules = rules.fillingMissingRoles
        guard rules != policy.ruleSet else { return false }
        let recovery = BrokerRoutingRecovery(
            profileID: id, profileName: profile.name,
            previousRules: policy.ruleSet, previousBaseline: baseline,
            appliedRules: rules, origin: "revision"
        )
        policy.assignExactRules(rules)
        activeProfileRules = rules
        routingRecovery = recovery
        isRoutingRecoveryDismissedInPopover = false
        return true
    }

    /// Restore rules and their original edit baseline without rewinding accounts or connections.
    @discardableResult
    mutating func undoRoutingUpdate(discardingEdits: Bool = false) -> Bool {
        guard canUndoRoutingUpdate, let recovery = routingRecovery,
              discardingEdits || policy.ruleSet == recovery.appliedRules else { return false }
        if recovery.origin == "revision" {
            policy.assignExactRules(recovery.previousRules)
        } else {
            policy.apply(recovery.previousRules)
        }
        activeProfileRules = recovery.previousBaseline
        routingRecovery = nil
        isRoutingRecoveryDismissedInPopover = false
        return true
    }

    /// Replaces the remote presets from a manifest refresh, dropping any
    /// entry whose id collides with a saved user profile (see the filter
    /// below).
    ///
    /// Deliberately touches nothing else — not `policy`, not
    /// `activeProfileID`, not `activeProfileRules` — the same posture as
    /// discovery reconciliation (review CR-02/CR-03): untrusted data fetched
    /// in the background must never make a routing decision by itself. If
    /// the active profile happens to be a remote preset that just changed,
    /// `activeProfileHasUpdatedRules` reflects that through the existing pin
    /// comparison, and adopting it is the same explicit re-pick an updated
    /// built-in already asks for.
    mutating func updateRemotePresets(_ presets: [BrokerAgentProfile]) {
        // Drop any incoming preset whose id collides with a user profile.
        // `activeProfile`/`applyProfile(id:)`/`isRemotePreset(id:)` all
        // resolve remote presets before `profiles`, so an id collision would
        // let a manifest silently shadow — and, through `applyProfile`,
        // silently swap the rules behind — a profile the user saved
        // themselves. A collision with a BUILT-IN id is the opposite case and
        // is allowed on purpose (it publishes that built-in's rules, with its
        // identity kept compiled); this filter guards the one identity space
        // a manifest author cannot see and must never be able to claim.
        let userProfileIDs = Set(profiles.map(\.id))
        remotePresets = presets.filter { !userProfileIDs.contains($0.id) }
    }

    /// Discards local edits by restoring the pinned baseline.
    ///
    /// Restores what was LOADED, not what the profile currently stores. If
    /// the profile has since been updated, reverting must not quietly hand
    /// the user different routing than they had — adopting an update is a
    /// separate, explicit re-pick (``activeProfileHasUpdatedRules``).
    mutating func revertToActiveProfile() {
        guard let pinnedProfileRules else { return }
        policy.apply(pinnedProfileRules)
    }

    /// Writes the live rules back into the active profile. Built-ins refuse:
    /// the caller offers "Duplicate" instead.
    @discardableResult
    mutating func saveActiveProfile() -> Bool {
        guard let activeProfileID,
              let index = profiles.firstIndex(where: { $0.id == activeProfileID })
        else { return false }
        profiles[index].rules = policy.ruleSet
        activeProfileRules = policy.ruleSet
        return true
    }

    /// Creates a user profile from the live rules and makes it active.
    @discardableResult
    mutating func createProfile(named name: String, detail: String = "") -> UUID {
        let profile = BrokerAgentProfile(
            name: uniqueProfileName(name),
            detail: detail.isEmpty ? "Your own saved rules." : detail,
            symbolName: "bookmark",
            rules: policy.ruleSet
        )
        profiles.append(profile)
        activeProfileID = profile.id
        activeProfileRules = profile.rules
        return profile.id
    }

    mutating func renameProfile(id: UUID, to name: String) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != profiles[index].name else { return }
        profiles[index].name = uniqueProfileName(trimmed, excluding: id)
    }

    /// Deletes a user profile. Deleting the active one leaves the live rules
    /// exactly as they are and clears the association, so the bar reads
    /// "Custom" — deletion must never silently re-route anything.
    mutating func deleteProfile(id: UUID) {
        profiles.removeAll { $0.id == id }
        if activeProfileID == id {
            activeProfileID = nil
            activeProfileRules = nil
        }
    }

    /// Stores an imported profile as a user profile without applying it.
    /// Returns the stored id, which differs from the file's id when that id
    /// already exists here.
    @discardableResult
    mutating func importProfile(_ imported: BrokerAgentProfile) -> UUID {
        let existingIDs = Set(profiles.map(\.id))
            .union(remotePresets.map(\.id))
            .union(presetIDsWithLocalLimits)
            .union(BrokerAgentProfile.builtIns.map(\.id))
        let stored = BrokerAgentProfile(
            id: existingIDs.contains(imported.id) ? UUID() : imported.id,
            name: uniqueProfileName(imported.name),
            detail: imported.detail,
            symbolName: imported.symbolName,
            isBuiltIn: false,
            // A file with no `pm` row predates the role, and may predate
            // `legal-review` too; keep this Mac's rows for both.
            rules: lacksPMRow(imported.rules)
                ? addingLiveRows(["pm", "legal-review"], to: imported.rules)
                : imported.rules
        )
        profiles.append(stored)
        return stored.id
    }

    /// A copy of the live rules under the given name, ready to write to disk.
    func exportableProfile(named name: String) -> BrokerAgentProfile {
        BrokerAgentProfile(
            name: name,
            detail: activeProfile?.detail ?? "",
            symbolName: activeProfile?.symbolName ?? "slider.horizontal.3",
            isBuiltIn: false,
            rules: policy.ruleSet
        )
    }

    /// T3 instance ids the given rules route to that this Mac has no row for.
    /// A non-empty result is a warning, never a block: the broker still
    /// resolves those candidates, they just cannot dispatch.
    func unknownInstanceReferences(in rules: BrokerRuleSet) -> [String] {
        let configured = Set(policy.t3Instances.map(\.id))
        let optionalLocalRoute = "t3:pi/default"
        let required = Set(rules.roles.values.flatMap { $0 }
            .filter { $0.route == .t3 && $0.id != optionalLocalRoute }
            .map { $0.instance ?? rules.instanceByModel[$0.model] ?? rules.defaultInstance })
        return rules.referencedInstanceIDs.filter {
            !configured.contains($0) && required.contains($0)
        }
    }

    /// Appends " 2", " 3", … until the name is free. Compared
    /// case-insensitively so "conserve" and "Conserve" can't both exist.
    ///
    /// `excluding` drops one profile from the taken set, which a rename must
    /// pass: without it a profile collides with its own current name, and
    /// changing "conserve" to "Conserve" yields "Conserve 2".
    func uniqueProfileName(_ base: String, excluding excludedID: UUID? = nil) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? "Untitled Profile" : trimmed
        let taken = Set(
            (profiles.filter { $0.id != excludedID }.map(\.name)
                + BrokerAgentProfile.builtIns.map(\.name)
                + remotePresets.map(\.name)).map { $0.lowercased() }
        )
        guard taken.contains(candidate.lowercased()) else { return candidate }
        var suffix = 2
        while taken.contains("\(candidate) \(suffix)".lowercased()) { suffix += 1 }
        return "\(candidate) \(suffix)"
    }
}
