import Foundation

/// The bounded vocabulary the outcome rollup uses to count refused `report`
/// calls (#428). A reason names the kind of fault, never the field value, so a
/// count cannot carry caller text. `pinemeterd` spells the same eight strings in
/// `store.ReportRejectReason`; the shared table
/// `pinemeterd/internal/testfixtures/data/report-rejection-reasons.json` pins
/// which reason each malformed report earns in both engines.
enum BrokerReportRejectReason: String, CaseIterable, Codable, Sendable {
    case unknownField = "unknown_field"
    case badDecisionID = "bad_decision_id"
    case badStatus = "bad_status"
    case badFieldType = "bad_field_type"
    case badValue = "bad_value"
    case inconsistentFields = "inconsistent_fields"
    case decisionState = "decision_state"
    case other = "other"
}

/// Thrown while a `report` call is being read, before it reaches the store.
struct BrokerReportRejection: Error, Equatable, Sendable {
    let reason: BrokerReportRejectReason
    init(_ reason: BrokerReportRejectReason) { self.reason = reason }
}
