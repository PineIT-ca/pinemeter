//
//  BrokerServiceProtocol.swift
//  Pinemeter
//

import Foundation

/// The broker's tool surface, as consumed by the MCP layer (D-08: pick,
/// status, down, up, refresh).
protocol BrokerServiceProtocol: Sendable {
    /// Picks a route/model for a task role.
    /// - Parameters:
    ///   - role: Task role, e.g. `planning` or `execution`.
    ///   - caller: Invoking harness id. `nil`/empty resolves to the default caller
    ///     and is echoed back in the decision.
    func pick(role: String, caller: String?, residency: BrokerResidency?) async throws -> BrokerDecision

    /// Picks through the normal broker gates, limited to routes this T3 launcher can execute.
    func pickForT3(role: String, caller: String?) async throws -> BrokerDecision

    /// Picks one exact configured candidate after an explicit operator instruction.
    func pick(role: String, caller: String?, overrideCandidate: String, residency: BrokerResidency?) async throws -> BrokerDecision

    /// Requests a verified consumer surface; brokers must not silently ignore it.
    func pick(
        role: String, caller: String?, overrideCandidate: String?,
        executionContext: BrokerExecutionContext, residency: BrokerResidency?
    ) async throws -> BrokerDecision

    func pick(
        role: String, caller: String?, overrideCandidate: String?,
        executionContext: BrokerExecutionContext?, residency: BrokerResidency?, constraints: BrokerPickConstraints
    ) async throws -> BrokerDecision

    /// Server/oracle/cooldown/T3 status — labels, percentages and ISO
    /// timestamps only, never credential material (D-07).
    func status() async -> BrokerStatus

    /// Marks `target` unavailable until `now + minutes` (clamped 1...10080,
    /// default 60). `target` is a cooldown key: a full candidate id, an
    /// instance-resolved id, or a bare route.
    func down(target: String, minutes: Int?) async throws

    /// Marks `target` unavailable until the clamped deadline and returns that deadline.
    func down(target: String, until: Date) async throws -> Date

    /// Releases the local hold for the exact target.
    @discardableResult
    func up(target: String) async throws -> BrokerCooldownRelease

    /// Suppresses the current automatic CLI cooldowns.
    func resetCooldowns(source: BrokerCooldownResetSource) async throws
    func hasResettableCooldowns() async -> Bool

    /// Invokes the injected refresh handler (oracle poll) and re-probes T3
    /// liveness. `pick` also invokes this once before returning a retryable
    /// degraded decision.
    func refresh() async throws

    /// Attaches one validated started or terminal outcome to a durable decision.
    func reportLifecycle(_ report: BrokerLifecycleReport, outcome: BrokerOutcomeDetail?) async throws -> BrokerLifecycleResult
    func reconcileT3Run(decisionID: String, receipt: BrokerT3RunReceipt, owner: BrokerReceiptPrincipal?) async throws -> BrokerLifecycleResult
    func readT3RunReceipt(decisionID: String, reader: BrokerReceiptPrincipal) async -> BrokerT3RunReceipt?

    /// Counts one `report` call the MCP layer refused as malformed, so the
    /// outcome rollup can show how often callers get the contract wrong (#428).
    func noteRejectedReport(_ reason: BrokerReportRejectReason) async

    /// Keeps the verdict of one graded `audit` call, so the Instructions pane
    /// can show when this machine was last checked and by whom. Paths,
    /// verdicts and finding text only; the graded content is already gone.
    func recordInstructionCheck(
        report: InstructionAuditReport,
        runID: String?,
        caller: String?
    ) async
}

extension BrokerServiceProtocol {
    func noteRejectedReport(_ reason: BrokerReportRejectReason) async {}

    func pick(
        role: String, caller: String?, overrideCandidate: String?,
        executionContext: BrokerExecutionContext?, residency: BrokerResidency?, constraints: BrokerPickConstraints
    ) async throws -> BrokerDecision {
        guard !constraints.isActive, constraints.preferCandidate == nil else {
            throw BrokerError.configError("pick constraints are unsupported by this broker")
        }
        if let executionContext {
            return try await pick(role: role, caller: caller, overrideCandidate: overrideCandidate,
                                  executionContext: executionContext, residency: residency)
        }
        if let overrideCandidate {
            return try await pick(role: role, caller: caller, overrideCandidate: overrideCandidate, residency: residency)
        }
        return try await pick(role: role, caller: caller, residency: residency)
    }

    func pickForT3(role: String, caller: String?) async throws -> BrokerDecision {
        throw BrokerError.configError("T3-only selection is unsupported by this broker")
    }

    func down(target: String, until: Date) async throws -> Date {
        throw BrokerError.configError("cooldown deadline is unsupported by this broker")
    }

    func pick(
        role: String, caller: String?, overrideCandidate: String?,
        executionContext: BrokerExecutionContext, residency: BrokerResidency? = nil
    ) async throws -> BrokerDecision {
        throw BrokerError.configError("execution context is unsupported by this broker")
    }

    func pick(role: String, caller: String?) async throws -> BrokerDecision {
        try await pick(role: role, caller: caller, residency: nil)
    }

    func pick(role: String, caller: String?, overrideCandidate: String) async throws -> BrokerDecision {
        try await pick(role: role, caller: caller, overrideCandidate: overrideCandidate, residency: nil)
    }

    func reportLifecycle(_ report: BrokerLifecycleReport) async throws -> BrokerLifecycleResult {
        try await reportLifecycle(report, outcome: nil)
    }

    func pick(role: String, caller: String?, overrideCandidate: String, residency: BrokerResidency?) async throws -> BrokerDecision {
        throw BrokerError.configError("human override is unsupported by this broker")
    }

    func reportLifecycle(_ report: BrokerLifecycleReport, outcome: BrokerOutcomeDetail?) async throws -> BrokerLifecycleResult {
        .unknownDecision
    }

    func reconcileT3Run(decisionID: String, receipt: BrokerT3RunReceipt, owner: BrokerReceiptPrincipal?) async throws -> BrokerLifecycleResult {
        .unknownDecision
    }

    func readT3RunReceipt(decisionID: String, reader: BrokerReceiptPrincipal) async -> BrokerT3RunReceipt? {
        nil
    }

    func resetCooldowns(source: BrokerCooldownResetSource) async throws {
        throw BrokerError.configError("automatic cooldown reset is unsupported by this broker")
    }

    func hasResettableCooldowns() async -> Bool { false }

    func recordInstructionCheck(
        report: InstructionAuditReport,
        runID: String?,
        caller: String?
    ) async {}
}
