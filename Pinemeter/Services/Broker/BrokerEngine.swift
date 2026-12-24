//
//  BrokerEngine.swift
//  Pinemeter
//
//  Pure decision function. Every input from the outside world (policy, quota
//  oracle, cooldowns, clock, T3 reachability) arrives as a parameter, so the
//  engine is fully testable without any IO.
//

import CryptoKit
import Foundation

enum BrokerFreshness {
    static func age(since timestamp: Date, now: Date) -> TimeInterval? {
        let age = now.timeIntervalSince(timestamp)
        return age.isFinite && age >= 0 ? age : nil
    }

    static func isFresh(_ timestamp: Date, now: Date, threshold: TimeInterval) -> Bool {
        age(since: timestamp, now: now).map { $0 <= threshold } ?? false
    }
}

enum BrokerError: LocalizedError, Equatable {
    case unknownRole(role: String, known: [String])
    case unknownCaller(caller: String, known: [String])
    case malformedCaller(caller: String)
    case overrideUnavailable(candidate: String, reasons: [String], recoveryAttempted: Bool)
    /// Every candidate was over its ceiling and the role forbids a forced
    /// degraded pick. Split out of `configError` because it is an exhaustion,
    /// not a misconfiguration: it can heal on its own, so `BrokerService`
    /// re-polls quota once before surfacing it, and it is the only pick
    /// failure worth persisting as a block. The rejection reasons and the
    /// oracle block that produced them ride along so that trace can be
    /// written without re-running the walk.
    case noHeadroom(role: String, candidatesTried: [BrokerCandidateTried], oracle: BrokerOracleBlock)
    case noControlledRoute(role: String, tried: [BrokerCandidateTried])
    case reviewPreferenceRole
    case noRunnableRoute(role: String, family: String?)
    case configError(String)

    var errorDescription: String? {
        switch self {
        case .unknownRole(let role, let known):
            // `role` is arbitrary input from the same unauthenticated port as
            // `caller`, so it gets the same redaction on the way out.
            return "Unknown role '\(BrokerPolicy.redactedCaller(role))'. "
                + "Known roles: \(known.joined(separator: ", "))"
        case .unknownCaller(let caller, let known):
            return "Unknown caller '\(caller)'. Known callers: \(known.joined(separator: ", "))"
        case .malformedCaller(let caller):
            // The offending value is echoed back bounded and escaped — it
            // arrives from an unauthenticated loopback port, and this message
            // is rendered in the UI and written to the audit store.
            return "Malformed caller '\(BrokerPolicy.redactedCaller(caller))'. "
                + "A caller id is 1-\(BrokerPolicy.maxCallerLength) characters: "
                + "letters, numbers, underscore, period, or hyphen."
        case .overrideUnavailable(let candidate, let reasons, let recoveryAttempted):
            let retry = recoveryAttempted ? " after automatic refresh" : ""
            let details = reasons.joined(separator: "; ")
            let normalized = details.lowercased()
            let action: String
            if normalized.contains("cooldown") {
                action = "Wait for the reported cooldown to expire, or omit override_candidate to use a healthy route."
            } else if normalized.contains("codex sign-in needed") {
                action = "A person has to sign in to Codex again on this host, or omit override_candidate to use a route available here."
            } else if normalized.contains("pacing risk") || normalized.contains("% >=") {
                action = "Wait for quota headroom, or omit override_candidate to use a healthy route."
            } else if normalized.contains("t3 unreachable: " + T3Liveness.probeTimeout) {
                // A refresh just ran or is throttled, so another one now does
                // nothing. A retry after the 10 second throttle re-probes by itself.
                action = "Retry in about 10 seconds, or omit override_candidate to use a route available here."
            } else if normalized.contains("(awaiting first probe)"), !normalized.contains("t3 unreachable") {
                action = "Refresh T3 liveness, then retry, or omit override_candidate to use a route available here."
            } else if normalized.contains("t3 signal absent"), !normalized.contains("t3 unreachable") {
                action = "This route is unavailable off the T3 desktop host; omit override_candidate to use a route available here."
            } else if normalized.contains("t3 signal") || normalized.contains("t3 unreachable") {
                action = "Open T3 Code, then retry."
            } else if normalized.contains("t3 provider") {
                action = "Fix the instance in T3 Code, then choose Refresh in Pinemeter and retry, or omit override_candidate to use a route available here."
            } else if normalized.contains("t3 model not listed") {
                action = "Name a model the instance lists in T3 Code, or omit override_candidate to use a route available here."
            } else if normalized.contains("disabled on t3 instance") {
                action = "Choose an enabled route or omit override_candidate."
            } else if normalized.contains("busy with another model") {
                action = "Wait for the local host to finish with the other model, then retry, or omit override_candidate to use a healthy route."
            } else if normalized.contains("load unknown") {
                action = "Only the Pinemeter app probes local hosts: there, check that the host is running and reachable, call the refresh tool, then retry in a few seconds. Or omit override_candidate to use a healthy route."
            } else if normalized.contains("model failed to load") {
                action = "On the local host, fix why the model does not load, then retry, or omit override_candidate to use a healthy route."
            } else {
                action = "Open Pinemeter, choose Scan for accounts, then retry."
            }
            return "Override candidate '\(candidate)' unavailable\(retry): \(details). \(action)"
        case .noHeadroom(let role, let rows, _):
            // Byte-identical to the `configError` text this case was split out
            // of, prefix included: agents read this message off the MCP wire
            // and it is quoted in the routing instructions, so giving the case
            // a name must not reword what the caller is told.
            return "Broker policy error: role '\(role)' has no candidate with headroom "
                + "and forced-degraded is disabled for it" + Self.signInNote(rows)
        case .noControlledRoute(let role, let rows):
            let tried = rows.isEmpty ? "none" : rows.map { "\($0.candidate) (\($0.why))" }.joined(separator: ", ")
            return "no controlled route available for role '\(role)'; tried: \(tried)"
        case .reviewPreferenceRole:
            return "'prefer_candidate' is only supported for the review role"
        case .noRunnableRoute(let role, let family):
            if let family { return "no route in family '\(family)' available for role '\(role)'" }
            return "no runnable route available for role '\(role)'"
        case .configError(let message):
            return "Broker policy error: \(message)"
        }
    }

    /// Appended to an exhaustion message when a tried route needs a person to
    /// sign in, because waiting does not clear that.
    static func signInNote(_ tried: [BrokerCandidateTried]) -> String {
        tried.contains { $0.why == CodexLoginReading.refusalReason }
            ? "; " + CodexLoginReading.refusalReason
            : ""
    }
}

/// Freshness of one quota row, mirroring `AppModel.aggregateQuotaState`.
enum BrokerQuotaState: String, Sendable, Equatable {
    case fresh
    case stale
    case error
    case unavailable
}

/// A usage read that gave no new reading.
struct UsageReadFailure: Sendable, Equatable, Encodable {
    enum Outcome: String, Sendable, Encodable { case failed, cancelled }
    let at: Date
    let outcome: Outcome
}

/// A Sendable snapshot of Pinemeter's in-memory quota state, pushed into the
/// broker on the same code path that exports the aggregate snapshot. The server
/// never hops to the main actor to answer a pick.
struct OracleSnapshot: Sendable, Equatable {
    struct AccountRow: Sendable, Equatable {
        let id: String
        let label: String
        let isPrimary: Bool
        let lastUpdated: Date?
        let state: BrokerQuotaState
        /// Utilization percentages, 0–100. `nil` when the provider did not report one.
        let session: Double?
        let weekly: Double?
        let sonnet: Double?
        let fable: Double?
        let sessionResetAt: Date?
        let weeklyResetAt: Date?
        let sonnetResetAt: Date?
        let fableResetAt: Date?
        /// For `status` only: no gate or ranking reads it.
        let lastFailedRead: UsageReadFailure?

        init(
            id: String,
            label: String,
            isPrimary: Bool,
            lastUpdated: Date?,
            state: BrokerQuotaState,
            session: Double?,
            weekly: Double?,
            sonnet: Double?,
            fable: Double?,
            sessionResetAt: Date? = nil,
            weeklyResetAt: Date? = nil,
            sonnetResetAt: Date? = nil,
            fableResetAt: Date? = nil,
            lastFailedRead: UsageReadFailure? = nil
        ) {
            self.id = id
            self.label = label
            self.isPrimary = isPrimary
            self.lastUpdated = lastUpdated
            self.state = state
            self.session = session
            self.weekly = weekly
            self.sonnet = sonnet
            self.fable = fable
            self.sessionResetAt = sessionResetAt
            self.weeklyResetAt = weeklyResetAt
            self.sonnetResetAt = sonnetResetAt
            self.fableResetAt = fableResetAt
            self.lastFailedRead = lastFailedRead
        }
    }

    /// One ChatGPT account's reading time and last failed read, for `status`.
    struct ChatGPTRead: Sendable, Equatable {
        let label: String
        let lastUpdated: Date?
        let lastFailedRead: UsageReadFailure?
    }

    struct ChatGPTRow: Codable, Sendable, Equatable {
        let label: String
        let usedPercent: Double?
        let resetAt: Date?
        let windowRole: ChatGPTUsageData.MenuBarQuotaRole?
        /// Server-reported window length; preferred over `windowRole` for
        /// pacing because a role can be served over different window lengths.
        let windowSeconds: Double?
        /// Which ChatGPT account this row belongs to, as `ChatGPTAccount`'s
        /// `brokerLabel` (a user-chosen label or the opaque account id, never
        /// the provider-reported email). Nil for snapshots written before
        /// ChatGPT became multi-account.
        let account: String?
        /// Account-level prepaid credits, nil when unknown or absent.
        let credits: BrokerCreditsStatus?
        /// The time of the reading a last known row came from. Only a row in
        /// `chatGPTLastKnownRows` carries it, so the row's own coding never
        /// reads or writes it: in a main row the key is ignored, whatever its
        /// value. `LastKnown` is the coding of a last known row.
        private(set) var lastKnownAt: Date? = nil

        private enum CodingKeys: String, CodingKey {
            case label, usedPercent, resetAt, windowRole, windowSeconds, account, credits
        }

        /// A `chatGPTLastKnownRows` entry on the wire: the row's keys plus
        /// `lastKnownAt`.
        struct LastKnown: Codable, Sendable, Equatable {
            let row: ChatGPTRow

            private enum CodingKeys: String, CodingKey { case lastKnownAt }

            init(_ row: ChatGPTRow) { self.row = row }

            init(from decoder: Decoder) throws {
                var row = try ChatGPTRow(from: decoder)
                row.lastKnownAt = try decoder.container(keyedBy: CodingKeys.self)
                    .decodeIfPresent(Date.self, forKey: .lastKnownAt)
                self.row = row
            }

            func encode(to encoder: Encoder) throws {
                try row.encode(to: encoder)
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encodeIfPresent(row.lastKnownAt, forKey: .lastKnownAt)
            }
        }

        init(
            label: String,
            usedPercent: Double?,
            resetAt: Date? = nil,
            windowRole: ChatGPTUsageData.MenuBarQuotaRole? = nil,
            windowSeconds: Double? = nil,
            account: String? = nil,
            credits: BrokerCreditsStatus? = nil,
            lastKnownAt: Date? = nil
        ) {
            self.label = label
            self.usedPercent = usedPercent
            self.resetAt = resetAt
            self.windowRole = windowRole
            self.windowSeconds = windowSeconds
            self.account = account
            self.credits = credits
            self.lastKnownAt = lastKnownAt
        }

        /// What a lane's `labelContains` needle is matched against: an account
        /// -scoped lane can name either the account or the window.
        var matchText: String {
            guard let account, !account.isEmpty else { return label }
            return "\(account) \(label)"
        }
    }

    static let maxChatGPTRows = 64

    let generatedAt: Date
    let accounts: [AccountRow]
    let chatGPTState: BrokerQuotaState
    let chatGPTRows: [ChatGPTRow]
    let chatGPTLastUpdated: Date?
    /// Whether a ChatGPT credential exists on this machine, independent of
    /// whether any usage has been fetched yet.
    ///
    /// `chatGPTState` is derived from *data*, and even though the last-good
    /// usage is now restored from an on-disk cache at launch, that cache is
    /// only ever written after a successful poll -- a fresh install, a
    /// cleared cache, or a machine that has never once fetched successfully
    /// still reports `.unavailable` until data actually lands. Anything
    /// asking "does this machine have ChatGPT at all" must read this instead,
    /// or it will wrongly answer "no" in exactly those windows.
    let chatGPTConfigured: Bool
    /// The last known rows of ChatGPT accounts that are not in `chatGPTRows`,
    /// each with its own reading time. Only the credit reserve hold reads them
    /// (`BrokerEngine.staleCreditReserve`): the fresh gate, pricing, ranking,
    /// demand and status never do, so a failed account's old rows do not age
    /// or move a healthy account's reading.
    let chatGPTLastKnownRows: [ChatGPTRow]
    /// Whether the provider accepts this host's Codex login, from the app's own
    /// CLI-token poll (#493). nil when it has established nothing.
    let codexLogin: CodexLoginReading?
    let chatGPTReads: [ChatGPTRead]

    init(
        generatedAt: Date,
        accounts: [AccountRow],
        chatGPTState: BrokerQuotaState,
        chatGPTRows: [ChatGPTRow],
        chatGPTLastUpdated: Date? = nil,
        chatGPTConfigured: Bool = false,
        chatGPTLastKnownRows: [ChatGPTRow] = [],
        codexLogin: CodexLoginReading? = nil,
        chatGPTReads: [ChatGPTRead] = []
    ) {
        self.chatGPTReads = chatGPTReads
        self.generatedAt = generatedAt
        self.accounts = accounts
        self.chatGPTState = chatGPTState
        self.chatGPTRows = chatGPTRows
        self.chatGPTLastUpdated = chatGPTLastUpdated
        self.chatGPTConfigured = chatGPTConfigured
        self.chatGPTLastKnownRows = chatGPTLastKnownRows
        self.codexLogin = codexLogin
    }

    /// The primary Claude account row, which gates every `native` candidate.
    var primaryAccount: AccountRow? {
        accounts.first { $0.isPrimary }
    }

    var newestDataAt: Date? {
        (accounts.map(\.lastUpdated) + [chatGPTLastUpdated]).compactMap { $0 }.max()
    }
}

/// T3's last status snapshot for one provider instance. T3 persists one per
/// instance, and the same snapshot is what `orchestrator_capabilities` turns into
/// its per-instance `constraints` (disabled, executable not installed, status
/// error, not authenticated). Reachability only says a server answers; this says
/// whether the instance behind a route can run a task and lists the model.
///
/// The engine does no I/O. The host reads the snapshot and hands it in on the
/// instance's ``T3Liveness`` entry; a host without T3 hands in nothing, and then
/// nothing changes. Mirrors `engine.T3Provider` in Go, and both must agree.
///
/// `status` is one of ready, warning, error, disabled, unknown and `auth` one of
/// authenticated, unauthenticated, unknown: normalized tokens, never T3's free
/// text, because free text from a cache file could reach an agent through a
/// decision's reason.
struct T3Provider: Sendable, Equatable {
    /// How old `checkedAt` may be before the snapshot is stale. T3 rewrites a
    /// snapshot when the provider changes and at start, not on a fixed beat: a
    /// healthy instance sits at 30 minutes or more between rewrites and a
    /// disabled one is not re-checked at all while it stays disabled. So the
    /// bound is far above the 20 minute Settings badge and only catches a file
    /// nobody has maintained for a day, such as the leftover of a removed
    /// instance.
    static let maxAge: TimeInterval = 24 * 60 * 60
    /// How far ahead of now `checkedAt` may be before the snapshot is untrusted:
    /// the 300 seconds discovery tolerates for clock drift.
    static let futureSkew: TimeInterval = 300

    let enabled: Bool
    let installed: Bool
    let status: String
    let auth: String
    /// Slugs and aliases the instance lists. Empty is "unknown", not "serves
    /// nothing", the same convention as `detectedModels`.
    let models: [String]
    /// When T3 took the snapshot; nil is unknown, which is stale.
    let checkedAt: Date?
    /// The Codex home the instance runs on, when T3 names one. It only tells
    /// the Codex login gate that an instance runs on some other login, and it
    /// never reaches a reason, a status or a log.
    var codexHome: String? = nil

    /// A stale snapshot is ignored, which leaves the lane to every other gate:
    /// its time is unknown, ahead of now by more than the skew, or older than
    /// ``maxAge``.
    func isStale(now: Date) -> Bool {
        guard let checkedAt else { return true }
        let age = now.timeIntervalSince(checkedAt)
        return age > Self.maxAge || age < -Self.futureSkew
    }
}

/// Whether a T3 base URL answered. Any HTTP response counts as reachable,
/// including 401 — "no credential" is not "app not running".
struct T3Liveness: Sendable, Equatable {
    static let probeTimeout = "probe timed out"
    let reachable: Bool
    let why: String
    /// T3's status snapshot for the instance. nil means the host has none, and
    /// an instance without one is judged on reachability alone. Only read for a
    /// reachable instance.
    private(set) var provider: T3Provider?

    /// The same entry carrying `provider`. The probe result is shared by every
    /// instance on one origin; the snapshot is per instance.
    func attaching(_ provider: T3Provider?) -> T3Liveness {
        var copy = self
        copy.provider = provider
        return copy
    }

    /// Set only when the Pi backend probe returns an unhealthy HTTP response.
    let unhealthyInferHTTPReply: Bool
    /// Set when the configured Pi infer health origin fails validation.
    let inferHealthOriginRejected: Bool
    // Bind cached guidance to the rejected policy value without retaining raw URL text.
    private let rejectedOriginDigest: Data?

    func rejectedOriginMatches(_ origin: String?) -> Bool {
        guard let rejectedOriginDigest, let origin else { return false }
        return rejectedOriginDigest == Self.originDigest(origin)
    }

    /// An origin rejection, current or stale, as opposed to a probe that ran.
    var originWasRejected: Bool {
        rejectedOriginDigest != nil || why == "invalid t3 origin"
    }

    private static func originDigest(_ origin: String) -> Data {
        Data(SHA256.hash(data: Data(origin.utf8)))
    }

    init(
        reachable: Bool,
        why: String,
        unhealthyInferHTTPReply: Bool = false,
        inferHealthOriginRejected: Bool = false,
        rejectedOriginOverride: String? = nil,
        provider: T3Provider? = nil
    ) {
        self.reachable = reachable
        self.why = why
        self.provider = provider
        self.unhealthyInferHTTPReply = unhealthyInferHTTPReply
        self.inferHealthOriginRejected = inferHealthOriginRejected
        self.rejectedOriginDigest = rejectedOriginOverride.map(Self.originDigest)
    }
}

enum BrokerEngine {
    /// Selects one exact configured candidate for one call. Normal ranking and
    /// quota gates are skipped, while caller, Codex login, cooldown, and
    /// reachability gates still apply, in that order.
    static func decideOverride(
        role: String,
        caller: String?,
        overrideCandidate rawOverride: String,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        cooldowns: [String: Date],
        now: Date,
        t3: [String: T3Liveness],
        local: BrokerLocalLoad? = nil,
        residency: BrokerResidency? = nil,
        executionContext: BrokerExecutionContext? = nil,
        constraints: BrokerPickConstraints = .init()
    ) throws -> BrokerDecision {
        try constraints.validateContext(executionContext)
        let resolvedCaller = BrokerPolicy.resolveCaller(caller)
        guard BrokerPolicy.isValidCaller(resolvedCaller)
            || policy.callers[resolvedCaller] != nil else {
            throw BrokerError.malformedCaller(caller: resolvedCaller)
        }
        let t3Role = Self.t3Role(for: role)
        let resolvedRole = policy.resolveRole(role)
        guard let roleChain = policy.roles[resolvedRole] else {
            throw BrokerError.unknownRole(role: role, known: policy.roles.keys.sorted())
        }
        guard !roleChain.isEmpty else {
            throw BrokerError.configError("role '\(role)' has no candidates; retrying will not help until the role is given candidates")
        }

        let ranked = rankingEquivalentCandidatesByHeadroom(
            expandingModelChoices(roleChain, policy: policy, oracle: oracle, now: now),
            policy: policy, oracle: oracle, now: now)
        let restricted = BrokerResidencyFilter.isRequired(request: residency, role: role, policy: policy)
        let controlledIDs = BrokerResidencyFilter.controlledIDs(role: role, policy: policy)
        let declaredLocalRoutes = policy.localRoutes
        let policy = BrokerLocalRouting.inject(ranked, role: role, policy: policy).policy
        let requested = rawOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        guard requested.utf8.count <= 512,
              requested.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              let parsed = BrokerCandidate(id: requested),
              parsed.id == requested else {
            throw BrokerError.configError("invalid override candidate")
        }

        if restricted {
            if !BrokerLocalRoute.allowedRoles.contains(resolvedRole) { throw BrokerError.noControlledRoute(role: role, tried: []) }
            if parsed.route != .auto && !parsed.isAnyInstance && !controlledIDs.contains(requested) {
                throw BrokerError.noControlledRoute(role: role, tried: [.init(candidate: requested, available: false, why: "not controlled infrastructure")])
            }
        }
        let orderedRoles = [resolvedRole] + policy.roles.keys.sorted().filter { $0 != resolvedRole }
        let configured = orderedRoles.flatMap { policy.roles[$0] ?? [] }
        var candidates: [BrokerCandidate]
        if parsed.route == .auto || parsed.isAnyInstance {
            guard let row = configured.first(where: { $0.id == requested }) else {
                throw BrokerError.configError("override candidate '\(requested)' is not configured")
            }
            let configuredRoute = constraints.threadScope == nil ? parsed : row
            candidates = parsed.route == .auto
                ? expandingModelChoices([configuredRoute], policy: policy, oracle: oracle, now: now)
                : expandingAnyInstance([configuredRoute], policy: policy, oracle: oracle, now: now)
        } else {
            let expanded = orderedRoles
                .flatMap {
                    expandingModelChoices(policy.roles[$0] ?? [], policy: policy, oracle: oracle, now: now)
                }
            guard let candidate = expanded.first(where: { $0.id == requested }) else {
                throw BrokerError.configError("override candidate '\(requested)' is not configured")
            }
            candidates = [candidate]
        }
        if restricted {
            candidates = BrokerResidencyFilter.filter(candidates, role: role, policy: policy)
            if candidates.isEmpty { throw BrokerError.noControlledRoute(role: role, tried: [.init(candidate: requested, available: false, why: "not controlled infrastructure")]) }
        }
        guard !candidates.isEmpty else {
            throw BrokerError.configError("override candidate '\(requested)' is not configured")
        }

        let filter = try CallerFilter(caller: resolvedCaller, policy: policy)
        candidates = try constraints.filter(
            candidates, policy: policy, caller: resolvedCaller, role: role, executionContext: executionContext
        ) { filter.rejection(for: $0, policy: policy) == nil }
        let block = oracleBlock(from: oracle, thresholds: policy.thresholds, now: now)
        let hasAlternatives = parsed.route == .auto || parsed.isAnyInstance
        var tried: [BrokerCandidateTried] = []
        for candidate in candidates {
            if let rejection = filter.rejection(for: candidate, policy: policy) {
                let row = callerFilteredRow(candidate, why: rejection)
                if hasAlternatives {
                    tried.append(row)
                    continue
                }
                if restricted { throw BrokerError.noControlledRoute(role: role, tried: [row]) }
                throw BrokerError.configError("override rejected: \(rejection)")
            }

            var evaluation: Evaluation
            // A route the provider refuses fails whatever the override says,
            // and the sign-in outranks a cooldown, which only waiting clears.
            if let refusal = codexLoginRefusal(
                candidate: candidate, policy: policy, oracle: oracle, t3: t3, now: now
            ) {
                evaluation = refusal
            } else if let cooling = cooldownState(for: candidate, policy: policy, cooldowns: cooldowns, now: now) {
                evaluation = cooldownEvaluation(for: candidate, hit: cooling)
            } else if candidate.route == .t3 {
                let instance = policy.resolvedInstance(for: candidate)
                if let liveness = t3[instance], liveness.reachable,
                   let refusal = t3ProviderRefusal(
                       candidate: candidate, instance: instance, provider: liveness.provider, now: now
                   ) {
                    evaluation = refusal
                } else if let liveness = t3[instance], liveness.reachable,
                   candidate.id == "t3:pi/default", let infer = t3[candidate.id], !infer.reachable {
                    evaluation = inferHealthRefusal(infer)
                } else if let liveness = t3[instance], liveness.reachable,
                          candidate.id == "t3:pi/default", t3[candidate.id] == nil {
                    evaluation = inferSignalAbsent(candidate)
                } else if let liveness = t3[instance], liveness.reachable {
                    evaluation = .available("quota gates bypassed")
                } else if let liveness = t3[instance] {
                    evaluation = t3Unreachable(liveness, instance: instance, policy: policy)
                } else {
                    evaluation = t3SignalAbsent(instance: instance, policy: policy)
                }
            } else {
                evaluation = .available("quota gates bypassed")
            }
            if evaluation.available, let route = declaredLocalRoutes.first(where: { $0.enabled && $0.candidate == candidate.id }),
               let reason = BrokerLocalRouting.gate(route: route, load: local, now: now) {
                evaluation = .unavailable(reason)
            }
            tried.append(BrokerCandidateTried(
                candidate: candidate.id,
                available: evaluation.available,
                why: evaluation.why,
                resolution: evaluation.resolution
            ))
            guard evaluation.available else { continue }

            let dispatched = candidate.clampingEffortToModelSupport(in: policy.models)
            let reason = "explicit human override: \(evaluation.why)"
            return BrokerDecision(
                role: role,
                caller: resolvedCaller,
                model: dispatched.id,
                route: dispatched.route,
                agentModel: agentModel(for: dispatched, policy: policy),
                invocation: invocation(for: dispatched, caller: resolvedCaller, policy: policy, executionContext: executionContext, t3Role: t3Role),
                reason: reason,
                source: .humanOverride,
                oracle: block,
                degraded: evaluation.failOpen,
                degradedReason: evaluation.failOpen ? reason : nil,
                retryable: false,
                suggestedAction: BrokerDecision.refreshAndRepickAction,
                candidatesTried: tried,
                effort: dispatched.effort,
                backups: [],
                residency: restricted ? "controlled" : nil,
                routeClass: BrokerResidencyFilter.routeClass(dispatched, policy: policy),
                pickBasis: Self.pickBasis(source: .humanOverride, winnerID: candidate.id, tried: tried),
                threadScope: constraints.threadScope
            )
        }

        if tried.allSatisfy(\.callerFiltered) {
            if restricted { throw BrokerError.noControlledRoute(role: role, tried: tried) }
            throw BrokerError.configError(
                "override rejected: \(tried.map(\.why).joined(separator: "; "))"
            )
        }
        throw BrokerError.overrideUnavailable(
            candidate: requested,
            reasons: tried.map(\.why),
            recoveryAttempted: false
        )
    }

    /// Picks a route/model for `role`, filtered for `caller`.
    ///
    /// The injected world keeps this pure and hermetically testable. The
    /// optional execution context changes invocation shape only.
    ///
    /// - Parameters:
    ///   - role: Task role. An unknown role fails loud.
    ///   - caller: Invoking harness id; `nil`/empty resolves to the default caller.
    ///   - policy: The routing policy.
    ///   - oracle: Latest quota snapshot, or `nil` when none is available.
    ///   - cooldowns: Cooldown key → the instant the key becomes available again.
    ///   - now: Injected clock; the only time source the engine reads.
    ///   - t3: Reachability keyed by resolved T3 instance id. A missing key means
    ///     unreachable — the t3 route fails closed.
    ///
    /// - Note: the walk applies, in order, the structural caller filter (never a
    ///   quota event), then the Codex login gate, then the cooldown gate, then
    ///   the per-route availability gates. The first available candidate wins.
    static func decide(
        role: String,
        caller: String?,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        cooldowns: [String: Date],
        now: Date,
        t3: [String: T3Liveness],
        demand: BrokerDemand? = nil,
        health: BrokerHealthSnapshot? = nil,
        local: BrokerLocalLoad? = nil,
        residency: BrokerResidency? = nil,
        executionContext: BrokerExecutionContext? = nil,
        constraints: BrokerPickConstraints = .init()
    ) throws -> BrokerDecision {
        try constraints.validateContext(executionContext)
        let resolvedCaller = BrokerPolicy.resolveCaller(caller)
        // The port is loopback but unauthenticated, and this value is echoed
        // into the decision, rendered, and persisted. Reject a malformed id
        // before it reaches any of those sinks.
        //
        // A caller the policy itself declares is exempt: that string is
        // user-authored config, at the same trust level as an instance name,
        // and there is no callers editor yet, so hand-writing the policy is
        // the only way to add one. The charset rule exists for port input.
        guard BrokerPolicy.isValidCaller(resolvedCaller)
            || policy.callers[resolvedCaller] != nil else {
            throw BrokerError.malformedCaller(caller: resolvedCaller)
        }

        let t3Role = Self.t3Role(for: role)
        let resolvedRole = policy.resolveRole(role)
        guard constraints.preferCandidate == nil || resolvedRole == "review" else {
            throw BrokerError.reviewPreferenceRole
        }
        guard let chain = policy.roles[resolvedRole] else {
            throw BrokerError.unknownRole(role: role, known: policy.roles.keys.sorted())
        }
        guard !chain.isEmpty else {
            throw BrokerError.configError("role '\(role)' has no candidates; retrying will not help until the role is given candidates")
        }

        // A role ranks models, not transports. Expand each model into every
        // execution route this Mac can actually identify, then rank equivalent
        // routes by quota headroom without changing model priority.
        let expanded = expandingModelChoices(chain, policy: policy, oracle: oracle, now: now)
        let ranked = rankingEquivalentCandidatesByHeadroom(
            expanded,
            policy: policy,
            oracle: oracle,
            now: now
        )
        let injection = BrokerLocalRouting.inject(ranked, role: role, policy: policy)
        let policy = injection.policy
        let restricted = BrokerResidencyFilter.isRequired(request: residency, role: role, policy: policy)
        var unpriced = restricted ? BrokerResidencyFilter.filter(injection.candidates, role: role, policy: policy) : injection.candidates
        if constraints.isActive && (!restricted || !unpriced.isEmpty) {
            let filter = try CallerFilter(caller: resolvedCaller, policy: policy)
            unpriced = try constraints.filter(
                unpriced, policy: policy, caller: resolvedCaller, role: role, executionContext: executionContext,
                raise: { BrokerScoringEngine.raiseTarget(for: $0, role: role, policy: policy, oracle: oracle, demand: demand, now: now) }
            ) { candidate in
                guard filter.rejection(for: candidate, policy: policy) == nil else { return false }
                if candidate.id == "t3:pi/default", t3[candidate.id]?.reachable != true { return false }
                return candidate.route != .t3 || t3[policy.resolvedInstance(for: candidate)]?.reachable == true
            }
        }
        let priced = BrokerScoringEngine.scoredOrder(unpriced, role: role, policy: policy,
                                                   oracle: oracle, demand: demand, now: now, local: local, liftFloor: restricted)
        let candidates = BrokerDemotion.apply(priced, unpriced: unpriced, health: health,
            role: resolvedRole, policy: policy, oracle: oracle, now: now).order
        // Ids the expansion introduced whose instance has no resolvable quota
        // lane. The pick is still allowed — an unbound instance is a
        // misconfiguration, not an outage — but it is quota-blind, and a `t3:*`
        // candidate that ranked on capacity nobody can see must say so rather
        // than report a verified win. Hand-written candidates keep the older,
        // narrower convention: an unmapped lane there is silence, not a flag.
        let quotaBlindExpansions: Set<String> = Set(
            candidates
                .filter { $0.route == .t3 && !chain.contains($0) && !injection.injectedIDs.contains($0.id) && policy.usageLane(for: $0) == nil }
                .map(\.id)
        )
        guard !candidates.isEmpty else {
            if restricted { throw BrokerError.noControlledRoute(role: role, tried: []) }
            throw BrokerError.configError(
                "role '\(role)' has no confirmed execution route for its configured models; "
                    + "retrying will not help until one of them has a configured execution route"
            )
        }

        let filter = try CallerFilter(caller: resolvedCaller, policy: policy)
        let block = oracleBlock(from: oracle, thresholds: policy.thresholds, now: now)

        var (tried, chosen) = walkCandidates(candidates, filter: filter, policy: policy, oracle: oracle,
                                            block: block, cooldowns: cooldowns, now: now, t3: t3,
                                            quotaBlindExpansions: quotaBlindExpansions, local: local)
        let pricedWinner = candidates == priced ? chosen : walkCandidates(
            priced, filter: filter, policy: policy, oracle: oracle,
            block: oracleBlock(from: oracle, thresholds: policy.thresholds, now: now),
            cooldowns: cooldowns, now: now, t3: t3, quotaBlindExpansions: quotaBlindExpansions, local: local).1
        let driftMoved = chosen != nil && pricedWinner != nil
            && chosen!.candidate.id != pricedWinner!.candidate.id
        let unpricedWinner = priced == unpriced ? nil : walkCandidates(
            unpriced, filter: filter, policy: policy, oracle: oracle,
            block: oracleBlock(from: oracle, thresholds: policy.thresholds, now: now),
            cooldowns: cooldowns, now: now, t3: t3, quotaBlindExpansions: quotaBlindExpansions, local: local).1
        let priceMoved = pricedWinner != nil && unpricedWinner != nil
            && pricedWinner!.candidate.id != unpricedWinner!.candidate.id

        var continuityKept = false
        var continuityMoved = false
        if let preferred = constraints.preferCandidate,
           let candidate = candidates.first(where: { $0.id.utf8.elementsEqual(preferred.utf8) }),
           filter.rejection(for: candidate, policy: policy) == nil,
           !BrokerDemotion.activeModels(health, role: resolvedRole, policy: policy, now: now).contains(candidate.model),
           candidate.route == .native || policy.usageLane(for: candidate) != nil {
            let evaluation = evaluate(candidate: candidate, policy: policy, oracle: oracle, block: block,
                                      cooldowns: cooldowns, now: now, t3: t3, local: local)
            if evaluation.available, !evaluation.failOpen, !evaluation.paced {
                continuityKept = true
                continuityMoved = chosen?.candidate.id != candidate.id
                chosen = (candidate, evaluation)
                if !tried.contains(where: { $0.candidate == candidate.id }) {
                    tried.append(.init(candidate: candidate.id, available: true, why: evaluation.why,
                                       resolution: evaluation.resolution))
                }
            }
        }

        let baseCandidates = constraints.threadScope == nil ? candidates : candidates.filter {
            constraints.allowsT3Target(invocation(
                for: $0.clampingEffortToModelSupport(in: policy.models),
                caller: resolvedCaller, policy: policy, executionContext: executionContext
            ))
        }
        let winner: BrokerCandidate
        let source: BrokerDecisionSource
        let degraded: Bool
        var reason: String

        if let chosen {
            winner = chosen.candidate
            source = .policy
            degraded = chosen.evaluation.failOpen
            reason = continuityMoved ? chosen.evaluation.why
                : buildReason(source: .policy, winner: chosen.candidate, evaluation: chosen.evaluation, tried: tried)
        } else {
            guard policy.allowsForcedDegraded(role: role) else {
                if restricted { throw BrokerError.noControlledRoute(role: role, tried: tried) }
                throw BrokerError.noHeadroom(role: role, candidatesTried: tried, oracle: block)
            }
            // Nothing had headroom: force the top-ranked candidate the caller
            // can actually invoke. Forcing a structurally filtered candidate —
            // or a t3 lane with no proof the local server is up — would hand
            // back an unactionable pick.
            //
            // `native` and `codex` have no reachability signal of their own, so
            // this is not a general fail-closed guarantee, only the strongest
            // one available per route. Two passes: prefer a candidate whose
            // lane has a configured quota source, and fall back to any
            // invocable candidate. Quota gates stay excluded from both passes —
            // every candidate is over its ceiling by the time this runs, so
            // consulting them would leave nothing to force.
            func isInvocable(_ candidate: BrokerCandidate) -> Bool {
                guard filter.rejection(for: candidate, policy: policy) == nil else { return false }
                if let route = BrokerLocalRouting.route(for: candidate, policy: policy),
                   BrokerLocalRouting.gate(route: route, load: local, now: now) != nil { return false }
                if codexLoginRefusal(candidate: candidate, policy: policy, oracle: oracle, t3: t3, now: now) != nil {
                    return false
                }
                guard candidate.route == .t3 else { return true }
                if candidate.id == "t3:pi/default", t3[candidate.id]?.reachable != true { return false }
                let instance = policy.resolvedInstance(for: candidate)
                guard let liveness = t3[instance], liveness.reachable else { return false }
                return t3ProviderRefusal(
                    candidate: candidate, instance: instance, provider: liveness.provider, now: now
                ) == nil
            }
            // A forced Codex fallback must stay in the current harness when it
            // can. Re-dispatching the same degraded lane through T3 only starts
            // another approval cycle. Healthy picks keep configured order.
            let forcedCandidates = resolvedCaller == "codex"
                ? baseCandidates.filter { $0.route == .codex } + baseCandidates.filter { $0.route != .codex }
                : baseCandidates
            let configured = forcedCandidates.first {
                isInvocable($0)
                    && !laneSourceUnconfigured(for: $0, policy: policy, oracle: oracle)
            }
            guard let forced = configured ?? forcedCandidates.first(where: isInvocable) else {
                if restricted { throw BrokerError.noControlledRoute(role: role, tried: tried) }
                throw BrokerError.configError(
                    "role '\(role)' has no candidates invocable by caller '\(resolvedCaller)'; "
                        + "retrying will not help until a route is enabled for this caller or its T3 route is reachable and healthy"
                        + BrokerError.signInNote(tried)
                )
            }
            winner = forced
            source = .forcedDegraded
            degraded = true
            // The walk evaluated the forced winner and kept only its row. The
            // same evaluation is made again, from the same inputs, so that
            // `buildReason` can tell when the winner is itself held for the
            // credit reserve. The walk's quota-blind rewrite replaces an
            // available result only, so it cannot change the flag.
            let held = evaluate(candidate: forced, policy: policy, oracle: oracle, block: block,
                                cooldowns: cooldowns, now: now, t3: t3, local: local)
            reason = buildReason(source: .forcedDegraded, winner: forced, evaluation: held, tried: tried)
        }

        if priceMoved && !continuityMoved {
            reason += "; quota price favoured \(pricedWinner!.candidate.id) over \(unpricedWinner!.candidate.id)"
        }

        if driftMoved && !continuityMoved {
            reason += "; model health favoured \(winner.id) over \(pricedWinner!.candidate.id)"
        }

        if constraints.preferCandidate != nil {
            reason += continuityKept
                ? "; reviewer continuity kept the preferred candidate"
                : "; reviewer continuity unavailable, used normal policy"
        }

        // Additive and side-effect-free: this never touches `tried`, `chosen`,
        // cooldowns, or which candidate won — it only ranks what is left of
        // the chain, using the same gates and the same caller filter the walk
        // above already applied to reach `winner`. Computed for every path
        // (policy and forced-degraded alike) since a caller can fail after
        // either kind of pick.
        let backups = collectBackups(
            candidates: baseCandidates,
            winner: winner,
            filter: filter,
            policy: policy,
            oracle: oracle,
            block: block,
            cooldowns: cooldowns,
            now: now,
            t3: t3,
            quotaBlindExpansions: quotaBlindExpansions, local: local, executionContext: executionContext, t3Role: t3Role
        )

        // Dispatch boundary (D-03): the editor clamps on write, but a policy
        // written anywhere else — hand-edited JSON, an import, a build from
        // before the clamp existed — can still carry an effort on a model with
        // no effort parameter. Drop it here so nothing unactionable ever
        // reaches a provider. Only a model known to have no effort parameter
        // is clamped; an unknown model keeps its effort (fail soft, D-02).
        // The clamp cannot move the decision: `effort` is excluded from
        // `BrokerCandidate.id`, so route, model, instance, cooldown keying and
        // every `candidatesTried` row are unchanged.
        var target = source == .policy ? BrokerScoringEngine.raiseTarget(
            for: winner, role: role, policy: policy, oracle: oracle, demand: demand, now: now) : nil
        var raisedWinner = winner
        if let raisedEffort = target {
            let raised = BrokerCandidate(route: winner.route, instance: winner.instance, model: winner.model, effort: raisedEffort)
            let raisedInvocation = invocation(
                for: raised.clampingEffortToModelSupport(in: policy.models),
                caller: resolvedCaller, policy: policy, executionContext: executionContext
            )
            if constraints.allowsT3Target(raisedInvocation) {
                raisedWinner = raised
                reason += "; quota price raised effort on \(winner.id) from \(winner.effort?.rawValue ?? "default") to \(raisedEffort.rawValue)"
            } else {
                target = nil
            }
        }
        let dispatched = raisedWinner.clampingEffortToModelSupport(in: policy.models)

        // Only when degraded: a healthy pick never renders a fault (and
        // `providerFault` is itself a no-op unless the winner's lane has an
        // errored oracle row), so this stays free on the common path.
        let fault = degraded ? providerFault(for: winner, policy: policy, oracle: oracle) : nil

        // The credit reserve holds on the candidates the caller can reach,
        // each with its source: the main rows of a reading that is not fresh
        // (true), or only the last known list (false).
        let holds: [(lane: String, staleReading: Bool)] = source == .forcedDegraded
            ? baseCandidates.filter { filter.rejection(for: $0, policy: policy) == nil }
                .compactMap { candidate in
                    creditReserveHold(for: candidate, policy: policy, oracle: oracle, now: now)
                        .map { (lane: candidate.id, staleReading: $0.staleReading) }
                }
            : []
        var heldLanes: [String] = []
        for hold in holds where !heldLanes.contains(hold.lane) { heldLanes.append(hold.lane) }

        return BrokerDecision(
            role: role,
            caller: resolvedCaller,
            model: dispatched.id,
            route: dispatched.route,
            agentModel: agentModel(for: dispatched, policy: policy),
            invocation: invocation(for: dispatched, caller: resolvedCaller, policy: policy, executionContext: executionContext, t3Role: t3Role),
            reason: reason,
            source: source,
            oracle: block,
            degraded: degraded,
            degradedReason: degraded ? reason : nil,
            // A lane held on a stale reading keeps the in-pick refresh on the
            // forced pick: one refresh can bring a fresh reading that reopens
            // it. A fresh at-reserve forced pick is not retryable.
            retryable: source == .forcedDegraded
                ? !holds.isEmpty
                : degraded && source == .policy && chosen?.evaluation.unconfigured == false,
            // When every hold is on the last known list a refresh cannot
            // clear it: the caller is told to have the account's poll restored.
            suggestedAction: fault?.agentAction
                ?? (!holds.isEmpty && !holds.contains { $0.staleReading }
                    ? BrokerDecision.restoreActionFor(heldLanes: heldLanes) : BrokerDecision.refreshAndRepickAction),
            candidatesTried: tried,
            effort: dispatched.effort,
            backups: backups,
            residency: restricted ? "controlled" : nil,
            routeClass: BrokerResidencyFilter.routeClass(dispatched, policy: policy),
            pickBasis: continuityMoved ? .continuity : Self.pickBasis(source: source, winnerID: winner.id, tried: tried, priceMoved: priceMoved, raised: target != nil, driftMoved: driftMoved),
            threadScope: constraints.threadScope
        )
    }

    private static func walkCandidates(
        _ candidates: [BrokerCandidate], filter: CallerFilter, policy: BrokerPolicy,
        oracle: OracleSnapshot?, block: BrokerOracleBlock, cooldowns: [String: Date],
        now: Date, t3: [String: T3Liveness], quotaBlindExpansions: Set<String>, local: BrokerLocalLoad? = nil
    ) -> ([BrokerCandidateTried], (candidate: BrokerCandidate, evaluation: Evaluation)?) {
        var tried: [BrokerCandidateTried] = []
        var chosen: (candidate: BrokerCandidate, evaluation: Evaluation)?
        // A candidate that is only available because its lane has no configured
        // quota source at all. It is held back rather than taken, so a lower-
        // ranked candidate whose headroom was actually verified can win. See
        // `laneSourceUnconfigured` for why this demotes instead of excluding.
        var unverified: (candidate: BrokerCandidate, evaluation: Evaluation)?
        // A candidate whose quota is real and under every ceiling but is being
        // spent ahead of pace. Held back so a lane pacing normally can win,
        // and taken ahead of `unverified`: known headroom spent fast beats
        // headroom nobody can see.
        var paced: (candidate: BrokerCandidate, evaluation: Evaluation)?
        // Set once a quota-blind expansion is held back. A later fail-open
        // lane is no better verified, so it must not displace it either.
        var blindHeld = false

        for candidate in candidates {
            if let why = filter.rejection(for: candidate, policy: policy) {
                tried.append(callerFilteredRow(candidate, why: why))
                continue
            }

            var evaluation = evaluate(
                candidate: candidate,
                policy: policy,
                oracle: oracle,
                block: block,
                cooldowns: cooldowns,
                now: now,
                t3: t3, local: local
            )
            if evaluation.available, !evaluation.failOpen, !evaluation.paced,
               quotaBlindExpansions.contains(candidate.id) {
                evaluation = .available(
                    failOpen: true,
                    "\(evaluation.why); instance \"\(policy.resolvedInstance(for: candidate))\" "
                        + "has no bound account, so its headroom is unknown"
                )
            }
            tried.append(
                BrokerCandidateTried(
                    candidate: candidate.id,
                    available: evaluation.available,
                    // Say so on the row itself: without this, an audit reader
                    // sees an `available` candidate that the walk passed over
                    // and cannot tell why. Worded for the outcome it does NOT
                    // yet know — this same candidate still wins when nothing
                    // better follows it.
                    why: heldBackNote(for: evaluation),
                    resolution: evaluation.resolution
                )
            )
            guard evaluation.available else { continue }
            // A `t3:*` expansion onto an instance with no quota lane is as
            // unverified as an unconfigured lane: nobody can see its headroom.
            // Hold it back the same way, so a lower-ranked lane with measured
            // headroom wins instead of a degraded, quota-blind pick.
            let blind = isQuotaBlindExpansion(evaluation, candidate: candidate, quotaBlindExpansions: quotaBlindExpansions)
            if evaluation.unconfigured || blind {
                // Rank still decides among equally unverified candidates: only
                // the first one is kept.
                if unverified == nil { unverified = (candidate, evaluation) }
                blindHeld = blindHeld || blind
                continue
            }
            if evaluation.paced {
                // Same rule for equally paced candidates: rank picks the first.
                if paced == nil { paced = (candidate, evaluation) }
                continue
            }
            // Headroom unknown here too: rank keeps the held blind lane, and
            // the walk goes on looking for one with measured headroom.
            if blindHeld, evaluation.failOpen { continue }
            chosen = (candidate, evaluation)
            break
        }
        // Nothing pacing normally: a held-back candidate is better than
        // forcing, and a lane with measured headroom beats an unmeasured one.
        chosen = chosen ?? paced ?? unverified

        return (tried, chosen)
    }

    /// True for an available `t3:*` expansion whose instance has no quota
    /// lane. Its headroom is unknown, so the primary walk holds it back behind
    /// any candidate with measured headroom, exactly as the backup tiers do.
    static func isQuotaBlindExpansion(
        _ evaluation: Evaluation, candidate: BrokerCandidate, quotaBlindExpansions: Set<String>
    ) -> Bool {
        evaluation.available && evaluation.failOpen && !evaluation.paced && !evaluation.unconfigured
            && quotaBlindExpansions.contains(candidate.id)
    }

    // MARK: - Backups

    /// Label the completed walk without changing its routing decision.
    static func pickBasis(
        source: BrokerDecisionSource, winnerID: String, tried: [BrokerCandidateTried], priceMoved: Bool = false, raised: Bool = false, driftMoved: Bool = false
    ) -> BrokerPickBasis {
        if source == .humanOverride { return .humanOverride }
        if driftMoved, source == .policy { return .drift }
        if priceMoved || raised, source == .policy { return .quota }
        guard let first = tried.first(where: { $0.available && !$0.callerFiltered }) else {
            return .quality
        }
        return first.candidate == winnerID ? .quality : .quota
    }

    /// Ranks up to ``BrokerDecision/maxBackups`` fallback options from what is
    /// left of `candidates` after `winner`, so a caller whose primary
    /// invocation fails can act without a second `pick` call.
    ///
    /// Four tiers, worse only ever shown when nothing better exists:
    /// 1. Verified available (a real gate passed, not fail-open).
    /// 2. Available but ahead of pace — measured headroom under every ceiling,
    ///    spent faster than the window sustains.
    /// 3. Available but unverified — fail-open or an unconfigured quota source;
    ///    still reachable, just quota-blind.
    /// 4. Gated — quota-capped, cooling down, or (for `t3`) unreachable. Offered
    ///    only to fill a slot nothing better could fill, and always says why.
    ///
    /// Within a tier, chain rank order is preserved (the input is already in
    /// that order, including `t3:*` headroom expansion). Every rejection this
    /// walk applies mirrors the primary walk exactly: same structural caller
    /// filter, same `evaluate`, same quota-blind demotion — a backup must never
    /// hand a caller something the primary walk would not have offered it.
    static func collectBackups(
        candidates: [BrokerCandidate],
        winner: BrokerCandidate,
        filter: CallerFilter,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        block: BrokerOracleBlock,
        cooldowns: [String: Date],
        now: Date,
        t3: [String: T3Liveness],
        quotaBlindExpansions: Set<String>,
        local: BrokerLocalLoad? = nil,
        executionContext: BrokerExecutionContext? = nil,
        t3Role: String? = nil
    ) -> [BrokerBackupOption] {
        struct Ranked {
            let candidate: BrokerCandidate
            let tier: Int
            let why: String
        }

        var seen = Set<String>([winner.id])
        var ranked: [Ranked] = []

        for candidate in candidates {
            guard seen.insert(candidate.id).inserted else { continue }
            if let route = BrokerLocalRouting.route(for: candidate, policy: policy),
               BrokerLocalRouting.gate(route: route, load: local, now: now) != nil { continue }
            // Never offer a caller something it is structurally barred from —
            // the identical check the primary walk uses to skip a candidate.
            guard filter.rejection(for: candidate, policy: policy) == nil else { continue }

            var evaluation = evaluate(
                candidate: candidate,
                policy: policy,
                oracle: oracle,
                block: block,
                cooldowns: cooldowns,
                now: now,
                t3: t3, local: local
            )
            if evaluation.available, !evaluation.failOpen, !evaluation.paced,
               quotaBlindExpansions.contains(candidate.id) {
                evaluation = .available(
                    failOpen: true,
                    "\(evaluation.why); instance \"\(policy.resolvedInstance(for: candidate))\" "
                        + "has no bound account, so its headroom is unknown"
                )
            }
            // The credit reserve is a hard floor. A caller runs backups in
            // rank order when its primary fails, so an at-reserve lane is
            // never offered.
            if evaluation.atCreditReserve { continue }
            // A provider T3 reports as unusable fails the dispatch whatever else
            // is true, so it is not an alternate even when nothing else is left.
            if evaluation.providerRefused { continue }

            let tier: Int
            let why: String
            if evaluation.available, !evaluation.failOpen, !evaluation.paced {
                tier = 0
                why = "next in chain"
            } else if evaluation.paced {
                tier = 1
                why = "ahead of pace, offered because nothing with spare pace was available: "
                    + evaluation.why
            } else if evaluation.available {
                tier = 2
                why = "headroom unverified: \(evaluation.why)"
            } else {
                tier = 3
                why = "gated, offered only because nothing better was available: \(evaluation.why)"
            }
            ranked.append(Ranked(candidate: candidate, tier: tier, why: why))
        }

        let sorted = ranked.enumerated().sorted { lhs, rhs in
            if (BrokerLocalRouting.route(for: lhs.element.candidate, policy: policy) != nil)
                != (BrokerLocalRouting.route(for: rhs.element.candidate, policy: policy) != nil) {
                return BrokerLocalRouting.route(for: lhs.element.candidate, policy: policy) == nil
            }
            return lhs.element.tier != rhs.element.tier
                ? lhs.element.tier < rhs.element.tier
                : lhs.offset < rhs.offset
        }.map(\.element)

        return sorted.prefix(BrokerDecision.maxBackups).map { entry in
            let dispatched = entry.candidate.clampingEffortToModelSupport(in: policy.models)
            return BrokerBackupOption(
                candidate: dispatched.id,
                route: dispatched.route,
                model: dispatched.model,
                effort: dispatched.effort,
                invocation: invocation(for: dispatched, caller: filter.caller, policy: policy, executionContext: executionContext, t3Role: t3Role),
                why: entry.why
            )
        }
    }

    // MARK: - Reasons

    /// The `tried` row wording for a candidate the walk may pass over, so an
    /// audit reader never sees an `available` row skipped with no explanation.
    static func heldBackNote(for evaluation: Evaluation) -> String {
        if evaluation.unconfigured {
            return "\(evaluation.why); held back for a source-verified candidate"
        }
        if evaluation.paced {
            return "\(evaluation.why); held back for a lane with spare pace"
        }
        return evaluation.why
    }

    /// The human-readable explanation attached to a decision.
    ///
    /// Three rules, all inherited from the reference: a forced pick distinguishes
    /// "nothing had headroom" from "nothing the caller can *reach* had headroom";
    /// a native fail-open pick is marked degraded inline; and a non-native pick
    /// explains what it routed around, preferring a real quota or cooldown event
    /// over a structural filter (for a route-restricted caller the filter is
    /// almost always first, and it would otherwise mask the actual event).
    ///
    /// A forced pick is passed the evaluation of its winner. When that
    /// evaluation carries the credit reserve flag, the forced winner is itself
    /// a lane held for the reserve, and the reason says so after either
    /// prefix: a degraded pick needs the operator's confirmation, and this one
    /// spends below the floor. A `nil` evaluation, or one without the flag,
    /// adds nothing.
    static func buildReason(
        source: BrokerDecisionSource,
        winner: BrokerCandidate,
        evaluation: Evaluation?,
        tried: [BrokerCandidateTried]
    ) -> String {
        if source == .forcedDegraded {
            let clause = evaluation?.atCreditReserve == true ? "; this pick spends prepaid credits below the reserve" : ""
            return tried.contains(where: \.callerFiltered)
                ? "no reachable candidate had headroom; forcing top reachable choice \(winner.id) (degraded)\(clause)"
                : "no candidate had headroom; forcing top choice \(winner.id) (degraded)\(clause)"
        }
        guard let evaluation else { return "no reason available" }
        if evaluation.failOpen { return "\(evaluation.why) (degraded)" }
        if evaluation.paced {
            return "\(evaluation.why); taken because no lane had spare pace"
        }
        if winner.route == .native { return evaluation.why }
        let skipped = tried.first { !$0.available && !$0.callerFiltered }
            ?? tried.first { !$0.available }
        if let skipped {
            return "\(skipped.why), routing to \(winner.route.rawValue)"
        }
        return evaluation.why
    }

    // MARK: - Availability

    /// The verdict for one candidate. `failOpen` marks a pick made *without*
    /// trustworthy quota data — the decision is then flagged `degraded` even
    /// though the source stays `policy`.
    struct Evaluation: Equatable {
        let available: Bool
        let failOpen: Bool
        /// Only ever set alongside `failOpen`. Distinguishes "this lane's quota
        /// source was never configured on this machine" from "it is configured
        /// but currently stale, erroring, or missing a field".
        ///
        /// That distinction is what the walk uses to demote a *weak* yes below
        /// a verified one. It must stay narrow: a stale or erroring source means
        /// the user does have the account, so treating it as unconfigured would
        /// silently migrate work off a route every time a poll ages out.
        let unconfigured: Bool
        /// The lane is under every hard ceiling but is burning its window
        /// faster than the window can sustain. That is a reason to prefer a
        /// lane with spare pace, not a reason to refuse work: the quota is
        /// still there to spend. A paced candidate is therefore available and
        /// demoted, never unavailable.
        let paced: Bool
        let why: String
        let resolution: BrokerCandidateResolution?
        /// A refused lane whose prepaid credits are at the reserve floor. Set by
        /// the ChatGPT gate's at-reserve result, and copied in `evaluate` onto
        /// a refusal that an earlier gate produced. Also set from the last
        /// known rows of a reading that is not fresh, and from the last known
        /// rows of an account that is not polled (`staleCreditReserve`).
        /// The reserve is a hard floor, so the backup walk never offers such
        /// a lane.
        var atCreditReserve = false
        /// A refusal from the T3 provider status gate: the instance is disabled,
        /// not installed, in error, not authenticated, or does not list the
        /// model. Nothing waiting clears it, so the backup walk never offers
        /// such a lane and a forced-degraded pick never forces one.
        var providerRefused = false

        static func available(
            failOpen: Bool = false,
            unconfigured: Bool = false,
            resolution: BrokerCandidateResolution? = nil,
            _ why: String
        ) -> Evaluation {
            Evaluation(
                available: true,
                failOpen: failOpen,
                unconfigured: unconfigured,
                paced: false,
                why: why,
                resolution: resolution
            )
        }

        /// A weak yes: real quota data, under every ceiling, spending ahead of
        /// pace. Not `failOpen` — the data was trustworthy — so a pick that
        /// lands here is a normal policy pick, not a degraded one.
        static func paced(_ why: String) -> Evaluation {
            Evaluation(
                available: true,
                failOpen: false,
                unconfigured: false,
                paced: true,
                why: why,
                resolution: .paced
            )
        }

        static func unavailable(_ why: String, resolution: BrokerCandidateResolution? = nil) -> Evaluation {
            Evaluation(
                available: false,
                failOpen: false,
                unconfigured: false,
                paced: false,
                why: why,
                resolution: resolution
            )
        }

        static func atCreditReserve(_ why: String, resolution: BrokerCandidateResolution? = nil) -> Evaluation {
            var evaluation = unavailable(why, resolution: resolution)
            evaluation.atCreditReserve = true
            return evaluation
        }
    }

    /// Live gates, in order. The Codex login gate runs first: waiting
    /// out a cooldown does not clear a refused login. The cooldown check comes
    /// next, before every per-route gate: a down-mark is a stronger, more specific signal than a
    /// stale oracle, so it must beat the native fail-open path.
    static func evaluate(candidate: BrokerCandidate, policy: BrokerPolicy, oracle: OracleSnapshot?,
                         block: BrokerOracleBlock, cooldowns: [String: Date], now: Date,
                         t3: [String: T3Liveness], local: BrokerLocalLoad? = nil) -> Evaluation {
        var evaluation = evaluateExisting(candidate: candidate, policy: policy, oracle: oracle,
            block: block, cooldowns: cooldowns, now: now, t3: t3)
        if evaluation.available, let route = BrokerLocalRouting.route(for: candidate, policy: policy),
           let reason = BrokerLocalRouting.gate(route: route, load: local, now: now) {
            evaluation = .unavailable(reason)
        }
        // The reserve is a hard floor whatever refused the lane first. A
        // cooldown or a T3 liveness refusal returns before the ChatGPT gate
        // runs, so the flag is copied here onto every refusal. The reason text
        // is unchanged.
        //
        // A reading that is not fresh gives no verdict and fails open, so the
        // last known rows are judged here, once, for every path: a fail-open
        // result becomes the flagged refusal, and an earlier refusal gains
        // the flag. The same holds for the last known rows of an account that
        // is not polled, whatever the freshness of the reading: an available
        // result is replaced.
        if !evaluation.atCreditReserve {
            if let stale = staleCreditReserve(for: candidate, policy: policy, oracle: oracle, now: now) {
                if evaluation.available {
                    evaluation = stale
                } else {
                    evaluation.atCreditReserve = true
                }
            } else if !evaluation.available,
                      laneVerdict(for: candidate, policy: policy, oracle: oracle, now: now)?.atCreditReserve == true {
                evaluation.atCreditReserve = true
            }
        }
        return evaluation
    }

    /// No liveness entry exists for the instance. For an instance the policy does
    /// not configure, no probe will ever produce one on this host, so the guidance
    /// is configuration. For a configured instance the entry is only missing until
    /// its first probe lands, which clears on its own, so the row carries none.
    private static func t3SignalAbsent(instance: String, policy: BrokerPolicy) -> Evaluation {
        let reason = "t3 signal absent for instance \"\(instance)\""
        if policy.t3Instances.contains(where: { $0.id == instance }) {
            return .unavailable(reason + " (awaiting first probe)")
        }
        return .unavailable(reason + " (route unavailable off the T3 desktop host)", resolution: .configuration)
    }

    /// The instance answered but this host produced no infer health entry for
    /// the candidate. That is structural for the host, not a transient gap.
    private static func inferSignalAbsent(_ candidate: BrokerCandidate) -> Evaluation {
        .unavailable("infer health signal absent for candidate \(candidate.id)", resolution: .configuration)
    }

    /// The placeholder an instance carries until its first probe lands. It
    /// clears on the next probe without anyone acting, so it carries no guidance.
    static let notProbedWhy = "not probed"

    private static func t3Unreachable(_ liveness: T3Liveness, instance: String, policy: BrokerPolicy) -> Evaluation {
        let origin = policy.t3Instances.first { $0.id == instance }?.baseURLOverride
        let resolution: BrokerCandidateResolution?
        if liveness.rejectedOriginMatches(origin) {
            resolution = .configuration
        } else if liveness.why == notProbedWhy || liveness.originWasRejected {
            // A placeholder clears on the next probe, and a cached origin
            // rejection is stale against the current policy. Neither is guidance.
            resolution = nil
        } else if liveness.why == T3Liveness.probeTimeout {
            resolution = .refresh
        } else {
            // T3 Code is not running or not answering; only a person can start it.
            resolution = .operatorAction
        }
        return .unavailable("t3 unreachable: \(liveness.why)", resolution: resolution)
    }

    /// The provider status gate: nil when it has no objection (no snapshot, a
    /// stale snapshot, or a healthy instance that lists the model). Disabled, not
    /// installed, error and not authenticated need a person in T3 Code, so they
    /// carry operator guidance. A model the instance does not list is the policy
    /// asking for something T3 does not offer there, so it carries configuration
    /// guidance. The reason names only the instance and the model from policy plus
    /// fixed wording. Mirrors `t3ProviderRefusal` in Go.
    private static func t3ProviderRefusal(
        candidate: BrokerCandidate,
        instance: String,
        provider: T3Provider?,
        now: Date
    ) -> Evaluation? {
        guard let provider, !provider.isStale(now: now) else { return nil }
        func refuse(_ resolution: BrokerCandidateResolution, _ why: String) -> Evaluation {
            var evaluation = Evaluation.unavailable(why, resolution: resolution)
            evaluation.providerRefused = true
            return evaluation
        }
        if !provider.enabled || provider.status == "disabled" {
            return refuse(.operatorAction, "t3 provider disabled: instance \"\(instance)\" is disabled in T3 Code")
        }
        if !provider.installed {
            return refuse(.operatorAction, "t3 provider not installed: instance \"\(instance)\" has no executable in T3 Code")
        }
        if provider.status == "error" {
            return refuse(.operatorAction, "t3 provider error: instance \"\(instance)\" reports an error status in T3 Code")
        }
        if provider.auth == "unauthenticated" {
            return refuse(.operatorAction, "t3 provider unauthenticated: instance \"\(instance)\" is not authenticated in T3 Code")
        }
        if !provider.models.isEmpty, !provider.models.contains(candidate.model) {
            return refuse(
                .configuration,
                "t3 model not listed: instance \"\(instance)\" does not list model \"\(candidate.model)\" in T3 Code"
            )
        }
        return nil
    }

    /// The Codex login gate (#493): the app's own poll found that the provider
    /// rejects this host's Codex login. T3 can go on reporting the instance as
    /// authenticated while every run fails, so this reading outranks it. Nil
    /// without a current refusal, or for a candidate that does not run on that
    /// login. Mirrors `codexLoginRefusal` in Go.
    static func codexLoginRefusal(
        candidate: BrokerCandidate,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        t3: [String: T3Liveness],
        now: Date
    ) -> Evaluation? {
        guard let login = oracle?.codexLogin, login.state == .refused, login.isCurrent(now: now) else { return nil }
        switch candidate.route {
        case .codex:
            break
        case .t3:
            let instance = policy.resolvedInstance(for: candidate)
            guard usesCodexLogin(instance: instance, policy: policy, home: login.home,
                                 provider: t3[instance]?.provider) else { return nil }
        case .native, .auto:
            return nil
        }
        var evaluation = Evaluation.unavailable(CodexLoginReading.refusalReason, resolution: .operatorAction)
        evaluation.providerRefused = true
        return evaluation
    }

    /// Whether a T3 instance runs on the login the app polls: the built-in
    /// `codex` instance, unless the policy gives it another driver or T3 names
    /// another Codex home for it. Mirrors `usesCodexLogin` in Go.
    static func usesCodexLogin(
        instance: String,
        policy: BrokerPolicy,
        home: String?,
        provider: T3Provider?
    ) -> Bool {
        guard instance == CodexLoginReading.t3Instance else { return false }
        if let driver = policy.t3Instances.first(where: { $0.id == instance })?.driver,
           driver != CodexLoginReading.t3Driver { return false }
        if let home, let other = provider?.codexHome, trimmedHome(home) != trimmedHome(other) { return false }
        return true
    }

    /// What `status` says about the Codex login itself.
    static func codexLoginStatus(_ login: CodexLoginReading?, now: Date) -> BrokerLoginStatus {
        guard let login, login.isCurrent(now: now) else { return .unknown }
        return BrokerLoginStatus(
            state: login.state == .ok ? .ok : .refused,
            source: .cliTokenPoll, checkedAt: login.checkedAt, now: now
        )
    }

    /// What `status` says about one T3 instance's login. An instance on the
    /// polled Codex login is `ok` only when that poll said so: T3 reports
    /// `authenticated` for a revoked login too (#493).
    static func loginStatus(
        instance: String,
        policy: BrokerPolicy,
        login: CodexLoginReading?,
        provider: T3Provider?,
        now: Date
    ) -> BrokerLoginStatus {
        let shared = usesCodexLogin(instance: instance, policy: policy, home: login?.home, provider: provider)
        let polled = shared ? codexLoginStatus(login, now: now) : .unknown
        if polled.state == .refused { return polled }
        let cached = provider.flatMap { $0.isStale(now: now) ? nil : $0 }
        func fromCache(_ state: BrokerLoginStatus.State) -> BrokerLoginStatus {
            BrokerLoginStatus(state: state, source: .t3Cache, checkedAt: cached?.checkedAt ?? now, now: now)
        }
        if cached?.auth == "unauthenticated" { return fromCache(.refused) }
        if shared { return polled }
        guard let cached else { return .unknown }
        return fromCache(cached.auth == "authenticated" ? .ok : .unknown)
    }

    private static func trimmedHome(_ path: String) -> String {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static func inferHealthRefusal(_ infer: T3Liveness) -> Evaluation {
        let why = "t3 unreachable: \(infer.why)"
        if infer.inferHealthOriginRejected {
            return .unavailable(why, resolution: .configuration)
        }
        return .unavailable(why, resolution: infer.unhealthyInferHTTPReply ? .operatorAction : nil)
    }

    private static func evaluateExisting(
        candidate: BrokerCandidate,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        block: BrokerOracleBlock,
        cooldowns: [String: Date],
        now: Date,
        t3: [String: T3Liveness]
    ) -> Evaluation {
        // A refused Codex login outranks even a cooldown: waiting clears the
        // cooldown and not the refusal, so the reason names the sign-in.
        if let refusal = codexLoginRefusal(
                candidate: candidate, policy: policy, oracle: oracle, t3: t3, now: now
            ) {
                return refusal
            }
        if let cooling = cooldownState(for: candidate, policy: policy, cooldowns: cooldowns, now: now) {
            return cooldownEvaluation(for: candidate, hit: cooling)
        }

        switch candidate.route {
        case .auto:
            return .unavailable("automatic model choice was not expanded")

        case .native:
            return evaluateNativePools(
                model: candidate.model,
                thresholds: policy.thresholds,
                block: block,
                rowState: oracle?.primaryAccount?.state,
                waiveFablePacing: policy.waivesFablePacing(accountID: oracle?.primaryAccount?.id, model: candidate.model, now: now),
                now: now
            )

        case .t3:
            // Fail closed: only an injected signal proving the local T3 server
            // is reachable makes this route available.
            let instance = policy.resolvedInstance(for: candidate)
            guard let liveness = t3[instance] else {
                return t3SignalAbsent(instance: instance, policy: policy)
            }
            guard liveness.reachable else {
                return t3Unreachable(liveness, instance: instance, policy: policy)
            }
            if let refusal = t3ProviderRefusal(
                candidate: candidate, instance: instance, provider: liveness.provider, now: now
            ) {
                return refusal
            }
            if candidate.id == "t3:pi/default" {
                guard let infer = t3[candidate.id] else {
                    return inferSignalAbsent(candidate)
                }
                guard infer.reachable else {
                    return inferHealthRefusal(infer)
                }
            }
            if let verdict = laneVerdict(for: candidate, policy: policy, oracle: oracle, now: now) {
                return verdict
            }
            if let blind = quotaBlindEvaluation(
                for: candidate,
                policy: policy,
                oracle: oracle,
                now: now,
                suffix: "t3 reachable, failing open"
            ) {
                // A mapped lane with no verdict fails OPEN like the native
                // oracle does: available, but the pick is quota-blind. Every
                // mapped lane is flagged, not just `.claudeAccount` ones — an
                // unflagged fail-open reports a quota-blind pick as verified.
                return blind
            }
            return .available("t3 reachable (\(liveness.why))")

        case .codex:
            // The lane oracle is the only proactive signal codex has; without a
            // verdict, cooldowns are what gate it.
            if let verdict = laneVerdict(for: candidate, policy: policy, oracle: oracle, now: now) {
                return verdict
            }
            if let blind = quotaBlindEvaluation(
                for: candidate,
                policy: policy,
                oracle: oracle,
                now: now,
                suffix: "failing open"
            ) {
                return blind
            }
            return .available("codex available (no cooldown)")
        }
    }

    /// The fail-open verdict for a candidate whose `usage_lanes` mapping exists
    /// but produced no judgement, or `nil` when the candidate is unmapped.
    ///
    /// An unmapped candidate deliberately gets no verdict here: mapping a lane
    /// is what declares "this candidate's headroom is knowable", so absence of
    /// a mapping is a policy gap, not a quota event (that gap is a separate
    /// problem — an edited chain silently orphans its lane).
    static func quotaBlindEvaluation(
        for candidate: BrokerCandidate,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        now: Date,
        suffix: String
    ) -> Evaluation? {
        guard let lane = policy.usageLane(for: candidate) else { return nil }
        guard laneSourceUnconfigured(for: candidate, policy: policy, oracle: oracle) else {
            // Name the cause when there is one. "No fresh data" is true of a
            // failed poll and of a merely old one, and the caller cannot act
            // on the two the same way: one clears itself, the other needs a
            // human. Reporting the union is what left agents asking the
            // operator what the message meant.
            if let fault = providerFault(for: candidate, policy: policy, oracle: oracle) {
                return .available(
                    failOpen: true,
                    resolution: .operatorAction,
                    "\(candidate.id) \(fault.reasonClause); \(suffix). \(fault.operatorRemedy)"
                )
            }
            return .available(
                failOpen: true,
                resolution: mappedQuotaAgeExceeded(
                    for: candidate, policy: policy, oracle: oracle, lane: lane, now: now
                ) ? .refresh : nil,
                "\(candidate.id) lane oracle has no fresh data; \(suffix)"
            )
        }
        return .available(
            failOpen: true,
            unconfigured: true,
            "\(candidate.id) lane has no configured quota source; \(suffix) unverified"
        )
    }

    /// Requires evidence from the observation the lane uses.
    private static func mappedQuotaAgeExceeded(
        for candidate: BrokerCandidate,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        lane: BrokerUsageLane,
        now: Date
    ) -> Bool {
        guard let oracle else { return false }
        let updated: Date?
        switch lane {
        case .claudeAccount(let accountId, let labelContains, let isPrimary):
            guard let row = claudeAccountRow(
                for: candidate, policy: policy, oracle: oracle,
                accountId: accountId, labelContains: labelContains, isPrimary: isPrimary
            ), row.state == .fresh, row.session != nil, row.weekly != nil else { return false }
            updated = row.lastUpdated
        case .chatGPT(let labelContains):
            guard oracle.chatGPTState == .fresh,
                  !matchedChatGPTRows(oracle.chatGPTRows, labelContains: labelContains).isEmpty
            else { return false }
            updated = oracle.chatGPTLastUpdated
        }
        guard let updated, let age = BrokerFreshness.age(since: updated, now: now) else { return false }
        return age > policy.thresholds.stalenessSeconds
    }

    /// Whether the quota source a candidate's lane maps to has **never**
    /// produced data on this machine, as opposed to being configured but stale
    /// or erroring.
    ///
    /// This is the capability signal the broker already owns. A `codex`
    /// candidate maps to a ChatGPT lane, and Codex CLI authenticates against a
    /// ChatGPT account, so "Pinemeter has never seen ChatGPT usage" is decent
    /// evidence that this machine has no Codex lane to route to. It is evidence,
    /// not proof — a user may run Codex without giving Pinemeter their ChatGPT
    /// session cookie — which is exactly why it only ever *demotes* a candidate
    /// below a verified one instead of removing it. If nothing else can serve
    /// the role, the candidate is still picked.
    ///
    /// `.error` and `.stale` are deliberately NOT unconfigured: both mean the
    /// account exists and a poll has succeeded at least once.
    ///
    /// This answers only with POSITIVE knowledge that a source is absent. Not
    /// knowing — no oracle pushed yet, no credential state — returns false.
    /// Demoting on ignorance is the same mistake as gating a route on a probe
    /// that cannot see it: it would silently reroute work during every launch
    /// window, before the first quota poll lands.
    static func laneSourceUnconfigured(
        for candidate: BrokerCandidate,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?
    ) -> Bool {
        // `native` is invocable by construction — the caller asking for a pick
        // is the harness that runs the Agent tool — so its capability is never
        // in question and a lane mapped to it must not demote it. The walk
        // never consults lanes for native either; this keeps the forced-degraded
        // pass consistent with it.
        guard candidate.route != .native else { return false }
        guard let lane = policy.usageLane(for: candidate) else { return false }
        guard let oracle else { return false }
        switch lane {
        case .chatGPT:
            // Credential presence beats data presence: `.unavailable` alone is
            // also what a configured machine reports before its first fetch.
            return oracle.chatGPTState == .unavailable && !oracle.chatGPTConfigured
        case .claudeAccount:
            // Deliberately NOT "the matcher resolved no row". An ambiguous
            // label, an `account_id` naming a row that no longer exists, and an
            // unbound second-account instance are all *misconfigurations* of a
            // machine that does have Claude accounts — the source exists, the
            // matcher just missed. Only a snapshot with no accounts at all
            // means there is nothing here to route to.
            return oracle.accounts.isEmpty
        }
    }

    /// Gates a native candidate on the primary account's pools.
    ///
    /// FAIL OPEN when the oracle is absent, stale, non-fresh, or missing session/weekly:
    /// the candidate stays available but the pick is flagged `degraded`, because
    /// it was made without trustworthy quota data.
    static func evaluateNativePools(
        model: String,
        thresholds: BrokerThresholds,
        block: BrokerOracleBlock,
        rowState: BrokerQuotaState?,
        waiveFablePacing: Bool = false,
        now: Date
    ) -> Evaluation {
        guard block.present else {
            return .available(failOpen: true, "oracle missing, failing open to native claude")
        }
        guard !block.stale else {
            guard let age = block.ageSeconds else {
                return .available(
                    failOpen: true,
                    "oracle timestamp missing or invalid, failing open to native claude"
                )
            }
            return .available(
                failOpen: true,
                resolution: rowState == .fresh ? .refresh : nil,
                "oracle stale (age \(percent(age))s > \(percent(thresholds.stalenessSeconds))s), failing open to native claude"
            )
        }
        guard rowState == .fresh else {
            return .available(
                failOpen: true,
                "oracle row state \(rowState?.rawValue ?? "unavailable"), failing open to native claude"
            )
        }
        guard let session = block.session, let weekly = block.weekly else {
            return .available(
                failOpen: true,
                "oracle present but session/weekly utilization missing, failing open to native claude"
            )
        }

        // Match only the model's own pool. Preserve the first refusal reason
        // while considering every blocked window for the retry guidance.
        let sonnet = model.hasPrefix("claude-sonnet-5") ? block.sonnet : nil
        let fable = model.hasPrefix("claude-fable-5") ? block.fable : nil
        let windows: [(label: String, used: Double?, cap: Double, resetAt: Date?)] = [
            ("native weekly", weekly, thresholds.weeklyPct, block.weeklyResetAt),
            ("native session", session, thresholds.sessionPct, block.sessionResetAt),
            ("native sonnet pool", sonnet, thresholds.sonnetWeeklyPct, block.sonnetResetAt),
            ("native fable pool", fable, thresholds.fableWeeklyPct, block.fableResetAt),
        ]
        if let verdict = quotaCapVerdict(windows, now: now) { return verdict }

        if let verdict = paceVerdict(
            label: "native weekly",
            utilization: weekly,
            resetAt: block.weeklyResetAt,
            windowDuration: Constants.Pacing.weeklyWindow,
            now: now
        ) { return verdict }
        if let verdict = paceVerdict(
            label: "native session",
            utilization: session,
            resetAt: block.sessionResetAt,
            windowDuration: Constants.Pacing.sessionWindow,
            now: now
        ) { return verdict }
        if let sonnet, let verdict = paceVerdict(
            label: "native sonnet pool",
            utilization: sonnet,
            resetAt: block.sonnetResetAt,
            windowDuration: Constants.Pacing.weeklyWindow,
            now: now
        ) { return verdict }
        if !waiveFablePacing, let fable, let verdict = paceVerdict(
            label: "native fable pool",
            utilization: fable,
            resetAt: block.fableResetAt,
            windowDuration: Constants.Pacing.weeklyWindow,
            now: now
        ) { return verdict }

        var why = "native weekly \(percent(weekly))% < \(percent(thresholds.weeklyPct))% ok"
        why += "; session \(percent(session))% ok"
        if let sonnet {
            why += "; sonnet \(percent(sonnet))% < \(percent(thresholds.sonnetWeeklyPct))% ok"
        }
        if let fable {
            why += "; fable \(percent(fable))% < \(percent(thresholds.fableWeeklyPct))% ok"
        }
        return .available(why)
    }

    // MARK: - Any-instance expansion

    /// Expands policy-only `auto` rows into every confirmed executable route.
    /// Explicit route rows keep their exact legacy behavior.
    static func expandingModelChoices(
        _ chain: [BrokerCandidate],
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        now: Date
    ) -> [BrokerCandidate] {
        chain.flatMap { choice -> [BrokerCandidate] in
            guard choice.route == .auto else {
                return expandingAnyInstance([choice], policy: policy, oracle: oracle, now: now)
            }

            let model = choice.model
            var seen = Set<String>()
            var routes: [BrokerCandidate] = []

            func append(_ candidate: BrokerCandidate) {
                let candidate = BrokerCandidate(
                    route: candidate.route,
                    instance: candidate.instance,
                    model: model,
                    effort: choice.effort
                )
                guard seen.insert(candidate.id).inserted else { return }
                routes.append(candidate)
            }

            if policy.agentModelAliases[model] != nil {
                append(BrokerCandidate(route: .native, model: model))
            }
            if policy.usageLanes["codex/\(model)"] != nil
                || policy.models[model]?.quota.map({ lane in
                    if case .chatGPT = lane { return true }
                    return false
                }) == true {
                append(BrokerCandidate(route: .codex, model: model))
            }
            // Unknown capability is not enough for automatic routing. Explicit
            // `t3:*` rows retain their fail-open treatment for legacy policies.
            for instance in policy.t3Instances where instance.detectedModels.contains(model) {
                append(BrokerCandidate(route: .t3, instance: instance.id, model: model))
            }

            return routes
        }
    }

    /// Replaces every `t3:*` candidate with one concrete candidate per eligible
    /// instance, most headroom first, leaving chain order untouched elsewhere.
    ///
    /// Headroom decides RANK only. An expanded candidate still passes through
    /// the same caller filter, cooldown gate and quota gates as a hand-written
    /// one, so the lane the oracle likes best can still lose to a cooldown the
    /// dispatcher recorded a second ago.
    ///
    /// An instance whose headroom is unknown — no lane, no bound account, stale
    /// or missing data — sorts last but is never dropped: unknown headroom is a
    /// reason to prefer a lane we can see, not a reason to refuse the work.
    /// Duplicate ids collapse to their earliest position, so a chain that both
    /// expands to an instance and names it explicitly ranks it once.
    static func expandingAnyInstance(
        _ chain: [BrokerCandidate],
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        now: Date
    ) -> [BrokerCandidate] {
        guard chain.contains(where: \.isAnyInstance) else { return chain }

        var seen = Set<String>()
        var expanded: [BrokerCandidate] = []

        func append(_ candidate: BrokerCandidate) {
            guard seen.insert(candidate.id).inserted else { return }
            expanded.append(candidate)
        }

        for candidate in chain {
            guard candidate.isAnyInstance else {
                append(candidate)
                continue
            }
            let ranked = policy.instances(serving: candidate.model)
                .enumerated()
                .map { order, instance -> (order: Int, candidate: BrokerCandidate, free: Double?) in
                    let pinned = candidate.pinned(to: instance.id)
                    return (
                        order,
                        pinned,
                        headroom(for: pinned, policy: policy, oracle: oracle, now: now)
                    )
                }
                // Sorted explicitly on the policy-order tiebreak: Swift's sort
                // is not stable, and two instances with identical headroom must
                // rank the same way on every decision or the audit trail reads
                // as churn.
                .sorted { lhs, rhs in
                    switch (lhs.free, rhs.free) {
                    case let (left?, right?):
                        return left == right ? lhs.order < rhs.order : left > right
                    case (.some, nil):
                        return true
                    case (nil, .some):
                        return false
                    case (nil, nil):
                        return lhs.order < rhs.order
                    }
                }
            for row in ranked { append(row.candidate) }
        }
        return expanded
    }

    /// Remaining headroom (0-100) on the lane a concrete candidate spends, or
    /// `nil` when nothing fresh covers it.
    ///
    /// Ordering only, and deliberately blunt: the WORST of the pools that gate
    /// this model, so an account with a nearly-spent weekly cannot outrank one
    /// with room just because its session window looks quiet. Same pools the
    /// gates read in ``laneVerdict``, so rank and availability never disagree
    /// about which number matters.
    static func headroom(
        for candidate: BrokerCandidate,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        now: Date
    ) -> Double? {
        guard let oracle else { return nil }
        let lane: BrokerUsageLane? = candidate.route == .native
            ? .claudeAccount(accountId: nil, labelContains: nil, isPrimary: true)
            : policy.usageLane(for: candidate)
        guard let lane else { return nil }
        let thresholds = policy.thresholds

        switch lane {
        case .claudeAccount(let accountId, let labelContains, let isPrimary):
            guard let row = claudeAccountRow(
                for: candidate,
                policy: policy,
                oracle: oracle,
                accountId: accountId,
                labelContains: labelContains,
                isPrimary: isPrimary
            ), row.state == .fresh,
               let lastUpdated = row.lastUpdated,
               BrokerFreshness.isFresh(
                lastUpdated,
                now: now,
                threshold: thresholds.stalenessSeconds
               ) else { return nil }
            var used = [row.session, row.weekly].compactMap { $0 }
            if candidate.model.contains("sonnet"), let sonnet = row.sonnet { used.append(sonnet) }
            if candidate.model.contains("fable"), let fable = row.fable { used.append(fable) }
            guard let worst = used.max() else { return nil }
            return 100 - worst

        case .chatGPT(let labelContains):
            guard oracle.chatGPTState == .fresh,
                  let lastUpdated = oracle.chatGPTLastUpdated,
                  BrokerFreshness.isFresh(
                      lastUpdated,
                      now: now,
                      threshold: thresholds.stalenessSeconds
                  ) else { return nil }
            let needle = labelContains?.lowercased()
            let used = oracle.chatGPTRows.compactMap { row -> Double? in
                guard let used = row.usedPercent else { return nil }
                guard let needle, !needle.isEmpty else { return used }
                return row.matchText.lowercased().contains(needle) ? used : nil
            }
            guard let worst = used.max() else { return nil }
            return 100 - worst
        }
    }

    /// When the durable quota behind a candidate expires: the soonest reset
    /// among the long windows that gate it, or `nil` when none is known.
    ///
    /// Long windows only. The 5-hour session window is excluded on purpose —
    /// it recycles several times a day, so it never holds quota that is lost
    /// unspent, and including it would drown the weekly signal every lane
    /// shares.
    static func expiringWindowResetAt(
        for candidate: BrokerCandidate,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        now: Date
    ) -> Date? {
        guard let oracle else { return nil }
        let lane: BrokerUsageLane? = candidate.route == .native
            ? .claudeAccount(accountId: nil, labelContains: nil, isPrimary: true)
            : policy.usageLane(for: candidate)
        guard let lane else { return nil }

        switch lane {
        case .claudeAccount(let accountId, let labelContains, let isPrimary):
            guard let row = claudeAccountRow(
                for: candidate,
                policy: policy,
                oracle: oracle,
                accountId: accountId,
                labelContains: labelContains,
                isPrimary: isPrimary
            ) else { return nil }
            var resets: [Date?] = [row.weeklyResetAt]
            if candidate.model.contains("sonnet") { resets.append(row.sonnetResetAt) }
            if candidate.model.contains("fable") { resets.append(row.fableResetAt) }
            return resets.compactMap { $0 }.filter { $0 > now }.min()

        case .chatGPT(let labelContains):
            let needle = labelContains?.lowercased()
            return oracle.chatGPTRows.compactMap { row -> Date? in
                guard let reset = row.resetAt, reset > now else { return nil }
                guard Self.isDurableWindow(row) else { return nil }
                guard let needle, !needle.isEmpty else { return reset }
                return row.matchText.lowercased().contains(needle) ? reset : nil
            }.min()
        }
    }

    /// Whether a ChatGPT row meters durable quota rather than a short window
    /// that recycles several times a day.
    ///
    /// Positive evidence is required. A row whose `windowSeconds` the server
    /// omitted is NOT assumed durable: the 5-hour row is exactly the one that
    /// arrives without a length (``ChatGPTAPIResponses`` falls back to the 5h
    /// role, and rows restored from a cache written before `window_seconds`
    /// existed carry none), so trusting the omission would let a window
    /// minutes from recycling divide the score and win every ranking.
    static func isDurableWindow(_ row: OracleSnapshot.ChatGPTRow) -> Bool {
        if let seconds = row.windowSeconds {
            return seconds >= Constants.Pacing.durableWindowFloor
        }
        switch row.windowRole {
        case .chatGPTWeekly, .chatGPTMonthly:
            return true
        case .chatGPT5h, .chatGPTPro, .chatGPTCodexSpark, nil:
            return false
        }
    }

    /// What equivalent routes are actually ordered on.
    ///
    /// With ``BrokerThresholds/preferExpiringQuota`` off this is plain
    /// headroom, the historical behaviour. With it on the headroom is divided
    /// by the hours left before it expires, which ranks the pools the way a
    /// perishable stock is spent: an account holding 60 points for 14 more
    /// hours (4.3/h) outranks one holding 80 points for six days (0.6/h),
    /// because only the first set of points is about to be lost. The division
    /// is self-limiting in principle: once the expiring account is spent down
    /// far enough, its rate falls below the durable one's and ranking swings
    /// back. In practice the quota ceilings usually remove that lane first, so
    /// the swing-back is a backstop rather than the common exit.
    ///
    /// The numerator is the worst pool gating the lane; the divisor is the
    /// soonest DURABLE reset. They can belong to different pools, so the score
    /// is an ordering signal, not a literal spend rate.
    ///
    /// An unknown or already-passed reset is treated as a full weekly window:
    /// least urgent, never most, so missing data cannot promote a lane.
    static func rankingScore(
        for candidate: BrokerCandidate,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        now: Date
    ) -> Double? {
        guard let headroom = headroom(for: candidate, policy: policy, oracle: oracle, now: now)
        else { return nil }
        guard policy.thresholds.preferExpiringQuota else { return headroom }

        let horizonHours = Constants.Pacing.weeklyWindow / 3600
        let hours: Double
        if let reset = expiringWindowResetAt(
            for: candidate, policy: policy, oracle: oracle, now: now
        ) {
            hours = min(
                max(reset.timeIntervalSince(now) / 3600, Constants.Pacing.minimumExpiryHours),
                horizonHours
            )
        } else {
            hours = horizonHours
        }
        return headroom / hours
    }

    /// Ranks every route for the same model by live quota capacity (see
    /// ``rankingScore``) while preserving the configured model priority.
    ///
    /// "The same model" means every occurrence in the chain, not only adjacent
    /// ones: a role ranks models, and a model's routes are interchangeable ways
    /// of running it. A chain of `[native/M, native/N, t3:*/M]` therefore ranks
    /// as M's routes by headroom, then N — the second M row is another route to
    /// M, not a rank below N. Ranking only contiguous runs instead would strand
    /// a T3 account that still has headroom behind a lower-priority model,
    /// which is exactly what
    /// `test_equivalentRoutesUseTheAccountWithTheMostHeadroomForEveryClaudeModel`
    /// forbids. The order of DISTINCT models is what stays fixed.
    static func rankingEquivalentCandidatesByHeadroom(
        _ candidates: [BrokerCandidate],
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        now: Date
    ) -> [BrokerCandidate] {
        var modelOrder: [String] = []
        var candidatesByModel: [String: [BrokerCandidate]] = [:]
        for candidate in candidates {
            if candidatesByModel[candidate.model] == nil {
                modelOrder.append(candidate.model)
            }
            candidatesByModel[candidate.model, default: []].append(candidate)
        }

        return modelOrder.flatMap { model in
            let group = candidatesByModel[model, default: []]
            return group.enumerated().sorted { left, right in
                let leftScore = rankingScore(
                    for: left.element, policy: policy, oracle: oracle, now: now
                )
                let rightScore = rankingScore(
                    for: right.element, policy: policy, oracle: oracle, now: now
                )
                switch (leftScore, rightScore) {
                case let (leftValue?, rightValue?):
                    return leftValue == rightValue
                        ? left.offset < right.offset
                        : leftValue > rightValue
                case (.some, nil):
                    return true
                case (nil, .some):
                    return false
                case (nil, nil):
                    return left.offset < right.offset
                }
            }.map(\.element)
        }
    }

    // MARK: - Lane oracle

    /// Cross-account quota verdict for a non-native candidate.
    ///
    /// Returns `nil` when no verdict is possible — no mapping, no matching row,
    /// or no fresh data. Lane matching is a pure tightening: real quota data
    /// blocks a capped lane sooner, but its absence never blocks anything the
    /// cooldowns would allow.
    ///
    /// That holds for this function only. A nil verdict is not outcome-neutral
    /// further up: ``laneSourceUnconfigured`` can rank the candidate below a
    /// source-verified one, and the forced-degraded fallback prefers a
    /// configured lane. Neither path makes a candidate *unavailable*.
    static func laneVerdict(
        for candidate: BrokerCandidate,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        now: Date
    ) -> Evaluation? {
        guard let lane = policy.usageLane(for: candidate), let oracle else { return nil }
        let thresholds = policy.thresholds

        switch lane {
        case .claudeAccount(let accountId, let labelContains, let isPrimary):
            guard let row = claudeAccountRow(
                for: candidate,
                policy: policy,
                oracle: oracle,
                accountId: accountId,
                labelContains: labelContains,
                isPrimary: isPrimary
            ), row.state == .fresh,
               let lastUpdated = row.lastUpdated,
               BrokerFreshness.isFresh(
                lastUpdated,
                now: now,
                threshold: thresholds.stalenessSeconds
               ) else { return nil }
            guard let session = row.session, let weekly = row.weekly else {
                return .available(
                    failOpen: true,
                    "\(candidate.id) account \"\(row.label)\" session/weekly utilization missing; failing open"
                )
            }

            let isFable = candidate.model.contains("fable")
            let isSonnet = candidate.model.contains("sonnet")
            let prefix = "\(candidate.id) account \"\(row.label)\""
            let windows: [(label: String, used: Double?, cap: Double, resetAt: Date?)] = [
                ("\(prefix) weekly", weekly, thresholds.weeklyPct, row.weeklyResetAt),
                ("\(prefix) session", session, thresholds.sessionPct, row.sessionResetAt),
                ("\(prefix) sonnet pool", isSonnet ? row.sonnet : nil, thresholds.sonnetWeeklyPct, row.sonnetResetAt),
                ("\(prefix) fable pool", isFable ? row.fable : nil, thresholds.fableWeeklyPct, row.fableResetAt),
            ]
            if let verdict = quotaCapVerdict(windows, now: now) { return verdict }

            if let verdict = paceVerdict(
                label: "\(candidate.id) account \"\(row.label)\" weekly",
                utilization: weekly,
                resetAt: row.weeklyResetAt,
                windowDuration: Constants.Pacing.weeklyWindow,
                now: now
            ) { return verdict }
            if let verdict = paceVerdict(
                label: "\(candidate.id) account \"\(row.label)\" session",
                utilization: session,
                resetAt: row.sessionResetAt,
                windowDuration: Constants.Pacing.sessionWindow,
                now: now
            ) { return verdict }
            if isSonnet, let sonnet = row.sonnet, let verdict = paceVerdict(
                label: "\(candidate.id) account \"\(row.label)\" sonnet pool",
                utilization: sonnet,
                resetAt: row.sonnetResetAt,
                windowDuration: Constants.Pacing.weeklyWindow,
                now: now
            ) { return verdict }
            if isFable, !policy.waivesFablePacing(accountID: row.id, model: candidate.model, now: now),
               let fable = row.fable, let verdict = paceVerdict(
                label: "\(candidate.id) account \"\(row.label)\" fable pool",
                utilization: fable,
                resetAt: row.fableResetAt,
                windowDuration: Constants.Pacing.weeklyWindow,
                now: now
            ) { return verdict }

            var why = "\(candidate.id) account \"\(row.label)\" weekly \(percent(weekly))% ok"
            if isFable, let fable = row.fable {
                why += "; fable \(percent(fable))% < \(percent(thresholds.fableWeeklyPct))% ok"
            }
            return .available(why)

        case .chatGPT(let labelContains):
            guard oracle.chatGPTState == .fresh,
                  let lastUpdated = oracle.chatGPTLastUpdated,
                  BrokerFreshness.isFresh(
                      lastUpdated,
                      now: now,
                      threshold: thresholds.stalenessSeconds
                  ) else { return nil }
            let rows = matchedChatGPTRows(oracle.chatGPTRows, labelContains: labelContains)
            guard let worst = rows.max(by: { ($0.usedPercent ?? 0) < ($1.usedPercent ?? 0) }),
                  let used = worst.usedPercent
            else { return nil }

            // Several matched rows (e.g. "Codex" + "Codex Tasks") gate on the
            // WORST one: if any shared window is capped, the lane is capped.
            if used >= thresholds.chatgptWeeklyPct {
                let head = "\(candidate.id) chatgpt \"\(worst.label)\" \(percent(used))% >= \(percent(thresholds.chatgptWeeklyPct))%"
                // Prepaid credits fund a capped window while the balance is
                // above the reserve. Every capped row must be spendable: two
                // accounts can match one lane, and one of them out of credits
                // caps the lane. The worst row is judged first, then the
                // others in row order.
                let capped = rows.filter { ($0.usedPercent ?? 0) >= thresholds.chatgptWeeklyPct }
                let verdicts = ([worst] + capped).map {
                    BrokerCreditSpendability.evaluate($0.credits, reservePct: thresholds.chatgptCreditReservePct)
                }
                guard let blocking = verdicts.first(where: { $0.state != .spendable }) else {
                    return .available("\(head) credit-funded: \(verdicts[0].detail)")
                }
                if blocking.state == .atReserve {
                    return .atCreditReserve("\(head); credits at reserve: \(blocking.detail)", resolution: .operatorAction)
                }
                let futureResets = capped.compactMap(\.resetAt).filter { $0 > now }
                // The reading is fresh and only reserve-eligible routes reach
                // this gate, so only the separate last-known hold can still apply.
                guard verdicts.allSatisfy({ $0.state == .none }),
                      futureResets.count == capped.count,
                      lastKnownReserve(for: candidate, thresholds: thresholds, oracle: oracle,
                                       labelContains: labelContains, now: now) == nil
                else { return .unavailable(head) }
                return .unavailable(head, resolution: futureResets.max().flatMap(retryAtResolution))
            }
            return .available(
                "\(candidate.id) chatgpt \"\(worst.label)\" \(percent(used))% < \(percent(thresholds.chatgptWeeklyPct))% ok"
            )
        }
    }

    /// The rows a ChatGPT lane gates on, in row order: a used percent is
    /// present and the lane's label needle matches.
    static func matchedChatGPTRows(
        _ rows: [OracleSnapshot.ChatGPTRow], labelContains: String?
    ) -> [OracleSnapshot.ChatGPTRow] {
        let needle = labelContains?.lowercased()
        return rows.filter { row in
            guard row.usedPercent != nil else { return false }
            guard let needle, !needle.isEmpty else { return true }
            return row.matchText.lowercased().contains(needle)
        }
    }

    /// Holds a ChatGPT lane on its last known rows while the reading is not
    /// fresh, or returns `nil`. The fresh gate owns a fresh reading.
    ///
    /// Without it a stale or failed reading fails open, and work spends below
    /// a reserve that was known before the data went stale. A row counts while
    /// its window has not reset: until `resetAt`, or for the row's own window
    /// after the reading when it carries no reset time. Any such row whose
    /// credits are at the reserve holds the lane, whatever its used percent,
    /// because the window can pass the cap unseen. The reserve percent is the
    /// current one.
    ///
    /// Only the routes whose fresh gate reads the lane are held. The worst row
    /// (first maximum) is named and judged first, then the rows in row order.
    ///
    /// The last known rows of an account that is not polled are judged after
    /// the main rows, whatever the freshness of the reading (`lastKnownReserve`).
    static func staleCreditReserve(
        for candidate: BrokerCandidate,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        now: Date
    ) -> Evaluation? {
        creditReserveHold(for: candidate, policy: policy, oracle: oracle, now: now)?.evaluation
    }

    /// `staleCreditReserve` with the source of the hold: `staleReading` is
    /// true when the main rows of a reading that is not fresh hold the lane,
    /// and false when only the last known list does.
    static func creditReserveHold(
        for candidate: BrokerCandidate,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?,
        now: Date
    ) -> (evaluation: Evaluation, staleReading: Bool)? {
        guard let oracle, case .chatGPT(let labelContains)? = policy.usageLane(for: candidate),
              candidate.route == .codex || candidate.route == .t3 else { return nil }
        // The hold on the main rows wins, so its result and text are unchanged.
        if let held = staleReadingReserve(for: candidate, policy: policy, oracle: oracle, labelContains: labelContains, now: now) {
            return (held, true)
        }
        return lastKnownReserve(for: candidate, thresholds: policy.thresholds, oracle: oracle,
                                labelContains: labelContains, now: now).map { ($0, false) }
    }

    /// Judges the main rows of a reading that is not fresh.
    private static func staleReadingReserve(
        for candidate: BrokerCandidate,
        policy: BrokerPolicy,
        oracle: OracleSnapshot,
        labelContains: String?,
        now: Date
    ) -> Evaluation? {
        let thresholds = policy.thresholds
        let fresh = oracle.chatGPTState == .fresh && oracle.chatGPTLastUpdated.map {
            BrokerFreshness.isFresh($0, now: now, threshold: thresholds.stalenessSeconds)
        } == true
        guard !fresh else { return nil }

        let trusted = matchedChatGPTRows(oracle.chatGPTRows, labelContains: labelContains).filter { row in
            let expiry = row.resetAt ?? oracle.chatGPTLastUpdated?
                .addingTimeInterval(TimeInterval(BrokerPoolPricing.windowSeconds(row)))
            return expiry.map { $0 > now } ?? false
        }
        guard let worst = trusted.max(by: { ($0.usedPercent ?? 0) < ($1.usedPercent ?? 0) }),
              let used = worst.usedPercent,
              let blocking = ([worst] + trusted).lazy
                .map({ BrokerCreditSpendability.evaluate($0.credits, reservePct: thresholds.chatgptCreditReservePct) })
                .first(where: { $0.state == .atReserve })
        else { return nil }

        var why = "\(candidate.id) chatgpt \"\(worst.label)\" \(percent(used))%"
        if used >= thresholds.chatgptWeeklyPct {
            why += " >= \(percent(thresholds.chatgptWeeklyPct))%"
        }
        why += "; credits at reserve: \(blocking.detail); last known, "
        if let fault = providerFault(for: candidate, policy: policy, oracle: oracle) {
            // No closing full stop: `buildReason` can append ", routing to <route>".
            let remedy = fault.operatorRemedy
            why += "\(fault.reasonClause). \(remedy.hasSuffix(".") ? String(remedy.dropLast()) : remedy)"
        } else {
            why += "ChatGPT reading is stale"
        }
        return .atCreditReserve(why)
    }

    /// Holds a ChatGPT lane on `OracleSnapshot.chatGPTLastKnownRows`: the last
    /// known rows of an account that is not in the main reading, for example
    /// one whose poll fails after a daemon restart while another account polls
    /// correctly. It is the only reader of that list, and the freshness of the
    /// main reading does not matter to it.
    ///
    /// A row counts while its window has not reset: until `resetAt`, with or
    /// without a reading time, or for the row's own window after a finite
    /// `lastKnownAt` when it carries no reset time. A row with neither time
    /// never counts. This is the rule of the hold on the main rows, with the
    /// row's own reading time in place of the main reading's. The match, the
    /// judging order and the reserve percent are those of the hold on the main
    /// rows. The text names the worst row and carries no cap clause, because
    /// the hold does not depend on the used percent.
    private static func lastKnownReserve(
        for candidate: BrokerCandidate,
        thresholds: BrokerThresholds,
        oracle: OracleSnapshot,
        labelContains: String?,
        now: Date
    ) -> Evaluation? {
        let trusted = matchedChatGPTRows(oracle.chatGPTLastKnownRows, labelContains: labelContains).filter { row in
            let readAt = row.lastKnownAt.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0 : nil }
            let expiry = row.resetAt ?? readAt?.addingTimeInterval(TimeInterval(BrokerPoolPricing.windowSeconds(row)))
            return expiry.map { $0 > now } ?? false
        }
        guard let worst = trusted.max(by: { ($0.usedPercent ?? 0) < ($1.usedPercent ?? 0) }),
              let used = worst.usedPercent,
              let blocking = ([worst] + trusted).lazy
                .map({ BrokerCreditSpendability.evaluate($0.credits, reservePct: thresholds.chatgptCreditReservePct) })
                .first(where: { $0.state == .atReserve })
        else { return nil }
        return .atCreditReserve(
            "\(candidate.id) chatgpt \"\(worst.label)\" \(percent(used))%; credits at reserve: \(blocking.detail)"
                + "; last known reading, account not polled")
    }

    /// The pacing verdict for one quota pool, or `nil` when the pool is pacing
    /// acceptably or carries no reset time.
    ///
    /// The verdict demotes: pacing means the lane is spending its window faster
    /// than the window can sustain, which is only meaningful next to a lane
    /// that is not. Refusing the lane outright made every Claude candidate
    /// unavailable whenever one account was ahead of pace, and the forced
    /// fallback then handed back the very candidate it had just rejected —
    /// the same route, reported as degraded. The fixed utilization ceilings
    /// above this check are what actually refuse an exhausted lane.
    ///
    /// Shares `UsageLimit.isAtRisk` with the menu bar card so the badge and the
    /// routing decision never disagree, which also means it inherits that
    /// method's clamped divisor: a window that has only just opened does not
    /// demote a lane on a ratio computed from a few minutes of history.
    static func paceVerdict(
        label: String,
        utilization: Double,
        resetAt: Date?,
        windowDuration: TimeInterval,
        now: Date
    ) -> Evaluation? {
        guard let resetAt,
              UsageLimit(utilization: utilization, resetAt: resetAt)
                .isAtRisk(windowDuration: windowDuration, now: now) else { return nil }
        return .paced("\(label) pacing risk")
    }

    /// Resolves the Claude account row a lane gates on.
    ///
    /// Precedence: the resolved T3 instance's bound account id (the in-app
    /// binding the editor writes), then the matcher's explicit id, then a
    /// case-insensitive label match, then the primary flag — and the primary
    /// flag only when it selects exactly one row.
    static func claudeAccountRow(
        for candidate: BrokerCandidate,
        policy: BrokerPolicy,
        oracle: OracleSnapshot,
        accountId: String?,
        labelContains: String?,
        isPrimary: Bool?
    ) -> OracleSnapshot.AccountRow? {
        if candidate.route == .t3 {
            let instance = policy.resolvedInstance(for: candidate)
            if let bound = policy.t3Instances.first(where: { $0.id == instance })?.boundAccountId,
               !bound.isEmpty {
                return oracle.accounts.first { $0.id == bound }
            }
        }
        if let accountId, !accountId.isEmpty {
            return oracle.accounts.first { $0.id == accountId }
        }
        if let labelContains, !labelContains.isEmpty {
            let needle = labelContains.lowercased()
            let matches = oracle.accounts.filter { $0.label.lowercased().contains(needle) }
            return matches.count == 1 ? matches[0] : nil
        }
        if let isPrimary {
            let flagged = oracle.accounts.filter { $0.isPrimary == isPrimary }
            return flagged.count == 1 ? flagged[0] : nil
        }
        return nil
    }

    /// Why a candidate's quota source is not answering, when the cause is a
    /// broken provider rather than an absent or merely old reading.
    ///
    /// Two consumers read this and must never disagree: the reason text the
    /// calling agent renders verbatim, and the title on the degraded-pick
    /// modal. Deriving it twice is how they drift, so it is derived here.
    ///
    /// Only `.error` counts. `.stale` and `.unavailable` are deliberately not
    /// faults: stale means the account answered recently and waiting fixes it,
    /// and unavailable means this machine has never fetched, which is an
    /// unconfigured lane rather than a broken one. Reporting either as a
    /// disconnect would send the operator to reconnect an account that is fine.
    /// This mirrors the rule the rest of the walk already follows -- not
    /// knowing is never evidence.
    static func providerFault(
        for candidate: BrokerCandidate,
        policy: BrokerPolicy,
        oracle: OracleSnapshot?
    ) -> BrokerProviderFault? {
        guard let oracle, let lane = policy.usageLane(for: candidate) else { return nil }

        switch lane {
        case .chatGPT:
            return oracle.chatGPTState == .error ? .chatGPTDisconnected : nil

        case .claudeAccount(let accountId, let labelContains, let isPrimary):
            guard let row = claudeAccountRow(
                for: candidate,
                policy: policy,
                oracle: oracle,
                accountId: accountId,
                labelContains: labelContains,
                isPrimary: isPrimary
            ), row.state == .error else { return nil }
            return .claudeAccountDisconnected(label: row.label)
        }
    }

    /// Percentages read better without a trailing `.0` in reasons.
    static func percent(_ value: Double) -> String {
        guard value.isFinite else { return "\(value)" }
        return value == value.rounded() ? String(Int(value)) : String(value)
    }

    /// A cooldown entry that is still in the future, with the key that matched.
    struct CooldownHit: Equatable {
        let key: String
        let availableAt: Date
    }

    /// Cooldown keys in precedence order: the full candidate id (so a qualified
    /// lane cools alone), then — for t3 — the instance-resolved id (t3-dispatch
    /// knows only the instance+model it dispatched to, never which candidate id
    /// ranked it), then the bare route (`t3` cools every t3 lane).
    static func cooldownKeys(for candidate: BrokerCandidate, policy: BrokerPolicy) -> [String] {
        var keys = [candidate.id]
        if candidate.route == .t3 {
            let resolved = "t3:\(policy.resolvedInstance(for: candidate))/\(candidate.model)"
            if resolved != candidate.id {
                keys.append(resolved)
            }
        }
        keys.append(candidate.route.rawValue)
        return keys
    }

    /// An entry cools iff its `availableAt` is in the future relative to the
    /// injected clock. Past entries self-expire — there is no cleanup pass.
    static func cooldownState(
        for candidate: BrokerCandidate,
        policy: BrokerPolicy,
        cooldowns: [String: Date],
        now: Date
    ) -> CooldownHit? {
        for key in cooldownKeys(for: candidate, policy: policy) {
            guard let availableAt = cooldowns[key], availableAt > now else { continue }
            return CooldownHit(key: key, availableAt: availableAt)
        }
        return nil
    }

    private static func cooldownEvaluation(for candidate: BrokerCandidate, hit: CooldownHit) -> Evaluation {
        .unavailable(
            "\(candidate.id) in cooldown until \(iso8601(hit.availableAt)) (key \(hit.key))",
            resolution: retryAtResolution(hit.availableAt)
        )
    }

    private static func quotaCapVerdict(
        _ windows: [(label: String, used: Double?, cap: Double, resetAt: Date?)], now: Date
    ) -> Evaluation? {
        let blocked = windows.compactMap { window -> (label: String, used: Double, cap: Double, resetAt: Date?)? in
            guard let used = window.used, used >= window.cap else { return nil }
            return (window.label, used, window.cap, window.resetAt)
        }
        if let first = blocked.first {
            let futureResets = blocked.compactMap(\.resetAt).filter { $0 > now }
            let resolution = futureResets.count == blocked.count
                ? futureResets.max().flatMap(retryAtResolution)
                : nil
            return .unavailable(
                "\(first.label) \(percent(first.used))% >= \(percent(first.cap))%",
                resolution: resolution
            )
        }
        return nil
    }

    private static func retryAtResolution(_ deadline: Date) -> BrokerCandidateResolution? {
        let retryAt = Date(timeIntervalSinceReferenceDate: deadline.timeIntervalSinceReferenceDate.rounded(.up))
        return iso8601(retryAt).utf8.count == 20 ? .retryAt(retryAt) : nil
    }

    static func iso8601(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    // MARK: - Structural caller filter

    private static func callerFilteredRow(_ candidate: BrokerCandidate, why: String) -> BrokerCandidateTried {
        .init(candidate: candidate.id, available: false, callerFiltered: true, why: why, resolution: .configuration)
    }

    /// The caller's structural allowances, resolved once per decision.
    ///
    /// These are never quota events: a Codex session can invoke only its own
    /// native child agents, so handing it a Claude-native pick is a defect, not
    /// a routing preference.
    /// Filtered candidates are excluded from the forced-degraded fallback too.
    struct CallerFilter {
        let caller: String
        /// `nil` means the policy declares no callers — every route is allowed.
        let allowedRoutes: Set<BrokerPolicy.Route>?
        let deniedCandidates: Set<String>
        let deniedInstances: Set<String>

        init(caller: String, policy: BrokerPolicy) throws {
            self.caller = caller
            guard !policy.callers.isEmpty else {
                allowedRoutes = nil
                deniedCandidates = []
                deniedInstances = []
                return
            }
            guard let declared = policy.callers[caller] else {
                // Fail loud: a typo'd caller must never silently gain all routes.
                throw BrokerError.unknownCaller(
                    caller: caller,
                    known: policy.callers.keys.sorted()
                )
            }
            allowedRoutes = Set(declared.routes)
            deniedCandidates = Set(declared.denyCandidates.map(\.id))
            deniedInstances = Set(declared.denyInstances)
        }

        /// The reason this candidate is structurally out of reach, or `nil`.
        func rejection(for candidate: BrokerCandidate, policy: BrokerPolicy) -> String? {
            if let allowedRoutes, !allowedRoutes.contains(candidate.route) {
                return "route \"\(candidate.route.rawValue)\" not invocable by caller \"\(caller)\""
            }
            if deniedCandidates.contains(candidate.id) {
                return "candidate \"\(candidate.id)\" denied for caller \"\(caller)\""
            }
            if candidate.route == .t3 {
                // Judged on the RESOLVED instance so a new model, or an
                // instance_by_model entry, cannot silently reopen the deny.
                let instance = policy.resolvedInstance(for: candidate)
                if deniedInstances.contains(instance) {
                    return "t3 instance \"\(instance)\" denied for caller \"\(caller)\""
                }
                if policy.isT3ModelDisabled(candidate.model, on: instance) {
                    return "model disabled on t3 instance \"\(instance)\""
                }
            }
            return nil
        }
    }

    /// The agent alias used for native invocations, if the policy defines one.
    static func agentModel(for candidate: BrokerCandidate, policy: BrokerPolicy) -> String? {
        guard candidate.route == .native else { return nil }
        return policy.agentModelAliases[candidate.model]
    }

    /// Static lane mapping (D-13), used only as an invocation hint (D-14).
    /// Mirrors engine.T3RoleFor in the Go daemon.
    static func t3Role(for role: String) -> String {
        let t3RoleByLane = [
            "explore": "research", "research": "research",
            "planning": "design", "design": "design",
            "review": "review",
            "verification": "test",
            "execution": "implementation", "standard": "implementation", "heavy": "implementation",
        ]
        return t3RoleByLane[BrokerPolicy.roleAliases[role] ?? role] ?? "general"
    }

    /// How the caller should invoke this candidate. The candidate's effort
    /// rides along untouched — no gate reads it.
    static func invocation(
        for candidate: BrokerCandidate,
        caller: String,
        policy: BrokerPolicy,
        executionContext: BrokerExecutionContext? = nil,
        t3Role: String? = nil
    ) -> BrokerInvocation {
        switch candidate.route {
        case .auto:
            preconditionFailure("automatic model choice must be expanded before invocation")
        case .native:
            return .agent(
                model: policy.agentModelAliases[candidate.model] ?? candidate.model,
                effort: candidate.effort
            )
        case .codex:
            return caller == "codex"
                ? .agent(model: candidate.model, effort: candidate.effort)
                : .codexExec(model: candidate.model, effort: candidate.effort)
        case .t3:
            if executionContext == .t3ExistingThread {
                return .t3ExistingThread(
                    model: candidate.model, instanceId: policy.resolvedInstance(for: candidate), effort: candidate.effort
                )
            }
            if executionContext == .t3Child {
                return .t3Delegate(
                    model: candidate.model,
                    instanceId: policy.resolvedInstance(for: candidate),
                    effort: candidate.effort,
                    t3Role: t3Role
                )
            }
            return .t3Dispatch(
                model: candidate.model,
                instanceId: policy.resolvedInstance(for: candidate),
                effort: candidate.effort
            )
        }
    }

    /// Projects the primary account's row into the decision's `oracle` block.
    static func oracleBlock(
        from snapshot: OracleSnapshot?,
        thresholds: BrokerThresholds,
        now: Date
    ) -> BrokerOracleBlock {
        guard let snapshot, let row = snapshot.primaryAccount else { return .absent }
        let ageSeconds = row.lastUpdated.flatMap { BrokerFreshness.age(since: $0, now: now) }
        let stale = ageSeconds.map { $0 > thresholds.stalenessSeconds } ?? true
        return BrokerOracleBlock(
            present: true,
            stale: stale,
            ageSeconds: ageSeconds,
            session: row.session,
            weekly: row.weekly,
            sonnet: row.sonnet,
            fable: row.fable,
            sessionResetAt: row.sessionResetAt,
            weeklyResetAt: row.weeklyResetAt,
            sonnetResetAt: row.sonnetResetAt,
            fableResetAt: row.fableResetAt,
            chatGPTRows: snapshot.chatGPTRows,
            chatGPTLastKnownRows: snapshot.chatGPTLastKnownRows
        )
    }
}
