//
//  BrokerDegradedAlertAction.swift
//  Pinemeter
//

import Foundation

/// The one action the degraded-pick alert offers beside `Dismiss`.
///
/// Split out of `AppDelegate` so the choice is testable: an `NSAlert` is only
/// observable through `runModal`, which a unit test cannot drive.
///
/// Why the choice exists at all: `BrokerService.pick` already runs the
/// refresh-and-re-pick retry for every retryable degraded decision *before* it
/// posts `.brokerDegradedPick`, and `refreshIfAllowed` then rate-limits a
/// second attempt for `minimumRefreshInterval`. So by the time this alert is on
/// screen, a re-poll has already been tried and has already failed to produce a
/// trustworthy route. Clearing an active automatic CLI cooldown can change
/// the next pick. Local holds require an explicit release for the exact key.
enum BrokerDegradedAlertAction: Equatable {
    /// At least one automatic CLI cooldown can be suppressed.
    case clearCooldowns
    /// Nothing the alert can do reaches the cause. Send the user to the pane
    /// that holds the real remedy (bind an account, fix an instance, renew a
    /// credential).
    case openBrokerSettings
    /// A provider this machine has is no longer answering. Opening a settings
    /// pane makes the operator go find the fix themselves; reconnecting the
    /// account IS the fix, so the alert performs it directly (D-02).
    case reconnect(CredentialProvider)

    /// A provider fault outranks the cooldown question. Clearing cooldowns
    /// cannot make a dead poll answer, so offering it while an account is
    /// disconnected sends the operator to the wrong pane for the wrong reason.
    static func forDecision(fault: BrokerProviderFault?, hasResettableCooldowns: Bool) -> Self {
        if let fault { return .reconnect(fault.credentialProvider) }
        return hasResettableCooldowns ? .clearCooldowns : .openBrokerSettings
    }

    var buttonTitle: String {
        switch self {
        case .clearCooldowns: "Clear Automatic Cooldowns"
        case .openBrokerSettings: "Open Broker Window"
        case .reconnect(let provider): "Reconnect \(provider.displayName)"
        }
    }
}
