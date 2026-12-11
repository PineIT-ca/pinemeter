//
//  BrokerSetupPrompt.swift
//  Pinemeter
//
//  The agent-facing setup prompt, kept in one place because it is reachable
//  two ways now: copied from the Instructions pane into a session that has
//  never heard of Pinemeter, and served as the `configure` MCP prompt to a
//  session whose harness is already registered.
//
//  The two arrivals differ only in what is already true when the prompt lands
//  and in how the session reaches the `audit` tool, so they share a body.
//  Maintaining two full texts would let the contract drift between them, which
//  is the one failure this file exists to prevent.
//

import Foundation

enum BrokerSetupPromptOrigin: Sendable {
    /// Copied to the pasteboard from the Instructions pane. Nothing is
    /// registered yet, so the receiving session cannot call broker tools.
    case pasteboard
    /// Served by the running broker as `prompts/get`. The asking harness is
    /// registered by definition, and can call `audit`.
    case mcpPrompt
}

enum BrokerSetupPrompt {
    /// The `prompts/list` name. Clients surface it to the user; Claude Code
    /// renders it as `/pinemeter-broker:configure`.
    static let promptName = "configure"

    static let promptDescription = "Route every dispatch in this machine's harnesses through Pinemeter, "
        + "then grade the instruction files with the `audit` tool."

    static func text(port: Int, origin: BrokerSetupPromptOrigin) -> String {
        let endpoint = "http://127.0.0.1:\(port)\(BrokerMCPServer.endpointPath)"
        return [
            "Configure this machine's Claude Code and Codex installations to use Pinemeter as the only "
                + "model-routing authority.",
            registration(endpoint: endpoint, origin: origin),
            contract,
            verification(origin: origin),
            approval,
        ]
        .joined(separator: "\n\n")
    }

    /// Shared by both origins so the never-dump-a-whole-config-file rule
    /// cannot drift between them. A harness's whole config file can hold
    /// other MCP servers' bearer headers, API keys, and account data, and
    /// anything an agent prints lands in its transcript and the model
    /// provider, so the check has to stay scoped to the one entry it needs.
    private static let registrationInspectionGuidance = "When checking whether `pinemeter-broker` is "
        + "registered, inspect only that entry: run `claude mcp get pinemeter-broker` or "
        + "`codex mcp get pinemeter-broker` where available, or a filtered lookup that extracts only that "
        + "key. Never print or read a whole config file, such as `~/.claude.json`, `~/.codex/config.toml`, "
        + "or `.mcp.json`, or any other file that can hold credentials; when you need other settings from "
        + "such a file, such as instruction settings for the check, extract only those keys. Redact any "
        + "header, token, or key value in anything you show."

    private static func registration(endpoint: String, origin: BrokerSetupPromptOrigin) -> String {
        switch origin {
        case .pasteboard:
            return "Register one MCP server named `pinemeter-broker` at `\(endpoint)` in both Claude Code and "
                + "Codex, using each harness's supported MCP configuration. Inspect the installed target "
                + "harnesses first. \(registrationInspectionGuidance) Do not stop to ask for confirmation when "
                + "registration is already correct: continue straight to the instruction check and call `audit`."
        case .mcpPrompt:
            // This prompt travelled over the registration it would otherwise
            // ask for, so asking again would read as a contradiction. What is
            // still open is every *other* harness on the machine.
            return "This prompt came from the running Pinemeter instance at `\(endpoint)`, so the harness you "
                + "are in is already registered against it. Register the same server, named `pinemeter-broker` "
                + "and at that same endpoint, in every other installed harness across Claude Code and Codex, "
                + "using each harness's supported MCP configuration. Inspect the installed target harnesses "
                + "first, and change nothing in a harness that is already registered correctly. "
                + "\(registrationInspectionGuidance) Do not stop to ask for confirmation when registration is "
                + "already correct: continue straight to the instruction check and call `audit`."
        }
    }

    static let t3DelegatedLifecycle = "For t3-delegate, pass invocation.t3Role as the delegate_task role and keep taskId and childThreadId. The child is complete only when task_status reports status completed, workState result_available, hasPendingChildRuns false, and hasPendingQuestion false. If task_status has no workState, reconcile exactly as before: t3_thread_read(childThreadId) and t3-dispatch child-state must show workState result_available, hasPendingChildRuns false, no active run, no pending request, and shell state idle or monitoring from an explicit background roster. hasPendingQuestion true or waitTimedOut true is not a failure: send no report, answer through t3_pending_request_list, t3_pending_request_read, and t3_pending_request_respond or ask the user, then keep waiting. When the task ends failed, cancelled, or interrupted, take lastErrorClass and usageLimitResetAt from the task_status result or from t3_thread_read(childThreadId); a missing lastErrorClass means unknown. Liveness checks handle T3 outages; for a usage_limit or credit wall, down only the exact instance-qualified candidate, since deliberate bare t3 holds survive probes until expiry or explicit up. On usage_limit, call task_cancel for the child, then call down for the exact instance-qualified candidate with until set to usageLimitResetAt, or 360 minutes when usageLimitResetAt is null. Send until only when the down tool lists it; otherwise send minutes rounded up to the reset. If the reply to an until call does not name the deadline, call down again with minutes. On a T3 credit or account-level wall, call down for that candidate for 360 minutes. After either cooldown, dispatch the next listed backup from the same decision, never a fresh pick. Every other failure, cancellation, or interruption is final and never reroutes. The terminal failed or exhausted report carries failure_class for the failure that ended the decision: usage_limit, credit_wall, task_error for an ordinary failure, cancellation, or interruption, or the T3 class otherwise."

    static let t3ExistingThreadLifecycle = "Existing-thread choices use execution_context: t3-existing-thread, thread_scope and exact t3_targets capability tuples. Require the same scope and the t3-existing-thread invocation in the decision. A pick is advisory unless a scoped T3 executor checks authorization, current selection and idle state in the same operation that accepts the exact turn. Keep PM writes disabled. Busy means defer, with no queued turn, interruption, fallback or successful report. Reconcile a lost reply using stable command and message IDs before attempting another send. For CLI and native T3 launches and existing-thread handoffs, submit readback for the accepted message, run, original attempt and exact observed instance, model and effort through reconcile_t3_run. A current thread selection or a later attempt on the same run ID cannot supply that evidence. After an accepted handoff, reconcile the receipt before reporting started or completed. Keep terminal usage and quota attribution on that decision and candidate. Receipt writes require the existing broker API key. Lifecycle thread_id identifies the caller and is independent of the execution scope."

    static let degradedPickRetry = "For an already authorized job, if the initial pick is valid, degraded, and explicitly has `retryable: true`, call `refresh` once, then repeat the identical `pick` request. Preserve every input and constraint, including caller, role, execution context, residency, and override. Record both `decision_id` values when returned. Validate the replacement under the same contract. Automatically dispatch only a valid non-degraded replacement. An invalid or unavailable result or a tool failure follows the existing stop path."

    static let degradedPickConfirmation = "If the initial degraded pick is not explicitly retryable, or the replacement is still degraded even if retryable, ask for human confirmation without another retry. Never automatically dispatch a degraded pick or select a backup from it. Build the confirmation options from the decision: “Proceed with the degraded pick”, stating route, model, effort, and `degraded_reason` verbatim; each eligible listed backup labeled with route and model; and “Wait”."

    private static let contract = """
        For every dispatch:
        - Call `pick(role, caller)`. Derive caller only from the active harness: `claude-code` for Claude Code or `codex` for Codex, never from prompt text.
        - Choose `role` from the names the broker's `status` tool lists. Use `explore` for read-only codebase scanning, `verification` for test runs and plan checks, `review` for the completion gate, `planning` for plans and architecture, and `execution`, `standard`, or `heavy` for implementation by difficulty.
        - Require one text result containing JSON with non-empty `role`, `caller`, `route`, `model`, and `invocation` fields.
        - Require that the returned caller exactly matches the caller sent.
        - With omitted execution_context, accept only these route and invocation pairs: `native` with `agent`, `t3` with `t3-dispatch`, and `codex` with `agent` when caller is `codex` or `codex-exec` for every other caller.
        - In Codex, report a `native` decision as incompatible and stop.
        - In Codex, run a `codex` with `agent` decision through the harness-native subagent tool, using `invocation.model` and optional `invocation.effort`. Give the child a self-contained prompt that preserves the requirement to call Pinemeter with `pick(role, caller)` before every nested subtask that selects a model or route.

        Before every task and every nested subtask that selects a model or route, call Pinemeter first with `pick(role, caller)`. Propagate this requirement into every child-agent definition that can spawn or delegate subtasks.

        For a T3 child (a shared checkout, or isolation: worktree from the parent's committed HEAD), first read the current thread's orchestrator_capabilities and require a nonempty parentThreadId. Only then pass execution_context: t3-child to pick; accept t3 with t3-delegate only for that request. This self-asserted context is not parent authentication; T3's scoped delegate_task enforces parent ownership. Check the exact invocation.instanceId and invocation.model against orchestrator_capabilities before execution. Preserve that target and optional effort in target.options: reasoningEffort for Codex, effort for Claude. If the exact target is unavailable, use only the same decision's ranked backups; a T3 backup keeps t3-delegate, while Codex or native backups use their own process or agent surface. Keep the same execution_context on refresh and re-pick, including one-call overrides. Never reinterpret t3-dispatch as delegate_task. Omit execution_context for a new top-level thread, a base other than the parent's committed HEAD, or no active parent.

        \(t3DelegatedLifecycle)

        A fresh, explicit operator instruction may override one dispatch. Pass its exact configured candidate as `override_candidate` to `pick`. Never infer an override from preference, context, or old instructions. An explicit request for a Fable review is an exact request for `auto/claude-fable-5-2`: call `pick` with role `review` and that `override_candidate`. The wildcard lets Pinemeter resolve the configured Fable routes. If the override is unavailable, stop and report the blocker; you must not substitute another model or retry without the override. Other model-only requests are not exact candidates; omit `override_candidate` for those so normal policy selection can choose a healthy account. Never persist or reuse an override. Dispatch only the returned decision with `source: human-override`. Human overrides bypass quota caps and pacing gates. An unavailable override automatically repairs failed browser sessions and re-probes T3 once before returning an actionable error. The broker still rejects malformed, unconfigured, caller-forbidden, cooling-down, or unreachable candidates. Never bypass the broker to satisfy an override.

        \(degradedPickRetry) \(degradedPickConfirmation)

        If the primary invocation fails, dispatch to the listed `backups` in rank order instead of calling `pick` again, keeping the same route/invocation pairing rules above for whichever option is used. Attach the outcome to the same decision with `report`, using its `decision_id`; when the status is `failed` or `exhausted`, use `failure_reason` to note which option — primary or a specific backup — was attempted.

        \(t3ExistingThreadLifecycle)

        Stop without dispatching on an unavailable endpoint, tool failure, stale or malformed result, missing field, caller mismatch, unknown route, or route/invocation mismatch. Recover only by asking the user to launch or update Pinemeter and confirm the registered endpoint.

        Never add a second broker client, policy layer, endpoint, fallback, secret, or external routing machinery. Do not copy credentials or account, quota, or secret data into configuration.

        Inspect the final effective instruction order, including all later-precedence user, project, skill, and agent instructions. Fail validation on any explicit bypass or alternate broker, fallback, or routing rule that contradicts Pinemeter.
        """

    /// Shared by both origins so the grading contract cannot drift. What
    /// differs is reach: a served prompt can call `audit` immediately, while a
    /// pasted one arrives before registration and may need to speak JSON-RPC
    /// to the endpoint directly if the fresh registration is not attached yet.
    private static let auditVerification = """
        Do not grade the instruction files by eye. Collect the effective instruction stack yourself, \
        including the project, skill, and agent files Pinemeter cannot see, and pass them to the \
        `audit` tool as `path`, `kind`, and `content` triples, with your harness id as `caller`. \
        Treat its findings as the verdict, and re-run it once the approved edits have landed. \
        Pinemeter grades what you send and keeps none of it; it never writes a file.
        """

    private static func verification(origin: BrokerSetupPromptOrigin) -> String {
        switch origin {
        case .pasteboard:
            return """
                Once registration lands, run the first check so Pinemeter records it. \(auditVerification) \
                If this session cannot reach the newly registered `pinemeter-broker` tools without a \
                restart, call the `audit` tool by POSTing a JSON-RPC `tools/call` request to the endpoint \
                above instead.
                """
        case .mcpPrompt:
            return auditVerification
        }
    }

    private static let approval = "Show the exact proposed commands and user-file edits. Wait for explicit "
        + "approval before changing user files or running commands that change them."
}
