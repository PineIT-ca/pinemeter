//
//  ChatGPTCredits.swift
//  Pinemeter
//

import Foundation

/// The `credits` object of `wham/usage`. Decoding throws for a value that is
/// not an object or has none of the known keys; decode it through
/// `LenientChatGPTCredits` (or `try?`) so an odd shape never breaks the usage
/// decode around it.
struct ChatGPTCredits: Codable, Equatable, Sendable {
    let hasCredits: Bool
    let unlimited: Bool
    /// Remaining balance; the server has served it as a number and as a string.
    let balance: Double?

    enum CodingKeys: String, CodingKey {
        case hasCredits = "has_credits"
        case unlimited
        case balance
    }

    init(hasCredits: Bool, unlimited: Bool = false, balance: Double? = nil) {
        self.hasCredits = hasCredits
        self.unlimited = unlimited
        self.balance = balance
    }

    init(from decoder: Decoder) throws {
        // A non-object or key-less value is not credits: throw so the lenient
        // wrapper (or `try?`) turns it into nil.
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.allKeys.isEmpty == false else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "no credits keys"))
        }
        let unlimited = (try? container.decodeIfPresent(Bool.self, forKey: .unlimited)) ?? false
        var balance = (try? container.decodeIfPresent(Double.self, forKey: .balance)) ?? nil
        if balance == nil, let text = (try? container.decodeIfPresent(String.self, forKey: .balance)) ?? nil {
            balance = Double(text.trimmingCharacters(in: .whitespaces))
        }
        if let value = balance, !BrokerCreditSpendability.isValidAmount(value) { balance = nil }
        let hasCredits = (try? container.decodeIfPresent(Bool.self, forKey: .hasCredits)) ?? false
        self.init(hasCredits: hasCredits, unlimited: unlimited, balance: balance)
    }
}

/// Decodes `credits` without ever throwing; anything that is not a credits
/// object becomes nil.
struct LenientChatGPTCredits: Codable, Equatable, Sendable {
    let value: ChatGPTCredits?

    init(_ value: ChatGPTCredits?) { self.value = value }

    init(from decoder: Decoder) throws {
        value = try? ChatGPTCredits(from: decoder)
    }

    func encode(to encoder: Encoder) throws {
        try value?.encode(to: encoder)
    }
}

/// Credits as the broker sees them: the balance plus what successive
/// observations say about burn. Burn and exhaustion are nil when unknown.
struct BrokerCreditsStatus: Codable, Equatable, Sendable {
    let hasCredits: Bool
    let unlimited: Bool
    let balance: Double?
    let burnPerHour: Double?
    let exhaustsAt: Date?
    /// Highest balance seen since the last top-up; the reserve floor is a
    /// share of it. Nil when unknown, and then omitted from the encoding.
    var peakBalance: Double? = nil
}

/// Whether prepaid credits may fund a window that is at its cap. One pure
/// function, mirrored by `creditSpendability` in `routing/engine/credits.go`;
/// the two must agree on every state and every byte of the detail text.
enum BrokerCreditSpendability {
    enum State: Equatable, Sendable {
        /// No credits to speak of: the pool behaves as it always did.
        case none
        /// Credits above the reserve fund the capped window.
        case spendable
        /// Credits exist, but the balance is at or below the reserve.
        case atReserve
    }

    /// A larger balance or peak is treated as unknown everywhere: reason text
    /// formats amounts through `BrokerEngine.percent`, which traps in
    /// `Int(value)` outside the Int range.
    static let maxAmount: Double = 1e15

    static func isValidAmount(_ value: Double) -> Bool {
        value.isFinite && value >= 0 && value <= maxAmount
    }

    /// `reservePct` is the share of the peak balance to keep, clamped to
    /// 0...100; a non-finite value fails closed to 100.
    static func evaluate(_ credits: BrokerCreditsStatus?, reservePct: Double) -> (state: State, detail: String) {
        guard let credits else { return (.none, "") }
        if credits.unlimited { return (.spendable, "unlimited credits") }
        guard credits.hasCredits else { return (.none, "") }
        let reserve = reservePct.isFinite ? min(100, max(0, reservePct)) : 100
        let text = BrokerEngine.percent
        guard let balance = credits.balance, isValidAmount(balance) else {
            return (reserve == 0 ? .spendable : .atReserve, "balance unknown, reserve \(text(reserve))%")
        }
        guard let peak = credits.peakBalance, isValidAmount(peak) else {
            return (reserve == 0 && balance > 0 ? .spendable : .atReserve,
                    "balance \(text(balance)), peak unknown, reserve \(text(reserve))%")
        }
        // A stale peak never sits below the balance. Multiply first, then
        // divide, in the same order as the daemon.
        let floor = max(peak, balance) * reserve / 100
        return (balance > floor ? .spendable : .atReserve, "balance \(text(balance)), reserve \(text(floor))")
    }
}

/// The peak balance after one poll. Pure and clock-free; mirrored by
/// `NextCreditPeak` in `routing/engine/credits.go`.
enum ChatGPTCreditPeak {
    /// - Missing credits, or an unusable balance: the previous peak is kept.
    /// - Unlimited credits: no peak.
    /// - No previous peak: the balance.
    /// - A rise of at least 1% of the previous peak is a top-up: the balance.
    /// - Any smaller rise, or a fall: the larger of the previous peak and the balance.
    ///
    /// The 1% step keeps provider rounding or a refund of a few credits at the
    /// reserve from resetting the peak and reopening a refused lane.
    static func next(previousPeak: Double?, previousBalance: Double?, credits: ChatGPTCredits?) -> Double? {
        let previousPeak = previousPeak.flatMap { BrokerCreditSpendability.isValidAmount($0) ? $0 : nil }
        guard let credits else { return previousPeak }
        if credits.unlimited { return nil }
        guard let balance = credits.balance, BrokerCreditSpendability.isValidAmount(balance) else { return previousPeak }
        guard let previousPeak else { return balance }
        if let previousBalance, BrokerCreditSpendability.isValidAmount(previousBalance),
           balance - previousBalance >= previousPeak / 100 {
            return balance
        }
        return max(previousPeak, balance)
    }
}

/// Successive balance observations for one account. Pure and clock-free.
struct ChatGPTCreditTracker: Sendable {
    static let maxObservations = 48
    static let minSpanSeconds: TimeInterval = 600

    private(set) var observations: [(at: Date, balance: Double)] = []

    /// A rising balance is a top-up and starts a new series; an observation
    /// not newer than the last one is ignored.
    mutating func record(balance: Double, at: Date) {
        guard balance.isFinite, balance >= 0 else { return }
        if let last = observations.last {
            guard at > last.at else { return }
            if balance > last.balance { observations.removeAll() }
        }
        observations.append((at, balance))
        if observations.count > Self.maxObservations {
            observations.removeFirst(observations.count - Self.maxObservations)
        }
    }

    /// Never negative. Nil until two observations at least `minSpanSeconds`
    /// apart exist.
    var burnPerHour: Double? {
        guard let first = observations.first, let last = observations.last else { return nil }
        let span = last.at.timeIntervalSince(first.at)
        guard span >= Self.minSpanSeconds else { return nil }
        return max(0, first.balance - last.balance) / (span / 3600)
    }

    /// Folds one poll into the series. Unlimited credits drop the series; a
    /// missing balance adds nothing.
    mutating func observe(_ credits: ChatGPTCredits, at: Date) {
        if credits.unlimited {
            observations.removeAll()
        } else if let balance = credits.balance {
            record(balance: balance, at: at)
        }
    }

    /// `peakBalance` rides along for the reserve floor; unlimited credits have none.
    func status(for credits: ChatGPTCredits, peakBalance: Double? = nil) -> BrokerCreditsStatus {
        guard !credits.unlimited, credits.balance != nil else {
            return BrokerCreditsStatus(hasCredits: credits.hasCredits, unlimited: credits.unlimited,
                                       balance: credits.balance, burnPerHour: nil, exhaustsAt: nil,
                                       peakBalance: credits.unlimited ? nil : peakBalance)
        }
        let burn = burnPerHour
        var exhausts: Date?
        if let burn, burn > 0, let last = observations.last {
            exhausts = last.at.addingTimeInterval(last.balance / burn * 3600)
        }
        return BrokerCreditsStatus(hasCredits: credits.hasCredits, unlimited: false,
                                   balance: credits.balance, burnPerHour: burn, exhaustsAt: exhausts,
                                   peakBalance: peakBalance)
    }
}

/// The credit trackers of every connected account, keyed by account identity.
///
/// The key is the stable account id, never a label: a label can be reused by a
/// different account after the first is removed, and the new account must not
/// inherit the old account's observations (a burn that never happened).
struct ChatGPTCreditTrackerBook: Sendable {
    private var trackers: [String: ChatGPTCreditTracker] = [:]

    func tracker(for key: String) -> ChatGPTCreditTracker? { trackers[key] }

    /// Folds one poll into the account's series and returns the series.
    @discardableResult
    mutating func observe(key: String, credits: ChatGPTCredits, at: Date) -> ChatGPTCreditTracker {
        var tracker = trackers[key] ?? ChatGPTCreditTracker()
        tracker.observe(credits, at: at)
        trackers[key] = tracker
        return tracker
    }

    /// Drops the series of every account that is no longer connected. A
    /// connected account that reported no credits in this poll keeps its series.
    mutating func prune(keeping keys: Set<String>) {
        trackers = trackers.filter { keys.contains($0.key) }
    }
}
