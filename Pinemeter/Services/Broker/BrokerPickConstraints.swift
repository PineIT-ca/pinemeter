import Foundation

struct BrokerPickCapabilities: Codable, Sendable {
    static let invocationKinds = ["agent", "codex-exec", "t3-dispatch", "t3-delegate", "t3-existing-thread"]
    var invocations: [String]? = nil
    var models: [String]? = nil
    var instances: [String]? = nil
}

struct BrokerThreadScope: Codable, Equatable, Sendable {
    let environmentID: String
    let projectID: String
    let threadID: String

    private enum CodingKeys: String, CodingKey {
        case environmentID = "environment_id", projectID = "project_id", threadID = "thread_id"
    }

    static func isValidIdentifier(_ value: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.:%")
        return (1...512).contains(value.utf8.count) && value.unicodeScalars.allSatisfy(allowed.contains)
    }

    var isValid: Bool {
        [environmentID, projectID, threadID].allSatisfy(Self.isValidIdentifier)
    }
}

struct BrokerT3Target: Codable, Equatable, Sendable {
    let instanceID: String
    let model: String
    var effort: BrokerEffort? = nil

    var isValid: Bool {
        T3InstanceConfig.isValidId(instanceID) && T3InstanceConfig.isValidModelSlug(model)
    }

    private enum CodingKeys: String, CodingKey {
        case instanceID = "instance_id", model, effort
    }

    func matchesSelection(_ invocation: BrokerInvocation) -> Bool {
        invocation.instanceID == instanceID
            && invocation.model.utf8.elementsEqual(model.utf8) && invocation.effort == effort
    }
}

extension BrokerT3Target {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        instanceID = try fields.decode(String.self, forKey: .instanceID)
        model = try fields.decode(String.self, forKey: .model)
        effort = fields.contains(.effort) ? try fields.decode(BrokerEffort.self, forKey: .effort) : nil
    }
}

struct BrokerPickConstraints: Sendable {
    var capabilities: BrokerPickCapabilities? = nil
    var routeFamily: String? = nil
    var preferCandidate: String? = nil
    var threadScope: BrokerThreadScope? = nil
    var t3Targets: [BrokerT3Target]? = nil

    func validateContext(_ context: BrokerExecutionContext?) throws {
        if context == .t3ExistingThread {
            guard threadScope?.isValid == true, let t3Targets,
                  t3Targets.count <= 1024, t3Targets.allSatisfy(\.isValid) else {
                throw BrokerError.configError("existing-thread picks require a valid thread_scope and t3_targets")
            }
        } else if threadScope != nil || t3Targets != nil {
            throw BrokerError.configError("thread_scope and t3_targets require t3-existing-thread")
        }
    }

    func allowsT3Target(_ invocation: BrokerInvocation) -> Bool {
        guard let t3Targets else { return threadScope == nil }
        return invocation.kind == "t3-existing-thread" && t3Targets.contains { $0.matchesSelection(invocation) }
    }

    static func isConcreteCandidate(_ value: String) -> Bool {
        guard value.utf8.count <= 512, value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              let candidate = BrokerCandidate(id: value) else { return false }
        return candidate.id.utf8.elementsEqual(value.utf8) && candidate.route != .auto && !candidate.isAnyInstance
    }

    var isActive: Bool {
        threadScope != nil || routeFamily != nil || capabilities?.invocations != nil || capabilities?.models != nil
            || capabilities?.instances != nil
    }

    func filter(
        _ candidates: [BrokerCandidate], policy: BrokerPolicy, caller: String, role: String,
        executionContext: BrokerExecutionContext?, raise: ((BrokerCandidate) -> BrokerEffort?)? = nil, admissible: (BrokerCandidate) -> Bool
    ) throws -> [BrokerCandidate] {
        guard isActive else { return candidates }
        let family = candidates.filter { candidate in
            guard routeFamily == "codex" else { return true }
            if candidate.route == .codex { return true }
            guard candidate.route == .t3 else { return false }
            let id = policy.resolvedInstance(for: candidate)
            let instances = policy.t3Instances.filter { $0.id == id }
            return !instances.isEmpty && instances.allSatisfy { $0.driver == "codex" }
        }
        if let routeFamily, !family.contains(where: admissible) {
            throw BrokerError.noRunnableRoute(role: role, family: routeFamily)
        }
        let runnable = family.filter {
            let invocation = BrokerEngine.invocation(
                for: $0.clampingEffortToModelSupport(in: policy.models), caller: caller, policy: policy, executionContext: executionContext
            )
            if threadScope != nil {
                guard admissible($0), invocation.kind == "t3-existing-thread" else { return false }
                if !allowsT3Target(invocation) {
                    guard let effort = raise?($0),
                          allowsT3Target(BrokerEngine.invocation(
                            for: BrokerCandidate(route: $0.route, instance: $0.instance, model: $0.model, effort: effort)
                                .clampingEffortToModelSupport(in: policy.models),
                            caller: caller, policy: policy, executionContext: executionContext
                          )) else { return false }
                }
            }
            return (capabilities?.invocations?.contains(invocation.kind) ?? true)
                && (capabilities?.models?.contains { $0.utf8.elementsEqual(invocation.model.utf8) } ?? true)
                // Native and direct Codex routes name no instance, so the broker cannot tell which account they bill.
                && (capabilities?.instances?.contains { id in
                    invocation.instanceID.map { $0.utf8.elementsEqual(id.utf8) } ?? false
                } ?? true)
        }
        guard runnable.contains(where: admissible) else {
            throw BrokerError.noRunnableRoute(role: role, family: nil)
        }
        return runnable
    }
}
