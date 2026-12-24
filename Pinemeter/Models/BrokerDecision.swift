//
//  BrokerDecision.swift
//  Pinemeter
//
//  The decision JSON returned by the `pick` MCP tool.
//
//  WARNING: the encoded field names here are a wire contract. Consumers
//  pattern-match `route`, `model`, `degraded`, `invocation.kind` and the
//  `caller` echo. Renaming a key is a breaking change for every consumer.
//  `effort` and `decision_id` are optional additive keys. A legacy decoded
//  decision keeps a nil identity; BrokerService assigns every new pick one.
//

import Foundation

/// How a decision was reached.
enum BrokerDecisionSource: String, Codable, Equatable, Sendable {
    /// A candidate passed every gate.
    case policy
    /// A fresh, explicit operator instruction selected one configured candidate.
    case humanOverride = "human-override"
    /// No candidate had headroom; the top invocable candidate was forced.
    case forcedDegraded = "forced-degraded"
}

/// Self-asserted execution surface. Consumers must verify a live T3 parent;
/// this enum is not parent authentication.
enum BrokerExecutionContext: String, Codable, Sendable {
    case t3Child = "t3-child"
    case t3ExistingThread = "t3-existing-thread"
}

/// Closed wire contract shared with the daemon's PickBasis.
enum BrokerPickBasis: String, Codable, CaseIterable, Sendable {
    case quality
    case quota
    case drift
    case continuity
    case humanOverride = "human-override"

    static func decodeLeniently<Key: CodingKey>(
        from container: KeyedDecodingContainer<Key>, forKey key: Key
    ) -> BrokerPickBasis? {
        guard let raw = try? container.decodeIfPresent(String.self, forKey: key) else { return nil }
        return BrokerPickBasis(rawValue: raw)
    }
}

/// How the caller should actually invoke the picked model.
///
/// `effort` is metadata the lane forwards (e.g. `t3-dispatch --effort`); `nil`
/// means the provider default, so the caller sends no effort at all.
enum BrokerInvocation: Codable, Equatable, Sendable {
    /// Native subagent: spawn an Agent with this model alias.
    case agent(model: String, effort: BrokerEffort? = nil)
    /// Headless Codex CLI lane.
    case codexExec(model: String, effort: BrokerEffort? = nil)
    /// A visible thread in the T3 desktop app, on a named provider instance.
    case t3Dispatch(model: String, instanceId: String, effort: BrokerEffort? = nil)

    /// A child of the current T3 parent (shared checkout, or `isolation: worktree`
    /// from the parent's committed HEAD), enforced by T3's scoped tool.
    case t3Delegate(model: String, instanceId: String, effort: BrokerEffort? = nil, t3Role: String? = nil)

    case t3ExistingThread(model: String, instanceId: String, effort: BrokerEffort? = nil)

    var instanceID: String? {
        switch self {
        case .t3Dispatch(_, let id, _), .t3Delegate(_, let id, _, _), .t3ExistingThread(_, let id, _): return id
        case .agent, .codexExec: return nil
        }
    }

    var kind: String {
        switch self {
        case .agent: return "agent"
        case .codexExec: return "codex-exec"
        case .t3Dispatch: return "t3-dispatch"
        case .t3Delegate: return "t3-delegate"
        case .t3ExistingThread: return "t3-existing-thread"
        }
    }

    var command: String? {
        switch self {
        case .agent, .t3Delegate, .t3ExistingThread: return nil
        case .codexExec: return "/codex-exec"
        case .t3Dispatch: return "/t3-dispatch"
        }
    }

    var model: String {
        switch self {
        case .agent(let model, _): return model
        case .codexExec(let model, _): return model
        case .t3Dispatch(let model, _, _), .t3Delegate(let model, _, _, _), .t3ExistingThread(let model, _, _): return model
        }
    }

    var effort: BrokerEffort? {
        switch self {
        case .agent(_, let effort): return effort
        case .codexExec(_, let effort): return effort
        case .t3Dispatch(_, _, let effort), .t3Delegate(_, _, let effort, _), .t3ExistingThread(_, _, let effort): return effort
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case command
        case model
        case instanceId
        case effort
        case t3Role
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        if let command { try container.encode(command, forKey: .command) }
        try container.encode(model, forKey: .model)
        try container.encodeIfPresent(instanceID, forKey: .instanceId)
        try container.encodeIfPresent(effort, forKey: .effort)
        if case .t3Delegate(_, _, _, let t3Role) = self {
            try container.encodeIfPresent(t3Role, forKey: .t3Role)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        let model = try container.decode(String.self, forKey: .model)
        let effort = try container.decodeIfPresent(BrokerEffort.self, forKey: .effort)
        switch kind {
        case "agent":
            self = .agent(model: model, effort: effort)
        case "codex-exec":
            self = .codexExec(model: model, effort: effort)
        case "t3-dispatch":
            let instanceId = try container.decode(String.self, forKey: .instanceId)
            self = .t3Dispatch(model: model, instanceId: instanceId, effort: effort)
        case "t3-existing-thread":
            let instanceId = try container.decode(String.self, forKey: .instanceId)
            self = .t3ExistingThread(model: model, instanceId: instanceId, effort: effort)
        case "t3-delegate":
            let instanceId = try container.decode(String.self, forKey: .instanceId)
            let t3Role = try container.decodeIfPresent(String.self, forKey: .t3Role)
            self = .t3Delegate(model: model, instanceId: instanceId, effort: effort, t3Role: t3Role)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown invocation kind '\(kind)'"
            )
        }
    }
}

/// Guidance about a candidate's observed gate. It does not authorize dispatch.
enum BrokerCandidateResolution: Codable, Equatable, Sendable {
    case configuration
    case paced
    case refresh
    /// A classified provider fault, fresh credit-reserve hold, unhealthy Pi backend reply
    /// or a T3 Code that is not answering.
    /// At the reserve, a quota reset can also restore plan-funded capacity.
    case operatorAction
    case retryAt(Date)

    private enum CodingKeys: String, CodingKey { case kind, at }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        let at = try container.decodeIfPresent(String.self, forKey: .at)
        switch kind {
        case "configuration" where at == nil:
            self = .configuration
        case "paced" where at == nil:
            self = .paced
        case "refresh" where at == nil:
            self = .refresh
        case "operator" where at == nil:
            self = .operatorAction
        case "retry_at":
            let formatter = ISO8601DateFormatter()
            guard let at, at.utf8.count == 20, let date = formatter.date(from: at),
                  formatter.string(from: date) == at else {
                throw DecodingError.dataCorruptedError(
                    forKey: .at, in: container, debugDescription: "Expected a UTC timestamp with whole seconds"
                )
            }
            self = .retryAt(date)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: container, debugDescription: "Invalid candidate resolution"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .configuration:
            try container.encode("configuration", forKey: .kind)
        case .paced:
            try container.encode("paced", forKey: .kind)
        case .refresh:
            try container.encode("refresh", forKey: .kind)
        case .operatorAction:
            try container.encode("operator", forKey: .kind)
        case .retryAt(let date):
            try container.encode("retry_at", forKey: .kind)
            try container.encode(ISO8601DateFormatter().string(from: date), forKey: .at)
        }
    }
}

/// One entry of the audit trail explaining why a candidate was or was not chosen.
struct BrokerCandidateTried: Codable, Equatable, Sendable {
    let candidate: String
    let available: Bool
    /// True when the candidate was removed by a structural caller filter
    /// (never a quota event). Encoded only when true, matching the reference.
    let callerFiltered: Bool
    let why: String
    let resolution: BrokerCandidateResolution?

    init(
        candidate: String, available: Bool, callerFiltered: Bool = false, why: String,
        resolution: BrokerCandidateResolution? = nil
    ) {
        self.candidate = candidate
        self.available = available
        self.callerFiltered = callerFiltered
        self.why = why
        self.resolution = resolution
    }

    private enum CodingKeys: String, CodingKey {
        case candidate
        case available
        case callerFiltered
        case why
        case resolution
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(candidate, forKey: .candidate)
        try container.encode(available, forKey: .available)
        if callerFiltered { try container.encode(true, forKey: .callerFiltered) }
        try container.encode(why, forKey: .why)
        try container.encodeIfPresent(resolution, forKey: .resolution)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        candidate = try container.decode(String.self, forKey: .candidate)
        available = try container.decode(Bool.self, forKey: .available)
        callerFiltered = try container.decodeIfPresent(Bool.self, forKey: .callerFiltered) ?? false
        why = try container.decode(String.self, forKey: .why)
        resolution = try? container.decodeIfPresent(BrokerCandidateResolution.self, forKey: .resolution)
    }
}

/// A ranked fallback the caller may dispatch without a new `pick` call, when
/// the winning invocation fails. Carries the same invocation payload shape as
/// the primary decision, so a caller can act on it directly — see
/// ``BrokerEngine/collectBackups(candidates:winner:filter:policy:oracle:block:cooldowns:now:t3:quotaBlindExpansions:)``
/// for how the ranking is built. Wire key `backups` on the decision: always
/// present, possibly empty, capped at ``BrokerDecision/maxBackups``.
struct BrokerBackupOption: Codable, Equatable, Sendable {
    /// The candidate's canonical id (`<route>[:<instance>]/<model>`), same
    /// form as ``BrokerCandidateTried/candidate``.
    let candidate: String
    let route: BrokerPolicy.Route
    /// The raw model slug, matching what `candidate` embeds — not the agent
    /// alias `invocation.model` may carry for a native pick.
    let model: String
    /// Recommended reasoning effort, or `nil` for the provider default.
    let effort: BrokerEffort?
    /// How the caller should invoke this backup — identical shape to the
    /// primary decision's `invocation`.
    let invocation: BrokerInvocation
    /// Short ranking rationale, e.g. "next in chain", "headroom unverified: …",
    /// or "gated: …" for a quota-capped or cooldown-blocked last resort.
    let why: String

    init(
        candidate: String,
        route: BrokerPolicy.Route,
        model: String,
        effort: BrokerEffort? = nil,
        invocation: BrokerInvocation,
        why: String
    ) {
        self.candidate = candidate
        self.route = route
        self.model = model
        self.effort = effort
        self.invocation = invocation
        self.why = why
    }

    private enum CodingKeys: String, CodingKey {
        case candidate
        case route
        case model
        case effort
        case invocation
        case why
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(candidate, forKey: .candidate)
        try container.encode(route, forKey: .route)
        try container.encode(model, forKey: .model)
        try container.encodeIfPresent(effort, forKey: .effort)
        try container.encode(invocation, forKey: .invocation)
        try container.encode(why, forKey: .why)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        candidate = try container.decode(String.self, forKey: .candidate)
        route = try container.decode(BrokerPolicy.Route.self, forKey: .route)
        model = try container.decode(String.self, forKey: .model)
        effort = try container.decodeIfPresent(BrokerEffort.self, forKey: .effort)
        invocation = try container.decode(BrokerInvocation.self, forKey: .invocation)
        why = try container.decode(String.self, forKey: .why)
    }
}

/// The quota oracle state the decision was made against. Always emitted (with
/// `present: false` when no oracle was available) so the key set is stable.
struct BrokerOracleBlock: Codable, Equatable, Sendable {
    let present: Bool
    let stale: Bool
    let ageSeconds: Double?
    let session: Double?
    let weekly: Double?
    let sonnet: Double?
    let fable: Double?
    let sessionResetAt: Date?
    let weeklyResetAt: Date?
    let sonnetResetAt: Date?
    let fableResetAt: Date?
    let chatGPTRows: [OracleSnapshot.ChatGPTRow]
    /// Echoes `OracleSnapshot.chatGPTLastKnownRows`. The key is written only
    /// when the list is not empty.
    let chatGPTLastKnownRows: [OracleSnapshot.ChatGPTRow]

    init(
        present: Bool,
        stale: Bool,
        ageSeconds: Double? = nil,
        session: Double? = nil,
        weekly: Double? = nil,
        sonnet: Double? = nil,
        fable: Double? = nil,
        sessionResetAt: Date? = nil,
        weeklyResetAt: Date? = nil,
        sonnetResetAt: Date? = nil,
        fableResetAt: Date? = nil,
        chatGPTRows: [OracleSnapshot.ChatGPTRow] = [],
        chatGPTLastKnownRows: [OracleSnapshot.ChatGPTRow] = []
    ) {
        self.present = present
        self.stale = stale
        self.ageSeconds = ageSeconds
        self.session = session
        self.weekly = weekly
        self.sonnet = sonnet
        self.fable = fable
        self.sessionResetAt = sessionResetAt
        self.weeklyResetAt = weeklyResetAt
        self.sonnetResetAt = sonnetResetAt
        self.fableResetAt = fableResetAt
        self.chatGPTRows = Array(chatGPTRows.prefix(OracleSnapshot.maxChatGPTRows))
        self.chatGPTLastKnownRows = Array(chatGPTLastKnownRows.prefix(OracleSnapshot.maxChatGPTRows))
    }

    /// No quota data was available to the engine.
    static let absent = BrokerOracleBlock(present: false, stale: false)

    private enum CodingKeys: String, CodingKey {
        case present, stale, ageSeconds, session, weekly, sonnet, fable
        case sessionResetAt, weeklyResetAt, sonnetResetAt, fableResetAt, chatGPTRows
        case chatGPTLastKnownRows
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(present, forKey: .present)
        try container.encode(stale, forKey: .stale)
        try container.encode(ageSeconds, forKey: .ageSeconds)
        try container.encode(session, forKey: .session)
        try container.encode(weekly, forKey: .weekly)
        try container.encode(sonnet, forKey: .sonnet)
        try container.encode(fable, forKey: .fable)
        try container.encode(sessionResetAt, forKey: .sessionResetAt)
        try container.encode(weeklyResetAt, forKey: .weeklyResetAt)
        try container.encode(sonnetResetAt, forKey: .sonnetResetAt)
        try container.encode(fableResetAt, forKey: .fableResetAt)
        try container.encode(chatGPTRows, forKey: .chatGPTRows)
        // Omitted when empty, so a decision made without the list keeps its bytes.
        if !chatGPTLastKnownRows.isEmpty {
            try container.encode(chatGPTLastKnownRows.map(OracleSnapshot.ChatGPTRow.LastKnown.init),
                                 forKey: .chatGPTLastKnownRows)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        present = try container.decode(Bool.self, forKey: .present)
        stale = try container.decode(Bool.self, forKey: .stale)
        ageSeconds = try container.decodeIfPresent(Double.self, forKey: .ageSeconds)
        session = try container.decodeIfPresent(Double.self, forKey: .session)
        weekly = try container.decodeIfPresent(Double.self, forKey: .weekly)
        sonnet = try container.decodeIfPresent(Double.self, forKey: .sonnet)
        fable = try container.decodeIfPresent(Double.self, forKey: .fable)
        sessionResetAt = try container.decodeIfPresent(Date.self, forKey: .sessionResetAt)
        weeklyResetAt = try container.decodeIfPresent(Date.self, forKey: .weeklyResetAt)
        sonnetResetAt = try container.decodeIfPresent(Date.self, forKey: .sonnetResetAt)
        fableResetAt = try container.decodeIfPresent(Date.self, forKey: .fableResetAt)
        chatGPTRows = Array(
            (try container.decodeIfPresent([OracleSnapshot.ChatGPTRow].self, forKey: .chatGPTRows) ?? [])
                .prefix(OracleSnapshot.maxChatGPTRows)
        )
        chatGPTLastKnownRows = Array(
            (try container.decodeIfPresent([OracleSnapshot.ChatGPTRow.LastKnown].self, forKey: .chatGPTLastKnownRows) ?? [])
                .prefix(OracleSnapshot.maxChatGPTRows).map(\.row)
        )
    }
}

/// The result of `BrokerEngine.decide`, serialized as the `pick` tool result.
struct BrokerDecision: Codable, Equatable, Sendable {
    let decisionID: String?
    let threadScope: BrokerThreadScope?
    let residency: String?
    let routeClass: String?
    let pickBasis: BrokerPickBasis?
    let role: String
    /// The caller this decision was filtered for. Always echoed back — clients
    /// MUST verify the echo, because an older build silently ignores the param.
    let caller: String
    /// The winning candidate's canonical id (`<route>[:<instance>]/<model>`).
    let model: String
    let route: BrokerPolicy.Route
    /// Agent alias for native picks (`fable`, `opus`, …); nil for other routes.
    let agentModel: String?
    let invocation: BrokerInvocation
    let reason: String
    let source: BrokerDecisionSource
    let oracle: BrokerOracleBlock
    let degraded: Bool
    /// Present only on degraded picks. This is the exact reason the caller
    /// must render before asking the user whether to proceed.
    let degradedReason: String?
    /// Present only on degraded picks. `true` means a refresh and re-pick may
    /// recover a trustworthy route; `false` means the cause is hard.
    let retryable: Bool?
    /// Present only when the degraded pick is retryable.
    let suggestedAction: String?
    let candidatesTried: [BrokerCandidateTried]
    /// The winning candidate's recommended reasoning effort. Encoded only when
    /// present — an absent key means the provider default, never a level.
    let effort: BrokerEffort?
    /// Ranked fallbacks the caller may dispatch without a new `pick` call, if
    /// the winning invocation fails. Always encoded, even when empty, so the
    /// key set is stable; capped at ``maxBackups``.
    let backups: [BrokerBackupOption]

    /// Wire cap on `backups`, both on construction and on decode.
    static let maxBackups = 2

    init(
        role: String,
        caller: String,
        model: String,
        route: BrokerPolicy.Route,
        agentModel: String?,
        invocation: BrokerInvocation,
        reason: String,
        source: BrokerDecisionSource,
        oracle: BrokerOracleBlock,
        degraded: Bool,
        degradedReason: String? = nil,
        retryable: Bool? = nil,
        suggestedAction: String? = nil,
        candidatesTried: [BrokerCandidateTried],
        effort: BrokerEffort? = nil,
        backups: [BrokerBackupOption] = [],
        residency: String? = nil,
        routeClass: String? = nil,
        pickBasis: BrokerPickBasis? = nil,
        decisionID: String? = nil,
        threadScope: BrokerThreadScope? = nil
    ) {
        self.residency = residency == "controlled" ? residency : nil
        self.routeClass = routeClass == "controlled" ? routeClass : nil
        self.pickBasis = pickBasis
        self.decisionID = decisionID
        self.threadScope = threadScope
        self.role = role
        self.caller = caller
        self.model = model
        self.route = route
        self.agentModel = agentModel
        self.invocation = invocation
        self.reason = reason
        self.source = source
        self.oracle = oracle
        self.degraded = degraded
        self.degradedReason = degraded ? degradedReason ?? reason : nil
        self.retryable = degraded ? retryable ?? false : nil
        self.suggestedAction = degraded && retryable == true
            ? suggestedAction ?? Self.refreshAndRepickAction
            : nil
        self.candidatesTried = candidatesTried
        self.effort = effort
        self.backups = Array(backups.prefix(BrokerDecision.maxBackups))
    }

    private enum CodingKeys: String, CodingKey {
        case residency, routeClass = "route_class"
        case pickBasis = "pick_basis"
        case decisionID = "decision_id"
        case threadScope = "thread_scope"
        case role, caller, model, route, agentModel, invocation
        case reason, source, oracle, degraded, degradedReason = "degraded_reason"
        case retryable, suggestedAction = "suggested_action", candidatesTried, effort, backups
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(residency, forKey: .residency)
        try container.encodeIfPresent(routeClass, forKey: .routeClass)
        try container.encodeIfPresent(pickBasis, forKey: .pickBasis)
        try container.encodeIfPresent(decisionID, forKey: .decisionID)
        try container.encodeIfPresent(threadScope, forKey: .threadScope)
        try container.encode(role, forKey: .role)
        try container.encode(caller, forKey: .caller)
        try container.encode(model, forKey: .model)
        try container.encode(route, forKey: .route)
        try container.encode(agentModel, forKey: .agentModel)
        try container.encode(invocation, forKey: .invocation)
        try container.encode(reason, forKey: .reason)
        try container.encode(source, forKey: .source)
        try container.encode(oracle, forKey: .oracle)
        try container.encode(degraded, forKey: .degraded)
        if degraded {
            try container.encode(degradedReason, forKey: .degradedReason)
            try container.encode(retryable, forKey: .retryable)
            if let suggestedAction { try container.encode(suggestedAction, forKey: .suggestedAction) }
        }
        try container.encode(candidatesTried, forKey: .candidatesTried)
        try container.encodeIfPresent(effort, forKey: .effort)
        try container.encode(backups, forKey: .backups)
    }

    // `backups` is additive: a decision decoded from a build that predates it
    // (a legacy audit record, a cached decision JSON) carries no such key, and
    // must decode to an empty list rather than fail the whole decision.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        residency = (try? container.decode(String.self, forKey: .residency)) == "controlled" ? "controlled" : nil
        routeClass = (try? container.decode(String.self, forKey: .routeClass)) == "controlled" ? "controlled" : nil
        pickBasis = BrokerPickBasis.decodeLeniently(from: container, forKey: .pickBasis)
        decisionID = try container.decodeIfPresent(String.self, forKey: .decisionID)
        threadScope = try container.decodeIfPresent(BrokerThreadScope.self, forKey: .threadScope)
        role = try container.decode(String.self, forKey: .role)
        caller = try container.decode(String.self, forKey: .caller)
        model = try container.decode(String.self, forKey: .model)
        route = try container.decode(BrokerPolicy.Route.self, forKey: .route)
        agentModel = try container.decodeIfPresent(String.self, forKey: .agentModel)
        invocation = try container.decode(BrokerInvocation.self, forKey: .invocation)
        reason = try container.decode(String.self, forKey: .reason)
        source = try container.decode(BrokerDecisionSource.self, forKey: .source)
        oracle = try container.decode(BrokerOracleBlock.self, forKey: .oracle)
        degraded = try container.decode(Bool.self, forKey: .degraded)
        degradedReason = degraded ? try container.decodeIfPresent(String.self, forKey: .degradedReason) ?? reason : nil
        retryable = degraded ? try container.decodeIfPresent(Bool.self, forKey: .retryable) ?? false : nil
        suggestedAction = degraded && retryable == true
            ? try container.decodeIfPresent(String.self, forKey: .suggestedAction) ?? Self.refreshAndRepickAction
            : nil
        candidatesTried = try container.decode([BrokerCandidateTried].self, forKey: .candidatesTried)
        effort = try container.decodeIfPresent(BrokerEffort.self, forKey: .effort)
        backups = Array(
            (try container.decodeIfPresent([BrokerBackupOption].self, forKey: .backups) ?? [])
                .prefix(BrokerDecision.maxBackups)
        )
    }
}

extension BrokerDecision {
    static let refreshAndRepickAction = "For already authorized work, follow the caller retry contract. Retry only a valid initial degraded pick explicitly marked retryable: refresh once, repeat the identical request, record both decision IDs when returned, and validate the replacement. Otherwise, a valid degraded pick requires human confirmation."
    /// The closing sentence pair of `restoreActionFor(heldLanes:)`, the
    /// `suggested_action` of a forced pick that is retryable only because a lane
    /// is held on the last known list. Verbatim in `routing/engine/decision.go`
    /// (`RestoreAccountPollAction`).
    static let restoreAccountPollAction = "For human confirmation, explain that restoring the ChatGPT account's poll or login in Pinemeter can clear the hold. "
        + "Do not repeat refresh: it cannot clear a hold on the account's last known credits."

    /// The `suggested_action` of a forced pick held only on the last known list.
    /// It names the held lanes (candidate ids, as in `candidatesTried`), so the
    /// operator restores the account behind a held lane. It says nothing about the
    /// forced pick's own account: the forced pick can be the held lane itself. It
    /// never says the account is "not polled": the last known list also
    /// holds an account whose reading is only hidden or carried, or one that is
    /// also in the main reading. It states only what is true of every held lane.
    /// Verbatim in `routing/engine/decision.go` (`RestoreActionFor`).
    static func restoreActionFor(heldLanes: [String]) -> String {
        "The hold is on \(heldLanes.joined(separator: ", ")): for each, the last known credits of the ChatGPT account behind it are at the reserve. "
            + restoreAccountPollAction
    }
}

extension BrokerDecision {
    func attachingDecisionID(_ decisionID: String) -> BrokerDecision {
        BrokerDecision(
            role: role,
            caller: caller,
            model: model,
            route: route,
            agentModel: agentModel,
            invocation: invocation,
            reason: reason,
            source: source,
            oracle: oracle,
            degraded: degraded,
            degradedReason: degradedReason,
            retryable: retryable,
            suggestedAction: suggestedAction,
            candidatesTried: candidatesTried,
            effort: effort,
            backups: backups,
            residency: residency,
            routeClass: routeClass,
            pickBasis: pickBasis,
            decisionID: decisionID,
            threadScope: threadScope
        )
    }

    /// Encoder used for the wire form. Slashes stay unescaped so candidate ids
    /// and slash commands read normally in tool output.
    ///
    /// Keys are sorted so the wire form is byte-deterministic. Without
    /// `.sortedKeys`, `JSONEncoder` emits keyed containers in Swift dictionary
    /// order, which is hash-seeded per process: the same decision encodes to a
    /// different byte sequence on the next launch. Sorting makes the golden
    /// corpus, the audit store and the Go daemon's decision bytes directly
    /// byte-comparable. Key order is not semantically visible to any consumer
    /// (JSON objects are unordered, and every reader decodes by key).
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// The decision as the JSON string returned in the `pick` tool result.
    func jsonString() throws -> String {
        let data = try BrokerDecision.makeEncoder().encode(self)
        return String(decoding: data, as: UTF8.self)
    }
}
