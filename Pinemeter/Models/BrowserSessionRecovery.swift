//
//  BrowserSessionRecovery.swift
//  Pinemeter
//
//  Incident 2026-10-01: every ChatGPT browser session expired and the
//  operator saw only "degraded", with no screen saying the real fix was
//  "sign in at chatgpt.com, then Scan for accounts". This file is the
//  operator-facing half of that fix: per-provider sign-in metadata, the
//  truthful login prompt copy (D-03), and the bounded recovery watch policy
//  that keeps retrying after the prompt without ever nagging again (D-04).
//

import Foundation

/// Per-provider browser sign-in metadata. `nil` for Gemini, which has no
/// browser session to restore.
extension CredentialProvider {
    /// The site the operator signs back into.
    var browserSignInHost: String? {
        switch self {
        case .chatGPT: "chatgpt.com"
        case .claude: "claude.ai"
        case .gemini: nil
        }
    }

    /// Where "Open <site>" points.
    var browserSignInURL: URL? {
        switch self {
        case .chatGPT: URL(string: "https://chatgpt.com/auth/login")
        case .claude: URL(string: "https://claude.ai/login")
        case .gemini: nil
        }
    }

    /// Which routes lose their headroom signal while this provider is
    /// disconnected, named so the operator understands the blast radius
    /// instead of just the symptom.
    var browserRouteDependency: String? {
        switch self {
        case .chatGPT: "Codex routes use your ChatGPT account."
        case .claude: "Claude routes use your Claude account."
        case .gemini: nil
        }
    }
}

/// How often, and how many times, the post-prompt recovery watch rechecks
/// browsers after a login prompt (D-04).
///
/// `standard` is the shipped policy, and it is the one number both the login
/// prompt's recheck-window sentence and ``AppModel/startBrowserRecoveryWatch(for:)``
/// read, so the two can never drift out of sync with each other.
struct BrowserRecoveryWatchPolicy: Equatable, Sendable {
    let interval: Duration
    let maxAttempts: Int

    static let standard = BrowserRecoveryWatchPolicy(interval: .seconds(30), maxAttempts: 20)
}

/// One Claude or ChatGPT account that Pinemeter polls. Its Keychain slot names
/// it, because an account id can change when a poll reports the real one.
struct PolledAccount: Hashable {
    let provider: CredentialProvider
    let keychainAccount: String

    static func primary(_ provider: CredentialProvider) -> PolledAccount {
        let slot = provider == .claude ? ClaudeAccount.primaryKeychainAccount : ChatGPTAccount.primaryKeychainAccount
        return PolledAccount(provider: provider, keychainAccount: slot)
    }
}

/// The result of a poll that ran to its end. A later poll has a higher number.
struct FinishedPoll: Equatable {
    let worked: Bool
    let number: Int
}

/// One failure of a provider, from the moment Pinemeter waits for a recovery
/// until a finished poll shows it.
struct SignInEpisode {
    /// Only a poll with a higher number can end the episode.
    let openedAfterPoll: Int
    /// What was seen failing: accounts by a finished poll, or the credential
    /// without one. The "reconnected" notice needs one of them to work again.
    var failing: Set<PolledAccount>
    var credentialFailed: Bool
    /// A missing session was not counted, because a Codex login might cover it.
    var isSessionUncounted = false
    /// Whether the sign-in message was shown, or Reconnect owes it, for a missing
    /// or refused credential. It opens by itself once per episode.
    var isPrompted = false
    /// Whether the 10-minute recheck covers the provider.
    var isRechecked = false
    /// Reconnect held the message back; a failed poll shows it.
    var isMessageOwed = false
}

/// One button on the login prompt: a label and where it opens.
struct BrowserSignInButton: Equatable, Sendable {
    let title: String
    let url: URL
}

/// The sign-in message for one provider (D-03): what failed and when, which
/// routes depend on the account, and the recheck (``BrowserRecoveryWatchPolicy``)
/// that opening the site starts.
///
/// The message stays open until the user closes it or a finished poll shows
/// that the provider works. A later sign-in elsewhere can precede that poll, so
/// the message reports the failure as a past event and never says that the
/// provider is signed out now.
struct BrowserLoginPromptCopy: Equatable {
    let title: String
    let message: String
    let signInButton: BrowserSignInButton
    let dismissButtonTitle = "Later"

    /// `refusedAt` is `nil` when the provider refused nothing: there was no
    /// saved sign-in, or its usage could not be read. `nil` for a provider
    /// without a browser sign-in (Gemini).
    init?(
        provider: CredentialProvider,
        refusedAt: Date?,
        now: Date = Date(),
        policy: BrowserRecoveryWatchPolicy = .standard
    ) {
        guard let host = provider.browserSignInHost, let url = provider.browserSignInURL else { return nil }
        let name = provider.displayName
        let time = (refusedAt ?? now).formatted(date: .abbreviated, time: .shortened)
        let seconds = Int(policy.interval.components.seconds)
        let minutes = seconds * policy.maxAttempts / 60

        title = "\(name) Sign-In Failed"
        message = [
            refusedAt == nil
                ? "Pinemeter could not restore your \(name) browser session (\(time))."
                : "\(name) refused your saved sign-in (\(time)), and Pinemeter could not restore it from your browsers.",
            provider.browserRouteDependency,
            "If \(name) still needs a sign-in, open \(host) here and sign in with Chrome, Safari, or Firefox.",
            "Pinemeter then rechecks your browsers every \(seconds) seconds for \(minutes) minutes "
                + "and reconnects automatically.",
        ].compactMap { $0 }.joined(separator: " ")
        signInButton = BrowserSignInButton(title: "Open \(host)", url: url)
    }
}

/// The "<Provider> reconnected" notification posted when the recovery watch
/// (or an explicit Reconnect action) restores a provider without needing a
/// second login prompt (D-04).
struct BrowserReconnectedNotice: Equatable, Sendable {
    let title: String
    let body: String

    init(provider: CredentialProvider) {
        switch provider {
        case .chatGPT:
            title = "ChatGPT reconnected"
            body = "Codex routes use fresh ChatGPT quota again."
        case .claude:
            title = "Claude reconnected"
            body = "Claude routes use fresh Claude quota again."
        case .gemini:
            title = "Gemini reconnected"
            body = "Gemini quota is fresh again."
        }
    }
}
