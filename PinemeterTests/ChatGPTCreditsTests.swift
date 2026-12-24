import Foundation
import XCTest
@testable import Pinemeter

final class ChatGPTCreditsTests: XCTestCase {
    private let now = BrokerFixture.now

    private func decode(_ json: String) throws -> ChatGPTWHAMUsageResponse {
        try JSONDecoder().decode(ChatGPTWHAMUsageResponse.self, from: Data(json.utf8))
    }

    private func usageJSON(credits: String?) -> String {
        let tail = credits.map { ",\"credits\":\($0)" } ?? ""
        return "{\"rate_limit\":{\"primary_window\":{\"used_percent\":100,\"limit_window_seconds\":604800}}\(tail)}"
    }

    // MARK: decoding

    func test_decodesCreditsWithStringAndNumberBalance() throws {
        let text = try decode(usageJSON(credits: #"{"has_credits":true,"unlimited":false,"balance":"42.5"}"#))
        XCTAssertEqual(text.credits, ChatGPTCredits(hasCredits: true, unlimited: false, balance: 42.5))
        let number = try decode(usageJSON(credits: #"{"has_credits":true,"unlimited":false,"balance":7}"#))
        XCTAssertEqual(number.credits?.balance, 7)
    }

    func test_absentOrMalformedCredits_decodeWithoutBreakingUsage() throws {
        let absent = try decode(usageJSON(credits: nil))
        XCTAssertNil(absent.credits)
        XCTAssertNil(try absent.toDomain(lastUpdated: now).credits)
        let null = try decode(usageJSON(credits: "null"))
        XCTAssertNil(null.credits)
        let odd = try decode(usageJSON(credits: "\"nope\""))
        XCTAssertNil(odd.credits)
        let empty = try decode(usageJSON(credits: "{}"))
        XCTAssertNil(empty.credits)
        XCTAssertEqual(try odd.toDomain(lastUpdated: now).rows.count, 1)
    }

    func test_cacheRoundTrip_andOldCacheWithoutCredits() throws {
        let data = ChatGPTUsageData(rows: [.init(label: "Codex weekly", usedPercent: 10, resetAt: nil)],
                                    lastUpdated: now, credits: .init(hasCredits: true, balance: 3))
        let encoded = try JSONEncoder().encode(data)
        XCTAssertEqual(try JSONDecoder().decode(ChatGPTUsageData.self, from: encoded), data)
        let plain = ChatGPTUsageData(rows: data.rows, lastUpdated: now)
        let plainJSON = try String(decoding: JSONEncoder().encode(plain), as: UTF8.self)
        XCTAssertFalse(plainJSON.contains("credits"))
        XCTAssertNil(try JSONDecoder().decode(ChatGPTUsageData.self, from: Data(plainJSON.utf8)).credits)
    }

    // MARK: tracker

    private func tracker(_ points: [(TimeInterval, Double)]) -> ChatGPTCreditTracker {
        var tracker = ChatGPTCreditTracker()
        for (offset, balance) in points { tracker.record(balance: balance, at: now.addingTimeInterval(offset)) }
        return tracker
    }

    func test_burnAndProjection_fromSuccessiveObservations() throws {
        let t = tracker([(0, 100), (3600, 90), (7200, 80)])
        XCTAssertEqual(try XCTUnwrap(t.burnPerHour), 10, accuracy: 1e-9)
        let status = t.status(for: .init(hasCredits: true, balance: 80))
        XCTAssertEqual(status.exhaustsAt, now.addingTimeInterval(7200 + 8 * 3600))
    }

    func test_notEnoughObservations_isUnknown() {
        XCTAssertNil(tracker([]).burnPerHour)
        XCTAssertNil(tracker([(0, 100)]).burnPerHour)
        XCTAssertNil(tracker([(0, 100), (60, 99)]).burnPerHour)
        let status = tracker([(0, 100)]).status(for: .init(hasCredits: true, balance: 100))
        XCTAssertNil(status.burnPerHour)
        XCTAssertNil(status.exhaustsAt)
    }

    func test_topUpResetsSeries_burnNeverNegative() throws {
        let t = tracker([(0, 100), (3600, 90), (7200, 500)])
        XCTAssertNil(t.burnPerHour)
        let later = tracker([(0, 100), (3600, 90), (7200, 500), (10800, 490)])
        XCTAssertEqual(try XCTUnwrap(later.burnPerHour), 10, accuracy: 1e-9)
        for points in [[(0.0, 5.0), (3600.0, 5.0)], [(0.0, 5.0), (3600.0, 9.0)]] {
            XCTAssertGreaterThanOrEqual(tracker(points).burnPerHour ?? 0, 0)
        }
        let flat = tracker([(0, 5), (3600, 5)])
        XCTAssertEqual(flat.burnPerHour, 0)
        XCTAssertNil(flat.status(for: .init(hasCredits: true, balance: 5)).exhaustsAt)
    }

    func test_missingBalance_reportsNoBurnOrExhaustion_evenWithStaleSeries() {
        let t = tracker([(0, 100), (3600, 90)])
        let status = t.status(for: .init(hasCredits: true, balance: nil))
        XCTAssertNil(status.burnPerHour)
        XCTAssertNil(status.exhaustsAt)
        var folded = t
        folded.observe(.init(hasCredits: true, balance: nil), at: now.addingTimeInterval(7200))
        XCTAssertEqual(folded.observations.count, 2)
    }

    func test_unlimitedCredits_resetTheSeries() {
        var t = tracker([(0, 100), (3600, 90)])
        t.observe(.init(hasCredits: true, unlimited: true, balance: 90), at: now.addingTimeInterval(7200))
        XCTAssertTrue(t.observations.isEmpty)
        XCTAssertNil(t.burnPerHour)
        t.observe(.init(hasCredits: true, balance: 50), at: now.addingTimeInterval(10_800))
        XCTAssertNil(t.burnPerHour)
    }

    func test_unlimitedCredits_neverProjectExhaustion() {
        let t = tracker([(0, 100), (3600, 50)])
        let status = t.status(for: .init(hasCredits: true, unlimited: true, balance: 50))
        XCTAssertNil(status.exhaustsAt)
        XCTAssertNil(status.burnPerHour)
        XCTAssertTrue(status.unlimited)
    }

    // MARK: pricing

    private let weeklyReset = BrokerFixture.now.addingTimeInterval(48 * 3600)

    private func oracle(used: Double, credits: BrokerCreditsStatus?) -> OracleSnapshot {
        BrokerFixture.oracle(chatGPTRows: [.init(label: "Codex weekly", usedPercent: used, resetAt: weeklyReset,
            windowRole: .chatGPTWeekly, account: "Workspace A", credits: credits)], chatGPTConfigured: true)
    }

    private func pool(used: Double, credits: BrokerCreditsStatus?) throws -> BrokerPoolPrice {
        var policy = BrokerFixture.policy(roles: [:])
        policy.thresholds.preferExpiringQuota = true
        let rows = BrokerPoolPricing.poolPrices(policy: policy, oracle: oracle(used: used, credits: credits),
                                                demand: nil, now: now)
        return try XCTUnwrap(rows.first)
    }

    /// 40 left of a peak of 40: above the default 10% reserve, so spendable.
    private let funded = BrokerCreditsStatus(hasCredits: true, unlimited: false, balance: 40,
                                             burnPerHour: 2, exhaustsAt: BrokerFixture.now.addingTimeInterval(72_000),
                                             peakBalance: 40)

    func test_exhaustedWindowWithCredits_isCreditFundedAndExposesCredits() throws {
        let row = try pool(used: 100, credits: funded)
        XCTAssertEqual(row.forecast.state, "credit_funded")
        XCTAssertEqual(row.price, 0)
        XCTAssertEqual(row.priceLevel, 0)
        XCTAssertEqual(row.credits, funded)
        let json = try String(decoding: JSONEncoder().encode(row), as: UTF8.self)
        XCTAssertTrue(json.contains("\"burnPerHour\":2"))
    }

    func test_exhaustedWindowWithoutCredits_orWithEmptyCredits_isNotCreditFunded() throws {
        XCTAssertNotEqual(try pool(used: 100, credits: nil).forecast.state, "credit_funded")
        XCTAssertNotEqual(try pool(used: 100, credits: nil).forecast.state, "credit_reserve")
        let empty = BrokerCreditsStatus(hasCredits: false, unlimited: false, balance: 0, burnPerHour: nil, exhaustsAt: nil)
        XCTAssertNotEqual(try pool(used: 100, credits: empty).forecast.state, "credit_funded")
        XCTAssertNotEqual(try pool(used: 100, credits: empty).forecast.state, "credit_reserve")
    }

    func test_planFundedPool_isNeverDemotedByCredits() throws {
        let withCredits = try pool(used: 60, credits: funded)
        let without = try pool(used: 60, credits: nil)
        XCTAssertNotEqual(withCredits.forecast.state, "credit_funded")
        XCTAssertEqual(withCredits.price, without.price)
        XCTAssertEqual(withCredits.priceLevel, without.priceLevel)
        XCTAssertEqual(withCredits.forecast, without.forecast)
    }

    func test_absentCredits_encodeExactlyAsBefore() throws {
        let json = try String(decoding: JSONEncoder().encode(pool(used: 30, credits: nil)), as: UTF8.self)
        XCTAssertFalse(json.contains("credits"))
    }

    // MARK: tracker book (#325)

    private func credits(_ balance: Double) -> ChatGPTCredits { .init(hasCredits: true, balance: balance) }

    func test_book_removedAccountDoesNotLendItsBurnToANewAccount() throws {
        var book = ChatGPTCreditTrackerBook()
        _ = book.observe(key: "acct-old", credits: credits(100), at: now)
        let old = book.observe(key: "acct-old", credits: credits(60), at: now.addingTimeInterval(3600))
        XCTAssertEqual(try XCTUnwrap(old.burnPerHour), 40, accuracy: 1e-9)

        // The account is removed; a different account later takes its label.
        book.prune(keeping: [])
        XCTAssertNil(book.tracker(for: "acct-old"))

        let fresh = book.observe(key: "acct-new", credits: credits(20), at: now.addingTimeInterval(7200))
        XCTAssertEqual(fresh.observations.count, 1)
        XCTAssertNil(fresh.burnPerHour)
        let status = fresh.status(for: credits(20))
        XCTAssertNil(status.burnPerHour)
        XCTAssertNil(status.exhaustsAt)
    }

    func test_book_twoLiveAccountsNeverShareASeries() throws {
        var book = ChatGPTCreditTrackerBook()
        _ = book.observe(key: "acct-a", credits: credits(100), at: now)
        let second = book.observe(key: "acct-b", credits: credits(10), at: now.addingTimeInterval(3600))
        XCTAssertEqual(second.observations.count, 1)
        XCTAssertNil(second.burnPerHour)
        XCTAssertEqual(book.tracker(for: "acct-a")?.observations.count, 1)
    }

    func test_book_unchangedAccountKeepsItsSeriesAcrossPolls() throws {
        var book = ChatGPTCreditTrackerBook()
        var last = book.observe(key: "acct-a", credits: credits(100), at: now)
        for (offset, balance) in [(3600.0, 90.0), (7200.0, 80.0)] {
            book.prune(keeping: ["acct-a"])
            last = book.observe(key: "acct-a", credits: credits(balance), at: now.addingTimeInterval(offset))
        }
        XCTAssertEqual(last.observations.count, 3)
        XCTAssertEqual(try XCTUnwrap(last.burnPerHour), 10, accuracy: 1e-9)
    }

    func test_book_pruneDropsOnlyAccountsThatAreGone() throws {
        var book = ChatGPTCreditTrackerBook()
        _ = book.observe(key: "acct-a", credits: credits(100), at: now)
        _ = book.observe(key: "acct-b", credits: credits(50), at: now)
        // An account connected but absent from this poll keeps its series.
        book.prune(keeping: ["acct-a", "acct-b", "acct-c"])
        XCTAssertEqual(book.tracker(for: "acct-a")?.observations.count, 1)
        XCTAssertEqual(book.tracker(for: "acct-b")?.observations.count, 1)
        book.prune(keeping: ["acct-a"])
        XCTAssertNotNil(book.tracker(for: "acct-a"))
        XCTAssertNil(book.tracker(for: "acct-b"))
    }

    func test_book_returnedTrackerMatchesTheStoredOne() throws {
        var book = ChatGPTCreditTrackerBook()
        _ = book.observe(key: "acct-a", credits: credits(100), at: now)
        let returned = book.observe(key: "acct-a", credits: credits(90), at: now.addingTimeInterval(3600))
        XCTAssertEqual(returned.observations.map(\.balance), book.tracker(for: "acct-a")?.observations.map(\.balance))
    }
}
