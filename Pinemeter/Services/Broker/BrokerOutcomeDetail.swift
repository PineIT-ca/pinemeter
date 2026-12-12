import Foundation

enum BrokerReviewVerdict: String, Codable, CaseIterable, Sendable {
    case pass
    case passWithNits = "pass-with-nits"
    case fail
    case inconclusive
}

enum BrokerFailureClass: String, Codable, CaseIterable, Sendable {
    case usageLimit = "usage_limit"
    case providerError = "provider_error"
    case transportError = "transport_error"
    case permissionError = "permission_error"
    case validationError = "validation_error"
    case unknown
    case creditWall = "credit_wall"
    case taskError = "task_error"
}

/// Additive run detail, kept outside the strict lifecycle report contract.
struct BrokerOutcomeDetail: Codable, Equatable, Sendable {
    var backupIndex: Int? = nil
    var harnessVersion: String? = nil
    var servedModel: String? = nil
    var reviewVerdict: BrokerReviewVerdict? = nil
    var reviewedDecisionIDs: [String]? = nil
    var totalTokens: Int? = nil
    var failureClass: BrokerFailureClass? = nil

    private enum CodingKeys: String, CodingKey {
        case backupIndex = "backup_index"
        case harnessVersion = "harness_version"
        case servedModel = "served_model"
        case reviewVerdict = "review_verdict"
        case reviewedDecisionIDs = "reviewed_decision_ids"
        case totalTokens = "total_tokens"
        case failureClass = "failure_class"
    }

    var isEmpty: Bool {
        backupIndex == nil && harnessVersion == nil && servedModel == nil && reviewVerdict == nil && reviewedDecisionIDs == nil && totalTokens == nil && failureClass == nil
    }

    func normalized(status: BrokerLifecycleStatus, backupCount: Int) throws -> BrokerOutcomeDetail? {
        do { return try classifiedNormalized(status: status, backupCount: backupCount) }
        catch is BrokerReportRejection { throw BrokerAuditStoreError.invalidLifecycleReport }
    }

    /// The same checks as `normalized`, in the same order as the Go store, with
    /// the reason each refusal earns (#428). The `report` handler calls this one
    /// so it can count the refusal; everything else keeps the opaque error.
    func classifiedNormalized(status: BrokerLifecycleStatus, backupCount: Int) throws -> BrokerOutcomeDetail? {
        guard !isEmpty else { return nil }
        guard status != .started else { throw BrokerReportRejection(.inconsistentFields) }
        guard backupIndex.map({ 0...backupCount ~= $0 }) ?? true,
              totalTokens.map({ 0...2_147_483_647 ~= $0 }) ?? true else {
            throw BrokerReportRejection(.badValue)
        }
        guard failureClass == nil || status == .failed || status == .exhausted else {
            throw BrokerReportRejection(.inconsistentFields)
        }
        guard reviewVerdict == nil || status == .completed,
              reviewedDecisionIDs == nil || reviewVerdict != nil else {
            throw BrokerReportRejection(.inconsistentFields)
        }
        var result = self
        if let reviewedDecisionIDs {
            guard reviewedDecisionIDs.count <= 8 else { throw BrokerReportRejection(.badValue) }
            let ids = try reviewedDecisionIDs.map { id in
                guard let normalized = BrokerLifecycleText.normalizedIdentifier(id) else {
                    throw BrokerReportRejection(.badValue)
                }
                return normalized
            }
            result.reviewedDecisionIDs = ids.isEmpty ? nil : ids
        }
        if let harnessVersion {
            guard let value = BrokerOutcomeText.normalizedHarnessVersion(harnessVersion) else {
                throw BrokerReportRejection(.badValue)
            }
            result.harnessVersion = value
        }
        if let servedModel {
            guard let value = BrokerOutcomeText.normalizedServedModel(servedModel) else {
                throw BrokerReportRejection(.badValue)
            }
            result.servedModel = value
        }
        return result
    }
    func resolvingReviewedIDs(decisionID: String, isKnown: (String) -> Bool) -> BrokerOutcomeDetail {
        var result = self
        var seen: Set<String> = []
        let ids = (reviewedDecisionIDs ?? []).filter {
            $0 != decisionID && isKnown($0) && seen.insert($0).inserted
        }
        result.reviewedDecisionIDs = ids.isEmpty ? nil : ids
        return result
    }
}

enum BrokerOutcomeText {
    static let credentialMarkers = [
        "sk-ant-", "sessionKey=", "__Secure-", "next-auth", "Bearer ", "Cookie:",
        "Set-Cookie", "Authorization:", "X-API-Key", "pm_", "AIza",
    ]

    static func trimmedASCII(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r"))
    }

    static func normalizedHarnessVersion(_ value: String) -> String? {
        normalized(value, pattern: #"\A[a-z0-9][a-z0-9-]{0,31}/[0-9A-Za-z.+-]{1,31}\z"#)
    }

    static func normalizedServedModel(_ value: String) -> String? {
        normalized(value, pattern: #"\A[A-Za-z0-9][A-Za-z0-9._:/@\[\]-]{0,95}\z"#)
    }

    private static func normalized(_ value: String, pattern: String) -> String? {
        let trimmed = trimmedASCII(value)
        guard trimmed.range(of: pattern, options: .regularExpression) != nil,
              !credentialMarkers.contains(where: { trimmed.contains($0) }) else { return nil }
        return trimmed
    }
}
