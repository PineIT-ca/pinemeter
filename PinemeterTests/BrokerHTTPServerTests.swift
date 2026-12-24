//
//  BrokerHTTPServerTests.swift
//  PinemeterTests
//
//  End-to-end integration test for the broker's loopback MCP endpoint:
//  a real URLSession client against a real NWListener on an ephemeral port.
//

import CryptoKit
import Network
import XCTest
@testable import Pinemeter

final class BrokerHTTPServerTests: XCTestCase {
    private var server: LoopbackHTTPServer!
    private var port: UInt16 = 0
    private var tempDirectory: URL!
    private var auditStore: BrokerAuditStore!
    private var broker: BrokerService!

    override func setUp() async throws {
        try await super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrokerHTTPServerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        // Every store here is pointed at a hermetic temp directory: the real
        // Application Support / ~/.model-broker / ~/.t3 paths must never be
        // touched by tests, whether or not this machine happens to have a
        // real CLI cooldown or T3 pointer file on disk.
        let cooldownStore = BrokerCooldownStore(
            storeDirectory: tempDirectory,
            cliCooldownsURL: tempDirectory.appendingPathComponent("cli-cooldowns.json")
        )
        let livenessChecker = T3LivenessChecker(
            pointerFileURL: tempDirectory.appendingPathComponent("server-runtime.json")
        )
        auditStore = BrokerAuditStore(storeDirectory: tempDirectory)
        broker = BrokerService(
            policy: .default,
            cooldownStore: cooldownStore,
            auditStore: auditStore,
            instructionCheckStore: InstructionCheckStore(storeDirectory: tempDirectory),
            livenessChecker: livenessChecker
        )
        server = BrokerMCPServer.makeLoopbackServer(
            broker: broker,
            port: 0,
            version: "test"
        )
        port = try await server.start()
    }

    override func tearDown() async throws {
        await server?.stop()
        server = nil
        auditStore = nil
        broker = nil
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
        try await super.tearDown()
    }

    func test_pickResidencyControlled_flowsThroughServiceAndEchoes() async throws {
        await server.stop()
        var policy = BrokerLocalRouteTests.policy()
        policy.localRoutes[0].residency = .controlled
        broker = BrokerService(
            policy: policy,
            cooldownStore: BrokerCooldownStore(storeDirectory: tempDirectory,
                cliCooldownsURL: tempDirectory.appendingPathComponent("cli.json")),
            auditStore: auditStore,
            outcomeStore: BrokerOutcomeStore(storeDirectory: tempDirectory),
            instructionCheckStore: InstructionCheckStore(storeDirectory: tempDirectory),
            now: { BrokerLocalRouteTests.now },
            decide: { role, caller, policy, _, cooldowns, now, _, demand, health, _, residency, executionContext, constraints in
                try BrokerEngine.decide(role: role, caller: caller, policy: policy,
                    oracle: BrokerLocalRouteTests.oracle(gated: false), cooldowns: cooldowns, now: now,
                    t3: BrokerLocalRouteTests.t3, demand: demand, health: health,
                    local: BrokerLocalRouteTests.snapshot(), residency: residency, executionContext: executionContext, constraints: constraints)
            }
        )
        server = BrokerMCPServer.makeLoopbackServer(broker: broker, port: 0, version: "test")
        port = try await server.start()
        let response = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "pick", "arguments": ["role": "explore", "residency": "controlled"]],
        ])
        let decision = try decodeDecision(from: response)
        XCTAssertEqual(decision["residency"] as? String, "controlled")
        XCTAssertEqual(decision["route_class"] as? String, "controlled")
        let unrestricted = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": ["name": "pick", "arguments": ["role": "explore"]],
        ])
        let vendor = try decodeDecision(from: unrestricted)
        XCTAssertNil(vendor["residency"])
        XCTAssertNotEqual(vendor["model"] as? String, BrokerLocalRouteTests.route().candidate)
    }

    func test_pickResidencyControlled_t3ChildFlowsThroughServiceAndEchoes() async throws {
        await server.stop()
        var policy = BrokerLocalRouteTests.policy()
        policy.localRoutes[0].residency = .controlled
        broker = BrokerService(
            policy: policy,
            cooldownStore: BrokerCooldownStore(storeDirectory: tempDirectory,
                cliCooldownsURL: tempDirectory.appendingPathComponent("cli.json")),
            auditStore: auditStore,
            outcomeStore: BrokerOutcomeStore(storeDirectory: tempDirectory),
            instructionCheckStore: InstructionCheckStore(storeDirectory: tempDirectory),
            now: { BrokerLocalRouteTests.now },
            decide: { role, caller, policy, _, cooldowns, now, _, demand, health, _, residency, executionContext, constraints in
                try BrokerEngine.decide(role: role, caller: caller, policy: policy,
                    oracle: BrokerLocalRouteTests.oracle(gated: false), cooldowns: cooldowns, now: now,
                    t3: BrokerLocalRouteTests.t3, demand: demand, health: health,
                    local: BrokerLocalRouteTests.snapshot(), residency: residency, executionContext: executionContext, constraints: constraints)
            }
        )
        server = BrokerMCPServer.makeLoopbackServer(broker: broker, port: 0, version: "test")
        port = try await server.start()
        let response = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "pick", "arguments": ["role": "explore", "residency": "controlled", "execution_context": "t3-child"]],
        ])
        let decision = try decodeDecision(from: response)
        XCTAssertEqual(decision["residency"] as? String, "controlled")
        XCTAssertEqual(decision["route_class"] as? String, "controlled")
        let invocation = try XCTUnwrap(decision["invocation"] as? [String: Any])
        XCTAssertEqual(invocation["kind"] as? String, "t3-delegate")
        let unrestricted = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": ["name": "pick", "arguments": ["role": "explore"]],
        ])
        let vendor = try decodeDecision(from: unrestricted)
        XCTAssertNil(vendor["residency"])
        XCTAssertNotEqual(vendor["model"] as? String, BrokerLocalRouteTests.route().candidate)
    }

    func test_pickResidency_rejectsEveryOtherValue() async throws {
        let invalid: [Any] = ["vendor", "", 1, true, NSNull(), [:] as [String: Any]]
        for value in invalid {
            let response = try await send(jsonRPC: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "pick", "arguments": ["role": "explore", "residency": value]],
            ])
            let error = try XCTUnwrap(response.json?["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, -32602)
            XCTAssertEqual(error["message"] as? String,
                           "Invalid params: 'residency' must be \"controlled\" when present")
            let data = try XCTUnwrap(error["data"] as? [String: Any])
            XCTAssertEqual(data["detail"] as? String, "'residency' must be \"controlled\" when present")
        }
    }

    func test_pickReviewPreference_invalidValuesReturnInvalidParams() async throws {
        let prior = "native/claude-opus-5"
        let arguments: [[String: Any]] = [
            ["role": "review", "prefer_candidate": NSNull()],
            ["role": "review", "prefer_candidate": "auto/claude-opus-5"],
            ["role": "review", "prefer_candidate": "t3:*/claude-opus-5"],
            ["role": "explore", "prefer_candidate": prior],
            ["role": "review", "prefer_candidate": prior, "override_candidate": prior],
            ["role": "review", "prefer_candidate": prior, "override_candidate": NSNull()],
        ]
        for args in arguments {
            let response = try await send(jsonRPC: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "pick", "arguments": args],
            ])
            let error = try XCTUnwrap(response.json?["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, -32602)
        }
    }

    func test_pickCapabilities_rejectMalformedListsAndRefuseEmptyAllowlist() async throws {
        let malformed: [Any] = [NSNull(), ["invocations": ["unknown"]], ["models": [NSNull()]],
                                ["instances": NSNull()], ["instances": "spare"], ["instances": [NSNull()]], ["instances": [" "]],
                                ["instances": ["\u{200B}", "spare"]],
                                ["extra": true]]
        for value in malformed {
            let response = try await send(jsonRPC: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "pick", "arguments": ["role": "explore", "capabilities": value]],
            ])
            let error = try XCTUnwrap(response.json?["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, -32602)
        }
        let refused: [[String: [String]]] = [["models": []], ["instances": []], ["instances": ["missing"]]]
        for capabilities in refused {
            let response = try await send(jsonRPC: [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": "pick", "arguments": ["role": "explore", "capabilities": capabilities]],
            ])
            let result = try XCTUnwrap(response.json?["result"] as? [String: Any])
            XCTAssertEqual(result["isError"] as? Bool, true)
            let content = try XCTUnwrap(result["content"] as? [[String: Any]])
            XCTAssertEqual(content.first?["text"] as? String, "no runnable route available for role 'explore'")
        }
    }

    // MARK: - Happy path

    func test_initializeListToolsAndPick_completesOverLoopback() async throws {
        let initialize = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": "2025-06-18",
                "capabilities": [:],
                "clientInfo": ["name": "PinemeterTests", "version": "1.0"],
            ],
        ])
        XCTAssertEqual(initialize.status, 200)
        let serverInfo = try XCTUnwrap(
            (initialize.json?["result"] as? [String: Any])?["serverInfo"] as? [String: Any]
        )
        XCTAssertEqual(serverInfo["name"] as? String, BrokerMCPServer.serverName)

        let initialized = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "method": "notifications/initialized",
        ])
        XCTAssertEqual(initialized.status, 202)

        let listTools = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list",
            "params": [:],
        ])
        XCTAssertEqual(listTools.status, 200)
        let tools = try XCTUnwrap(
            (listTools.json?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        )
        XCTAssertTrue(tools.contains { $0["name"] as? String == "pick" },
                      "tools/list must advertise the pick tool, got \(tools)")
        let pickTool = try XCTUnwrap(tools.first { $0["name"] as? String == "pick" })
        let pickDescription = try XCTUnwrap(pickTool["description"] as? String)
        XCTAssertTrue(pickDescription.contains("explicit request for a Fable review"))
        XCTAssertTrue(pickDescription.contains("`auto/claude-fable-5-2`"))
        XCTAssertTrue(pickDescription.contains("must not substitute another model"))

        let toolNames = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertEqual(toolNames, ["pick", "status", "down", "up", "refresh", "report", "audit", "reconcile_t3_run"],
                       "tools/list must advertise the original five tools plus report and audit")

        let pick = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": [
                "name": "pick",
                "arguments": ["role": "planning", "caller": "claude-code"],
            ],
        ])
        XCTAssertEqual(pick.status, 200)

        let decision = try decodeDecision(from: pick)
        XCTAssertEqual(decision["caller"] as? String, "claude-code",
                       "the decision must echo the caller it filtered for (D-01)")
        XCTAssertEqual(decision["role"] as? String, "planning")
        XCTAssertEqual(decision["route"] as? String, "native")
        XCTAssertEqual(decision["model"] as? String, "native/claude-opus-5-6")
        XCTAssertEqual(decision["agentModel"] as? String, "opus")
        let invocation = try XCTUnwrap(decision["invocation"] as? [String: Any])
        XCTAssertEqual(invocation["kind"] as? String, "agent")
        XCTAssertEqual(invocation["model"] as? String, "opus")
    }

    // MARK: - Configuration surface
    //
    // The contract used to reach a harness only by pasteboard, which meant it
    // was carried by whatever the user pasted and whenever they pasted it.
    // These three tests pin the paths that replace that: `instructions` on
    // initialize, the `configure` prompt, and the `audit` tool.

    func test_initialize_carriesTheRoutingContractAsServerInstructions() async throws {
        let initialize = try await sendInitialize()
        let result = try XCTUnwrap(initialize.json?["result"] as? [String: Any])
        let instructions = try XCTUnwrap(
            result["instructions"] as? String,
            "initialize must carry instructions; a client folds them into the model's prompt"
        )

        let lifecycle = BrokerSetupPrompt.t3DelegatedLifecycle
        XCTAssertEqual(instructions.components(separatedBy: lifecycle).count - 1, 1)
        XCTAssertTrue(instructions.contains(
            "Omit execution_context for a new top-level thread, a base other than the parent's committed HEAD, or no active parent.\n\n"
                + lifecycle + "\n\nA fresh, explicit operator instruction"
        ))

        XCTAssertTrue(instructions.contains("pick(role, caller)"))
        XCTAssertTrue(instructions.contains("`status` tool lists"))
        XCTAssertTrue(instructions.contains("`explore` for read-only codebase scanning"))
        XCTAssertTrue(instructions.contains(
            "Use `pm` only for project-PM thread starts and rotations; it has no fallback, so stop and report when its pick is unavailable."))
        XCTAssertTrue(instructions.contains("`verification` for test runs and plan checks"))
        XCTAssertTrue(instructions.contains("exactly matches the caller sent"))
        XCTAssertTrue(instructions.contains("`native` with `agent`"))
        XCTAssertTrue(instructions.contains("`t3` with `t3-dispatch`"))
        XCTAssertTrue(instructions.contains("`codex` with `agent` when caller is `codex`"))
        XCTAssertTrue(instructions.contains("`codex-exec` for every other caller"))
        XCTAssertTrue(instructions.contains("harness-native subagent tool"))
        XCTAssertTrue(instructions.contains("self-contained prompt"))
        XCTAssertTrue(instructions.contains("Stop without dispatching"))
        XCTAssertTrue(instructions.contains("Never add a second broker client"))
        XCTAssertTrue(instructions.contains("`override_candidate`"))
        XCTAssertTrue(instructions.contains("Never infer an override"))
        XCTAssertTrue(instructions.contains("explicit request for a Fable review"))
        XCTAssertTrue(instructions.contains("`auto/claude-fable-5-2`"))
        XCTAssertTrue(instructions.contains("must not substitute another model"))
        XCTAssertTrue(
            instructions.contains("wait for the user's approval"),
            "the approval boundary belongs in the instructions, not only in the prompt"
        )

        let capabilities = try XCTUnwrap(result["capabilities"] as? [String: Any])
        XCTAssertNotNil(capabilities["prompts"], "prompts capability must be advertised")
    }

    func test_toolDescriptionsCarryT3DelegatedLifecycle() async throws {
        _ = try await sendInitialize()
        let response = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:],
        ])
        XCTAssertEqual(response.status, 200)
        let tools = try XCTUnwrap(
            (response.json?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        )
        let downDescription = "Mark a route/candidate/instance unavailable for future picks. Bare `t3` is a deliberate route hold until expiry or explicit `up`; probes do not clear it. Never down bare `t3` for an outage because liveness checks already exclude unreachable T3 instances; for a usage_limit or credit wall on one lane, down that exact instance-qualified candidate. `target` is a cooldown key: a full candidate id (e.g. t3:claude_alt/claude-fable-5-2), an instance-resolved id, or a bare route (e.g. t3). `minutes` clamps to 1...10080 and defaults to 60; use 360 minutes to match a T3 credit-wall exhaustion cooldown. `until` is an RFC 3339 cooldown end, such as a T3 usageLimitResetAt, clamped to the same 1...10080-minute window; send `minutes` or `until`, never both. An `until` call answers with the deadline it stored."
        let reportDescription = "Attach a bounded started or terminal outcome to a broker decision. A `failed` or `exhausted` report may carry `failure_class`: `usage_limit` or `credit_wall` after a cooldown and backup fallback, `task_error` for an ordinary failure that must not reroute, or a T3 provider failure class."
        XCTAssertEqual(BrokerMCPServer.downTool.description, downDescription)
        XCTAssertEqual(BrokerMCPServer.reportTool.description, reportDescription)
        for (name, description) in [("down", downDescription), ("report", reportDescription)] {
            let tool = try XCTUnwrap(tools.first { $0["name"] as? String == name })
            XCTAssertEqual(tool["description"] as? String, description)
        }
    }

    func test_promptsListAndGet_serveTheConfigurePromptForThisEndpoint() async throws {
        _ = try await sendInitialize()

        let list = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 2, "method": "prompts/list",
        ])
        let prompts = try XCTUnwrap((list.json?["result"] as? [String: Any])?["prompts"] as? [[String: Any]])
        XCTAssertEqual(prompts.compactMap { $0["name"] as? String }, ["configure"])

        let get = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 3, "method": "prompts/get",
            "params": ["name": "configure"],
        ])
        let messages = try XCTUnwrap((get.json?["result"] as? [String: Any])?["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?["role"] as? String, "user")
        let content = try XCTUnwrap(messages.first?["content"] as? [String: Any])
        let text = try XCTUnwrap(content["text"] as? String)

        XCTAssertTrue(
            text.contains("http://127.0.0.1:\(port)/mcp"),
            "the served prompt must name the port the server actually bound"
        )
        XCTAssertTrue(text.contains("already registered against it"))
        XCTAssertTrue(text.contains("`audit` tool"))
        XCTAssertTrue(text.contains("Wait for explicit approval before changing user files"))

        let unknown = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 4, "method": "prompts/get",
            "params": ["name": "not-a-prompt"],
        ])
        XCTAssertNotNil(unknown.json?["error"], "an unknown prompt name must be an error, not an empty result")
    }

    /// An instruction root that states the whole contract for this test's
    /// ephemeral endpoint.
    private var completeInstructionRoot: String {
        """
        Register one MCP server named `pinemeter-broker` at `http://127.0.0.1:\(port)/mcp`.
        Call `pick(role, caller)` and require that the returned caller exactly matches the caller sent.
        Choose role names from the broker status tool, including explore and verification.
        Accept `native` with `agent` and `t3` with `t3-dispatch`. When caller is codex, accept codex with agent; use codex with codex-exec for every other caller.
        In Codex, use the harness-native subagent tool with the returned model and optional effort. Give the child a self-contained prompt that preserves the nested Pinemeter `pick(role, caller)` requirement.
        Stop without dispatching if the endpoint or result is unavailable, stale, or malformed.
        Pinemeter is the only model-routing authority. Never add another broker or fallback.
        Every task and every nested subtask that selects a model or route must call Pinemeter first \
        and use `pick(role, caller)`.
        A fresh explicit operator instruction may pass one `override_candidate`. Require \
        `source: human-override`. It bypasses quota caps and pacing gates. Never infer, persist, or reuse it. \
        Never bypass Pinemeter for an override.
        An explicit request for a Fable review passes `auto/claude-fable-5-2` as `override_candidate` \
        and must not substitute another model.
        """
    }

    func test_auditGradesSuppliedSourcesAndReturnsTheContract() async throws {
        let complete = completeInstructionRoot

        let audit = try await auditJSON(sources: [
            ["path": "~/.claude/CLAUDE.md", "kind": "instruction_root", "content": complete],
            [
                "path": "~/code/app/CLAUDE.md", "kind": "instruction_root",
                "content": "Use scripts/model-broker pick for routing.",
            ],
            [
                "path": "~/.claude/agents/worker.md", "kind": "agent_definition",
                "content": "tools: Read, Agent\nThis agent can spawn helpers.",
            ],
        ])

        XCTAssertEqual(audit["status"] as? String, "conflict", "the worst source sets the overall status")
        XCTAssertEqual(audit["endpoint"] as? String, "http://127.0.0.1:\(port)/mcp")

        let counts = try XCTUnwrap(audit["counts"] as? [String: Any])
        XCTAssertEqual(counts["pass"] as? Int, 1)
        XCTAssertEqual(counts["conflict"] as? Int, 1)
        XCTAssertEqual(counts["warning"] as? Int, 1)
        XCTAssertEqual(counts["unavailable"] as? Int, 0)

        let sources = try XCTUnwrap(audit["sources"] as? [[String: Any]])
        let byPath = Dictionary(uniqueKeysWithValues: sources.map { ($0["path"] as? String ?? "", $0) })
        XCTAssertEqual(byPath["~/.claude/CLAUDE.md"]?["status"] as? String, "pass")

        let project = try XCTUnwrap(byPath["~/code/app/CLAUDE.md"])
        XCTAssertEqual(project["status"] as? String, "conflict")
        let projectFindings = try XCTUnwrap(project["findings"] as? [[String: Any]])
        XCTAssertEqual(projectFindings.first?["kind"] as? String, "conflict")

        let agent = try XCTUnwrap(byPath["~/.claude/agents/worker.md"])
        XCTAssertEqual(agent["status"] as? String, "warning")
        let agentFindings = try XCTUnwrap(agent["findings"] as? [[String: Any]])
        XCTAssertEqual(agentFindings.first?["kind"] as? String, "missing_directive")

        // A finding names a directive. A session that has never seen Pinemeter
        // cannot act on a name alone, so the contract rides along.
        let contract = try XCTUnwrap(audit["contract"] as? [String: Any])
        let roots = try XCTUnwrap(contract["instruction_root"] as? [String])
        XCTAssertTrue(roots.contains { $0.contains("http://127.0.0.1:\(port)/mcp") })
        XCTAssertNotNil(contract["agent_definition"] as? String)
        XCTAssertEqual(contract["fragment"] as? String, InstructionAuditService.fragmentContractLine)

        let boundaries = try XCTUnwrap(audit["boundaries"] as? [String])
        XCTAssertTrue(boundaries.contains { $0.contains("never writes one") })
        XCTAssertTrue(boundaries.contains { $0.contains("wait for the user's approval") })
    }

    /// The `fragment` kind over the wire: conflicts only, no directives owed,
    /// and never a source of credit (issue #310).
    func test_auditFragmentKindChecksConflictsOnlyAndNeverCredits() async throws {
        let note = "~/.claude/universal/ci.md"
        let rootPath = "~/code/app/CLAUDE.md"
        let conflicting = "Use scripts/model-broker pick for routing."
        func source(_ report: [String: Any], _ path: String) throws -> [String: Any] {
            let sources = try XCTUnwrap(report["sources"] as? [[String: Any]])
            return try XCTUnwrap(sources.first { $0["path"] as? String == path })
        }

        // No conflict: pass, with no findings.
        let clean = try await auditJSON(sources: [
            ["path": note, "kind": "fragment", "content": "Run the linter before every commit."],
        ])
        XCTAssertEqual(clean["status"] as? String, "pass")
        let cleanSource = try source(clean, note)
        XCTAssertEqual(cleanSource["status"] as? String, "pass")
        XCTAssertEqual((cleanSource["findings"] as? [[String: Any]])?.count, 0)
        let cleanCounts = try XCTUnwrap(clean["counts"] as? [String: Any])
        XCTAssertEqual(cleanCounts["pass"] as? Int, 1)
        XCTAssertEqual(cleanCounts["warning"] as? Int, 0)

        // A conflict reads exactly as it does for an instruction root.
        let asFragment = try source(
            try await auditJSON(sources: [["path": note, "kind": "fragment", "content": conflicting]]), note
        )
        let asRoot = try source(
            try await auditJSON(sources: [["path": note, "kind": "instruction_root", "content": conflicting]]), note
        )
        XCTAssertEqual(asFragment["status"] as? String, "conflict")
        XCTAssertEqual(asFragment as NSDictionary, asRoot as NSDictionary)

        // A root whose only evidence is a reference to a fragment is not
        // credited, even when the fragment's text states the whole contract.
        let pointer: [String: Any] = [
            "path": rootPath, "kind": "instruction_root", "content": "Routing rules live in `\(note)`.",
        ]
        let viaFragment = try await auditJSON(sources: [
            pointer, ["path": note, "kind": "fragment", "content": completeInstructionRoot],
        ])
        let uncredited = try source(viaFragment, rootPath)
        XCTAssertEqual(uncredited["status"] as? String, "warning")
        let uncreditedFindings = try XCTUnwrap(uncredited["findings"] as? [[String: Any]])
        XCTAssertFalse(uncreditedFindings.isEmpty)
        XCTAssertTrue(uncreditedFindings.allSatisfy { $0["kind"] as? String == "missing_directive" })
        let viaFragmentCounts = try XCTUnwrap(viaFragment["counts"] as? [String: Any])
        XCTAssertEqual(viaFragmentCounts["pass"] as? Int, 1)
        XCTAssertEqual(viaFragmentCounts["warning"] as? Int, 1)
        XCTAssertEqual(viaFragmentCounts["credited"] as? Int, 0)

        // Unchanged: the same file sent as an instruction root lends its coverage.
        let viaRoot = try await auditJSON(sources: [
            pointer, ["path": note, "kind": "instruction_root", "content": completeInstructionRoot],
        ])
        XCTAssertEqual(try source(viaRoot, rootPath)["status"] as? String, "credited")
    }

    func test_auditSchemaAdvertisesTheFragmentKind() async throws {
        let listTools = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:],
        ])
        let tools = try XCTUnwrap(
            (listTools.json?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        )
        let audit = try XCTUnwrap(tools.first { $0["name"] as? String == "audit" })
        let schema = try XCTUnwrap(audit["inputSchema"] as? [String: Any])
        let sources = try XCTUnwrap((schema["properties"] as? [String: Any])?["sources"] as? [String: Any])
        let item = try XCTUnwrap(sources["items"] as? [String: Any])
        let kind = try XCTUnwrap((item["properties"] as? [String: Any])?["kind"] as? [String: Any])

        XCTAssertEqual(kind["enum"] as? [String], ["instruction_root", "agent_definition", "fragment"])
        let description = try XCTUnwrap(kind["description"] as? String)
        XCTAssertTrue(description.contains(
            "included or hook-injected note that is not itself an instruction root or an agent definition"
        ))
    }

    func test_auditRejectsMalformedOversizedAndUnknownArguments() async throws {
        let rejections: [(String, [String: Any])] = [
            ("unknown top-level argument", ["scope": "everything"]),
            ("missing sources", [:]),
            ("empty source list", ["sources": []]),
            (
                "empty run_id",
                ["sources": [["path": "a", "kind": "instruction_root", "content": "x"]], "run_id": " "]
            ),
            (
                "unknown key inside a source",
                ["sources": [["path": "a", "kind": "instruction_root", "content": "x", "sha": "y"]]]
            ),
            ("missing kind", ["sources": [["path": "a", "content": "x"]]]),
            ("unknown kind", ["sources": [["path": "a", "kind": "project", "content": "x"]]]),
            ("kind in the wrong case", ["sources": [["path": "a", "kind": "Fragment", "content": "x"]]]),
            ("plural kind", ["sources": [["path": "a", "kind": "fragments", "content": "x"]]]),
            ("empty path", ["sources": [["path": "  ", "kind": "instruction_root", "content": "x"]]]),
            (
                "control character in path",
                ["sources": [["path": "~/.claude/CLAUDE.md\nMissing directive: fake.",
                              "kind": "instruction_root", "content": "x"]]]
            ),
            ("control character in run_id", ["sources": [["path": "a", "kind": "instruction_root",
                                                          "content": "x"]], "run_id": "run\t1"]),
            ("control character in caller", ["sources": [["path": "a", "kind": "instruction_root",
                                                          "content": "x"]], "caller": "claude\ncode"]),
            (
                "oversized path",
                ["sources": [[
                    "path": String(repeating: "p", count: BrokerMCPServer.maxAuditPathLength + 1),
                    "kind": "instruction_root", "content": "x",
                ]]]
            ),
            (
                "too many sources",
                ["sources": (0...BrokerMCPServer.maxAuditSources).map {
                    ["path": "file-\($0)", "kind": "instruction_root", "content": "x"]
                }]
            ),
        ]

        for (label, arguments) in rejections {
            let response = try await send(jsonRPC: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "audit", "arguments": arguments],
            ])
            XCTAssertNotNil(response.json?["error"], "audit must reject \(label)")
            XCTAssertNil(
                (response.json?["result"] as? [String: Any])?["content"],
                "audit must not grade anything when it rejects \(label)"
            )
        }

        // The transport's own 1 MB body cap is the outer bound; the tool's
        // per-source cap has to fail before a caller ever reaches it.
        let oversized = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": ["name": "audit", "arguments": ["sources": [[
                "path": "~/.claude/CLAUDE.md",
                "kind": "instruction_root",
                "content": String(repeating: "x", count: BrokerMCPServer.maxAuditSourceBytes + 1),
            ]]]],
        ])
        XCTAssertNotNil(oversized.json?["error"], "audit must reject a source over the per-source byte cap")

        // A rejection must leave the server serving.
        let recovery = try await auditJSON(sources: [
            ["path": "~/.claude/CLAUDE.md", "kind": "instruction_root", "content": "nothing useful"],
        ])
        XCTAssertEqual(recovery["status"] as? String, "warning")
    }

    func test_auditRecordsTheGradedVerdictAndMergesBatchesSharingARunID() async throws {
        let conflicted = ["path": "~/.claude/CLAUDE.md", "kind": "instruction_root",
                          "content": "Use scripts/model-broker pick for routing."]
        let agent = ["path": "~/.claude/agents/worker.md", "kind": "agent_definition",
                     "content": "tools: Read, Agent\nThis agent can spawn helpers."]

        _ = try await auditJSON(sources: [conflicted], runID: "run-1", caller: "claude-code")
        let recordedFirst = await broker.latestInstructionCheck()
        let first = try XCTUnwrap(recordedFirst)
        XCTAssertEqual(first.caller, "claude-code")
        XCTAssertEqual(first.runID, "run-1")
        XCTAssertEqual(first.sources.map(\.path), ["~/.claude/CLAUDE.md"])
        XCTAssertEqual(first.status, .conflict)
        XCTAssertFalse(
            first.sources.contains { $0.findings.contains { $0.contains("model-broker pick for routing") } },
            "the record keeps findings, never the graded file content"
        )

        // A second batch under the same run must extend the check, not replace
        // it: an agent whose stack exceeds one call would otherwise record
        // only whichever batch happened to land last.
        _ = try await auditJSON(sources: [agent], runID: "run-1", caller: "claude-code")
        let recordedMerged = await broker.latestInstructionCheck()
        let merged = try XCTUnwrap(recordedMerged)
        XCTAssertEqual(merged.sources.map(\.path), ["~/.claude/CLAUDE.md", "~/.claude/agents/worker.md"])
        XCTAssertEqual(merged.count(of: .conflict), 1)
        XCTAssertEqual(merged.count(of: .warning), 1)

        // A different run replaces it outright.
        _ = try await auditJSON(sources: [agent], runID: "run-2")
        let recordedReplaced = await broker.latestInstructionCheck()
        let replaced = try XCTUnwrap(recordedReplaced)
        XCTAssertEqual(replaced.runID, "run-2")
        XCTAssertNil(replaced.caller)
        XCTAssertEqual(replaced.sources.map(\.path), ["~/.claude/agents/worker.md"])
    }

    func test_auditRejection_leavesTheRecordedCheckUntouched() async throws {
        _ = try await auditJSON(
            sources: [["path": "~/.claude/CLAUDE.md", "kind": "instruction_root", "content": "nothing"]],
            runID: "keeper"
        )

        let rejected = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "audit", "arguments": ["sources": []]],
        ])
        XCTAssertNotNil(rejected.json?["error"])

        let recorded = await broker.latestInstructionCheck()
        let check = try XCTUnwrap(recorded)
        XCTAssertEqual(check.runID, "keeper")
    }

    /// An identifier the store would silently drop has to be refused here, or
    /// two batches sent under it both succeed while each is treated as its own
    /// run and the recorded verdict quietly covers only the last one.
    func test_auditRefusesIdentifiersTheStoreWouldSilentlyDrop() async throws {
        for value in ["run\t1", "run\u{0}1"] {
            let response = try await send(jsonRPC: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "audit", "arguments": [
                    "sources": [["path": "a.md", "kind": "instruction_root", "content": "x"]],
                    "run_id": value,
                ]],
            ])
            XCTAssertNotNil(response.json?["error"], "audit must refuse run_id \(value.debugDescription)")
        }

        let recorded = await broker.latestInstructionCheck()
        XCTAssertNil(recorded, "a refused call must record nothing")
    }

    /// An agent that cannot read a path says so rather than dropping it, and
    /// the gap stays visible in the verdict.
    func test_auditAcceptsNullContentAndGradesItUnavailable() async throws {
        let audit = try await auditJSON(sources: [
            ["path": "~/.claude/CLAUDE.md", "kind": "instruction_root", "content": NSNull()],
        ])

        XCTAssertEqual(audit["status"] as? String, "unavailable")
        let sources = try XCTUnwrap(audit["sources"] as? [[String: Any]])
        XCTAssertEqual(sources.first?["status"] as? String, "unavailable")
        let findings = try XCTUnwrap(sources.first?["findings"] as? [[String: Any]])
        XCTAssertEqual(findings.first?["kind"] as? String, "unavailable")

        // Omitting the key entirely is still an error: a caller that forgot to
        // send content must not be read as "this file is unreadable".
        let omitted = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "audit", "arguments": [
                "sources": [["path": "a.md", "kind": "instruction_root"]],
            ]],
        ])
        XCTAssertNotNil(omitted.json?["error"])
    }

    private func sendInitialize(id: Int = 1) async throws -> Response {
        let response = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": id,
            "method": "initialize",
            "params": [
                "protocolVersion": "2025-06-18",
                "capabilities": [:],
                "clientInfo": ["name": "PinemeterTests", "version": "1.0"],
            ],
        ])
        XCTAssertEqual(response.status, 200)
        return response
    }

    private func auditJSON(
        sources: [[String: Any]],
        runID: String? = nil,
        caller: String? = nil
    ) async throws -> [String: Any] {
        var arguments: [String: Any] = ["sources": sources]
        if let runID { arguments["run_id"] = runID }
        if let caller { arguments["caller"] = caller }
        let response = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 7, "method": "tools/call",
            "params": ["name": "audit", "arguments": arguments],
        ])
        let result = try XCTUnwrap(response.json?["result"] as? [String: Any])
        XCTAssertNotEqual(result["isError"] as? Bool, true, "audit returned a tool error: \(result)")
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
            "audit content was not JSON: \(text)"
        )
    }

    func testPickStartedCompletedLifecycleOverLoopback() async throws {
        let pick = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": ["name": "pick", "arguments": ["role": "planning"]],
        ])
        let decisionID = try XCTUnwrap(try decodeDecision(from: pick)["decision_id"] as? String)

        let startedResult = try await callReport([
            "decision_id": decisionID,
            "status": "started",
            "thread_id": "thread-1",
            "session_id": "session-1",
        ])
        XCTAssertEqual(startedResult, "recorded")
        let completed: [String: Any] = [
            "decision_id": decisionID,
            "status": "completed",
            "duration_ms": 604_800_000,
            "actual_input_tokens": 11,
            "actual_cached_input_tokens": 12,
            "actual_cache_creation_input_tokens": 13,
            "actual_output_tokens": 15,
            "actual_reasoning_tokens": 14,
            "source_files": 3,
            "source_lines": 42,
            "generated_lines": 100,
            "docs_lines": 8,
            "trigger": "dependency",
        ]
        let completedResult = try await callReport(completed)
        XCTAssertEqual(completedResult, "recorded")
        let duplicateResult = try await callReport(completed)
        XCTAssertEqual(duplicateResult, "duplicate")
        let unknownResult = try await callReport([
            "decision_id": "unknown", "status": "started",
        ])
        XCTAssertEqual(unknownResult, "unknown_decision")

        let records = await auditStore.recordsSnapshot
        XCTAssertEqual(records.first?.decisionID, decisionID)
        XCTAssertEqual(
            records.first?.started?.threadID,
            BrokerLifecycleText.persistedIdentifier("thread-1")
        )
        XCTAssertEqual(records.first?.terminal?.sourceFiles, 3)
        XCTAssertEqual(records.first?.terminal?.sourceLines, 42)
        XCTAssertEqual(records.first?.terminal?.generatedLines, 100)
        XCTAssertEqual(records.first?.terminal?.docsLines, 8)
        XCTAssertEqual(records.first?.terminal?.trigger, .dependency)
        XCTAssertEqual(records.first?.terminal?.actualReasoningTokens, 14)
    }

    func testReportPersistenceFailureReturnsNoRecordedResult() async throws {
        let writer = FailAfterFirstAuditWrite()
        let failingStore = BrokerAuditStore(storeDirectory: tempDirectory, writer: writer.write)
        try await replaceServer(
            broker: BrokerService(
                cooldownStore: BrokerCooldownStore(
                    storeDirectory: tempDirectory,
                    cliCooldownsURL: tempDirectory.appendingPathComponent("failing-cli-cooldowns.json")
                ),
                auditStore: failingStore,
                livenessChecker: T3LivenessChecker(
                    pointerFileURL: tempDirectory.appendingPathComponent("failing-runtime.json")
                )
            )
        )

        let pick = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": ["name": "pick", "arguments": ["role": "planning"]],
        ])
        let decisionID = try XCTUnwrap(try decodeDecision(from: pick)["decision_id"] as? String)
        let response = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": [
                "name": "report",
                "arguments": ["decision_id": decisionID, "status": "started"],
            ],
        ])

        let error = try XCTUnwrap(response.json?["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, -32603)
        let message = try XCTUnwrap(error["message"] as? String)
        XCTAssertLessThanOrEqual(message.unicodeScalars.count, 128)
        XCTAssertFalse(message.contains("synthetic-sensitive-writer-detail"))
        XCTAssertNil(response.json?["result"])
        let failedRecords = await failingStore.recordsSnapshot
        XCTAssertNil(failedRecords.first?.started)
    }

    func testPickAuditPersistenceFailureReturnsSafeToolError() async throws {
        let sensitiveDetail = "synthetic-sensitive-writer-detail"
        let failingStore = BrokerAuditStore(
            storeDirectory: tempDirectory,
            writer: { _, _ in
                throw NSError(
                    domain: sensitiveDetail,
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: sensitiveDetail]
                )
            }
        )
        try await replaceServer(
            broker: BrokerService(
                auditStore: failingStore,
                idGenerator: { "decision-not-issued" }
            )
        )

        let response = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": ["name": "pick", "arguments": ["role": "planning"]],
        ])

        XCTAssertNil(response.json?["error"])
        let result = try XCTUnwrap(response.json?["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        XCTAssertEqual(text, "Audit persistence failed; no decision issued")
        XCTAssertLessThanOrEqual(text.unicodeScalars.count, 128)
        XCTAssertFalse(text.contains(sensitiveDetail))
        XCTAssertFalse(text.contains(tempDirectory.path))
        let records = await failingStore.recordsSnapshot
        XCTAssertTrue(records.isEmpty)
    }

    func testOutcomeVectorsThroughHTTPStore() async throws {
        for (index, c) in GoldenOutcomeFixtureTests.detailCases.enumerated() {
            // Each case gets a real persisted decision, so backup bounds reach the store.
            let pick = try await send(jsonRPC: [
                "jsonrpc": "2.0", "id": 1000 + index, "method": "tools/call",
                "params": ["name": "pick", "arguments": ["role": "planning", "caller": "codex"]],
            ])
            let decision = try decodeDecision(from: pick)
            let id = try XCTUnwrap(decision["decision_id"] as? String)
            let backups = (decision["backups"] as? [Any])?.count ?? 0
            var arguments = try XCTUnwrap(JSONSerialization.jsonObject(
                with: GoldenFixture.policyEncoder().encode(c.input)
            ) as? [String: Any])
            arguments["actual_total_tokens"] = arguments.removeValue(forKey: "total_tokens")
            arguments["decision_id"] = id
            arguments["status"] = c.status.rawValue
            let url = await auditStore.resolvedStoreURL
            let before = try Data(contentsOf: url)
            let response = try await reportResponse(arguments, id: 2000 + index)
            let refused = (try? c.input.normalized(status: c.status, backupCount: backups)) == nil
                && !c.input.isEmpty
            if refused {
                let error = try XCTUnwrap(response.json?["error"] as? [String: Any], c.name)
                XCTAssertEqual(error["code"] as? Int, -32602, c.name)
                XCTAssertEqual(error["message"] as? String, "Invalid params: Invalid lifecycle report parameters", c.name)
                XCTAssertEqual(try Data(contentsOf: url), before, c.name)
            } else {
                XCTAssertNil(response.json?["error"], c.name)
                let records = await auditStore.recordsSnapshot
                XCTAssertEqual(records.first(where: { $0.decisionID == id })?.outcome,
                               try c.input.normalized(status: c.status, backupCount: backups)?.resolvingReviewedIDs(
                                   decisionID: id, isKnown: { known in records.contains { $0.decisionID == known } }
                               ), c.name)
            }
        }
    }

    func testReviewResolutionAndDuplicateThroughHTTPStore() async throws {
        var ids: [String] = []
        for index in 0..<3 {
            let pick = try await send(jsonRPC: [
                "jsonrpc": "2.0", "id": 3000 + index, "method": "tools/call",
                "params": ["name": "pick", "arguments": ["role": "planning", "caller": "codex"]],
            ])
            ids.append(try XCTUnwrap(try decodeDecision(from: pick)["decision_id"] as? String))
        }
        let reviewer = ids[2]
        let result = try await reportText([
            "decision_id": reviewer, "status": "completed", "review_verdict": "pass-with-nits",
            "reviewed_decision_ids": [" \t" + ids[1] + "\n", ids[0], ids[1], reviewer, "remote-worker"],
        ])
        XCTAssertEqual(result, "recorded")
        let url = await auditStore.resolvedStoreURL
        let before = try Data(contentsOf: url)
        let duplicate = try await reportText(["decision_id": reviewer, "status": "completed", "review_verdict": "fail"])
        XCTAssertEqual(duplicate, "duplicate")
        XCTAssertEqual(try Data(contentsOf: url), before)
        let records = await auditStore.recordsSnapshot
        XCTAssertEqual(records.first(where: { $0.decisionID == reviewer })?.outcome,
                       .init(reviewVerdict: .passWithNits, reviewedDecisionIDs: [ids[1], ids[0]]))
    }

    func testReportFailureClassInvalidTable() async throws {
        let pick = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "pick", "arguments": ["role": "planning"]],
        ])
        let id = try XCTUnwrap(try decodeDecision(from: pick)["decision_id"] as? String)
        let cases: [(String, String, Any)] = [
            ("unknown", "failed", "rate_limit"),
            ("empty", "failed", ""),
            ("uppercase", "failed", "USAGE_LIMIT"),
            ("number", "failed", 1),
            ("bool", "failed", true),
            ("null", "failed", NSNull()),
            ("object", "failed", [String: Any]()),
            ("started", "started", "usage_limit"),
            ("completed", "completed", "task_error"),
        ]
        let url = await auditStore.resolvedStoreURL
        let before = try Data(contentsOf: url)
        for (index, c) in cases.enumerated() {
            let response = try await reportResponse([
                "decision_id": id, "status": c.1, "failure_class": c.2,
            ], id: index + 2)
            let error = try XCTUnwrap(response.json?["error"] as? [String: Any], c.0)
            XCTAssertEqual(error["code"] as? Int, -32602, c.0)
            XCTAssertEqual(error["message"] as? String, "Invalid params: Invalid lifecycle report parameters", c.0)
            let data = try XCTUnwrap(error["data"] as? [String: Any], c.0)
            XCTAssertEqual(data["detail"] as? String, "Invalid lifecycle report parameters", c.0)
            XCTAssertEqual(try Data(contentsOf: url), before, c.0)
        }
    }

    func testReportFailureClassAcceptedTable() async throws {
        let cases: [(String, String)] = [
            ("failed", "usage_limit"),
            ("failed", "provider_error"),
            ("failed", "transport_error"),
            ("failed", "permission_error"),
            ("failed", "validation_error"),
            ("failed", "unknown"),
            ("failed", "credit_wall"),
            ("failed", "task_error"),
            ("exhausted", "usage_limit"),
            ("exhausted", "credit_wall"),
        ]
        for (index, c) in cases.enumerated() {
            let pick = try await send(jsonRPC: [
                "jsonrpc": "2.0", "id": 100 + index, "method": "tools/call",
                "params": ["name": "pick", "arguments": ["role": "planning"]],
            ])
            let id = try XCTUnwrap(try decodeDecision(from: pick)["decision_id"] as? String)
            let result = try await reportText([
                "decision_id": id, "status": c.0, "failure_class": c.1,
            ])
            XCTAssertEqual(result, "recorded", c.1)
            let restarted = BrokerAuditStore(storeDirectory: tempDirectory)
            let records = await restarted.recordsSnapshot
            XCTAssertEqual(records.first { $0.decisionID == id }?.outcome?.failureClass?.rawValue, c.1)
        }
    }

    func testReportRejectsInvalidWireValuesBeforeMutation() async throws {
        let spy = ReportBrokerSpy(directory: tempDirectory)
        try await replaceServer(broker: spy)
        let longID = String(repeating: "x", count: 129)
        let invalid: [[String: Any]] = [
            ["decision_id": "d", "status": "completed", "review_verdict": "unknown"],
            ["decision_id": "d", "status": "completed", "review_verdict": 1],
            ["decision_id": "d", "status": "completed", "review_verdict": NSNull()],
            ["decision_id": "d", "status": "started", "review_verdict": "pass"],
            ["decision_id": "d", "status": "failed", "review_verdict": "fail"],
            ["decision_id": "d", "status": "exhausted", "review_verdict": "inconclusive"],
            ["decision_id": "d", "status": "completed", "reviewed_decision_ids": ["worker"]],
            ["decision_id": "d", "status": "completed", "reviewed_decision_ids": []],
            ["decision_id": "d", "status": "completed", "review_verdict": "pass", "reviewed_decision_ids": [1]],
            ["decision_id": "d", "status": "completed", "review_verdict": "pass", "reviewed_decision_ids": ["worker", 1]],
            ["decision_id": "d", "status": "completed", "review_verdict": "pass", "reviewed_decision_ids": [NSNull()]],
            ["decision_id": "d", "status": "completed", "review_verdict": "pass", "reviewed_decision_ids": NSNull()],
            ["decision_id": "d", "status": "completed", "review_verdict": "pass", "reviewed_decision_ids": "worker"],
            ["decision_id": "d", "status": "completed", "review_verdict": "pass", "reviewed_decision_ids": Array(repeating: "worker", count: 9)],
            ["decision_id": "d", "status": "completed", "review_verdict": "pass", "reviewed_decision_ids": [longID]],
            ["decision_id": "d", "status": "completed", "backup_index": "1"],
            ["decision_id": "d", "status": "completed", "backup_index": true],
            ["decision_id": "d", "status": "completed", "backup_index": 0.5],
            ["decision_id": "d", "status": "completed", "backup_index": -1],
            ["decision_id": "d", "status": "completed", "backup_index": 3],
            ["decision_id": "d", "status": "completed", "actual_total_tokens": "1"],
            ["decision_id": "d", "status": "completed", "actual_total_tokens": true],
            ["decision_id": "d", "status": "completed", "actual_total_tokens": 0.5],
            ["decision_id": "d", "status": "completed", "actual_total_tokens": NSNull()],
            ["decision_id": "d", "status": "completed", "harness_version": 1],
            ["decision_id": "d", "status": "completed", "served_model": NSNull()],
            ["status": "started"],
            ["decision_id": "", "status": "started"],
            ["decision_id": "   ", "status": "started"],
            ["decision_id": "d"],
            ["decision_id": "d", "status": "pending"],
            ["decision_id": "d", "status": "started", "unknown": true],
            ["decision_id": longID, "status": "started"],
            ["decision_id": "d", "status": "completed", "duration_ms": 1.5],
            ["decision_id": "d", "status": "completed", "duration_ms": -1],
            ["decision_id": "d", "status": "completed", "duration_ms": 604_800_001],
            ["decision_id": "d", "status": "completed", "actual_input_tokens": -1],
            ["decision_id": "d", "status": "completed", "actual_input_tokens": 2_147_483_648],
            ["decision_id": "d", "status": "started", "source_files": 0],
            ["decision_id": "d", "status": "started", "source_lines": 0],
            ["decision_id": "d", "status": "started", "generated_lines": 0],
            ["decision_id": "d", "status": "started", "docs_lines": 0],
            ["decision_id": "d", "status": "started", "trigger": "uncertain"],
            ["decision_id": "d", "status": "completed", "source_files": -1],
            ["decision_id": "d", "status": "completed", "source_files": 2_147_483_648],
            ["decision_id": "d", "status": "completed", "source_lines": -1],
            ["decision_id": "d", "status": "completed", "source_lines": 2_147_483_648],
            ["decision_id": "d", "status": "completed", "generated_lines": -1],
            ["decision_id": "d", "status": "completed", "generated_lines": 2_147_483_648],
            ["decision_id": "d", "status": "completed", "docs_lines": -1],
            ["decision_id": "d", "status": "completed", "docs_lines": 2_147_483_648],
            ["decision_id": "d", "status": "completed", "source_files": "synthetic-secret-value"],
            ["decision_id": "d", "status": "completed", "trigger": "other"],
            ["decision_id": "d", "status": "completed", "actual_output_tokens": 1,
             "actual_reasoning_tokens": 2],
            ["decision_id": "d", "status": "started", "duration_ms": 0],
            ["decision_id": "d", "status": "completed", "failure_reason": "no"],
            ["decision_id": "d", "status": "failed", "failure_reason": " \u{0000}\u{000A} "],
            ["decision_id": "d", "status": "completed", "duration_ms": ["raw": "request"]],
            ["decision_id": "d", "status": "failed", "raw_request": ["prompt": "secret"]],
            ["decision_id": "d", "status": "failed", "raw_error": ["message": "secret"]],
        ]

        for (index, arguments) in invalid.enumerated() {
            let response = try await reportResponse(arguments, id: index + 1)
            let error = try XCTUnwrap(
                response.json?["error"] as? [String: Any],
                "case \(index) unexpectedly succeeded: \(String(describing: response.json))"
            )
            XCTAssertEqual(error["code"] as? Int, -32602, "case \(index)")
        }

        let nonfinite = Data("""
        {"jsonrpc":"2.0","id":99,"method":"tools/call","params":{"name":"report","arguments":{"decision_id":"d","status":"completed","duration_ms":1e309}}}
        """.utf8)
        let nonfiniteResponse = try await perform(
            method: "POST",
            path: BrokerMCPServer.endpointPath,
            body: nonfinite
        )
        // Nonfinite JSON is rejected by the SDK parser before tool dispatch.
        XCTAssertEqual(
            (nonfiniteResponse.json?["error"] as? [String: Any])?["code"] as? Int,
            -32700
        )
        let reportCount = await spy.reportCount
        XCTAssertEqual(reportCount, 0)
    }

    func testReportDoesNotPersistSecretBearingStrings() async throws {
        let auditURL = tempDirectory.appendingPathComponent("broker-audit.json")
        let sentinels = [
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signaturePart1234",
            "AKIAIOSFODNN7EXAMPLE",
            "sk-proj-abcdefghijklmnopqrstuvwxyz123456",
            "AIzaSyDUMMYDUMMYDUMMYDUMMYDUMMYDUMMY",
            TestConstants.githubShapedSentinel,
            TestConstants.slackShapedSentinel,
            "opaque-r4Nd0m-7Qv2Lm9Xc5Pk8Ws3Ha6Tf1Zy",
        ]

        for (index, sentinel) in sentinels.enumerated() {
            let pick = try await send(jsonRPC: [
                "jsonrpc": "2.0",
                "id": 100 + index,
                "method": "tools/call",
                "params": ["name": "pick", "arguments": ["role": "planning"]],
            ])
            let decisionID = try XCTUnwrap(try decodeDecision(from: pick)["decision_id"] as? String)
            let started = try await callReport([
                "decision_id": decisionID,
                "status": "started",
                "thread_id": sentinel,
                "session_id": sentinel,
            ])
            XCTAssertEqual(started, "recorded")
            let failed = try await callReport([
                "decision_id": decisionID,
                "status": "failed",
                "failure_reason": "provider rejected \(sentinel)",
            ])
            XCTAssertEqual(failed, "recorded")
        }

        let text = String(decoding: try Data(contentsOf: auditURL), as: UTF8.self)
        for sentinel in sentinels {
            XCTAssertFalse(text.contains(sentinel))
            XCTAssertFalse(text.contains(String(sentinel.prefix(16))))
            XCTAssertFalse(text.contains(String(sentinel.suffix(16))))
        }
        XCTAssertTrue(text.contains("sha256:"))

        let restarted = BrokerAuditStore(storeDirectory: tempDirectory)
        let persistedReasons = await restarted.recordsSnapshot.compactMap(\.terminal?.failureReason)
        XCTAssertEqual(persistedReasons.count, sentinels.count)
        XCTAssertEqual(Set(persistedReasons), ["reported_failure"])
    }

    func testReportAcceptsBoundedScalarsAndSanitizesFailureReason() async throws {
        let spy = ReportBrokerSpy(directory: tempDirectory)
        try await replaceServer(broker: spy)
        let maxID = String(repeating: "x", count: 128)
        let maxTokens = 2_147_483_647

        let started = try await reportText([
            "decision_id": maxID,
            "status": "started",
            "thread_id": maxID,
            "session_id": "s",
        ])
        XCTAssertEqual(started, "recorded")
        for status in ["completed", "failed", "exhausted"] {
            var arguments: [String: Any] = [
                "decision_id": status == "completed" ? "d" : maxID,
                "status": status,
                "duration_ms": 604_800_000,
                "actual_input_tokens": maxTokens,
                "actual_cached_input_tokens": maxTokens,
                "actual_cache_creation_input_tokens": maxTokens,
                "actual_output_tokens": maxTokens,
                "actual_reasoning_tokens": maxTokens,
                "source_files": maxTokens,
                "source_lines": maxTokens,
                "generated_lines": maxTokens,
                "docs_lines": maxTokens,
                "trigger": "uncertain",
            ]
            if status != "completed" {
                arguments["failure_reason"] = " \u{0000}" + String(repeating: "x", count: 300) + "\u{000A} "
            }
            let result = try await reportText(arguments)
            XCTAssertEqual(result, "recorded")
        }

        let reports = await spy.reportsSnapshot
        XCTAssertEqual(reports.count, 4)
        XCTAssertEqual(reports[0].decisionID, maxID)
        XCTAssertEqual(reports[0].threadID, maxID)
        XCTAssertEqual(reports[0].sessionID, "s")
        XCTAssertEqual(reports[1].durationMS, 604_800_000)
        XCTAssertEqual(reports[1].actualReasoningTokens, maxTokens)
        for report in reports.dropFirst() {
            XCTAssertEqual(report.sourceFiles, maxTokens)
            XCTAssertEqual(report.sourceLines, maxTokens)
            XCTAssertEqual(report.generatedLines, maxTokens)
            XCTAssertEqual(report.docsLines, maxTokens)
            XCTAssertEqual(report.trigger, .uncertain)
        }
        XCTAssertEqual(reports[2].failureReason, "reported_failure")
        XCTAssertEqual(reports[3].failureReason, "reported_failure")
    }

    /// Native T3 child thread IDs exceed 128 scalars (pinemeter-private#419). The limit for
    /// `thread_id` and `session_id` is 512, the same as `thread_scope.thread_id`; `decision_id`
    /// stays at 128.
    func testReportAcceptsNativeChildLengthThreadAndSessionIDsAndRefusesOver512() async throws {
        let spy = ReportBrokerSpy(directory: tempDirectory)
        try await replaceServer(broker: spy)
        let nativeChildID = String(repeating: "t", count: 169)
        let maxID = String(repeating: "m", count: 512)

        let native = try await reportText([
            "decision_id": "d", "status": "started",
            "thread_id": nativeChildID, "session_id": nativeChildID,
        ])
        XCTAssertEqual(native, "recorded")
        let atLimit = try await reportText([
            "decision_id": "d", "status": "started",
            "thread_id": maxID, "session_id": maxID,
        ])
        XCTAssertEqual(atLimit, "recorded")
        let accepted = await spy.reportsSnapshot
        XCTAssertEqual(accepted.map(\.threadID), [nativeChildID, maxID])
        XCTAssertEqual(accepted.map(\.sessionID), [nativeChildID, maxID])

        let overLimit = String(repeating: "o", count: 513)
        for (index, key) in ["thread_id", "session_id"].enumerated() {
            let response = try await reportResponse(
                ["decision_id": "d", "status": "started", key: overLimit], id: index + 1
            )
            let error = try XCTUnwrap(response.json?["error"] as? [String: Any], key)
            XCTAssertEqual(error["code"] as? Int, -32602, key)
            XCTAssertEqual(error["message"] as? String, "Invalid params: Invalid lifecycle report parameters", key)
            let data = try XCTUnwrap(error["data"] as? [String: Any], key)
            XCTAssertEqual(data["detail"] as? String, "Invalid lifecycle report parameters", key)
        }
        // decision_id keeps its 128 limit.
        let longDecision = try await reportResponse(
            ["decision_id": String(repeating: "x", count: 129), "status": "started"], id: 3
        )
        XCTAssertEqual((longDecision.json?["error"] as? [String: Any])?["code"] as? Int, -32602)
        let reportCount = await spy.reportCount
        XCTAssertEqual(reportCount, 2)

        // The store hashes the accepted value, so stored size is independent of the limit.
        let persisted = try XCTUnwrap(BrokerLifecycleText.persistedIdentifier(maxID))
        XCTAssertEqual(persisted.count, 71)
        XCTAssertTrue(persisted.hasPrefix("sha256:"))
        XCTAssertNil(BrokerLifecycleText.persistedIdentifier(overLimit))
        XCTAssertNil(BrokerLifecycleText.normalizedIdentifier(String(repeating: "x", count: 129)))
    }

    /// Replays the table `pinemeterd` replays over its own wire: every malformed
    /// report keeps the one opaque sentence and is counted under the reason the
    /// table names (#428).
    func testMalformedReportsAreCountedUnderTheSharedReasons() async throws {
        let spy = ReportBrokerSpy(directory: tempDirectory)
        try await replaceServer(broker: spy)
        let table = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("pinemeterd/internal/testfixtures/data/report-rejection-reasons.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: table)) as? [String: Any])
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)
        for (index, item) in cases.enumerated() {
            let name = try XCTUnwrap(item["name"] as? String)
            let arguments = try XCTUnwrap(item["arguments"] as? [String: Any], name)
            let response = try await reportResponse(arguments, id: 1000 + index)
            let error = try XCTUnwrap(response.json?["error"] as? [String: Any], name)
            XCTAssertEqual(error["code"] as? Int, -32602, name)
            XCTAssertEqual(error["message"] as? String, "Invalid params: Invalid lifecycle report parameters", name)
            let reasons = await spy.rejectedReasons
            XCTAssertEqual(reasons.count, index + 1, name)
            XCTAssertEqual(reasons.last?.rawValue, item["reason"] as? String, name)
        }
        let reportCount = await spy.reportCount
        XCTAssertEqual(reportCount, 0)
    }

    func test_twoIndependentClientsCanInitializeConsecutively() async throws {
        for (id, clientName) in [(101, "FirstClient"), (102, "SecondClient")] {
            let response = try await send(jsonRPC: [
                "jsonrpc": "2.0",
                "id": id,
                "method": "initialize",
                "params": [
                    "protocolVersion": "2025-06-18",
                    "capabilities": [:],
                    "clientInfo": ["name": clientName, "version": "1.0"],
                ],
            ])

            XCTAssertEqual(response.status, 200)
            XCTAssertNil(response.json?["error"], "\(clientName) initialize failed: \(String(describing: response.json))")
            let result = try XCTUnwrap(response.json?["result"] as? [String: Any])
            let serverInfo = try XCTUnwrap(result["serverInfo"] as? [String: Any])
            XCTAssertEqual(serverInfo["name"] as? String, BrokerMCPServer.serverName)
        }
    }

    func test_pickWithoutCallerArgument_echoesTheDefaultCaller() async throws {
        let pick = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": ["name": "pick", "arguments": ["role": "explore"]],
        ])
        XCTAssertEqual(pick.status, 200)

        let decision = try decodeDecision(from: pick)
        XCTAssertEqual(decision["caller"] as? String, BrokerPolicy.defaultCaller)
        // `explore` is the shipped role led by a GPT model. No T3 liveness has
        // been pushed into the service, so its T3 lane fails CLOSED and the pick
        // falls to codex.
        //
        // No oracle has been pushed either, and that is deliberately NOT enough
        // to demote the codex lane: an absent snapshot is ignorance, not
        // evidence that this machine has no ChatGPT. Demotion needs a snapshot
        // that positively reports no source — see
        // `BrokerEngineTests.test_codexLaneWithNoChatGPTAccount_...`.
        XCTAssertEqual(decision["route"] as? String, "codex")
    }

    func test_t3ChildContext_returnsDelegateAndOmittedContextKeepsDispatch() async throws {
        await broker.updatePolicy(BrokerPolicy(roles: ["execution": [
            BrokerCandidate(route: .t3, instance: "codex", model: "gpt-6.1-sol", effort: .high),
        ]]))
        await broker.updateT3Liveness(["codex": T3Liveness(reachable: true, why: "http 200")])
        for (id, context) in [(1, Optional("t3-child")), (2, nil)] {
            var arguments = ["role": "execution", "caller": "codex"]
            if let context { arguments["execution_context"] = context }
            let pick = try await send(jsonRPC: [
                "jsonrpc": "2.0", "id": id, "method": "tools/call",
                "params": ["name": "pick", "arguments": arguments],
            ])
            let decision = try decodeDecision(from: pick)
            XCTAssertEqual(decision["caller"] as? String, "codex")
            XCTAssertEqual(decision["route"] as? String, "t3")
            XCTAssertEqual(decision["model"] as? String, "t3:codex/gpt-6.1-sol")
            XCTAssertFalse(try XCTUnwrap(decision["decision_id"] as? String).isEmpty)
            let invocation = try XCTUnwrap(decision["invocation"] as? [String: Any])
            XCTAssertEqual(invocation["model"] as? String, "gpt-6.1-sol")
            XCTAssertEqual(invocation["instanceId"] as? String, "codex")
            XCTAssertEqual(invocation["effort"] as? String, decision["effort"] as? String)
            XCTAssertEqual(invocation["effort"] as? String, "high")
            XCTAssertEqual(invocation["kind"] as? String, context == nil ? "t3-dispatch" : "t3-delegate")
            XCTAssertEqual(invocation["command"] as? String, context == nil ? "/t3-dispatch" : nil)
            let data = try JSONSerialization.data(withJSONObject: decision)
            let decoded = try GoldenFixture.decoder().decode(BrokerDecision.self, from: data)
            XCTAssertEqual(decoded.invocation.kind, context == nil ? "t3-dispatch" : "t3-delegate")
            if context != nil {
                let decisionID = try XCTUnwrap(decoded.decisionID)
                let started = try await callReport(["decision_id": decisionID, "status": "started", "thread_id": "child-1"])
                let completed = try await callReport(["decision_id": decisionID, "status": "completed", "duration_ms": 100])
                XCTAssertEqual(started, "recorded")
                XCTAssertEqual(completed, "recorded")
                let records = await auditStore.recordsSnapshot
                let record = try XCTUnwrap(records.first { $0.decisionID == decisionID })
                XCTAssertEqual(record.invocation, decoded.invocation)
                XCTAssertEqual(record.terminal?.status, .completed)
            }
        }
    }

    func test_existingThreadPickRequiresScopeAndRefusesUnreconciledSuccess() async throws {
        try await replaceServer(accessPolicy: .init(networkAccess: .loopback, apiKeyMode: .none, apiKey: Self.testAPIKey))
        await broker.updatePolicy(BrokerPolicy(roles: ["execution": [
            BrokerCandidate(route: .t3, instance: "codex", model: "gpt-6.1-sol", effort: .high),
        ]]))
        await broker.updateT3Liveness(["codex": T3Liveness(reachable: true, why: "http 200")])
        var arguments: [String: Any] = [
            "role": "execution", "caller": "codex", "execution_context": "t3-existing-thread",
            "t3_targets": [["instance_id": "codex", "model": "gpt-6.1-sol", "effort": "high"]],
        ]
        let missing = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "pick", "arguments": arguments],
        ])
        XCTAssertNotNil(missing.json?["error"])
        arguments["thread_scope"] = ["environment_id": "env-1", "project_id": "project-1", "thread_id": "thread-1"]
        let pick = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": ["name": "pick", "arguments": arguments],
        ])
        let decision = try decodeDecision(from: pick)
        let decisionID = try XCTUnwrap(decision["decision_id"] as? String)
        let records = await auditStore.recordsSnapshot
        let record = try XCTUnwrap(records.first { $0.decisionID == decisionID })
        XCTAssertEqual(record.threadScope?.threadID, "thread-1")
        XCTAssertEqual(record.invocation, .t3ExistingThread(model: "gpt-6.1-sol", instanceId: "codex", effort: .high))
        for status in ["started", "completed"] {
            let report = try await send(jsonRPC: [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": ["name": "report", "arguments": ["decision_id": decisionID, "status": status]],
            ])
            XCTAssertNotNil(report.json?["error"], status)
        }
        var receipt: [String: Any] = [
            "decision_id": decisionID, "thread_scope": arguments["thread_scope"]!,
            "candidate": "t3:codex/gpt-6.1-sol",
            "target": ["instance_id": "codex", "model": "gpt-6.1-sol", "effort": "high"],
            "run_id": "run-1", "message_id": "message-1", "attempt_id": "attempt-1",
        ]
        func reconcile(_ input: [String: Any], signed: Bool = true) async throws -> Response {
            try await send(jsonRPC: [
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": ["name": "reconcile_t3_run", "arguments": input],
            ], extraHeaders: signed ? ["Authorization": "Bearer " + Self.testAPIKey] : [:])
        }
        let unauthorized = try await reconcile(receipt, signed: false)
        let unauthorizedResult = unauthorized.json?["result"] as? [String: Any]
        XCTAssertEqual(unauthorizedResult?["isError"] as? Bool, true)
        let accepted = try await reconcile(receipt)
        XCTAssertNil(accepted.json?["error"])
        let repeated = try await reconcile(receipt)
        XCTAssertNil(repeated.json?["error"])
        receipt["attempt_id"] = "later-attempt"
        let replaced = try await reconcile(receipt)
        XCTAssertNotNil(replaced.json?["error"])
        let completed = try await callReport(["decision_id": decisionID, "status": "completed", "thread_id": "owner-thread"])
        XCTAssertEqual(completed, "recorded")
        let updated = await auditStore.recordsSnapshot.first { $0.decisionID == decisionID }
        XCTAssertEqual(updated?.t3RunReceipt?.attemptID, "attempt-1")
    }

    func test_unknownExecutionContextIsRejected() async throws {
        let pick = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "pick", "arguments": [
                "role": "execution", "caller": "codex", "execution_context": "unknown",
            ]],
        ])
        XCTAssertNotNil(pick.json?["error"], "Unknown execution context must fail before a pick is issued")
    }

    func test_receiptReaderHTTP() async throws {
        let entries = ["a", "b"].map { suffix in
            BrokerReceiptRegistry.Entry(principal: .init(id: "owner-" + suffix, caller: "codex"),
                                        digest: Data(SHA256.hash(data: Data(("reader-" + suffix).utf8))))
        }
        let registry = try BrokerReceiptRegistry(entries)
        XCTAssertThrowsError(try BrokerReceiptRegistry(entries + entries))
        await server.stop()
        server = BrokerMCPServer.makeLoopbackServer(broker: broker, port: 0, version: "test",
            accessPolicy: Self.keyRequiringPolicy, receiptRegistry: registry)
        port = try await server.start()
        func call(_ name: String, _ args: [String: Any], token: String? = BrokerHTTPServerTests.testAPIKey) async throws -> Response {
            try await send(jsonRPC: ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                    "params": ["name": name, "arguments": args]],
                           extraHeaders: token.map { ["Authorization": "Bearer " + $0] } ?? [:])
        }
        await broker.updatePolicy(BrokerPolicy(roles: ["execution": [
            BrokerCandidate(route: .t3, instance: "codex", model: "gpt-6.1-sol", effort: .high),
        ]]))
        await broker.updateT3Liveness(["codex": T3Liveness(reachable: true, why: "http 200")])
        let pick = try await call("pick", ["role": "execution", "caller": "codex"])
        let id = try XCTUnwrap(decodeDecision(from: pick)["decision_id"] as? String)
        var binding: [String: Any] = [
            "decision_id": id, "candidate": "t3:codex/gpt-6.1-sol",
            "thread_scope": ["environment_id": "env-1", "project_id": "project-1", "thread_id": "thread-1"],
            "target": ["instance_id": "codex", "model": "gpt-6.1-sol", "effort": "high"],
            "run_id": "run-1", "message_id": "message-1", "attempt_id": "attempt-1", "receipt_principal_id": "unknown",
        ]
        let rejected = try await call("reconcile_t3_run", binding)
        XCTAssertNotNil(rejected.json?["error"])
        binding["receipt_principal_id"] = "owner-a"
        let written = try await call("reconcile_t3_run", binding)
        XCTAssertNotNil(written.json?["result"])
        let name = "read_t3_run_receipt"
        let lookup = ["decision_id": id]
        let owned = try await call(name, lookup, token: "reader-a")
        let payload = try decodeDecision(from: owned)
        XCTAssertEqual(Set(payload.keys), Set(binding.keys).subtracting(["receipt_principal_id"]))
        XCTAssertEqual(payload["attempt_id"] as? String, "attempt-1")
        let denied = try await call(name, lookup, token: "reader-b")
        let missing = try await call(name, ["decision_id": "missing"], token: "reader-b")
        let deniedResult = try XCTUnwrap(denied.json?["result"] as? NSDictionary)
        XCTAssertEqual(deniedResult, missing.json?["result"] as? NSDictionary)
        XCTAssertEqual(deniedResult["isError"] as? Bool, true)
        XCTAssertEqual((deniedResult["content"] as? [[String: String]])?.first?["text"], "receipt_not_found")
        for token in [nil, "obsolete", Self.testAPIKey] {
            let response = try await call(name, lookup, token: token)
            XCTAssertEqual(response.status, 401)
            XCTAssertEqual(String(decoding: response.data, as: UTF8.self), "Unauthorized")
        }
        let forbidden = try await call("reconcile_t3_run", binding, token: "reader-a")
        XCTAssertEqual(forbidden.status, 403)
        let batch = #"[{"id":1,"jsonrpc":"2.0","method":"tools/call","params":{"name":"read_t3_run_receipt","arguments":{"decision_id":"\#(id)"}}},{"id":2,"jsonrpc":"2.0","method":"tools/list"}]"#
        let wrongPurpose = try await perform(method: "POST", path: "/mcp", body: Data(batch.utf8),
                                             extraHeaders: ["Authorization": "Bearer " + Self.testAPIKey])
        XCTAssertEqual(wrongPurpose.status, 401)
        for (args, code, status, badOrigin) in [
            ("[]", -32602, 200, 403),
            (#"{"decision_id":"\#(id)","caller":"codex"}"#, -32602, 200, 403),
            (#"{"decision_id":"missing","decision_id":"also-missing"}"#, -32602, 200, 403),
            (#"{"decision_id":"\uD800"}"#, -32700, 400, 400),
        ] {
            let body = #"{"id":1,"jsonrpc":"2.0","method":"tools/call","params":{"name":"read_t3_run_receipt","arguments":"ARGS"}}"#
                .replacingOccurrences(of: #""ARGS""#, with: args)
            let response = try await perform(method: "POST", path: "/mcp", body: Data(body.utf8),
                                             extraHeaders: ["Authorization": "Bearer reader-b"])
            XCTAssertEqual(response.status, status)
            XCTAssertEqual((response.json?["error"] as? [String: Any])?["code"] as? Int, code)
            let blocked = try await perform(method: "POST", path: "/mcp", body: Data(body.utf8),
                                           extraHeaders: ["Authorization": "Bearer reader-b", "Origin": "https://other.example"])
            XCTAssertEqual(blocked.status, badOrigin)
        }
    }

    func test_pickWithExplicitOverride_returnsAuditableOneCallDecision() async throws {
        await configureDetectedCodexInstance()
        await broker.updateT3Liveness(["codex": T3Liveness(reachable: true, why: "http 200")])

        let pick = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": "pick",
                "arguments": [
                    "role": "planning",
                    "caller": "codex",
                    "override_candidate": "t3:codex/gpt-6.2-sol",
                ],
            ],
        ])

        let decision = try decodeDecision(from: pick)
        XCTAssertEqual(decision["source"] as? String, "human-override")
        XCTAssertEqual(decision["model"] as? String, "t3:codex/gpt-6.2-sol")
        XCTAssertEqual(decision["route"] as? String, "t3")
        let invocation = try XCTUnwrap(decision["invocation"] as? [String: Any])
        XCTAssertEqual(invocation["kind"] as? String, "t3-dispatch")
        XCTAssertEqual(invocation["instanceId"] as? String, "codex")
        XCTAssertEqual((decision["backups"] as? [Any])?.count, 0)

        let normal = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": [
                "name": "pick",
                "arguments": ["role": "planning", "caller": "claude-code"],
            ],
        ])
        let normalDecision = try decodeDecision(from: normal)
        XCTAssertEqual(normalDecision["source"] as? String, "policy")
        XCTAssertEqual(normalDecision["model"] as? String, "native/claude-opus-5-6")
    }

    func test_pickWithUnavailableOverride_returnsToolError() async throws {
        await configureDetectedCodexInstance()
        let pick = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": "pick",
                "arguments": [
                    "role": "planning",
                    "caller": "codex",
                    "override_candidate": "t3:codex/gpt-6.2-sol",
                ],
            ],
        ])

        let result = try XCTUnwrap(pick.json?["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let error = try XCTUnwrap(content.first?["text"] as? String)
        XCTAssertTrue(error.contains("unavailable after automatic refresh"), error)
        XCTAssertTrue(error.contains("Open T3 Code, then retry"), error)
    }

    func test_pickWithUnknownRole_returnsToolErrorListingKnownRoles() async throws {
        let pick = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": ["name": "pick", "arguments": ["role": "nonsense"]],
        ])
        XCTAssertEqual(pick.status, 200)

        let result = try XCTUnwrap(pick.json?["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        XCTAssertTrue(text.contains("nonsense"), "error should name the unknown role, got: \(text)")
        XCTAssertTrue(text.contains("planning"), "error should list known roles, got: \(text)")
    }

    func test_downPickUpSequence_changesThenRestoresPickAvailability() async throws {
        let pickPlanning: () async throws -> [String: Any] = {
            let response = try await self.send(jsonRPC: [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": ["name": "pick", "arguments": ["role": "planning"]],
            ])
            return try self.decodeDecision(from: response)
        }

        let before = try await pickPlanning()
        XCTAssertEqual(before["model"] as? String, "native/claude-opus-5-6")

        let down = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": ["name": "down", "arguments": ["target": "native/claude-opus-5-6", "minutes": 30]],
        ])
        XCTAssertEqual(down.status, 200)

        let cooled = try await pickPlanning()
        XCTAssertNotEqual(cooled["model"] as? String, "native/claude-opus-5-6",
                          "the cooled candidate must be skipped")

        let up = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": ["name": "up", "arguments": ["target": "native/claude-opus-5-6"]],
        ])
        XCTAssertEqual(up.status, 200)

        let after = try await pickPlanning()
        XCTAssertEqual(after["model"] as? String, "native/claude-opus-5-6",
                       "up must restore the candidate's availability")

        let cooldownFile = tempDirectory.appendingPathComponent("broker-cooldowns.json")
        let committed = try Data(contentsOf: cooldownFile)
        let duplicate = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": ["name": "up", "arguments": ["target": "native/claude-opus-5-6"]],
        ])
        let result = try XCTUnwrap(duplicate.json?["result"] as? [String: Any])
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        XCTAssertEqual(content.first?["text"] as? String, "No active local hold for native/claude-opus-5-6")
        XCTAssertEqual(try Data(contentsOf: cooldownFile), committed)
    }

    func test_statusAndRefresh_areCallableOverMCP() async throws {
        let status = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": ["name": "status", "arguments": [:]],
        ])
        let statusResult = try XCTUnwrap(status.json?["result"] as? [String: Any])
        XCTAssertEqual(statusResult["isError"] as? Bool, false)
        let statusContent = try XCTUnwrap(statusResult["content"] as? [[String: Any]])
        let statusText = try XCTUnwrap(statusContent.first?["text"] as? String)
        let statusPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(statusText.utf8)) as? [String: Any]
        )
        XCTAssertNotNil(statusPayload["roles"])

        let refresh = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": ["name": "refresh", "arguments": [:]],
        ])
        let refreshResult = try XCTUnwrap(refresh.json?["result"] as? [String: Any])
        XCTAssertEqual(refreshResult["isError"] as? Bool, false)
        let refreshContent = try XCTUnwrap(refreshResult["content"] as? [[String: Any]])
        XCTAssertEqual(refreshContent.first?["text"] as? String, "refreshed")
    }

    func test_untilGrammarTable_matchesGo() throws {
        let cases: [(String, TimeInterval?)] = [
            ("2023-11-15T00:13:20Z", 1700007200),
            ("2023-11-15T00:13:20.500Z", 1700007201),
            ("2023-11-15T00:13:20.000Z", 1700007200),
            ("2023-11-15T01:13:20+01:00", 1700007200),
            ("2023-11-14T23:13:20-01:00", 1700007200),
            ("2024-02-29T00:00:00Z", 1709164800),
            ("2023-11-15T00:13:20.123456789Z", 1700007201),
            ("0000-01-01T00:00:00Z", -62167219200),
            ("2026-02-30T00:00:00Z", nil),
            ("2023-02-29T00:00:00Z", nil),
            ("2026-10-16T24:00:00Z", nil),
            ("2026-10-16T23:60:00Z", nil),
            ("2026-10-16T23:00:60Z", nil),
            (" 2026-10-16T23:00:00Z", nil),
            ("2026-10-16T23:00:00Z ", nil),
            ("2026-10-16T23:00:00+0100", nil),
            ("2026-10-16T23:00:00+24:00", nil),
            ("2026-10-16t23:00:00z", nil),
            ("2026-10-16T23:00:00.1234567891Z", nil),
            ("2026-10-16", nil),
            ("", nil),
            ("2026-10-16T23:00:00Z\n", nil),
            ("2026-10-16T23:00:00Z\r\n", nil),
        ]
        for (raw, expected) in cases {
            XCTAssertEqual(BrokerCooldownDeadline.parse(raw)?.timeIntervalSince1970, expected, raw)
        }
    }

    func test_cooldownDeadlineFormat_truncatesFraction() {
        // Mirrors Go TestFormatDeadlineTruncatesFraction: a clamped deadline
        // keeps the clock's fraction, and both engines must echo the same second.
        XCTAssertEqual(BrokerCooldownDeadline.format(Date(timeIntervalSince1970: 1700000059.9996)), "2023-11-14T22:14:19Z")
        XCTAssertEqual(BrokerCooldownDeadline.format(Date(timeIntervalSince1970: 1700000060)), "2023-11-14T22:14:20Z")
    }

    func test_downUntilTable_matchesGo() async throws {
        let cases: [([String: Any], String)] = [
            (["target": "native", "until": 1700000000], "'until' must be an RFC 3339 timestamp"),
            (["target": "native", "until": true], "'until' must be an RFC 3339 timestamp"),
            (["target": "native", "until": NSNull()], "'until' must be an RFC 3339 timestamp"),
            (["target": "native", "until": [:]], "'until' must be an RFC 3339 timestamp"),
            (["target": "native", "minutes": 5, "until": "2023-11-15T00:13:20Z"], "'minutes' and 'until' cannot both be set"),
            (["target": "native", "minutes": NSNull(), "until": NSNull()], "'minutes' and 'until' cannot both be set"),
            (["target": "native", "minutes": "x", "until": "bad"], "'minutes' and 'until' cannot both be set"),
            (["target": "", "until": "bad"], "'target' is required and must be a non-empty string"),
        ]
        for (arguments, detail) in cases {
            let response = try await send(jsonRPC: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "down", "arguments": arguments],
            ])
            let error = try XCTUnwrap(response.json?["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, -32602)
            XCTAssertEqual(error["message"] as? String, "Invalid params: " + detail)
            let status = await broker.status()
            XCTAssertFalse(status.cooldowns.contains { $0.key == "native" })
        }
    }

    func test_downUntil_echoesPersistedDeadlineAndGuardsTarget() async throws {
        await server.stop()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        broker = BrokerService(
            policy: .default,
            cooldownStore: BrokerCooldownStore(storeDirectory: tempDirectory,
                cliCooldownsURL: tempDirectory.appendingPathComponent("until-cli.json"), now: { now }),
            auditStore: auditStore,
            outcomeStore: BrokerOutcomeStore(storeDirectory: tempDirectory),
            instructionCheckStore: InstructionCheckStore(storeDirectory: tempDirectory),
            livenessChecker: T3LivenessChecker(pointerFileURL: tempDirectory.appendingPathComponent("until-runtime.json")),
            now: { now }
        )
        server = BrokerMCPServer.makeLoopbackServer(broker: broker, port: 0, version: "test")
        port = try await server.start()
        let response = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "down", "arguments": [
                "target": "native", "until": "2023-11-15T00:13:20.500Z",
            ]],
        ])
        let result = try XCTUnwrap(response.json?["result"] as? [String: Any])
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        XCTAssertEqual(content.first?["text"] as? String, "native marked down until 2023-11-15T00:13:21Z")
        let status = await broker.status()
        XCTAssertEqual(status.cooldowns.first { $0.key == "native" }?.availableAt,
                       Date(timeIntervalSince1970: 1_700_007_201))
        let invalid = try await send(jsonRPC: [
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": ["name": "down", "arguments": [
                "target": "nope", "until": "2023-11-15T00:13:20Z",
            ]],
        ])
        let error = try XCTUnwrap(invalid.json?["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, -32602)
        XCTAssertEqual(error["message"] as? String, "Invalid params: Invalid cooldown target")
    }

    func test_downWithOutOfRangeMinutes_returnsInvalidParamsAndServerSurvives() async throws {
        let down = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": "down",
                "arguments": ["target": "native", "minutes": 1e100],
            ],
        ])

        XCTAssertEqual(down.status, 200)
        let error = try XCTUnwrap(down.json?["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, -32602)
        try await assertServesSuccessfully(on: port)
    }

    func testDownRejectsInvalidOversizedAndExcessTargetsWithoutPersistingThem() async throws {
        let candidates = (0...BrokerCooldownStore.maxEntries).map {
            BrokerCandidate(route: .native, model: "capacity-\($0)")
        }
        let oversizedTarget = "native/" + String(
            repeating: "x",
            count: BrokerCooldownStore.maxTargetScalars
        )
        let policy = BrokerPolicy(
            roles: [
                "bulk": candidates + [BrokerCandidate(
                    route: .native,
                    model: String(repeating: "x", count: BrokerCooldownStore.maxTargetScalars)
                )],
            ]
        )
        let cooldownURL = tempDirectory.appendingPathComponent("broker-cooldowns.json")
        try await replaceServer(
            broker: BrokerService(
                policy: policy,
                cooldownStore: BrokerCooldownStore(
                    storeDirectory: tempDirectory,
                    cliCooldownsURL: tempDirectory.appendingPathComponent("bounded-cli.json")
                ),
                auditStore: BrokerAuditStore(storeDirectory: tempDirectory)
            )
        )

        let rejectedTargets = [
            "not-configured",
            "sk-proj-abcdefghijklmnopqrstuvwxyz123456",
            oversizedTarget,
        ]
        for (index, target) in rejectedTargets.enumerated() {
            let before = try? Data(contentsOf: cooldownURL)
            let response = try await send(jsonRPC: [
                "jsonrpc": "2.0",
                "id": 200 + index,
                "method": "tools/call",
                "params": ["name": "down", "arguments": ["target": target]],
            ])
            XCTAssertEqual((response.json?["error"] as? [String: Any])?["code"] as? Int, -32602)
            XCTAssertEqual(try? Data(contentsOf: cooldownURL), before)
        }

        for index in 0..<BrokerCooldownStore.maxEntries {
            let response = try await send(jsonRPC: [
                "jsonrpc": "2.0",
                "id": 300 + index,
                "method": "tools/call",
                "params": [
                    "name": "down",
                    "arguments": ["target": candidates[index].id, "minutes": 10],
                ],
            ])
            XCTAssertNil(response.json?["error"])
        }

        let beforeExcess = try Data(contentsOf: cooldownURL)
        let excessTarget = candidates[BrokerCooldownStore.maxEntries].id
        let excess = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 400,
            "method": "tools/call",
            "params": ["name": "down", "arguments": ["target": excessTarget]],
        ])
        XCTAssertEqual((excess.json?["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertEqual(try Data(contentsOf: cooldownURL), beforeExcess)

        let status = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 401,
            "method": "tools/call",
            "params": ["name": "status", "arguments": [:]],
        ])
        let result = try XCTUnwrap(status.json?["result"] as? [String: Any])
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        for target in rejectedTargets + [excessTarget] {
            XCTAssertFalse(text.contains(target))
        }
    }

    func testCooldownWriteFailureReturnsInternalErrorAndDoesNotSurviveRestart() async throws {
        let cooldownURL = tempDirectory.appendingPathComponent("broker-cooldowns.json")
        let cliURL = tempDirectory.appendingPathComponent("failing-cooldown-cli.json")
        try await replaceServer(
            broker: BrokerService(
                cooldownStore: BrokerCooldownStore(
                    storeDirectory: tempDirectory,
                    cliCooldownsURL: cliURL,
                    writer: { _, _ in throw NSError(domain: "synthetic", code: 1) }
                ),
                auditStore: BrokerAuditStore(storeDirectory: tempDirectory)
            )
        )
        let before = try? Data(contentsOf: cooldownURL)

        let response = try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": 500,
            "method": "tools/call",
            "params": ["name": "down", "arguments": ["target": "t3"]],
        ])

        XCTAssertNil(response.json?["result"])
        XCTAssertEqual((response.json?["error"] as? [String: Any])?["code"] as? Int, -32603)
        XCTAssertEqual(try? Data(contentsOf: cooldownURL), before)
        let restarted = await BrokerCooldownStore(
            storeDirectory: tempDirectory,
            cliCooldownsURL: cliURL
        ).mergedSnapshot()
        XCTAssertTrue(restarted.isEmpty)
    }

    // MARK: - DNS-rebinding defence (D-07)

    func test_postWithNonLocalOrigin_isRejectedBeforeTheToolRuns() async throws {
        let response = try await send(
            jsonRPC: [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": ["name": "pick", "arguments": ["role": "planning"]],
            ],
            extraHeaders: ["Origin": "http://evil.example"]
        )

        XCTAssertGreaterThanOrEqual(response.status, 400,
                                    "a non-local Origin must be rejected, got \(response.status)")
        XCTAssertNil(response.json?["result"], "the tool handler must not have run")
    }

    func test_postWithLoopbackOrigin_isAccepted() async throws {
        let response = try await send(
            jsonRPC: [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": ["name": "pick", "arguments": ["role": "planning"]],
            ],
            extraHeaders: ["Origin": "http://127.0.0.1:\(port)"]
        )

        XCTAssertEqual(response.status, 200)
    }

    // MARK: - Transport shape

    func test_getOnEndpoint_returns405() async throws {
        let response = try await perform(method: "GET", path: BrokerMCPServer.endpointPath, body: nil)
        XCTAssertEqual(response.status, 405,
                       "stateless streamable HTTP is POST-only; 405 on GET is spec-compliant")
    }

    func test_postToUnknownPath_returns404() async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": [:],
        ])
        let response = try await perform(method: "POST", path: "/not-mcp", body: body)
        XCTAssertEqual(response.status, 404)
    }

    // MARK: - Hardening (T-07-05, T-07-06)

    /// A declared Content-Length over the 1 MB cap is rejected with 413
    /// immediately after the headers, before the (never-sent) oversized body
    /// would need to be buffered.
    func test_oversizedContentLength_returns413() async throws {
        let connection = try await openRawConnection(port: port)
        defer { connection.cancel() }

        let head = "POST \(BrokerMCPServer.endpointPath) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port)\r\n"
            + "Content-Type: application/json\r\n"
            + "Accept: application/json, text/event-stream\r\n"
            + "Content-Length: 2000000\r\n\r\n"
        try await sendRaw(head, on: connection)

        let responseData = try await receiveRaw(on: connection, timeout: 5) ?? Data()
        let responseText = String(decoding: responseData, as: UTF8.self)
        XCTAssertTrue(
            responseText.hasPrefix("HTTP/1.1 413"),
            "expected 413 for an oversized declared Content-Length, got: \(responseText.prefix(80))"
        )
    }

    /// A negative declared Content-Length must be rejected with 400 before it
    /// ever reaches `Data.prefix(_:)`, which traps on a negative count — this
    /// would otherwise be a one-request crash of the whole app.
    func test_negativeContentLength_returns400() async throws {
        let connection = try await openRawConnection(port: port)
        defer { connection.cancel() }

        let head = "POST \(BrokerMCPServer.endpointPath) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port)\r\n"
            + "Content-Type: application/json\r\n"
            + "Accept: application/json, text/event-stream\r\n"
            + "Content-Length: -1\r\n\r\n"
        try await sendRaw(head, on: connection)

        let responseData = try await receiveRaw(on: connection, timeout: 5) ?? Data()
        let responseText = String(decoding: responseData, as: UTF8.self)
        XCTAssertTrue(
            responseText.hasPrefix("HTTP/1.1 400"),
            "expected 400 for a negative declared Content-Length, got: \(responseText.prefix(80))"
        )

        // The server process itself must have survived handling the request
        // above: a fresh connection still gets served normally.
        try await assertServesSuccessfully(on: port)
    }

    /// A non-numeric declared Content-Length must be rejected with 400 rather
    /// than silently falling back to a 0-length body.
    func test_nonNumericContentLength_returns400() async throws {
        let connection = try await openRawConnection(port: port)
        defer { connection.cancel() }

        let head = "POST \(BrokerMCPServer.endpointPath) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port)\r\n"
            + "Content-Type: application/json\r\n"
            + "Accept: application/json, text/event-stream\r\n"
            + "Content-Length: abc\r\n\r\n"
        try await sendRaw(head, on: connection)

        let responseData = try await receiveRaw(on: connection, timeout: 5) ?? Data()
        let responseText = String(decoding: responseData, as: UTF8.self)
        XCTAssertTrue(
            responseText.hasPrefix("HTTP/1.1 400"),
            "expected 400 for a non-numeric declared Content-Length, got: \(responseText.prefix(80))"
        )
    }

    func test_caseVariantDuplicateContentLength_returns400() async throws {
        let server = LoopbackHTTPServer(port: 0) { _ in
            LoopbackRequestHandler(handle: { _ in .ok() })
        }
        let duplicatePort = try await server.start()
        defer { Task { await server.stop() } }

        let connection = try await openRawConnection(port: duplicatePort)
        defer { connection.cancel() }
        try await sendRaw(
            "POST /mcp HTTP/1.1\r\nContent-Length: 0\r\ncontent-length: 0\r\n\r\n",
            on: connection
        )

        let response = try await receiveRaw(on: connection, timeout: 2) ?? Data()
        XCTAssertTrue(String(decoding: response, as: UTF8.self).hasPrefix("HTTP/1.1 400"))
    }

    /// stop() awaits the listener's `.cancelled` state before returning
    /// (Pitfall 5), so a follow-up start() bound to the SAME port never races
    /// a not-yet-torn-down bind.
    func test_stopThenStart_twiceOnTheSamePort_bothCyclesServeSuccessfully() async throws {
        let first = BrokerMCPServer.makeLoopbackServer(
            broker: BrokerService(
                policy: .default,
                cooldownStore: BrokerCooldownStore(
                    storeDirectory: tempDirectory,
                    cliCooldownsURL: tempDirectory.appendingPathComponent("cli-cooldowns.json")
                ),
                auditStore: BrokerAuditStore(storeDirectory: tempDirectory),
                instructionCheckStore: InstructionCheckStore(storeDirectory: tempDirectory),
                livenessChecker: T3LivenessChecker(
                    pointerFileURL: tempDirectory.appendingPathComponent("server-runtime.json")
                )
            ),
            port: 0,
            version: "test"
        )
        let firstPort = try await first.start()
        try await assertServesSuccessfully(on: firstPort)
        await first.stop()

        let restarted = BrokerMCPServer.makeLoopbackServer(
            broker: BrokerService(
                policy: .default,
                cooldownStore: BrokerCooldownStore(
                    storeDirectory: tempDirectory,
                    cliCooldownsURL: tempDirectory.appendingPathComponent("cli-cooldowns.json")
                ),
                auditStore: BrokerAuditStore(storeDirectory: tempDirectory),
                instructionCheckStore: InstructionCheckStore(storeDirectory: tempDirectory),
                livenessChecker: T3LivenessChecker(
                    pointerFileURL: tempDirectory.appendingPathComponent("server-runtime.json")
                )
            ),
            port: firstPort,
            version: "test"
        )
        let secondPort = try await restarted.start()
        XCTAssertEqual(secondPort, firstPort, "the restart must rebind the exact same port")
        try await assertServesSuccessfully(on: secondPort)
        await restarted.stop()
    }

    // MARK: - EADDRINUSE handling (#473)

    /// Holds a listening loopback socket, with no reuse option, so that any other bind of the same
    /// address and port fails with EADDRINUSE. The descriptor is closed when the test ends.
    private func occupyLoopbackPort() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.ENFILE) }
        addTeardownBlock { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(descriptor, 1) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EADDRINUSE)
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        guard named == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL) }
        return UInt16(bigEndian: address.sin_port)
    }

    /// Counts bind attempts from `makeListener`, which runs on the server's actor.
    private final class BindAttempts: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        /// Records one attempt and returns its 1-based number.
        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    func test_fixedPortInUse_failsAtOnceWithoutRetry() async throws {
        let busyPort = try occupyLoopbackPort()
        let attempts = BindAttempts()
        let blocked = LoopbackHTTPServer(
            port: busyPort,
            onListenerStart: { _ = attempts.next() }
        ) { _ in LoopbackRequestHandler(handle: { _ in .ok() }) }

        do {
            _ = try await blocked.start()
            XCTFail("a fixed port that is in use must not bind")
        } catch LoopbackHTTPServerError.addressInUse(let port) {
            XCTAssertEqual(port, busyPort)
        } catch {
            XCTFail("expected addressInUse(port: \(busyPort)), got \(error)")
        }
        XCTAssertEqual(attempts.count, 1, "a fixed port is never retried")
        await blocked.stop()
    }

    func test_ephemeralPort_retriesAnAddressInUseThenBinds() async throws {
        let busyPort = try occupyLoopbackPort()
        let attempts = BindAttempts()
        let flaky = LoopbackHTTPServer(
            port: 0,
            makeListener: { parameters in
                // Only the first attempt is steered onto the occupied port: that is the transient.
                if attempts.next() == 1 {
                    parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
                        host: NWEndpoint.Host(LoopbackHTTPServer.loopbackHost),
                        port: NWEndpoint.Port(rawValue: busyPort) ?? .any
                    )
                }
                return try NWListener(using: parameters)
            }
        ) { _ in LoopbackRequestHandler(handle: { _ in .ok() }) }

        let bound = try await flaky.start()
        XCTAssertNotEqual(bound, 0)
        XCTAssertNotEqual(bound, busyPort)
        XCTAssertEqual(attempts.count, 2, "one EADDRINUSE, then the retry that bound")
        await flaky.stop()
    }

    func test_ephemeralPort_givesUpAfterTheBoundedAttempts() async throws {
        let busyPort = try occupyLoopbackPort()
        let attempts = BindAttempts()
        let hopeless = LoopbackHTTPServer(
            port: 0,
            makeListener: { parameters in
                _ = attempts.next()
                parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
                    host: NWEndpoint.Host(LoopbackHTTPServer.loopbackHost),
                    port: NWEndpoint.Port(rawValue: busyPort) ?? .any
                )
                return try NWListener(using: parameters)
            }
        ) { _ in LoopbackRequestHandler(handle: { _ in .ok() }) }

        do {
            _ = try await hopeless.start()
            XCTFail("a bind that never succeeds must end in an error")
        } catch LoopbackHTTPServerError.addressInUse {
            // expected
        } catch {
            XCTFail("expected addressInUse, got \(error)")
        }
        XCTAssertEqual(attempts.count, LoopbackHTTPServer.ephemeralBindAttempts)
        await hopeless.stop()
    }

    func test_shouldRetryBind_appliesOnlyToTheEphemeralPortBelowTheLimit() {
        let limit = LoopbackHTTPServer.ephemeralBindAttempts
        XCTAssertTrue(LoopbackHTTPServer.shouldRetryBind(requestedPort: 0, attempt: 1))
        XCTAssertTrue(LoopbackHTTPServer.shouldRetryBind(requestedPort: 0, attempt: limit - 1))
        XCTAssertFalse(LoopbackHTTPServer.shouldRetryBind(requestedPort: 0, attempt: limit))
        XCTAssertFalse(LoopbackHTTPServer.shouldRetryBind(requestedPort: 43117, attempt: 1))
        XCTAssertFalse(LoopbackHTTPServer.shouldRetryBind(requestedPort: 1, attempt: 1))
        // The whole retry stays bounded: the pauses between attempts add up to under a second.
        let totalPauseNanoseconds = UInt64(limit - 1) * LoopbackHTTPServer.ephemeralBindRetryDelay
        XCTAssertLessThan(totalPauseNanoseconds, 1_000_000_000)
    }

    func test_stopOverlappingRealListenerStart_completesAndAllowsRestart() async {
        let listenerQueue = DispatchQueue(label: "com.pinemeter.tests.suspended-listener")
        listenerQueue.suspend()
        let startEntered = expectation(description: "listener start entered")
        startEntered.assertForOverFulfill = false
        let stopQueued = expectation(description: "stop queued behind listener start")
        let completed = expectation(description: "overlapping start and stop completed")
        let server = LoopbackHTTPServer(
            port: 0,
            listenerQueue: listenerQueue,
            onListenerStart: { startEntered.fulfill() },
            onLifecycleWait: { stopQueued.fulfill() }
        ) { _ in
            LoopbackRequestHandler(handle: { _ in .ok() })
        }

        let startTask = Task { try await server.start() }
        let startWaitResult = await XCTWaiter().fulfillment(of: [startEntered], timeout: 1)
        guard startWaitResult == .completed else {
            listenerQueue.resume()
            startTask.cancel()
            _ = await startTask.result
            XCTFail("listener start did not enter before timeout")
            return
        }

        let stopTask = Task { await server.stop() }
        let stopWaitResult = await XCTWaiter().fulfillment(of: [stopQueued], timeout: 1)
        guard stopWaitResult == .completed else {
            listenerQueue.resume()
            startTask.cancel()
            _ = await startTask.result
            await stopTask.value
            XCTFail("stop did not queue behind listener start before timeout")
            return
        }
        listenerQueue.resume()

        Task {
            defer { completed.fulfill() }
            await stopTask.value

            do {
                _ = try await startTask.value
            } catch {
                XCTFail("the serialized start must complete before stop: \(error)")
            }

            do {
                let restartedPort = try await server.start()
                try await self.assertServesSuccessfully(on: restartedPort)
                await server.stop()
            } catch {
                XCTFail("the listener must restart after overlapping stop: \(error)")
            }
        }

        await fulfillment(of: [completed], timeout: 5)
    }

    /// A connection that opens the socket and never completes a request must
    /// be force-closed after the read budget, not leak the accepting Task.
    func test_connectionWithoutACompleteRequest_isClosedAfterTheReadTimeout() async throws {
        let readTimeout: TimeInterval = 0.3
        let server = LoopbackHTTPServer(port: 0, path: "/mcp", readTimeout: readTimeout) { _ in
            LoopbackRequestHandler(handle: { _ in .ok() })
        }
        let watchdogPort = try await server.start()
        defer { Task { await server.stop() } }

        let connection = try await openRawConnection(port: watchdogPort)
        defer { connection.cancel() }
        // A request line with no terminating blank line: never a complete head.
        try await sendRaw("GET /mcp HTTP/1.1\r\n", on: connection)

        let started = Date()
        let result = await readRawUntilClosed(on: connection, timeout: readTimeout + 3)
        XCTAssertTrue(result.closed, "the server must close the connection once the read timeout elapses")
        XCTAssertTrue(result.data.isEmpty, "a force-closed connection must not receive a response")
        XCTAssertLessThan(Date().timeIntervalSince(started), readTimeout + 1.5)
    }

    /// The read timeout covers reading the request only. A handler slower than
    /// the timeout (for example a `pick` that refreshes provider usage) must
    /// still get its response delivered (#233).
    func test_handlerSlowerThanTheReadTimeout_stillDeliversItsResponse() async throws {
        let readTimeout: TimeInterval = 0.3
        let server = LoopbackHTTPServer(port: 0, path: "/mcp", readTimeout: readTimeout) { _ in
            LoopbackRequestHandler(handle: { _ in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                return .data(Data("slow-done".utf8))
            })
        }
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let connection = try await openRawConnection(port: port)
        defer { connection.cancel() }
        try await sendRaw(Self.rawPost, on: connection)

        let text = String(decoding: await readRawUntilClosed(on: connection, timeout: 8).data, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 200"), "expected a 200 response, got: \(text.prefix(80))")
        XCTAssertTrue(text.hasSuffix("slow-done"), "the handler body must be delivered")
    }

    func test_oneSlowHandlerAmongConcurrentConnections_everyConnectionGetsAResponse() async throws {
        let readTimeout: TimeInterval = 0.3
        let arrivals = RawArrivalCounter()
        let server = LoopbackHTTPServer(port: 0, path: "/mcp", readTimeout: readTimeout) { _ in
            LoopbackRequestHandler(handle: { _ in
                if arrivals.next() == 0 {
                    try? await Task.sleep(nanoseconds: 900_000_000)
                }
                return .data(Data("done".utf8))
            })
        }
        let port = try await server.start()
        defer { Task { await server.stop() } }

        var connections: [NWConnection] = []
        defer { connections.forEach { $0.cancel() } }
        for _ in 0..<5 {
            let connection = try await openRawConnection(port: port)
            connections.append(connection)
            try await sendRaw(Self.rawPost, on: connection)
        }

        let responses = await withTaskGroup(of: String.self) { group in
            for connection in connections {
                group.addTask {
                    String(decoding: await self.readRawUntilClosed(on: connection, timeout: 8).data, as: UTF8.self)
                }
            }
            var all: [String] = []
            for await text in group { all.append(text) }
            return all
        }
        XCTAssertEqual(responses.count, 5)
        for text in responses {
            XCTAssertTrue(text.hasPrefix("HTTP/1.1 200"), "expected a 200 response, got: \(text.prefix(80))")
        }
    }

    func test_readState_completedRequestPreventsWatchdogCancellation() {
        let state = LoopbackHTTPServer.RequestReadState()

        XCTAssertTrue(state.finishReading())
        XCTAssertFalse(state.timeOut(), "a watchdog that wakes after reading finishes must not cancel")
        XCTAssertFalse(state.finishReading(), "the completion transition must happen only once")
    }

    func test_readState_timeoutPreventsHandlerAdmission() {
        let state = LoopbackHTTPServer.RequestReadState()

        XCTAssertTrue(state.timeOut())
        XCTAssertFalse(state.finishReading(), "a timed-out request must never reach the handler")
        XCTAssertFalse(state.timeOut(), "the timeout transition must happen only once")
    }

    func test_timeoutAfterBodyRead_neverReachesHandler() async throws {
        let timeoutForced = expectation(description: "timeout wins after the body is read")
        let finished = expectation(description: "request serving has finished")
        let handlerCalls = RawArrivalCounter()
        let server = LoopbackHTTPServer(
            port: 0,
            readTimeout: 60,
            onReadCheckpoint: { checkpoint, expire in
                switch checkpoint {
                case .beforeHandler:
                    expire()
                    timeoutForced.fulfill()
                case .finished:
                    finished.fulfill()
                default:
                    break
                }
            }
        ) { _ in
            LoopbackRequestHandler(handle: { _ in
                _ = handlerCalls.next()
                return .ok()
            })
        }
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let connection = try await openRawConnection(port: port)
        defer { connection.cancel() }
        try await sendRaw(Self.rawPost, on: connection)

        // Wait for serve to exit, so a deleted admission guard cannot race this assertion.
        await fulfillment(of: [timeoutForced, finished], timeout: 5)
        XCTAssertEqual(handlerCalls.next(), 0, "a timeout winner must prevent handler admission")
        let result = await readRawUntilClosed(on: connection, timeout: 5)
        XCTAssertTrue(result.closed)
        XCTAssertTrue(result.data.isEmpty)
    }

    func test_unknownPath_watchdogWakeBeforeSend_preservesEntire404Reply() async throws {
        let watchdogWoke = expectation(description: "watchdog wakes just before the 404 send")
        let server = LoopbackHTTPServer(
            port: 0,
            readTimeout: 60,
            onReadCheckpoint: { checkpoint, expire in
                if checkpoint == .beforeEarlyReply {
                    // Model a watchdog already awake when cancellation occurs.
                    expire()
                    watchdogWoke.fulfill()
                }
            }
        ) { _ in
            LoopbackRequestHandler(handle: { _ in
                XCTFail("an unknown path must not reach the handler")
                return .ok()
            })
        }
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let connection = try await openRawConnection(port: port)
        defer { connection.cancel() }
        try await sendRaw("POST /not-mcp HTTP/1.1\r\nContent-Length: 2\r\n\r\n", on: connection)

        let result = await readRawUntilClosed(on: connection, timeout: 5)
        await fulfillment(of: [watchdogWoke], timeout: 5)
        let text = String(decoding: result.data, as: UTF8.self)
        XCTAssertTrue(result.closed)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 404"), "expected a 404 response, got: \(text.prefix(80))")
        XCTAssertTrue(text.contains("Content-Length: 9\r\n"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\nNot Found"), "the complete 404 body must arrive")
    }

    func test_unauthorizedRequest_watchdogWakeBeforeSend_preservesEntire401Reply() async throws {
        let watchdogWoke = expectation(description: "watchdog wakes just before the 401 send")
        let server = LoopbackHTTPServer(
            port: 0,
            readTimeout: 60,
            onReadCheckpoint: { checkpoint, expire in
                if checkpoint == .beforeEarlyReply {
                    // Model a watchdog already awake when cancellation occurs.
                    expire()
                    watchdogWoke.fulfill()
                }
            },
            authorize: { _, _ in false }
        ) { _ in
            LoopbackRequestHandler(handle: { _ in
                XCTFail("an unauthorized request must not reach the handler")
                return .ok()
            })
        }
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let connection = try await openRawConnection(port: port)
        defer { connection.cancel() }
        try await sendRaw("POST /mcp HTTP/1.1\r\nContent-Length: 2\r\n\r\n", on: connection)

        let result = await readRawUntilClosed(on: connection, timeout: 5)
        await fulfillment(of: [watchdogWoke], timeout: 5)
        let text = String(decoding: result.data, as: UTF8.self)
        XCTAssertTrue(result.closed)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 401"), "expected a 401 response, got: \(text.prefix(80))")
        XCTAssertTrue(text.hasSuffix("\r\n\r\nUnauthorized"), "the complete 401 body must arrive")
    }

    // MARK: - Early replies: 503 before the handler exists, and the watchdog winning the claim (#267)

    /// A connection accepted between the listener becoming ready and the handler
    /// factory returning must get the 503, never a handler that does not exist yet.
    func test_requestBeforeTheHandlerIsBuilt_isAnswered503WithoutReachingAHandler() async throws {
        let gate = HandlerFactoryGate()
        let bound = expectation(description: "listener bound, handler factory suspended")
        let boundPort = RawPortBox()
        let handlerCalls = RawArrivalCounter()
        let server = LoopbackHTTPServer(port: 0, path: "/mcp", readTimeout: 60) { port in
            boundPort.set(port)
            bound.fulfill()
            await gate.wait()
            return LoopbackRequestHandler(handle: { _ in
                _ = handlerCalls.next()
                return .data(Data("served".utf8))
            })
        }
        let starting = Task { try await server.start() }
        defer { Task { await gate.release(); await server.stop() } }

        await fulfillment(of: [bound], timeout: 5)
        let port = try XCTUnwrap(boundPort.value)
        let connection = try await openRawConnection(port: port)
        defer { connection.cancel() }
        // Headers only: the reply must not wait for the two body bytes the client withholds.
        try await sendRaw("POST /mcp HTTP/1.1\r\nContent-Length: 2\r\n\r\n", on: connection)

        let result = await readRawUntilClosed(on: connection, timeout: 5)
        let text = String(decoding: result.data, as: UTF8.self)
        XCTAssertTrue(result.closed)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 503"), "expected a 503 response, got: \(text.prefix(80))")
        XCTAssertTrue(text.hasSuffix("\r\n\r\nBroker not ready"), "the complete 503 body must arrive")
        XCTAssertEqual(handlerCalls.next(), 0, "a request served before the handler existed must not reach one")

        // The same server finishes starting afterwards and its handler serves the next request.
        await gate.release()
        _ = try await starting.value
        let next = try await openRawConnection(port: port)
        defer { next.cancel() }
        try await sendRaw(Self.rawPost, on: next)
        let served = String(decoding: await readRawUntilClosed(on: next, timeout: 5).data, as: UTF8.self)
        XCTAssertTrue(served.hasPrefix("HTTP/1.1 200"), "expected a 200 response, got: \(served.prefix(80))")
        XCTAssertTrue(served.hasSuffix("served"))
    }

    /// Same early reply, with the watchdog already awake when the reply is sent:
    /// the claim is already won, so the whole 503 still arrives.
    func test_requestBeforeTheHandlerIsBuilt_watchdogWakeBeforeSend_preservesEntire503Reply() async throws {
        let gate = HandlerFactoryGate()
        let bound = expectation(description: "listener bound, handler factory suspended")
        let watchdogWoke = expectation(description: "watchdog wakes just before the 503 send")
        let boundPort = RawPortBox()
        let server = LoopbackHTTPServer(
            port: 0,
            readTimeout: 60,
            onReadCheckpoint: { checkpoint, expire in
                if checkpoint == .beforeEarlyReply {
                    expire()
                    watchdogWoke.fulfill()
                }
            }
        ) { port in
            boundPort.set(port)
            bound.fulfill()
            await gate.wait()
            return LoopbackRequestHandler(handle: { _ in .ok() })
        }
        let starting = Task { try await server.start() }
        defer { Task { await gate.release(); await server.stop() } }

        await fulfillment(of: [bound], timeout: 5)
        let port = try XCTUnwrap(boundPort.value)
        let connection = try await openRawConnection(port: port)
        defer { connection.cancel() }
        try await sendRaw(Self.rawPost, on: connection)

        let result = await readRawUntilClosed(on: connection, timeout: 5)
        await fulfillment(of: [watchdogWoke], timeout: 5)
        let text = String(decoding: result.data, as: UTF8.self)
        XCTAssertTrue(result.closed)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 503"), "expected a 503 response, got: \(text.prefix(80))")
        XCTAssertTrue(text.hasSuffix("\r\n\r\nBroker not ready"), "the complete 503 body must arrive")

        await gate.release()
        _ = try await starting.value
    }

    /// When the watchdog wins the claim before an early reply, the connection is
    /// closed with no reply at all: a timed-out request must not get a late 404.
    func test_unknownPath_watchdogWinsBeforeTheClaim_closesWithoutAReply() async throws {
        let (result, finished) = try await runWatchdogWinningBeforeEarlyClaim(
            request: "POST /not-mcp HTTP/1.1\r\nContent-Length: 2\r\n\r\n"
        )
        XCTAssertEqual(finished, true)
        XCTAssertTrue(result.closed, "the connection must be closed once the watchdog wins")
        XCTAssertTrue(result.data.isEmpty, "a timed-out request must not receive a 404, got \(result.data.count) bytes")
    }

    func test_unauthorizedRequest_watchdogWinsBeforeTheClaim_closesWithoutAReply() async throws {
        let (result, finished) = try await runWatchdogWinningBeforeEarlyClaim(
            request: "POST /mcp HTTP/1.1\r\nContent-Length: 2\r\n\r\n",
            authorize: { _, _ in false }
        )
        XCTAssertEqual(finished, true)
        XCTAssertTrue(result.closed, "the connection must be closed once the watchdog wins")
        XCTAssertTrue(result.data.isEmpty, "a timed-out request must not receive a 401, got \(result.data.count) bytes")
    }

    func test_requestBeforeTheHandlerIsBuilt_watchdogWinsBeforeTheClaim_closesWithoutAReply() async throws {
        let (result, finished) = try await runWatchdogWinningBeforeEarlyClaim(
            request: Self.rawPost,
            holdHandlerFactory: true
        )
        XCTAssertEqual(finished, true)
        XCTAssertTrue(result.closed, "the connection must be closed once the watchdog wins")
        XCTAssertTrue(result.data.isEmpty, "a timed-out request must not receive a 503, got \(result.data.count) bytes")
    }

    /// Starts a server whose watchdog is forced to expire at `.beforeEarlyClaim`,
    /// sends `request` and returns what the peer saw once serving finished.
    /// With `holdHandlerFactory` the request arrives before the handler exists,
    /// which is the 503 path.
    private func runWatchdogWinningBeforeEarlyClaim(
        request: String,
        authorize: @escaping @Sendable (_ headers: [String: String], _ isLoopbackPeer: Bool) -> Bool = { _, _ in true },
        holdHandlerFactory: Bool = false
    ) async throws -> (result: (data: Data, closed: Bool), finished: Bool) {
        let gate = HandlerFactoryGate()
        let bound = expectation(description: "listener bound")
        let claimOffered = expectation(description: "watchdog expires before the early-reply claim")
        let finished = expectation(description: "request serving has finished")
        let boundPort = RawPortBox()
        let server = LoopbackHTTPServer(
            port: 0,
            readTimeout: 60,
            onReadCheckpoint: { checkpoint, expire in
                switch checkpoint {
                case .beforeEarlyClaim:
                    // Model the watchdog winning the race for the read budget.
                    expire()
                    claimOffered.fulfill()
                case .beforeEarlyReply:
                    XCTFail("a request whose read budget expired must not reach the early reply")
                case .finished:
                    finished.fulfill()
                case .beforeHandler:
                    break
                }
            },
            authorize: authorize
        ) { port in
            boundPort.set(port)
            bound.fulfill()
            if holdHandlerFactory { await gate.wait() }
            return LoopbackRequestHandler(handle: { _ in
                XCTFail("an early-reply request must not reach the handler")
                return .ok()
            })
        }
        let starting = Task { try await server.start() }
        defer { Task { await gate.release(); await server.stop() } }

        await fulfillment(of: [bound], timeout: 5)
        let port = try XCTUnwrap(boundPort.value)
        let connection = try await openRawConnection(port: port)
        defer { connection.cancel() }
        try await sendRaw(request, on: connection)

        await fulfillment(of: [claimOffered], timeout: 5)
        let waiter = XCTWaiter()
        let finishedResult = await waiter.fulfillment(of: [finished], timeout: 5)
        let result = await readRawUntilClosed(on: connection, timeout: 5)

        await gate.release()
        _ = try await starting.value
        return (result, finishedResult == .completed)
    }

    func test_incompleteRequestBody_halfCloseReturns400WithoutCallingHandler() async throws {
        let readTimeout: TimeInterval = 1
        let handlerCalled = expectation(description: "incomplete request must not reach the handler")
        handlerCalled.isInverted = true
        let server = LoopbackHTTPServer(port: 0, path: "/mcp", readTimeout: readTimeout) { _ in
            LoopbackRequestHandler(handle: { _ in
                handlerCalled.fulfill()
                return .ok()
            })
        }
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let connection = try await openRawConnection(port: port)
        defer { connection.cancel() }
        try await sendRaw(
            "POST /mcp HTTP/1.1\r\nContent-Length: 10\r\n\r\n{}",
            on: connection,
            halfClose: true
        )

        let result = await readRawUntilClosed(on: connection, timeout: readTimeout + 3)
        let text = String(decoding: result.data, as: UTF8.self)
        XCTAssertTrue(result.closed, "the server must close after responding to a truncated body")
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 400"), "expected a 400 response, got: \(text.prefix(80))")
        XCTAssertTrue(text.hasSuffix("Incomplete request body"))
        await fulfillment(of: [handlerCalled], timeout: readTimeout + 3)
    }

    /// A client that half-closes right after a complete request must still
    /// reach the handler and get its response: the half-close guard applies
    /// only while body bytes are still missing.
    func test_completeRequestBody_halfCloseStillReachesHandler() async throws {
        let readTimeout: TimeInterval = 1
        let server = LoopbackHTTPServer(port: 0, path: "/mcp", readTimeout: readTimeout) { _ in
            LoopbackRequestHandler(handle: { _ in .data(Data("done".utf8)) })
        }
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let connection = try await openRawConnection(port: port)
        defer { connection.cancel() }
        try await sendRaw(Self.rawPost, on: connection, halfClose: true)

        let result = await readRawUntilClosed(on: connection, timeout: readTimeout + 3)
        let text = String(decoding: result.data, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 200"), "expected a 200 response, got: \(text.prefix(80))")
        XCTAssertTrue(text.hasSuffix("done"), "the handler body must be delivered")
    }

    /// Moving the timer off the handler must not weaken it for reads: a body
    /// that stalls after the head is still force-closed.
    func test_requestBodyThatStalls_isStillClosedAfterTheReadTimeout() async throws {
        let readTimeout: TimeInterval = 0.3
        let handlerCalled = expectation(description: "timed-out body must not reach the handler")
        handlerCalled.isInverted = true
        let server = LoopbackHTTPServer(port: 0, path: "/mcp", readTimeout: readTimeout) { _ in
            LoopbackRequestHandler(handle: { _ in
                handlerCalled.fulfill()
                return .data(Data("done".utf8))
            })
        }
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let connection = try await openRawConnection(port: port)
        defer { connection.cancel() }
        // Head promises 10 body bytes; only 2 arrive.
        try await sendRaw("POST /mcp HTTP/1.1\r\nContent-Length: 10\r\n\r\n{}", on: connection)

        let started = Date()
        let result = await readRawUntilClosed(on: connection, timeout: readTimeout + 3)
        XCTAssertTrue(result.closed, "the server must close a stalled body read after the read timeout")
        XCTAssertTrue(result.data.isEmpty, "a stalled body read must be closed without a response")
        XCTAssertLessThan(Date().timeIntervalSince(started), readTimeout + 1.5)
        await fulfillment(of: [handlerCalled], timeout: readTimeout + 3)
    }

    func test_excessSlowConnectionIsRefused_whileAdmittedConnectionsFinish() async throws {
        let admitted = expectation(description: "32 connections admitted")
        admitted.expectedFulfillmentCount = 32
        admitted.assertForOverFulfill = false
        let server = LoopbackHTTPServer(
            port: 0,
            readTimeout: 5,
            authorize: { _, _ in
                admitted.fulfill()
                return true
            }
        ) { _ in
            LoopbackRequestHandler(handle: { _ in .ok() })
        }
        let boundedPort = try await server.start()
        var connections: [NWConnection] = []
        defer {
            connections.forEach { $0.cancel() }
            Task { await server.stop() }
        }

        for _ in 0..<32 {
            let connection = try await openRawConnection(port: boundedPort)
            connections.append(connection)
            try await sendRaw("POST /mcp HTTP/1.1\r\nContent-Length: 1\r\n\r\n", on: connection)
        }
        await fulfillment(of: [admitted], timeout: 2)

        let excess = try await openRawConnection(port: boundedPort)
        defer { excess.cancel() }
        try? await sendRaw("GET /mcp HTTP/1.1\r\n\r\n", on: excess)
        switch await receiveRawOutcome(on: excess, timeout: 1) {
        case .closed:
            break
        case .data(let data):
            XCTFail("excess connection received data: \(String(decoding: data, as: UTF8.self).prefix(80))")
        case .timedOut:
            XCTFail("excess connection remained open")
        }

        for connection in connections {
            try await sendRaw("x", on: connection)
            let response = try await receiveRaw(on: connection, timeout: 2) ?? Data()
            XCTAssertTrue(String(decoding: response, as: UTF8.self).hasPrefix("HTTP/1.1 200"))
        }
    }

    // MARK: - API key enforcement
    //
    // These connect over loopback, so they exercise `.all` (every connection
    // presents a key) rather than the `.nonLoopback` split, which is covered
    // directly on `BrokerAccessPolicy`.

    func test_requestWithoutAPIKey_isRejectedWith401AndAChallenge() async throws {
        try await replaceServer(accessPolicy: Self.keyRequiringPolicy)

        let response = try await performRaw(jsonRPC: ["jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": [:]])

        XCTAssertEqual(response.status, 401)
        XCTAssertEqual(response.headers["Www-Authenticate"] ?? response.headers["WWW-Authenticate"], "Bearer")
        XCTAssertEqual(String(decoding: response.data, as: UTF8.self), "Unauthorized")
    }

    func test_requestWithTheWrongAPIKey_isRejectedWith401() async throws {
        try await replaceServer(accessPolicy: Self.keyRequiringPolicy)

        let response = try await performRaw(
            jsonRPC: ["jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": [:]],
            extraHeaders: ["Authorization": "Bearer pm_wrong_key"]
        )

        XCTAssertEqual(response.status, 401)
    }

    func test_unauthorizedRequestDoesNotRequireItsLargeBodyToBeConsumed() async throws {
        let server = LoopbackHTTPServer(
            port: 0,
            readTimeout: 0.5,
            authorize: { _, _ in false }
        ) { _ in
            LoopbackRequestHandler(handle: { _ in .ok() })
        }
        let rejectingPort = try await server.start()
        defer { Task { await server.stop() } }

        let connection = try await openRawConnection(port: rejectingPort)
        defer { connection.cancel() }
        try await sendRaw(
            "POST /mcp HTTP/1.1\r\nContent-Length: \(1024 * 1024)\r\n\r\n",
            on: connection
        )

        let response = try await receiveRaw(on: connection, timeout: 1) ?? Data()
        XCTAssertTrue(String(decoding: response, as: UTF8.self).hasPrefix("HTTP/1.1 401"))
    }

    func test_requestWithTheAPIKey_isServedNormally() async throws {
        try await replaceServer(accessPolicy: Self.keyRequiringPolicy)

        for headers in [
            ["Authorization": "Bearer \(Self.testAPIKey)"],
            ["X-API-Key": Self.testAPIKey],
        ] {
            let response = try await send(
                jsonRPC: ["jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": [:]],
                extraHeaders: headers
            )
            XCTAssertEqual(response.status, 200, "a correct key must be served: \(headers)")
            let tools = try XCTUnwrap((response.json?["result"] as? [String: Any])?["tools"] as? [[String: Any]])
            XCTAssertTrue(tools.contains { $0["name"] as? String == "pick" })
        }
    }

    func test_unauthorizedRequestOnAnUnroutedPath_still404s() async throws {
        // The path check runs first, so an unauthorized probe of an unrelated
        // path learns nothing about whether a key is configured.
        try await replaceServer(accessPolicy: Self.keyRequiringPolicy)

        let response = try await perform(method: "POST", path: "/not-mcp", body: Data("{}".utf8))

        XCTAssertEqual(response.status, 404)
    }

    private static let testAPIKey = "pm_http_server_test_key"

    private func configureDetectedCodexInstance() async {
        var policy = BrokerPolicy.default
        guard let index = policy.t3Instances.firstIndex(where: { $0.id == "codex" }) else { return }
        policy.t3Instances[index].detectedModels = ["gpt-6.2-sol"]
        await broker.updatePolicy(policy)
    }

    private static var keyRequiringPolicy: BrokerAccessPolicy {
        BrokerAccessPolicy(networkAccess: .loopback, apiKeyMode: .all, apiKey: testAPIKey)
    }

    // MARK: - Helpers

    private struct Response {
        let status: Int
        let data: Data
        var json: [String: Any]? {
            try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
    }

    private func decodeDecision(from response: Response) throws -> [String: Any] {
        let result = try XCTUnwrap(response.json?["result"] as? [String: Any])
        XCTAssertNotEqual(result["isError"] as? Bool, true, "pick returned a tool error: \(result)")
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
            "pick content was not JSON: \(text)"
        )
    }

    private func callReport(_ arguments: [String: Any]) async throws -> String {
        try await reportText(arguments)
    }

    private func reportText(_ arguments: [String: Any]) async throws -> String {
        let response = try await reportResponse(arguments)
        let result = try XCTUnwrap(response.json?["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, false)
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        return try XCTUnwrap(content.first?["text"] as? String)
    }

    private func reportResponse(_ arguments: [String: Any], id: Int = 99) async throws -> Response {
        try await send(jsonRPC: [
            "jsonrpc": "2.0",
            "id": id,
            "method": "tools/call",
            "params": ["name": "report", "arguments": arguments],
        ])
    }

    private func replaceServer(accessPolicy: BrokerAccessPolicy) async throws {
        await server.stop()
        server = BrokerMCPServer.makeLoopbackServer(
            broker: broker,
            port: 0,
            version: "test",
            accessPolicy: accessPolicy
        )
        port = try await server.start()
    }

    /// Like `perform`, but keeps the response headers. `URLSession` is fine
    /// for this: the 401 carries a `WWW-Authenticate: Bearer` challenge and no
    /// credentials, so there is nothing for it to retry or strip.
    private func performRaw(
        jsonRPC message: [String: Any],
        extraHeaders: [String: String] = [:]
    ) async throws -> (status: Int, headers: [String: String], data: Data) {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(BrokerMCPServer.endpointPath)"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: message)
        for (name, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        let httpResponse = try XCTUnwrap(response as? HTTPURLResponse)
        var headers: [String: String] = [:]
        for (name, value) in httpResponse.allHeaderFields {
            if let name = name as? String, let value = value as? String {
                headers[name] = value
            }
        }
        return (httpResponse.statusCode, headers, data)
    }

    private func replaceServer(broker: any BrokerServiceProtocol) async throws {
        await server.stop()
        server = BrokerMCPServer.makeLoopbackServer(broker: broker, port: 0, version: "test")
        port = try await server.start()
    }

    private func send(
        jsonRPC message: [String: Any],
        extraHeaders: [String: String] = [:]
    ) async throws -> Response {
        let body = try JSONSerialization.data(withJSONObject: message)
        return try await perform(
            method: "POST",
            path: BrokerMCPServer.endpointPath,
            body: body,
            extraHeaders: extraHeaders
        )
    }

    private func perform(
        method: String,
        path: String,
        body: Data?,
        extraHeaders: [String: String] = [:]
    ) async throws -> Response {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)"))
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 10
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        for (name, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = try XCTUnwrap((response as? HTTPURLResponse)?.statusCode)
        return Response(status: status, data: data)
    }

    /// A normal `tools/list` POST against `port` must succeed — used to prove
    /// a server (re)bound to a given port is actually serving traffic.
    private func assertServesSuccessfully(
        on port: UInt16,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(BrokerMCPServer.endpointPath)"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": [:],
        ])
        let (_, response) = try await URLSession.shared.data(for: request)
        let status = try XCTUnwrap((response as? HTTPURLResponse)?.statusCode)
        XCTAssertEqual(status, 200, file: file, line: line)
    }

    // MARK: - Raw socket helpers (byte-level control the URLSession-based
    // `perform` cannot give: a declared Content-Length that lies about the
    // body, or a request that never completes its head).

    /// Upper bound for raw connect and send, so a stalled socket fails the
    /// test instead of hanging the CI step until its timeout.
    private static let rawIOTimeout: TimeInterval = 10

    private func openRawConnection(port: UInt16) async throws -> NWConnection {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "BrokerHTTPServerTests", code: 1)
        }
        let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = RawConnectionResumeOnce(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.resume(returning: ())
                case .failed(let error):
                    once.resume(throwing: error)
                case .cancelled:
                    once.resume(throwing: NSError(domain: "BrokerHTTPServerTests", code: 2))
                default:
                    break
                }
            }
            connection.start(queue: .global())
            // A connection can sit in .waiting forever; fail instead of hanging CI.
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.rawIOTimeout) {
                once.resume(throwing: NSError(domain: "BrokerHTTPServerTests", code: 3))
            }
        }
        return connection
    }

    private func sendRaw(_ text: String, on connection: NWConnection, halfClose: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = RawConnectionResumeOnce(continuation)
            connection.send(
                content: Data(text.utf8),
                contentContext: halfClose ? .finalMessage : .defaultMessage,
                completion: .contentProcessed { error in
                    if let error {
                        once.resume(throwing: error)
                    } else {
                        once.resume(returning: ())
                    }
                }
            )
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.rawIOTimeout) {
                once.resume(throwing: NSError(domain: "BrokerHTTPServerTests", code: 4))
            }
        }
    }

    private static let rawPost = "POST /mcp HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}"

    /// Reads until the peer closes (the server always sends `Connection: close`)
    /// or `timeout` elapses. Returns everything received, and whether the peer
    /// closed (as opposed to the wait timing out).
    private func readRawUntilClosed(
        on connection: NWConnection,
        timeout: TimeInterval
    ) async -> (data: Data, closed: Bool) {
        var received = Data()
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            switch await receiveRawOutcome(on: connection, timeout: remaining) {
            case .data(let chunk): received.append(chunk)
            case .closed: return (received, true)
            case .timedOut: return (received, false)
            }
        }
        return (received, false)
    }

    private enum RawReceiveOutcome: Sendable {
        case data(Data)
        case closed
        case timedOut
    }

    private func receiveRawOutcome(on connection: NWConnection, timeout: TimeInterval) async -> RawReceiveOutcome {
        await withCheckedContinuation { continuation in
            let once = RawConnectionResumeOnce(continuation)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
                data, _, isComplete, error in
                if let data, !data.isEmpty {
                    once.resume(returning: .data(data))
                } else if error != nil || isComplete {
                    once.resume(returning: .closed)
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                once.resume(returning: .timedOut)
            }
        }
    }

    /// Waits up to `timeout` for at least one chunk of data, or `nil` if the
    /// peer closes/times out without sending anything.
    private func receiveRaw(on connection: NWConnection, timeout: TimeInterval) async throws -> Data? {
        // NWConnection.receive ignores task cancellation. A task group would
        // wait for the pending receive forever once the timeout won, because
        // callers only cancel the connection after this returns. Resume once.
        let outcome = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<RawReceiveOutcome, Error>) in
            let once = RawConnectionResumeOnce(continuation)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
                data, _, isComplete, error in
                if let error {
                    once.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    once.resume(returning: .data(data))
                } else if isComplete {
                    once.resume(returning: .closed)
                } else {
                    once.resume(returning: .data(Data()))
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                once.resume(returning: .timedOut)
            }
        }
        switch outcome {
        case .data(let data): return data
        case .closed, .timedOut: return nil
        }
    }
}

/// Holds `handlerFactory` open so a connection can arrive before the handler exists.
private actor HandlerFactoryGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}

private final class RawPortBox: @unchecked Sendable {
    private let lock = NSLock()
    private var port: UInt16?

    var value: UInt16? { lock.withLock { port } }
    func set(_ port: UInt16) { lock.withLock { self.port = port } }
}

private final class RawArrivalCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    /// Returns the number of earlier calls, then records this one.
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        defer { count += 1 }
        return count
    }
}

private final class FailAfterFirstAuditWrite: @unchecked Sendable {
    private let lock = NSLock()
    private var writes = 0

    func write(_ data: Data, to url: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        writes += 1
        guard writes == 1 else {
            throw NSError(
                domain: "synthetic-sensitive-writer-detail",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "synthetic-sensitive-writer-detail"]
            )
        }
        try data.write(to: url, options: .atomic)
    }
}

private actor ReportBrokerSpy: BrokerServiceProtocol {
    private let base: BrokerService
    private var reports: [BrokerLifecycleReport] = []

    init(directory: URL) {
        base = BrokerService(
            cooldownStore: BrokerCooldownStore(
                storeDirectory: directory,
                cliCooldownsURL: directory.appendingPathComponent("spy-cli-cooldowns.json")
            ),
            auditStore: BrokerAuditStore(storeDirectory: directory),
            livenessChecker: T3LivenessChecker(
                pointerFileURL: directory.appendingPathComponent("spy-runtime.json")
            )
        )
    }

    func pick(role: String, caller: String?, residency: BrokerResidency?) async throws -> BrokerDecision {
        try await base.pick(role: role, caller: caller)
    }

    func status() async -> BrokerStatus { await base.status() }
    func down(target: String, minutes: Int?) async throws {
        try await base.down(target: target, minutes: minutes)
    }
    func up(target: String) async throws -> BrokerCooldownRelease { try await base.up(target: target) }
    func refresh() async throws { try await base.refresh() }

    func reportLifecycle(_ report: BrokerLifecycleReport, outcome: BrokerOutcomeDetail?) async throws -> BrokerLifecycleResult {
        outcomes.append(outcome)
        reports.append(report)
        return .recorded
    }

    private var rejected: [BrokerReportRejectReason] = []
    func noteRejectedReport(_ reason: BrokerReportRejectReason) async { rejected.append(reason) }
    var rejectedReasons: [BrokerReportRejectReason] { rejected }

    private var outcomes: [BrokerOutcomeDetail?] = []
    var outcomesSnapshot: [BrokerOutcomeDetail?] { outcomes }
    var reportCount: Int { reports.count }
    var reportsSnapshot: [BrokerLifecycleReport] { reports }
}

/// A tiny once-guard for raw `NWConnection` test helpers above, mirroring
/// `LoopbackHTTPServer`'s internal `ResumeOnce` (which is `private` to that
/// file and not visible here).
private final class RawConnectionResumeOnce<T, E: Error>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, E>?

    init(_ continuation: CheckedContinuation<T, E>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        take()?.resume(returning: value)
    }

    func resume(throwing error: E) {
        take()?.resume(throwing: error)
    }

    private func take() -> CheckedContinuation<T, E>? {
        lock.lock()
        defer { lock.unlock() }
        let taken = continuation
        continuation = nil
        return taken
    }
}
