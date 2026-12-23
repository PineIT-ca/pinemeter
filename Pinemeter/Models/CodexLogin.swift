//
//  CodexLogin.swift
//  Pinemeter
//
//  Whether the provider still accepts this host's Codex login. T3 can record
//  `authenticated` for hours after the provider revokes a login, so the only
//  evidence used is a request made with the Codex CLI's own token. No token,
//  account id or email leaves this file's types (pinemeter-private#493).
//

import Foundation

/// What the last Codex CLI-token poll said about this host's Codex login. No
/// reading is "unknown". Mirrors `engine.CodexLogin` in Go.
struct CodexLoginReading: Sendable, Equatable {
    enum State: String, Sendable, Equatable {
        case ok, refused
    }

    /// The bound a T3 provider snapshot has: a reading that nothing confirmed
    /// for a day is dropped.
    static let maxAge = T3Provider.maxAge
    static let futureSkew = T3Provider.futureSkew
    /// The T3 instance that runs on the default Codex login, and its driver.
    static let t3Instance = "codex"
    static let t3Driver = "codex"
    /// The whole reason a refused lane carries. Fixed wording: nothing from the
    /// provider or the login reaches an agent through it.
    static let refusalReason = "codex sign-in needed: the provider rejected this host's Codex login. "
        + "A person has to sign in to Codex again; agents must not run a login or logout"

    let state: State
    let checkedAt: Date
    /// The Codex home the polled token was read from, nil when unknown. It is
    /// only compared with the home T3 records for its instance, never output.
    var home: String? = nil

    func isCurrent(now: Date) -> Bool {
        let age = now.timeIntervalSince(checkedAt)
        return age <= Self.maxAge && age >= -Self.futureSkew
    }
}

/// What one CLI-token poll established about the login itself. Every other
/// outcome (403, 429, a timeout, an account mismatch, a missing or expired
/// login) establishes nothing and has no verdict.
enum CodexLoginVerdict: Sendable, Equatable {
    case accepted(tokenDigest: Data, home: String?)
    /// A `401`, confirmed by a second `401` after re-reading the login.
    case refused(tokenDigest: Data, home: String?)
}

/// The login state carried between poll cycles. Held in memory only, so a
/// restart checks again.
struct CodexLoginTracker: Sendable {
    private(set) var reading: CodexLoginReading?
    private var refusedDigest: Data?

    mutating func record(_ verdict: CodexLoginVerdict, at now: Date) {
        switch verdict {
        case .accepted(_, let home):
            reading = CodexLoginReading(state: .ok, checkedAt: now, home: home)
            refusedDigest = nil
        case .refused(let digest, let home):
            reading = CodexLoginReading(state: .refused, checkedAt: now, home: home)
            refusedDigest = digest
        }
    }

    /// Drops a refusal once the login file holds a different unexpired token:
    /// only a successful sign-in or token refresh writes one. A missing or
    /// expired login changes nothing. Returns whether a refusal was dropped.
    @discardableResult
    mutating func observe(_ login: CodexCLILogin?, now: Date) -> Bool {
        guard let refusedDigest, let login, !login.isExpired(now: now),
              login.accessToken.digest != refusedDigest else { return false }
        reading = nil
        self.refusedDigest = nil
        return true
    }
}

/// The login state `status` reports, and which reading it rests on. Mirrors
/// `engine.LoginStatus` in Go.
struct BrokerLoginStatus: Sendable, Equatable, Encodable {
    enum State: String, Sendable, Equatable, Encodable {
        case ok, refused, unknown
    }

    enum Source: String, Sendable, Equatable, Encodable {
        case cliTokenPoll = "cli_token_poll"
        case t3Cache = "t3_cache"
    }

    let state: State
    var source: Source? = nil
    var checkedAt: Date? = nil
    var ageSeconds: Double? = nil

    static let unknown = BrokerLoginStatus(state: .unknown)

    private init(state: State) {
        self.state = state
    }

    init(state: State, source: Source, checkedAt: Date, now: Date) {
        self.state = state
        self.source = source
        self.checkedAt = checkedAt
        self.ageSeconds = max(0, now.timeIntervalSince(checkedAt)).rounded(.down)
    }
}
