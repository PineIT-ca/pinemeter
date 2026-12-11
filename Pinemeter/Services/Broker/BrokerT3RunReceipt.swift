import Foundation

/// Selection evidence from the original accepted T3 attempt. The authenticated
/// T3 caller observes it. This record is neither authentication nor provider attestation.
struct BrokerT3RunReceipt: Codable, Equatable, Sendable {
    let attemptID: String
    let candidate: String
    let messageID: String
    let runID: String
    let target: BrokerT3Target
    let threadScope: BrokerThreadScope

    private enum CodingKeys: String, CodingKey {
        case attemptID = "attempt_id", candidate, messageID = "message_id"
        case runID = "run_id", target, threadScope = "thread_scope"
    }

    var isValid: Bool {
        threadScope.isValid && target.isValid && BrokerPickConstraints.isConcreteCandidate(candidate)
            && [runID, messageID, attemptID].allSatisfy(BrokerThreadScope.isValidIdentifier)
    }

    struct RunKey: Hashable {
        let environmentID: String
        let runID: String
    }

    var runKey: RunKey { RunKey(environmentID: threadScope.environmentID, runID: runID) }

    func selection(in record: BrokerAuditRecord) -> Int? {
        var indices = candidate.utf8.elementsEqual(record.candidate.utf8) ? [0] : []
        for (index, backup) in record.backups.enumerated() where candidate.utf8.elementsEqual(backup.candidate.utf8) {
            indices.append(index + 1)
        }
        return indices.count == 1 ? indices.first : nil
    }

    func matches(_ record: BrokerAuditRecord) -> Bool {
        guard isValid, let index = selection(in: record) else { return false }
        let invocation = index == 0 ? record.invocation : record.backups[index - 1].invocation
        switch invocation {
        case .t3Dispatch:
            return record.threadScope == nil && target.matchesSelection(invocation)
        case .t3ExistingThread:
            return record.threadScope == threadScope && target.matchesSelection(invocation)
        default:
            return false
        }
    }
}

struct BrokerT3ReceiptReadback: Encodable {
    let decisionID: String
    let receipt: BrokerT3RunReceipt

    private enum CodingKeys: String, CodingKey { case decisionID = "decision_id" }

    func encode(to encoder: any Encoder) throws {
        try receipt.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(decisionID, forKey: .decisionID)
    }
}
