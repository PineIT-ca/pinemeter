//
//  BrokerSetupPromptTests.swift
//  PinemeterTests
//
//  The setup prompt reaches an agent two ways, and the risk of two ways is
//  that they stop saying the same thing. These tests pin the contract to the
//  shared body and pin each origin to the one thing it alone can assume.
//

import XCTest
@testable import Pinemeter

final class BrokerSetupPromptTests: XCTestCase {
    private let port = 54321

    private func prompt(_ origin: BrokerSetupPromptOrigin) -> String {
        BrokerSetupPrompt.text(port: port, origin: origin)
    }

    func test_delegationContractRequiresLiveParentAndExactTarget() {
        for origin in [BrokerSetupPromptOrigin.pasteboard, .mcpPrompt] {
            let text = prompt(origin)
            let lifecycle = BrokerSetupPrompt.t3DelegatedLifecycle
            XCTAssertEqual(text.components(separatedBy: lifecycle).count - 1, 1)
            XCTAssertTrue(text.contains(
                "Omit execution_context for a new top-level thread, a base other than the parent's committed HEAD, or no active parent.\n\n"
                    + lifecycle + "\n\nA fresh, explicit operator instruction"
            ))
            for clause in ["execution_context", "t3-child", "t3-delegate", "parentThreadId",
                           "not parent authentication", "delegate_task", "target.options",
                           "reasoningEffort", "isolation: worktree"] {
                XCTAssertTrue(text.contains(clause), "Missing delegation clause: \(clause)")
            }
        }
    }

    func test_t3DelegatedLifecycleUsesTheDefaultExhaustionMinutes() {
        XCTAssertTrue(BrokerSetupPrompt.t3DelegatedLifecycle.contains("360 minutes"))
        XCTAssertEqual(Int(BrokerCooldownStore.defaultT3ExhaustionSeconds / 60), 360)
    }

    func test_bothOriginsCarryTheSameContract() {
        let clauses = [
            "Derive caller only from the active harness",
            "non-empty `role`, `caller`, `route`, `model`, and `invocation`",
            "exactly matches the caller sent",
            "`native` with `agent`",
            "`t3` with `t3-dispatch`",
            "`codex` with `agent` when caller is `codex`",
            "`codex-exec` for every other caller",
            "inspect only that entry",
            "`claude mcp get pinemeter-broker`",
            "or `codex mcp get pinemeter-broker`",
            "extract only those keys",
            "Never print or read a whole config file",
            "`~/.claude.json`, `~/.codex/config.toml`, or `.mcp.json`",
            "Redact any header, token, or key value",
            "Do not stop to ask for confirmation when registration is already correct",
            "continue straight to the instruction check and call `audit`",
            "harness-native subagent tool",
            "`invocation.model` and optional `invocation.effort`",
            "self-contained prompt",
            "call Pinemeter with `pick(role, caller)` before every nested subtask",
            "every task and every nested subtask",
            "child-agent definition that can spawn or delegate",
            "fresh, explicit operator instruction",
            "`override_candidate`",
            "Never infer an override",
            "explicit request for a Fable review",
            "`auto/claude-fable-5-2`",
            "must not substitute another model",
            "Never persist or reuse an override",
            "source: human-override",
            "overrides bypass quota caps and pacing gates",
            "For an already authorized job",
            "explicitly has `retryable: true`",
            "call `refresh` once, then repeat the identical `pick` request",
            "including caller, role, execution context, residency, and override",
            "Record both `decision_id` values",
            "Validate the replacement under the same contract",
            "Automatically dispatch only a valid non-degraded replacement",
            "An invalid or unavailable result or a tool failure follows the existing stop path",
            "still degraded even if retryable, ask for human confirmation without another retry",
            "Never automatically dispatch a degraded pick or select a backup from it",
            "degraded_reason",
            "dispatch to the listed `backups` in rank order",
            "using its `decision_id`",
            "Stop without dispatching",
            "Never add a second broker client",
            "final effective instruction order",
            "Do not grade the instruction files by eye",
            "`path`, `kind`, and `content` triples",
            "harness id as `caller`",
            "re-run it once the approved edits have landed",
            "keeps none of it; it never writes a file",
            "Wait for explicit approval before changing user files",
            "pass invocation.t3Role as the delegate_task role",
            "workState result_available",
            "hasPendingChildRuns false",
            "hasPendingQuestion false",
            "If task_status has no workState, reconcile exactly as before",
            "t3-dispatch child-state",
            "shell state idle or monitoring",
            "is not a failure: send no report",
            "t3_pending_request_respond",
            "a missing lastErrorClass means unknown",
            "call task_cancel for the child",
            "with until set to usageLimitResetAt",
            "Send until only when the down tool lists it",
            "call down again with minutes",
            "never a fresh pick",
            "never reroutes",
            "carries failure_class",
        ]

        for clause in clauses {
            XCTAssertTrue(
                prompt(.pasteboard).contains(clause),
                "the pasteboard prompt dropped: \(clause)"
            )
            XCTAssertTrue(
                prompt(.mcpPrompt).contains(clause),
                "the served prompt dropped: \(clause)"
            )
        }

        for origin in [BrokerSetupPromptOrigin.pasteboard, .mcpPrompt] {
            XCTAssertTrue(prompt(origin).contains("http://127.0.0.1:54321/mcp"))
            XCTAssertTrue(prompt(origin).contains("pinemeter-broker"))
        }
    }

    func test_registrationCheckNeverSuggestsAnUnscopedListing() {
        for origin in [BrokerSetupPromptOrigin.pasteboard, .mcpPrompt] {
            XCTAssertFalse(
                prompt(origin).contains("mcp list"),
                "a listing prints every configured server, not only the pinemeter-broker entry"
            )
        }
    }

    func test_pasteboardPromptAsksForRegistrationThenRunsTheFirstCheck() {
        let text = prompt(.pasteboard)

        XCTAssertTrue(text.contains("Register one MCP server named `pinemeter-broker`"))
        XCTAssertTrue(text.contains("in both Claude Code and Codex"))
        XCTAssertFalse(
            text.contains("already registered"),
            "a pasted prompt cannot assume any registration exists yet"
        )
        XCTAssertTrue(
            text.contains("Once registration lands, run the first check"),
            "a pasted prompt must sequence the audit after registration, not assume it is callable"
        )
        XCTAssertTrue(
            text.contains("JSON-RPC `tools/call`"),
            "a pasted prompt must offer the direct-endpoint path for a session "
                + "that cannot attach the fresh registration without a restart"
        )
    }

    func test_servedPromptAssumesItsOwnHarnessAndCallsAuditDirectly() {
        let text = prompt(.mcpPrompt)

        XCTAssertTrue(text.contains("came from the running Pinemeter instance"))
        XCTAssertTrue(text.contains("already registered against it"))
        XCTAssertTrue(text.contains("every other installed harness"))
        XCTAssertTrue(text.contains("change nothing in a harness that is already registered correctly"))
        XCTAssertTrue(
            text.contains("Do not stop to ask for confirmation when registration is already correct"),
            "an already-correct registration must not block the instruction check and audit"
        )
        XCTAssertFalse(
            text.contains("JSON-RPC `tools/call`"),
            "a served prompt travelled over a working registration and never needs the raw endpoint path"
        )
    }

    func test_pasteboardOriginIsWhatTheInstructionsTabCopies() {
        XCTAssertEqual(BrokerWindowView.setupPrompt(port: port), prompt(.pasteboard))
    }
}
