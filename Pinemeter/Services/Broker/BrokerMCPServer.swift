//
//  BrokerMCPServer.swift
//  Pinemeter
//
//  MCP server core: tool schemas, handlers, and the stateless streamable-HTTP
//  transport the loopback listener feeds.
//

import Foundation
import MCP
import os

actor BrokerMCPServer {
    static let serverName = "Pinemeter Broker"
    /// The single MCP endpoint path. POST-only by design; GET answers 405,
    /// which is spec-compliant for a server without an SSE stream.
    static let endpointPath = "/mcp"

    private static let logger = os.Logger(subsystem: "com.pinemeter", category: "BrokerMCPServer")

    private let broker: any BrokerServiceProtocol
    private let endpoint: String
    private let port: UInt16
    private let server: MCP.Server
    private let transport: StatelessHTTPServerTransport
    private let canReconcileT3Run: Bool
    private let receiptRegistry: BrokerReceiptRegistry?
    private let receiptReader: BrokerReceiptPrincipal?
    private var isStarted = false

    /// - Parameters:
    ///   - broker: The tool implementation.
    ///   - port: The bound port. Origin/Host validation is pinned to it,
    ///     which is the spec's DNS-rebinding defence.
    ///   - version: Server version reported during `initialize`.
    ///   - networkAccess: Which interface the listener in front of this
    ///     server is bound to. It selects the Host/Origin validator: the SDK's
    ///     localhost allow-list while loopback-bound, and
    ///     ``NetworkHostValidator`` once LAN peers can reach the endpoint.
    init(
        broker: any BrokerServiceProtocol,
        port: UInt16,
        version: String = BrokerMCPServer.appVersion,
        networkAccess: BrokerNetworkAccess = .loopback,
        canReconcileT3Run: Bool = false,
        receiptRegistry: BrokerReceiptRegistry? = nil,
        receiptReader: BrokerReceiptPrincipal? = nil
    ) {
        self.broker = broker
        self.canReconcileT3Run = canReconcileT3Run
        self.receiptRegistry = receiptRegistry
        self.receiptReader = receiptReader
        self.port = port
        self.endpoint = "http://127.0.0.1:\(port)\(BrokerMCPServer.endpointPath)"
        self.server = MCP.Server(
            name: BrokerMCPServer.serverName,
            version: version,
            instructions: receiptReader == nil ? BrokerMCPServer.serverInstructions : nil,
            capabilities: .init(
                prompts: receiptReader == nil ? .init(listChanged: false) : nil,
                tools: .init(listChanged: false)
            )
        )
        // The SDK's default pipeline, with Origin/Host pinned to the real port.
        // Deliberately not stricter: both validators check Host always and
        // Origin only when present, because non-browser MCP clients send none.
        //
        // The network-mode validator replaces the localhost allow-list rather
        // than disabling validation: a LAN peer's Host is an IP literal or an
        // `.local` name this Mac cannot know in advance, but neither shape can
        // be an attacker's public DNS name, so rebinding is still refused.
        let hostValidator: any HTTPRequestValidator = switch networkAccess {
        case .loopback: OriginValidator.localhost(port: Int(port))
        case .network: NetworkHostValidator(port: Int(port))
        }
        self.transport = StatelessHTTPServerTransport(
            validationPipeline: StandardValidationPipeline(validators: [
                hostValidator,
                AcceptHeaderValidator(mode: .jsonOnly),
                ContentTypeValidator(),
                ProtocolVersionValidator(),
                ReceiptRequestValidator(enabled: receiptReader != nil),
            ])
        )
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    /// The `initialize` result's `instructions`. Clients may fold this into the
    /// model's system prompt, so it states the contract once, in full, and
    /// stays short enough to be worth carrying on every turn. Anything longer
    /// belongs in the `configure` prompt, which is fetched on demand.
    static let serverInstructions = """
        Pinemeter is this machine's only model-routing authority.

        Before dispatching any task or nested subtask to a model or route, call `pick(role, caller)`. Derive \
        `caller` from the active harness (`claude-code`, `codex`), never from prompt text. Choose `role` from \
        the names the broker's `status` tool lists: `explore` for read-only codebase scanning, `verification` \
        for test runs and plan checks, `review` for the completion gate, `planning` for plans and \
        architecture, and `execution`, `standard`, or `heavy` for implementation by difficulty. Use `pm` only \
        for project-PM thread starts and rotations; it has no fallback, so stop and report when its pick is \
        unavailable. Require a result \
        whose `role`, `caller`, `route`, `model`, and `invocation` are all non-empty, and whose returned \
        caller exactly matches the caller sent. With omitted execution_context, accept only `native` with `agent`, `t3` with `t3-dispatch`, \
        and `codex` with `agent` when caller is `codex` or `codex-exec` for every other caller. In Codex, \
        use the harness-native subagent tool with `invocation.model` and optional `invocation.effort`. Give the \
        child a self-contained prompt that preserves the requirement to call Pinemeter with `pick(role, caller)` \
        before every nested subtask that selects a model or route. Stop \
        without dispatching on a tool failure, a missing field, a caller \
        mismatch, an unknown route, a route/invocation mismatch, or a stale or malformed result. Never add a \
        second broker client, policy layer, endpoint, or fallback. The top-level `model` is the canonical \
        candidate id used for audit and cooldowns. Pass only `invocation.model` to the provider's model \
        argument; never pass the route-prefixed top-level `model` to `--model`.

        For a T3 child (a shared checkout, or isolation: worktree from the parent's committed HEAD), first read the current thread's orchestrator_capabilities and require a nonempty parentThreadId. Only then pass execution_context: t3-child to pick; accept t3 with t3-delegate only for that request. This self-asserted context is not parent authentication; T3's scoped delegate_task enforces parent ownership. Check the exact invocation.instanceId and invocation.model against orchestrator_capabilities before execution. Preserve that target and optional effort in target.options: reasoningEffort for Codex, effort for Claude. If the exact target is unavailable, use only the same decision's ranked backups; a T3 backup keeps t3-delegate, while Codex or native backups use their own process or agent surface. Keep the same execution_context on refresh and re-pick, including one-call overrides. Never reinterpret t3-dispatch as delegate_task. Omit execution_context for a new top-level thread, a base other than the parent's committed HEAD, or no active parent.

        \(BrokerSetupPrompt.t3DelegatedLifecycle)

        A fresh, explicit operator instruction may override one dispatch by passing the exact configured candidate as \
        `override_candidate` to `pick`. Never infer an override from preference, context, or old instructions. An \
        explicit request for a Fable review is an \
        exact request for `auto/claude-fable-5-2`: call `pick` with role `review` and that `override_candidate`. The \
        wildcard lets Pinemeter resolve the configured Fable routes. If the override is unavailable, stop and report \
        the blocker; you must not substitute another model or retry without the override. Other model-only requests \
        are \
        not exact candidates; omit `override_candidate` for those so normal policy selection can choose a healthy \
        account. Never \
        persist or reuse it. Dispatch only a returned decision whose `source` is `human-override`. Human overrides \
        bypass quota caps and pacing gates, but the broker still rejects malformed, unconfigured, caller-forbidden, \
        cooling-down, or unreachable candidates. Never bypass the broker to satisfy an override.

        \(BrokerSetupPrompt.degradedPickRetry) \(BrokerSetupPrompt.degradedPickConfirmation)

        \(BrokerSetupPrompt.t3ExistingThreadLifecycle)

        Attach each dispatch's outcome to its decision with `report`. `audit` grades instruction files \
        against that contract, and the `configure` prompt walks the whole setup. Neither writes a file: \
        propose the edits and wait for the user's approval.
        """

    func start() async throws {
        guard !isStarted else { return }
        let broker = self.broker
        let endpoint = self.endpoint
        let port = self.port
        let canReconcileT3Run = self.canReconcileT3Run
        let receiptRegistry = self.receiptRegistry
        if let reader = receiptReader {
            await server.withMethodHandler(ListTools.self) { _ in
                ListTools.Result(tools: [Self.receiptReadTool])
            }
            await server.withMethodHandler(CallTool.self) { params in
                try await Self.handleReceiptRead(params, broker: broker, reader: reader)
            }
            try await server.start(transport: transport)
            isStarted = true
            return
        }

        await server.withMethodHandler(ListTools.self) { _ in
            ListTools.Result(tools: [
                BrokerMCPServer.pickTool,
                BrokerMCPServer.statusTool,
                BrokerMCPServer.downTool,
                BrokerMCPServer.upTool,
                BrokerMCPServer.refreshTool,
                BrokerMCPServer.reportTool,
                BrokerMCPServer.auditTool,
                BrokerMCPServer.makeReconcileT3RunTool(allowsOwner: receiptRegistry != nil),
            ])
        }

        await server.withMethodHandler(CallTool.self) { params in
            switch params.name {
            case BrokerMCPServer.pickToolName:
                return try await BrokerMCPServer.handlePick(params, broker: broker)
            case BrokerMCPServer.statusToolName:
                return try await BrokerMCPServer.handleStatus(broker: broker)
            case BrokerMCPServer.downToolName:
                return try await BrokerMCPServer.handleDown(params, broker: broker)
            case BrokerMCPServer.upToolName:
                return try await BrokerMCPServer.handleUp(params, broker: broker)
            case BrokerMCPServer.refreshToolName:
                return try await BrokerMCPServer.handleRefresh(broker: broker)
            case BrokerMCPServer.reportToolName:
                return try await BrokerMCPServer.handleReport(params, broker: broker)
            case BrokerMCPServer.reconcileT3RunToolName:
                guard canReconcileT3Run else {
                    return CallTool.Result(
                        content: [.text(text: "T3 run reconciliation requires the broker API key", annotations: nil, _meta: nil)],
                        isError: true
                    )
                }
                return try await BrokerMCPServer.handleReconcileT3Run(params, broker: broker, registry: receiptRegistry)
            case BrokerMCPServer.auditToolName:
                return try await BrokerMCPServer.handleAudit(params, endpoint: endpoint, broker: broker)
            default:
                throw MCPError.invalidParams("Unknown tool '\(params.name)'")
            }
        }

        await server.withMethodHandler(ListPrompts.self) { _ in
            ListPrompts.Result(prompts: [BrokerMCPServer.configurePrompt])
        }

        await server.withMethodHandler(GetPrompt.self) { params in
            guard params.name == BrokerSetupPrompt.promptName else {
                throw MCPError.invalidParams("Unknown prompt '\(params.name)'")
            }
            return GetPrompt.Result(
                description: BrokerSetupPrompt.promptDescription,
                messages: [.user(.text(text: BrokerSetupPrompt.text(port: Int(port), origin: .mcpPrompt)))]
            )
        }

        try await server.start(transport: transport)
        isStarted = true
    }

    func stop() async {
        await server.stop()
        isStarted = false
    }

    /// Bridges a parsed HTTP request into the MCP transport.
    func handle(_ request: MCP.HTTPRequest) async -> MCP.HTTPResponse {
        await transport.handleRequest(request)
    }

    // MARK: - Tools

    static let pickToolName = "pick"

    static var pickTool: Tool {
        Tool(
            name: pickToolName,
            description: """
            Pick a model/route for a unit of work, given a task role. \
            The decision may carry an optional `effort` recommendation \
            as a validated lowercase token declared by the selected model, \
            at top level and inside `invocation`; \
            an omitted `effort` means the provider default/adaptive setting. \
            It also carries `backups`: up to 2 ranked fallbacks, each shaped \
            like the primary pick, that may be dispatched in order without a \
            new `pick` call if the primary invocation fails — always present, \
            possibly empty. When `degraded` is true, it also carries required \
            `degraded_reason` and `retryable`; retryable picks carry \
            `suggested_action`. A fresh, explicit operator instruction may set \
            `override_candidate` to one exact configured candidate for this call only. \
            An explicit request for a Fable review means `auto/claude-fable-5-2`; \
            use role `review`, and if that override is unavailable you must not substitute another model. \
            Never infer, persist, or reuse an override. Overrides bypass quota \
            caps and pacing gates. An unavailable override automatically \
            repairs failed browser sessions and \
            re-probes T3 once before returning an actionable error. \
            \(BrokerSetupPrompt.degradedPickRetry) \(BrokerSetupPrompt.degradedPickConfirmation)
            """,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "role": .object([
                        "type": .string("string"),
                        "description": .string("Task role, e.g. planning or execution"),
                    ]),
                    "caller": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Invoking harness id; defaults to \(BrokerPolicy.defaultCaller). Echoed back in the decision."
                        ),
                    ]),
                    "execution_context": .object([
                        "type": .string("string"),
                        "enum": .array([.string("t3-child"), .string("t3-existing-thread")]),
                        "description": .string(
                            "Self-asserted T3 child surface (a shared checkout, or isolation: worktree from the parent's committed HEAD). First verify a nonempty "
                                + "orchestrator_capabilities.parentThreadId. This is not parent authentication; "
                                + "T3 enforces ownership. For t3-existing-thread, send thread_scope and t3_targets. Omit for a new top-level thread, a base other than the parent's committed HEAD, or no active parent."
                        ),
                    ]),
                    "thread_scope": threadScopeSchema,
                    "t3_targets": .object([
                        "type": .string("array"), "maxItems": .int(1024),
                        "items": t3TargetSchema,
                    ]),
                    "capabilities": .object([
                        "type": .string("object"),
                        "additionalProperties": .bool(false),
                        "description": .string("Allowlisted invocation kinds, exact invocation.model values and exact invocation.instanceId values (T3 instances, so accounts). A route without a T3 instance never matches the instances list. An omitted list is unrestricted; an empty list allows none."),
                        "properties": .object([
                            "invocations": .object([
                                "type": .string("array"),
                                "items": .object([
                                    "type": .string("string"),
                                    "enum": .array(BrokerPickCapabilities.invocationKinds.map { .string($0) }),
                                ]),
                            ]),
                            "models": .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("string")]),
                            ]),
                            "instances": .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("string")]),
                            ]),
                        ]),
                    ]),
                    "prefer_candidate": .object([
                        "type": .string("string"),
                        "description": .string("Exact prior candidate ID for review continuity. Normal policy applies when unavailable. Cannot be combined with override_candidate."),
                    ]),
                    "route_family": .object([
                        "type": .string("string"),
                        "enum": .array([.string("codex")]),
                        "description": .string("Require direct Codex or a T3 instance with the Codex driver."),
                    ]),
                    "residency": .object([
                        "type": .string("string"),
                        "enum": .array([.string("controlled")]),
                        "description": .string("Require controlled infrastructure for this pick."),
                    ]),
                    "override_candidate": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Exact configured candidate for one fresh, explicit operator override, e.g. "
                                + "auto/claude-fable-5-2. An explicit Fable review request uses that wildcard. "
                                + "Other model names alone are not exact candidates; omit this field so normal "
                                + "policy selection can choose a healthy account."
                        ),
                    ]),
                ]),
                "required": .array([.string("role")]),
                "additionalProperties": .bool(false),
            ])
        )
    }

    private static func pickConstraints(_ args: [String: Value]) throws -> BrokerPickConstraints {
        var constraints = BrokerPickConstraints()
        if let value = args["route_family"] {
            guard value.stringValue == "codex" else {
                throw MCPError.invalidParams("'route_family' must be \"codex\" when present")
            }
            constraints.routeFamily = "codex"
        }
        if let value = args["capabilities"] {
            guard let object = value.objectValue else {
                throw MCPError.invalidParams("'capabilities' must be an object")
            }
            guard object.keys.allSatisfy({ ["invocations", "models", "instances"].contains($0) }) else {
                throw MCPError.invalidParams("'capabilities' accepts only 'invocations', 'models' and 'instances'")
            }
            var capabilities = BrokerPickCapabilities()
            if let value = object["invocations"] {
                guard let items = value.arrayValue else {
                    throw MCPError.invalidParams("'capabilities.invocations' must be an array of invocation kinds")
                }
                let kinds = items.compactMap(\.stringValue)
                guard kinds.count == items.count, kinds.allSatisfy(BrokerPickCapabilities.invocationKinds.contains) else {
                    throw MCPError.invalidParams("'capabilities.invocations' must be an array of invocation kinds")
                }
                capabilities.invocations = kinds
            }
            capabilities.models = try stringList(object, "models", of: "non-blank strings") {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            capabilities.instances = try stringList(
                object, "instances", of: "T3 instance IDs", where: T3InstanceConfig.isValidId
            )
            constraints.capabilities = capabilities
        }
        if let value = args["prefer_candidate"] {
            guard let candidate = value.stringValue, BrokerPickConstraints.isConcreteCandidate(candidate) else {
                throw MCPError.invalidParams("'prefer_candidate' must be an exact concrete candidate ID")
            }
            guard args["override_candidate"] == nil else {
                throw MCPError.invalidParams("'prefer_candidate' cannot be combined with 'override_candidate'")
            }
            constraints.preferCandidate = candidate
        }
        return constraints
    }

    private static func stringList(
        _ object: [String: Value], _ key: String, of want: String, where isValid: (String) -> Bool
    ) throws -> [String]? {
        guard let value = object[key] else { return nil }
        let items = value.arrayValue
        let strings = items?.compactMap(\.stringValue)
        guard let items, let strings, strings.count == items.count, strings.allSatisfy(isValid) else {
            throw MCPError.invalidParams("'capabilities.\(key)' must be an array of \(want)")
        }
        return strings
    }

    private static func parseThreadScope(_ value: Value) throws -> BrokerThreadScope {
        guard let fields = value.objectValue, fields.count == 3,
              let environmentID = fields["environment_id"]?.stringValue,
              let projectID = fields["project_id"]?.stringValue,
              let threadID = fields["thread_id"]?.stringValue else {
            throw MCPError.invalidParams("invalid thread_scope")
        }
        let scope = BrokerThreadScope(environmentID: environmentID, projectID: projectID, threadID: threadID)
        guard scope.isValid else { throw MCPError.invalidParams("invalid thread_scope") }
        return scope
    }

    private static func scopedT3Targets(_ value: Value) throws -> [BrokerT3Target] {
        let error = MCPError.invalidParams("invalid t3_targets")
        guard let values = value.arrayValue, values.count <= 1024 else { throw error }
        return try values.map(parseT3Target)
    }

    private static func parseT3Target(_ value: Value) throws -> BrokerT3Target {
        let error = MCPError.invalidParams("invalid t3_targets")
        guard let fields = value.objectValue,
              fields.keys.allSatisfy({ ["instance_id", "model", "effort"].contains($0) }),
              let instanceID = fields["instance_id"]?.stringValue,
              let model = fields["model"]?.stringValue else { throw error }
        var target = BrokerT3Target(instanceID: instanceID, model: model)
        if let field = fields["effort"] {
            guard let raw = field.stringValue, let effort = BrokerEffort(rawValue: raw) else { throw error }
            target.effort = effort
        }
        guard target.isValid else { throw error }
        return target
    }

    private static func handlePick(
        _ params: CallTool.Parameters,
        broker: any BrokerServiceProtocol
    ) async throws -> CallTool.Result {
        guard let role = params.arguments?["role"]?.stringValue,
              !role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw MCPError.invalidParams("'role' is required and must be a non-empty string")
        }
        let caller = params.arguments?["caller"]?.stringValue
        let overrideCandidate = params.arguments?["override_candidate"]?.stringValue
        var executionContext: BrokerExecutionContext?
        if let value = params.arguments?["execution_context"] {
            guard let raw = value.stringValue, let context = BrokerExecutionContext(rawValue: raw) else {
                throw MCPError.invalidParams("'execution_context' must be 't3-child' or 't3-existing-thread' when provided")
            }
            executionContext = context
        }

        var residency: BrokerResidency?
        if let value = params.arguments?["residency"] {
            guard value.stringValue == "controlled" else {
                throw MCPError.invalidParams("'residency' must be \"controlled\" when present")
            }
            residency = .controlled
        }

        var constraints = try pickConstraints(params.arguments ?? [:])
        if let scope = params.arguments?["thread_scope"] {
            constraints.threadScope = try parseThreadScope(scope)
        }
        if let targets = params.arguments?["t3_targets"] {
            constraints.t3Targets = try scopedT3Targets(targets)
        }
        if executionContext == .t3ExistingThread,
           params.arguments?["override_candidate"] != nil && overrideCandidate == nil {
            throw MCPError.invalidParams("'override_candidate' must be a string for existing-thread picks")
        }
        do {
            try constraints.validateContext(executionContext)
        } catch {
            throw MCPError.invalidParams(error.localizedDescription)
        }
        do {
            let decision = try await broker.pick(
                role: role, caller: caller, overrideCandidate: overrideCandidate,
                executionContext: executionContext, residency: residency, constraints: constraints
            )
            return CallTool.Result(
                content: [.text(text: try decision.jsonString(), annotations: nil, _meta: nil)],
                isError: false
            )
        } catch BrokerError.reviewPreferenceRole {
            throw MCPError.invalidParams("'prefer_candidate' is only supported for the review role")
        } catch let error as BrokerError {
            // Policy-level failures are tool errors, not protocol errors: the
            // client gets a readable message and can pick a different role.
            return CallTool.Result(
                content: [
                    .text(
                        text: error.errorDescription ?? "Broker error",
                        annotations: nil,
                        _meta: nil
                    )
                ],
                isError: true
            )
        } catch is BrokerAuditStoreError {
            return CallTool.Result(
                content: [
                    .text(
                        text: "Audit persistence failed; no decision issued",
                        annotations: nil,
                        _meta: nil
                    )
                ],
                isError: true
            )
        }
    }

    // MARK: - status

    static let statusToolName = "status"

    static var statusTool: Tool {
        Tool(
            name: statusToolName,
            description: "Server, oracle freshness, cooldowns, T3 reachability and recent-picks summary.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
                "additionalProperties": .bool(false),
            ])
        )
    }

    private static func handleStatus(broker: any BrokerServiceProtocol) async throws -> CallTool.Result {
        let status = await broker.status()
        return CallTool.Result(
            content: [.text(text: try status.jsonString(), annotations: nil, _meta: nil)],
            isError: false
        )
    }

    // MARK: - down

    static let downToolName = "down"

    static var downTool: Tool {
        Tool(
            name: downToolName,
            description: """
            Mark a route/candidate/instance unavailable for future picks. \
            Bare `t3` is a deliberate route hold until expiry or explicit `up`; probes do not clear it. \
            Never down bare `t3` for an outage because liveness checks already exclude unreachable T3 instances; for a usage_limit or credit wall on one lane, down that exact instance-qualified candidate. \
            `target` is a cooldown key: a full candidate id (e.g. t3:claude_alt/claude-fable-5-2), \
            an instance-resolved id, or a bare route (e.g. t3). `minutes` clamps to 1...10080 and \
            defaults to 60; use \(Int(BrokerCooldownStore.defaultT3ExhaustionSeconds / 60)) minutes \
            to match a T3 credit-wall exhaustion cooldown. \
            `until` is an RFC 3339 cooldown end, such as a T3 usageLimitResetAt, clamped to the same \
            1...10080-minute window; send `minutes` or `until`, never both. \
            An `until` call answers with the deadline it stored.
            """,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "target": .object([
                        "type": .string("string"),
                        "description": .string("Cooldown key: candidate id, resolved instance id, or bare route."),
                    ]),
                    "minutes": .object([
                        "type": .string("number"),
                        "description": .string("Cooldown length in minutes, clamped 1...10080. Defaults to 60."),
                    ]),
                    "until": .object([
                        "type": .string("string"),
                        "description": .string("RFC 3339 cooldown end, e.g. a T3 usageLimitResetAt. Clamped like minutes. Do not combine with minutes."),
                    ]),
                ]),
                "required": .array([.string("target")]),
                "additionalProperties": .bool(false),
            ])
        )
    }

    private static func handleDown(
        _ params: CallTool.Parameters,
        broker: any BrokerServiceProtocol
    ) async throws -> CallTool.Result {
        guard let target = params.arguments?["target"]?.stringValue,
              !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw MCPError.invalidParams("'target' is required and must be a non-empty string")
        }
        if params.arguments?["minutes"] != nil && params.arguments?["until"] != nil {
            throw MCPError.invalidParams("'minutes' and 'until' cannot both be set")
        }
        let minutes: Int?
        if let value = params.arguments?["minutes"] {
            if let integer = value.intValue {
                minutes = integer
            } else if let number = value.doubleValue,
                      number.isFinite,
                      let integer = Int(exactly: number) {
                minutes = integer
            } else {
                throw MCPError.invalidParams("'minutes' must be a finite whole number")
            }
        } else {
            minutes = nil
        }
        let until: Date?
        if let value = params.arguments?["until"] {
            guard let raw = value.stringValue, let parsed = BrokerCooldownDeadline.parse(raw) else {
                throw MCPError.invalidParams("'until' must be an RFC 3339 timestamp")
            }
            until = parsed
        } else {
            until = nil
        }
        let text: String
        do {
            if let until {
                let availableAt = try await broker.down(target: target, until: until)
                text = "\(target) marked down until \(BrokerCooldownDeadline.format(availableAt))"
            } else {
                try await broker.down(target: target, minutes: minutes)
                text = "\(target) marked down"
            }
        } catch BrokerCooldownError.invalidTarget {
            throw MCPError.invalidParams("Invalid cooldown target")
        } catch BrokerCooldownError.capacityExceeded {
            throw MCPError.invalidParams("Cooldown entry limit reached")
        } catch {
            throw MCPError.internalError("Failed to update cooldown")
        }
        return CallTool.Result(
            content: [.text(text: text, annotations: nil, _meta: nil)],
            isError: false
        )
    }

    // MARK: - up

    static let upToolName = "up"

    static var upTool: Tool {
        Tool(
            name: upToolName,
            description: "Restore a route/candidate/instance to immediate availability.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "target": .object([
                        "type": .string("string"),
                        "description": .string("The same cooldown key passed to `down`."),
                    ]),
                ]),
                "required": .array([.string("target")]),
                "additionalProperties": .bool(false),
            ])
        )
    }

    private static func handleUp(
        _ params: CallTool.Parameters,
        broker: any BrokerServiceProtocol
    ) async throws -> CallTool.Result {
        guard let target = params.arguments?["target"]?.stringValue,
              !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw MCPError.invalidParams("'target' is required and must be a non-empty string")
        }
        let text: String
        do {
            switch try await broker.up(target: target) {
            case .released:
                text = "\(target) marked up"
            case .releasedWithCLICooldown:
                text = "Released local hold for \(target). An automatic CLI cooldown remains."
            case .noLocalHold:
                text = "No active local hold for \(target)"
            }
        } catch BrokerCooldownError.invalidTarget {
            throw MCPError.invalidParams("Invalid cooldown target")
        } catch BrokerCooldownError.capacityExceeded {
            throw MCPError.invalidParams("Cooldown entry limit reached")
        } catch {
            throw MCPError.internalError("Failed to update cooldown")
        }
        return CallTool.Result(
            content: [.text(text: text, annotations: nil, _meta: nil)],
            isError: false
        )
    }

    // MARK: - refresh

    static let refreshToolName = "refresh"

    static var refreshTool: Tool {
        Tool(
            name: refreshToolName,
            description: "Re-poll quota and T3 reachability. For an already authorized job, a valid degraded pick explicitly marked retryable permits one caller refresh followed by an identical pick. Broker-internal override recovery also uses this path once.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
                "additionalProperties": .bool(false),
            ])
        )
    }

    private static func handleRefresh(broker: any BrokerServiceProtocol) async throws -> CallTool.Result {
        do {
            try await broker.refresh()
            return CallTool.Result(
                content: [.text(text: "refreshed", annotations: nil, _meta: nil)],
                isError: false
            )
        } catch {
            return CallTool.Result(
                content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)],
                isError: true
            )
        }
    }

    // MARK: - report

    static let reportToolName = "report"

    static var reportTool: Tool {
        Tool(
            name: reportToolName,
            description: "Attach a bounded started or terminal outcome to a broker decision. A `failed` or `exhausted` report may carry `failure_class`: `usage_limit` or `credit_wall` after a cooldown and backup fallback, `task_error` for an ordinary failure that must not reroute, or a T3 provider failure class.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "decision_id": .object(["type": .string("string"), "maxLength": .int(128)]),
                    "status": .object([
                        "type": .string("string"),
                        "enum": .array(BrokerLifecycleStatus.allCases.map { .string($0.rawValue) }),
                    ]),
                    "thread_id": .object(["type": .string("string"), "maxLength": .int(BrokerLifecycleText.maxThreadSessionIdentifierScalars)]),
                    "session_id": .object(["type": .string("string"), "maxLength": .int(BrokerLifecycleText.maxThreadSessionIdentifierScalars)]),
                    "duration_ms": integerSchema(maximum: 604_800_000),
                    "actual_input_tokens": integerSchema(maximum: 2_147_483_647),
                    "actual_cached_input_tokens": integerSchema(maximum: 2_147_483_647),
                    "actual_cache_creation_input_tokens": integerSchema(maximum: 2_147_483_647),
                    "actual_output_tokens": integerSchema(maximum: 2_147_483_647),
                    "actual_reasoning_tokens": integerSchema(maximum: 2_147_483_647),
                    "source_files": integerSchema(maximum: 2_147_483_647),
                    "source_lines": integerSchema(maximum: 2_147_483_647),
                    "generated_lines": integerSchema(maximum: 2_147_483_647),
                    "docs_lines": integerSchema(maximum: 2_147_483_647),
                    "trigger": .object([
                        "type": .string("string"),
                        "enum": .array(BrokerReviewTrigger.allCases.map { .string($0.rawValue) }),
                    ]),
                    "review_verdict": .object([
                        "type": .string("string"),
                        "enum": .array(BrokerReviewVerdict.allCases.map { .string($0.rawValue) }),
                    ]),
                    "reviewed_decision_ids": .object([
                        "type": .string("array"), "maxItems": .int(8),
                        "items": .object(["type": .string("string"), "maxLength": .int(128)]),
                    ]),
                    "harness_version": .object(["type": .string("string"), "maxLength": .int(64)]),
                    "served_model": .object(["type": .string("string"), "maxLength": .int(96)]),
                    "backup_index": integerSchema(maximum: 2),
                    "actual_total_tokens": integerSchema(maximum: 2_147_483_647),
                    "failure_class": .object([
                        "type": .string("string"),
                        "enum": .array(BrokerFailureClass.allCases.map { .string($0.rawValue) }),
                    ]),
                    "failure_reason": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("decision_id"), .string("status")]),
                "additionalProperties": .bool(false),
            ])
        )
    }

    private static func integerSchema(maximum: Int) -> Value {
        .object([
            "type": .string("integer"),
            "minimum": .int(0),
            "maximum": .int(maximum),
        ])
    }

    /// Counts a malformed report under its bounded reason (#428), then answers
    /// with the one opaque sentence every refusal gets.
    private static func handleReport(
        _ params: CallTool.Parameters,
        broker: any BrokerServiceProtocol
    ) async throws -> CallTool.Result {
        do {
            return try await readReport(params, broker: broker)
        } catch let rejection as BrokerReportRejection {
            await broker.noteRejectedReport(rejection.reason)
            throw invalidReportParams()
        }
    }

    /// Reads and records one report. Anything that makes the report malformed
    /// throws `BrokerReportRejection`; a refusal by the store is counted by the
    /// service, so it reaches the caller as `invalidReportParams` without a
    /// second count.
    private static func readReport(
        _ params: CallTool.Parameters,
        broker: any BrokerServiceProtocol
    ) async throws -> CallTool.Result {
        let allowedFields: Set<String> = [
            "decision_id", "status", "thread_id", "session_id", "duration_ms",
            "actual_input_tokens", "actual_cached_input_tokens",
            "actual_cache_creation_input_tokens", "actual_output_tokens",
            "actual_reasoning_tokens", "source_files", "source_lines",
            "generated_lines", "docs_lines", "trigger", "failure_reason",
            "harness_version", "served_model", "backup_index", "actual_total_tokens",
            "review_verdict", "reviewed_decision_ids", "failure_class",
        ]
        guard let arguments = params.arguments else { throw BrokerReportRejection(.badDecisionID) }
        guard Set(arguments.keys).isSubset(of: allowedFields) else { throw BrokerReportRejection(.unknownField) }
        guard let rawDecisionID = arguments["decision_id"]?.stringValue,
              let decisionID = normalizedIdentifier(rawDecisionID) else {
            throw BrokerReportRejection(.badDecisionID)
        }
        guard let statusValue = arguments["status"]?.stringValue,
              let status = BrokerLifecycleStatus(rawValue: statusValue) else {
            throw BrokerReportRejection(.badStatus)
        }
        func outcomeString(_ key: String) throws -> String? {
            guard let value = arguments[key] else { return nil }
            guard let text = value.stringValue else { throw BrokerReportRejection(.badFieldType) }
            return text
        }
        var failureClass: BrokerFailureClass?
        if let raw = try outcomeString("failure_class") {
            guard let value = BrokerFailureClass(rawValue: raw) else { throw BrokerReportRejection(.badValue) }
            failureClass = value
        }
        var reviewVerdict: BrokerReviewVerdict?
        if let raw = try outcomeString("review_verdict") {
            guard let verdict = BrokerReviewVerdict(rawValue: raw) else { throw BrokerReportRejection(.badValue) }
            reviewVerdict = verdict
        }
        var reviewedDecisionIDs: [String]?
        if let value = arguments["reviewed_decision_ids"] {
            guard case .array(let values) = value else { throw BrokerReportRejection(.badFieldType) }
            reviewedDecisionIDs = try values.map {
                guard let text = $0.stringValue else { throw BrokerReportRejection(.badFieldType) }
                return text
            }
        }
        let outcome = BrokerOutcomeDetail(
            backupIndex: try boundedInteger(arguments["backup_index"], maximum: 2),
            harnessVersion: try outcomeString("harness_version"),
            servedModel: try outcomeString("served_model"),
            reviewVerdict: reviewVerdict, reviewedDecisionIDs: reviewedDecisionIDs,
            totalTokens: try boundedInteger(arguments["actual_total_tokens"], maximum: 2_147_483_647),
            failureClass: failureClass
        )
        _ = try outcome.classifiedNormalized(status: status, backupCount: BrokerDecision.maxBackups)
        let threadID = try normalizedOptionalIdentifier(arguments["thread_id"])
        let sessionID = try normalizedOptionalIdentifier(arguments["session_id"])
        let durationMS = try boundedInteger(arguments["duration_ms"], maximum: 604_800_000)
        let actualInputTokens = try boundedInteger(
            arguments["actual_input_tokens"], maximum: 2_147_483_647
        )
        let actualCachedInputTokens = try boundedInteger(
            arguments["actual_cached_input_tokens"], maximum: 2_147_483_647
        )
        let actualCacheCreationInputTokens = try boundedInteger(
            arguments["actual_cache_creation_input_tokens"], maximum: 2_147_483_647
        )
        let actualOutputTokens = try boundedInteger(
            arguments["actual_output_tokens"], maximum: 2_147_483_647
        )
        let actualReasoningTokens = try boundedInteger(
            arguments["actual_reasoning_tokens"], maximum: 2_147_483_647
        )
        let sourceFiles = try boundedInteger(arguments["source_files"], maximum: 2_147_483_647)
        let sourceLines = try boundedInteger(arguments["source_lines"], maximum: 2_147_483_647)
        let generatedLines = try boundedInteger(arguments["generated_lines"], maximum: 2_147_483_647)
        let docsLines = try boundedInteger(arguments["docs_lines"], maximum: 2_147_483_647)
        let trigger: BrokerReviewTrigger?
        if let value = arguments["trigger"] {
            guard let rawValue = value.stringValue else { throw BrokerReportRejection(.badFieldType) }
            guard let parsed = BrokerReviewTrigger(rawValue: rawValue) else { throw BrokerReportRejection(.badValue) }
            trigger = parsed
        } else {
            trigger = nil
        }
        if let actualReasoningTokens {
            guard let actualOutputTokens, actualReasoningTokens <= actualOutputTokens else {
                throw BrokerReportRejection(.inconsistentFields)
            }
        }

        let hasOutcome = durationMS != nil || actualInputTokens != nil
            || actualCachedInputTokens != nil || actualCacheCreationInputTokens != nil
            || actualOutputTokens != nil || actualReasoningTokens != nil
            || sourceFiles != nil || sourceLines != nil || generatedLines != nil
            || docsLines != nil || trigger != nil
        let failureReason: String?
        if let value = arguments["failure_reason"] {
            guard let raw = value.stringValue else { throw BrokerReportRejection(.badFieldType) }
            guard status == .failed || status == .exhausted else { throw BrokerReportRejection(.inconsistentFields) }
            guard let sanitized = sanitizedFailureReason(raw) else { throw BrokerReportRejection(.badValue) }
            failureReason = sanitized
        } else {
            failureReason = nil
        }
        guard status != .started || (!hasOutcome && failureReason == nil),
              status != .completed || failureReason == nil else {
            throw BrokerReportRejection(.inconsistentFields)
        }

        let report = BrokerLifecycleReport(
            decisionID: decisionID,
            status: status,
            threadID: threadID,
            sessionID: sessionID,
            durationMS: durationMS,
            actualInputTokens: actualInputTokens,
            actualCachedInputTokens: actualCachedInputTokens,
            actualCacheCreationInputTokens: actualCacheCreationInputTokens,
            actualOutputTokens: actualOutputTokens,
            actualReasoningTokens: actualReasoningTokens,
            sourceFiles: sourceFiles,
            sourceLines: sourceLines,
            generatedLines: generatedLines,
            docsLines: docsLines,
            trigger: trigger,
            failureReason: failureReason
        )

        do {
            let result = try await broker.reportLifecycle(report, outcome: outcome.isEmpty ? nil : outcome)
            return CallTool.Result(
                content: [.text(text: result.rawValue, annotations: nil, _meta: nil)],
                isError: false
            )
        } catch BrokerAuditStoreError.invalidLifecycleReport {
            throw invalidReportParams()
        } catch {
            throw MCPError.internalError("Failed to record lifecycle report")
        }
    }

    private static func invalidReportParams() -> MCPError {
        .invalidParams("Invalid lifecycle report parameters")
    }

    // MARK: - T3 run reconciliation

    static let reconcileT3RunToolName = "reconcile_t3_run"
    private static let t3RunRequired = ["decision_id", "thread_scope", "target", "run_id", "message_id", "attempt_id", "candidate"]
    private static let t3IdentifierSchema: Value = .object(["type": .string("string"), "maxLength": .int(512)])
    private static let threadScopeSchema: Value = .object([
        "type": .string("object"), "additionalProperties": .bool(false),
        "required": .array(["environment_id", "project_id", "thread_id"].map { .string($0) }),
        "properties": .object(["environment_id": t3IdentifierSchema, "project_id": t3IdentifierSchema, "thread_id": t3IdentifierSchema]),
    ])
    private static let t3TargetSchema: Value = .object([
        "type": .string("object"), "additionalProperties": .bool(false),
        "required": .array([.string("instance_id"), .string("model")]),
        "properties": .object(["instance_id", "model", "effort"].reduce(into: [:]) {
            $0[$1] = .object(["type": .string("string")])
        }),
    ])

    private static func makeReconcileT3RunTool(allowsOwner: Bool) -> Tool {
        var properties: [String: Value] = [
            "decision_id": receiptDecisionIDSchema,
            "thread_scope": threadScopeSchema, "target": t3TargetSchema,
            "run_id": t3IdentifierSchema, "message_id": t3IdentifierSchema, "attempt_id": t3IdentifierSchema,
            "candidate": t3IdentifierSchema,
        ]
        if allowsOwner { properties["receipt_principal_id"] = receiptDecisionIDSchema }
        return Tool(
            name: reconcileT3RunToolName,
            description: "Bind an accepted T3 run to its original broker decision using the exact scoped thread, message, attempt, and observed selection. Accepts run readback from CLI and native T3 launches or handoffs. Never submit a receipt for a busy or unverified run.",
            inputSchema: .object([
                "type": .string("object"), "additionalProperties": .bool(false),
                "required": .array(t3RunRequired.map { .string($0) }),
                "properties": .object(properties),
            ])
        )
    }

    private static func handleReconcileT3Run(
        _ params: CallTool.Parameters, broker: any BrokerServiceProtocol, registry: BrokerReceiptRegistry?
    ) async throws -> CallTool.Result {
        let invalid = MCPError.invalidParams("Invalid T3 run receipt")
        let args = params.arguments ?? [:]
        guard args.keys.allSatisfy({ t3RunRequired.contains($0) || $0 == "receipt_principal_id" }),
              let decisionID = args["decision_id"]?.stringValue,
              let scope = args["thread_scope"], let target = args["target"],
              let runID = args["run_id"]?.stringValue, let messageID = args["message_id"]?.stringValue,
              let attemptID = args["attempt_id"]?.stringValue, let candidate = args["candidate"]?.stringValue else { throw invalid }
        var owner: BrokerReceiptPrincipal?
        if let requested = args["receipt_principal_id"] {
            guard let id = requested.stringValue, let registered = registry?.principal(id: id) else { throw invalid }
            owner = registered
        }
        let receipt: BrokerT3RunReceipt
        do {
            receipt = try BrokerT3RunReceipt(
                attemptID: attemptID, candidate: candidate,
                messageID: messageID, runID: runID, target: parseT3Target(target), threadScope: parseThreadScope(scope)
            )
        } catch {
            throw invalid
        }
        do {
            let result = try await broker.reconcileT3Run(decisionID: decisionID, receipt: receipt, owner: owner)
            return CallTool.Result(content: [.text(text: result.rawValue, annotations: nil, _meta: nil)], isError: false)
        } catch BrokerAuditStoreError.invalidT3RunReceipt {
            throw invalid
        } catch {
            throw MCPError.internalError("Failed to record T3 run receipt")
        }
    }

    private static let receiptReadToolName = "read_t3_run_receipt"
    private static let receiptDecisionIDSchema: Value = .object(["type": .string("string"), "maxLength": .int(128)])
    private static var receiptReadTool: Tool {
        Tool(name: receiptReadToolName, description: "Read an owned T3 run receipt by exact decision ID.", inputSchema: .object([
            "type": .string("object"), "additionalProperties": .bool(false),
            "required": .array([.string("decision_id")]), "properties": .object(["decision_id": receiptDecisionIDSchema]),
        ]))
    }

    private static func handleReceiptRead(
        _ params: CallTool.Parameters, broker: any BrokerServiceProtocol, reader: BrokerReceiptPrincipal
    ) async throws -> CallTool.Result {
        guard params.name == receiptReadToolName, let args = params.arguments, args.count == 1,
              let id = args["decision_id"]?.stringValue, BrokerLifecycleText.normalizedIdentifier(id) == id
        else { throw MCPError.invalidParams("Invalid receipt lookup") }
        let receipt = await broker.readT3RunReceipt(decisionID: id, reader: reader)
        let text = try receipt.map {
            String(decoding: try JSONEncoder().encode(BrokerT3ReceiptReadback(decisionID: id, receipt: $0)), as: UTF8.self)
        } ?? "receipt_not_found"
        return CallTool.Result(content: [.text(text: text, annotations: nil, _meta: nil)], isError: receipt == nil)
    }

    // MARK: - audit

    static let auditToolName = "audit"

    /// Caps on a graded submission. The loopback listener already refuses a
    /// body over 1 MB, so these exist to fail a caller with a readable reason
    /// before the transport fails it with a bare 413, and to keep one call
    /// from pinning a core on a pathological payload.
    static let maxAuditSources = 64
    static let maxAuditSourceBytes = 262_144
    static let maxAuditPathLength = 512

    static var auditTool: Tool {
        Tool(
            name: auditToolName,
            description: """
            Grade instruction files against the broker contract. Collect the effective instruction stack \
            yourself, in precedence order and including the project, skill, profile, and hook-injected files \
            Pinemeter cannot see, and send it as `sources`. Pinemeter grades only what you send, so a partial \
            submission yields a partial verdict. Returns per-source findings plus the contract each one is \
            missing. Send more than \(maxAuditSources) sources as several calls sharing one `run_id`. \
            A file that points to another file is credited only when that file is sent in the same call \
            and passes, so keep a pointer and the file it names together. \
            A `fragment` source never credits another file. \
            Submitted content is graded and discarded; Pinemeter never writes a file, so propose the edits \
            and wait for the user's approval.
            """,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "run_id": .object([
                        "type": .string("string"),
                        "maxLength": .int(InstructionCheckStore.maxIdentifierLength),
                        "description": .string(
                            "Groups the calls of ONE check. Calls sharing a run_id merge by path, so the "
                                + "recorded verdict covers the whole stack instead of the last batch. Use a "
                                + "fresh id per check and never a stable one: a reused id going stale "
                                + "(after \(Int(InstructionCheckStore.mergeWindow / 60)) minutes) starts a "
                                + "new check rather than folding today's batch into an old record."
                        ),
                    ]),
                    "caller": .object([
                        "type": .string("string"),
                        "maxLength": .int(InstructionCheckStore.maxIdentifierLength),
                        "description": .string(
                            "Invoking harness id, e.g. claude-code. Shown beside the recorded verdict."
                        ),
                    ]),
                    "sources": .object([
                        "type": .string("array"),
                        "description": .string(
                            "Instruction sources to grade, at most \(maxAuditSources) per call."
                        ),
                        "minItems": .int(1),
                        "maxItems": .int(maxAuditSources),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "path": .object([
                                    "type": .string("string"),
                                    "maxLength": .int(maxAuditPathLength),
                                    "description": .string("Display path, e.g. ~/.claude/CLAUDE.md."),
                                ]),
                                "kind": .object([
                                    "type": .string("string"),
                                    "enum": .array([
                                        .string(InstructionAuditSource.Kind.instructionRoot.rawValue),
                                        .string(InstructionAuditSource.Kind.agentDefinition.rawValue),
                                        .string(InstructionAuditSource.Kind.fragment.rawValue),
                                    ]),
                                    "description": .string(
                                        "instruction_root owes the whole contract; agent_definition owes the "
                                            + "nested-subtask rule, and only when it can spawn or delegate; "
                                            + "fragment owes no directives and is checked for conflicts only. "
                                            + "Use fragment for an included or hook-injected note that is not "
                                            + "itself an instruction root or an agent definition."
                                    ),
                                ]),
                                "content": .object([
                                    "type": .array([.string("string"), .string("null")]),
                                    "maxLength": .int(maxAuditSourceBytes),
                                    "description": .string(
                                        "The file's text, or null for a path you could not read. A source "
                                            + "you drop silently is a gap the verdict cannot show."
                                    ),
                                ]),
                            ]),
                            "required": .array([.string("path"), .string("kind"), .string("content")]),
                            "additionalProperties": .bool(false),
                        ]),
                    ]),
                ]),
                "required": .array([.string("sources")]),
                "additionalProperties": .bool(false),
            ])
        )
    }

    /// Grades a submitted instruction stack.
    ///
    /// Submitted content is graded in memory and dropped with the call. What
    /// outlives it is the verdict alone — path, status, finding text — kept so
    /// the Instructions pane can say when this machine was last checked. The
    /// content itself is never persisted and never logged.
    private static func handleAudit(
        _ params: CallTool.Parameters,
        endpoint: String,
        broker: any BrokerServiceProtocol
    ) async throws -> CallTool.Result {
        let arguments = params.arguments ?? [:]
        guard Set(arguments.keys).isSubset(of: ["sources", "run_id", "caller"]) else {
            throw MCPError.invalidParams(
                "Unknown audit parameter; only 'sources', 'run_id' and 'caller' are accepted"
            )
        }
        guard let entries = arguments["sources"]?.arrayValue, !entries.isEmpty else {
            throw MCPError.invalidParams("'sources' is required and must be a non-empty array")
        }
        guard entries.count <= maxAuditSources else {
            throw MCPError.invalidParams(
                "At most \(maxAuditSources) sources per call; send the rest as further calls sharing a run_id"
            )
        }
        let runID = try optionalIdentifier(arguments["run_id"], field: "run_id")
        let caller = try optionalIdentifier(arguments["caller"], field: "caller")

        let report = InstructionAuditService.analyze(
            sources: try entries.map(auditSource(from:)),
            endpoint: endpoint
        )

        let text: String
        do {
            text = try report.wireJSONString(endpoint: endpoint)
        } catch {
            throw MCPError.internalError("Failed to encode audit report")
        }

        // After encoding, so a caller whose result cannot be produced never
        // leaves a recorded verdict behind for a check they never received.
        await broker.recordInstructionCheck(report: report, runID: runID, caller: caller)

        return CallTool.Result(
            content: [.text(text: text, annotations: nil, _meta: nil)],
            isError: false
        )
    }

    /// Rejects exactly what `InstructionCheckStore` would refuse to keep.
    ///
    /// The store drops a control-bearing identifier to `nil`. If this layer let
    /// one through, two batches sent under `"run\t1"` would both succeed while
    /// the store treated each as its own run, so the second would replace the
    /// first and the recorded verdict would silently cover one batch. `report`
    /// already throws on the same shapes; `audit` matches it.
    private static func optionalIdentifier(_ value: Value?, field: String) throws -> String? {
        guard let value else { return nil }
        guard let raw = value.stringValue,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              raw.count <= InstructionCheckStore.maxIdentifierLength,
              !containsControlCharacters(raw) else {
            throw MCPError.invalidParams(
                "'\(field)' must be a non-empty string of \(InstructionCheckStore.maxIdentifierLength) "
                    + "characters or fewer, without control characters"
            )
        }
        return raw
    }

    private static func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// One submitted source, validated.
    ///
    /// `path` is the only caller-controlled string that outlives the call: it
    /// is persisted and drawn verbatim in the Instructions pane. A path carrying
    /// a newline would render as an extra line under its own row and could
    /// impersonate a finding, and control characters JSON-escape to six bytes
    /// each, so a merged record of escape-heavy paths could exceed the store's
    /// file cap and leave the previous check silently in place. Both are shut
    /// off here rather than papered over at the point of display.
    ///
    /// `content` may be null: an agent that finds a path it cannot read says so
    /// instead of dropping it, and the source is graded `unavailable`. A gap in
    /// the stack has to stay visible in the verdict.
    private static func auditSource(from value: Value) throws -> InstructionAuditSource {
        guard let object = value.objectValue,
              Set(object.keys).isSubset(of: ["path", "kind", "content"]),
              object.keys.contains("content"),
              let path = object["path"]?.stringValue,
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              path.count <= maxAuditPathLength,
              !containsControlCharacters(path),
              let kindName = object["kind"]?.stringValue,
              let kind = InstructionAuditSource.Kind(rawValue: kindName)
        else {
            throw invalidAuditSource()
        }

        let content: String?
        switch object["content"] {
        case .null, .none:
            content = nil
        case .some(let value):
            guard let string = value.stringValue, string.utf8.count <= maxAuditSourceBytes else {
                throw invalidAuditSource()
            }
            content = string
        }

        return InstructionAuditSource(path: path, kind: kind, content: content)
    }

    private static func invalidAuditSource() -> MCPError {
        .invalidParams(
            "Each source needs a non-empty 'path' of \(maxAuditPathLength) characters or fewer without "
                + "control characters, a 'kind' of '\(InstructionAuditSource.Kind.instructionRoot.rawValue)', "
                + "'\(InstructionAuditSource.Kind.agentDefinition.rawValue)' or "
                + "'\(InstructionAuditSource.Kind.fragment.rawValue)', and 'content' that is "
                + "either null or a string of \(maxAuditSourceBytes) bytes or fewer"
        )
    }

    // MARK: - Prompts

    static var configurePrompt: Prompt {
        Prompt(
            name: BrokerSetupPrompt.promptName,
            title: "Configure Pinemeter routing",
            description: BrokerSetupPrompt.promptDescription
        )
    }

    private static func normalizedOptionalIdentifier(_ value: Value?) throws -> String? {
        guard let value else { return nil }
        guard let raw = value.stringValue else { throw BrokerReportRejection(.badFieldType) }
        guard let normalized = BrokerLifecycleText.normalizedIdentifier(
            raw, maxScalars: BrokerLifecycleText.maxThreadSessionIdentifierScalars
        ) else {
            throw BrokerReportRejection(.badValue)
        }
        return normalized
    }

    private static func normalizedIdentifier(_ value: String) -> String? {
        BrokerLifecycleText.normalizedIdentifier(value)
    }

    private static func boundedInteger(_ value: Value?, maximum: Int) throws -> Int? {
        guard let value else { return nil }
        let integer: Int?
        if let int = value.intValue {
            integer = int
        } else if let double = value.doubleValue, double.isFinite {
            integer = Int(exactly: double)
        } else {
            integer = nil
        }
        guard let integer else { throw BrokerReportRejection(.badFieldType) }
        guard 0...maximum ~= integer else { throw BrokerReportRejection(.badValue) }
        return integer
    }

    private static func sanitizedFailureReason(_ value: String) -> String? {
        BrokerLifecycleText.sanitizedFailureReason(value)
    }
}

extension BrokerMCPServer {
    /// Assembles the whole loopback stack: a listener bound to 127.0.0.1 whose
    /// MCP server is configured for the port the listener actually got.
    /// - Parameters:
    ///   - accessPolicy: Which interface to bind and when a caller must
    ///     present the API key. Defaults to the loopback-only, no-auth policy
    ///     the broker has always used.
    static func makeLoopbackServer(
        broker: any BrokerServiceProtocol,
        port: UInt16,
        version: String = BrokerMCPServer.appVersion,
        accessPolicy: BrokerAccessPolicy = .loopbackDefault,
        receiptRegistry: BrokerReceiptRegistry? = nil
    ) -> LoopbackHTTPServer {
        let networkAccess = accessPolicy.networkAccess
        let registry = receiptRegistry
        let invalidReceiptPolicy = registry?.compatible(with: accessPolicy) == false
        let bindHost = networkAccess == .network
            ? LoopbackHTTPServer.allInterfacesHost
            : LoopbackHTTPServer.loopbackHost
        return LoopbackHTTPServer(
            port: port,
            bindHost: bindHost,
            path: endpointPath,
            authorize: { headers, isLoopbackPeer in
                guard !invalidReceiptPolicy else { return false }
                guard registry != nil else {
                    return accessPolicy.authorizes(headers: headers, isLoopbackPeer: isLoopbackPeer)
                }
                return BrokerReceiptRegistry.unambiguousCredentials(headers) &&
                    (registry?.authenticate(headers) != nil || accessPolicy.authenticatesKey(headers: headers))
            }
        ) { resolvedPort in
            LoopbackRequestHandler(authorizesRequest: { request in
                guard let registry, request.method == "POST", registry.authenticate(request.headers) == nil else { return true }
                return !includesReceiptCall(request)
            }, handle: { request in
                let reader = registry?.authenticate(request.headers)
                if reader != nil, let body = request.body,
                   (try? JSONSerialization.jsonObject(with: body)) is [Any] {
                    return forbiddenReceiptRequest()
                }
                let mcpServer = BrokerMCPServer(
                    broker: broker,
                    port: resolvedPort,
                    version: version,
                    networkAccess: networkAccess,
                    canReconcileT3Run: accessPolicy.authenticatesKey(headers: request.headers),
                    receiptRegistry: registry,
                    receiptReader: reader
                )
                do {
                    try await mcpServer.start()
                } catch {
                    await mcpServer.stop()
                    return .error(
                        statusCode: 500,
                        .internalError("Failed to start broker MCP server")
                    )
                }

                let response = await mcpServer.handle(request)
                await mcpServer.stop()
                return response
            })
        }
    }

    private static func isReceiptCall(_ message: [String: Any]?) -> Bool {
        let params = message?["params"] as? [String: Any]
        return message?["method"] as? String == "tools/call" && params?["name"] as? String == receiptReadToolName
    }

    private static func includesReceiptCall(_ request: MCP.HTTPRequest) -> Bool {
        guard let body = request.body, let value = try? JSONSerialization.jsonObject(with: body) else { return false }
        if body.contains(0) || String(data: body, encoding: .utf8) == nil || hasDuplicateJSONKeys(body) { return true }
        if let messages = value as? [Any] {
            return messages.contains { isReceiptCall($0 as? [String: Any]) }
        }
        return isReceiptCall(value as? [String: Any])
    }

    private static func forbiddenReceiptRequest() -> MCP.HTTPResponse {
        .error(statusCode: 403, .invalidRequest("Forbidden: API key not permitted for this request"))
    }

    private struct ReceiptRequestValidator: HTTPRequestValidator {
        let enabled: Bool

        func validate(_ request: MCP.HTTPRequest, context: HTTPValidationContext) -> MCP.HTTPResponse? {
            enabled ? BrokerMCPServer.receiptRequestRefusal(request) : nil
        }
    }

    private static func receiptRequestRefusal(_ request: MCP.HTTPRequest) -> MCP.HTTPResponse? {
        let forbidden = forbiddenReceiptRequest()
        guard let body = request.body, let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return forbidden }
        let unique = !body.contains(0) && String(data: body, encoding: .utf8) != nil && !hasDuplicateJSONKeys(body)
        let setup = ["initialize", "notifications/initialized", "notifications/cancelled", "ping", "tools/list"]
        if (message["method"] as? String).map(setup.contains) == true { return unique ? nil : forbidden }
        guard isReceiptCall(message) else { return forbidden }
        struct Envelope: Decodable { let id: MCP.ID }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: body) else { return forbidden }
        let params = message["params"] as? [String: Any]
        if unique, let args = params?["arguments"] as? [String: Any], args.count == 1, args["decision_id"] is String { return nil }
        let error = MCP.Response<CallTool>(id: envelope.id, error: .invalidParams("Invalid receipt lookup"))
        guard let data = try? JSONEncoder().encode(error) else { return forbidden }
        return .data(data, headers: ["Content-Type": "application/json"])
    }

    /// Foundation's decoded dictionary drops duplicate member names. Walk the
    /// original, already validated JSON before handing a receipt lookup to MCP.
    private static func hasDuplicateJSONKeys(_ data: Data) -> Bool {
        let bytes = Array(data)
        var keys: [Set<Data>] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case 123: keys.append([]) // {
            case 125: _ = keys.popLast() // }
            case 34: // "
                let start = index - 1
                while index < bytes.count, bytes[index] != 34 {
                    index += bytes[index] == 92 ? 2 : 1
                }
                guard index < bytes.count else { return true }
                let end = index + 1
                index = end
                while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
                if index < bytes.count, bytes[index] == 58, let object = keys.indices.last {
                    guard let key = try? JSONDecoder().decode(String.self, from: Data(bytes[start..<end])),
                          keys[object].insert(Data(key.utf8)).inserted else { return true }
                }
            default: break
            }
        }
        return false
    }
}
