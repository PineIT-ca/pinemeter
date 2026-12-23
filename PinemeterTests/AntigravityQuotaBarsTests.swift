import Foundation
import Observation
import XCTest
@testable import Pinemeter

/// The Google AI Pro quota as ordinary meter bars: the remaining-to-used
/// conversion, grouping and order, the mini bars, and the stale, missing and
/// failed cases.
@MainActor
final class AntigravityQuotaBarsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Conversion (remaining fraction to used percent)

    func test_usedPercentage_convertsRemainingFractionOnce() {
        XCTAssertEqual(AntigravityQuotaSnapshot.usedPercentage(remainingFraction: 1), 0, accuracy: 0.0001)
        XCTAssertEqual(AntigravityQuotaSnapshot.usedPercentage(remainingFraction: 0.625), 37.5, accuracy: 0.0001)
        XCTAssertEqual(AntigravityQuotaSnapshot.usedPercentage(remainingFraction: 0), 100, accuracy: 0.0001)
    }

    func test_usedPercentage_clampsOutOfRangeFractions() {
        XCTAssertEqual(AntigravityQuotaSnapshot.usedPercentage(remainingFraction: 1.2), 0, accuracy: 0.0001)
        XCTAssertEqual(AntigravityQuotaSnapshot.usedPercentage(remainingFraction: -0.2), 100, accuracy: 0.0001)
    }

    // MARK: - Bars from a snapshot

    func test_bars_areOneColumnPerWindowGroupedByGroupInSnapshotOrder() {
        let bars = snapshot().quotaBars(now: now, colorScheme: .spectrum, resetAnnouncement: { "reset \($0.timeIntervalSince1970)" })

        XCTAssertEqual(bars.map(\.label), [
            "Google AI Pro Gemini 5h", "Google AI Pro Gemini weekly",
            "Google AI Pro Claude/GPT 5h", "Google AI Pro Claude/GPT weekly",
        ])
        XCTAssertEqual(bars.map(\.heading), ["5h", "Weekly", "5h", "Weekly"])
        XCTAssertEqual(bars.map(\.owner), [
            "Google Gemini", "Google Gemini", "Google Claude/GPT", "Google Claude/GPT",
        ])
        XCTAssertEqual(bars.map(\.kind), [.fiveHour, .weekly, .fiveHour, .weekly])
        XCTAssertEqual(MenuBarQuotaBar.groupedByOwner(bars).map(\.count), [2, 2], "two meter groups of two")
        XCTAssertTrue(bars.allSatisfy { $0.detailIsReset && $0.detail != nil && $0.renameTarget == nil })
        XCTAssertTrue(bars.allSatisfy { $0.lastUpdated == now })
    }

    func test_bars_showUsedNotRemaining() {
        let bars = snapshot().quotaBars(now: now, colorScheme: .spectrum, resetAnnouncement: { _ in nil })

        // Gemini 5h: 0.625 remaining. Gemini weekly: 1.0 remaining.
        // Claude and GPT 5h: 0 remaining. Weekly: 0.05 remaining.
        XCTAssertEqual(bars.map(\.percentage), [37.5, 0, 100, 95])
        XCTAssertEqual(bars.map(\.status), [.safe, .safe, .critical, .critical])
    }

    func test_barTurnsRedNearTheLimitNotWhenNearlyUnused() {
        let bars = snapshot().quotaBars(now: now, colorScheme: .spectrum, resetAnnouncement: { _ in nil })

        XCTAssertEqual(bars.map(\.isNearLimit), [false, false, true, true])
        XCTAssertEqual(bars[0].meterColor, MenuBarColorScheme.spectrum.color(for: .fiveHour))
        XCTAssertEqual(bars[2].meterColor, .red)
    }

    func test_aMissingWindowOrAnAlreadyResetWindowHasNoBar_neverZeroUsed() {
        let past = now.addingTimeInterval(-60)
        let snapshot = AntigravityQuotaSnapshot(groups: [
            .init(name: "Gemini Models", windows: [
                .weekly: .init(remainingFraction: 0.4, resetAt: now.addingTimeInterval(86_400)),
            ]),
            .init(name: "Claude and GPT models", windows: [
                .fiveHour: .init(remainingFraction: 0.9, resetAt: past),
                .weekly: .init(remainingFraction: 0.5, resetAt: now.addingTimeInterval(86_400)),
            ]),
        ], sampledAt: now)

        let bars = snapshot.quotaBars(now: now, colorScheme: .spectrum, resetAnnouncement: { _ in nil })

        XCTAssertEqual(bars.map(\.label), ["Google AI Pro Gemini weekly", "Google AI Pro Claude/GPT weekly"])
        XCTAssertEqual(bars.map(\.percentage), [60, 50])
    }

    func test_onlyTheTwoVerifiedGroupNamesAreMappedAndNamedAsGoogle() {
        let reset = now.addingTimeInterval(3_600)
        let snapshot = AntigravityQuotaSnapshot(groups: [
            .init(name: "gemini MODELS", windows: [.weekly: .init(remainingFraction: 0.5, resetAt: reset)]),
            .init(name: "Private account information", windows: [.weekly: .init(remainingFraction: 0.5, resetAt: reset)]),
            .init(name: "Claude and GPT models", windows: [.weekly: .init(remainingFraction: 0.5, resetAt: reset)]),
        ], sampledAt: now)

        let bars = snapshot.quotaBars(now: now, colorScheme: .spectrum, resetAnnouncement: { _ in nil })

        XCTAssertEqual(bars.map(\.owner), ["Google Gemini", "Google Claude/GPT"], "an unverified label is never shown")
        XCTAssertTrue(bars.allSatisfy { $0.owner.hasPrefix("Google") && $0.label.hasPrefix("Google AI Pro ") })
    }

    func test_ownerNamesAreShortEnoughForTheirColumns() {
        let bars = snapshot().quotaBars(now: now, colorScheme: .spectrum, resetAnnouncement: { _ in nil })
        // A two-bar group is 2 x 72 pt + gap wide; the owner label is caption2 text on up to two lines.
        XCTAssertTrue(bars.allSatisfy { $0.owner.count <= 20 })
    }

    // MARK: - Mini bars: width cap

    func test_theIconKeepsUpToSixteenBarsInOrder_soGoogleIsNotDroppedAtThirteen() {
        let bars = (0..<16).map { index in
            MenuBarQuotaBar(label: "Bar \(index)", percentage: Double(index), status: .safe, heading: index.isMultiple(of: 2) ? "5h" : "Weekly")
        }
        XCTAssertEqual(DualBarIcon.visibleBars(from: Array(bars.prefix(12))), Array(bars.prefix(12)), "up to 12 nothing changes")
        XCTAssertEqual(DualBarIcon.visibleBars(from: Array(bars.prefix(13))), Array(bars.prefix(13)))
        XCTAssertEqual(DualBarIcon.visibleBars(from: bars), bars, "all 16 reach the icon, in order")
        XCTAssertEqual(DualBarIcon.visibleBars(from: bars + [bars[0]]), bars, "the cap still guards runaway width")
    }

    func test_aSnapshotWithNoUsableWindowsMakesNoBars() {
        let snapshot = AntigravityQuotaSnapshot(groups: [.init(name: "Gemini Models", windows: [:])], sampledAt: now)
        XCTAssertTrue(snapshot.quotaBars(now: now, colorScheme: .spectrum, resetAnnouncement: { _ in nil }).isEmpty)
    }

    // MARK: - In the app model: popover chart and mini bars

    func test_googleBarsFollowTheOtherProvidersInChartOrderAndReachTheMiniBars() async {
        let model = makeModel(reader: FixedQuotaReader(result: .success(snapshot())))
        model.isSetupComplete = true
        model.usageData = UsageData(
            sessionUsage: UsageLimit(utilization: 10, resetAt: now.addingTimeInterval(3_600)),
            weeklyUsage: UsageLimit(utilization: 20, resetAt: now.addingTimeInterval(86_400)),
            sonnetUsage: nil,
            lastUpdated: now
        )
        await model.refreshAntigravityQuota()

        let bars = model.usageQuotaBars
        XCTAssertEqual(bars.prefix(2).map(\.owner), ["Claude", "Claude"], "other providers keep their place")
        XCTAssertEqual(bars.suffix(4).map(\.label), [
            "Google AI Pro Gemini 5h", "Google AI Pro Gemini weekly",
            "Google AI Pro Claude/GPT 5h", "Google AI Pro Claude/GPT weekly",
        ])
        XCTAssertEqual(model.menuBarIconQuotaBars, bars, "the mini bars mirror every popover quota bar")
    }

    func test_aGoogleOnlyUserGetsPopoverContentAndMiniBars() async {
        let model = makeModel(reader: FixedQuotaReader(result: .success(snapshot())))
        XCTAssertFalse(model.hasUsagePopoverContent)
        XCTAssertTrue(model.menuBarIconQuotaBars.isEmpty)

        await model.refreshAntigravityQuota()

        XCTAssertTrue(model.hasUsagePopoverContent)
        XCTAssertEqual(model.menuBarIconQuotaBars.count, 4)
    }

    func test_withoutTheCLINothingChanges() async {
        let model = makeModel(reader: FixedQuotaReader(result: .failure(AntigravityQuotaError.executableMissing)))
        let before = model.usageQuotaBars
        let contentBefore = model.hasUsagePopoverContent

        await model.refreshAntigravityQuota()

        XCTAssertEqual(model.usageQuotaBars, before)
        XCTAssertEqual(model.menuBarIconQuotaBars, before)
        XCTAssertEqual(model.hasUsagePopoverContent, contentBefore)
        XCTAssertFalse(model.showsAntigravityQuota)
    }

    func test_aFailedReadHasNoBarsAndKeepsTheErrorText() async {
        let model = makeModel(reader: FixedQuotaReader(result: .failure(AntigravityQuotaError.unavailable)))

        await model.refreshAntigravityQuota()

        XCTAssertTrue(model.usageQuotaBars.isEmpty, "a failed reading is never drawn as 0% used")
        XCTAssertTrue(model.showsAntigravityQuota)
        XCTAssertNotNil(model.antigravityQuotaError)
        XCTAssertTrue(model.hasUsagePopoverContent, "the error row needs the content area")
    }

    func test_aStaleReadingKeepsItsBarsAndIsMarkedByItsSampleTime() async {
        let model = makeModel(reader: FixedQuotaReader(result: .success(snapshot())))
        await model.refreshAntigravityQuota()

        let bars = model.usageQuotaBars
        XCTAssertEqual(bars.count, 4)
        let later = now.addingTimeInterval(Constants.Refresh.stalenessThreshold + 1)
        XCTAssertTrue(UsageFreshness.isStale(lastUpdated: bars[0].lastUpdated, now: later),
                      "the chart shows the same Saved data label it uses for other providers")
        XCTAssertFalse(UsageFreshness.isStale(lastUpdated: bars[0].lastUpdated, now: now))
    }

    // MARK: - A Google-only popover is never blank

    func test_noteIsAbsentWhenThereAreBars_anErrorRow_orNoCLI() async {
        let withBars = makeModel(reader: FixedQuotaReader(result: .success(snapshot())))
        await withBars.refreshAntigravityQuota()
        XCTAssertNil(withBars.antigravityQuotaStatusNote)

        let failed = makeModel(reader: FixedQuotaReader(result: .failure(AntigravityQuotaError.unavailable)))
        await failed.refreshAntigravityQuota()
        XCTAssertNil(failed.antigravityQuotaStatusNote, "the error row already explains it")

        let missing = makeModel(reader: FixedQuotaReader(result: .failure(AntigravityQuotaError.executableMissing)))
        await missing.refreshAntigravityQuota()
        XCTAssertNil(missing.antigravityQuotaStatusNote, "no CLI stays silent")

        let unread = makeModel(reader: FixedQuotaReader(result: .success(snapshot())))
        XCTAssertNil(unread.antigravityQuotaStatusNote, "nothing is shown before the first read ends")
    }

    func test_aReadingWithNoUsableWindowsGetsANoteInsteadOfABlankPopover() async {
        let empty = AntigravityQuotaSnapshot(groups: [.init(name: "Gemini Models", windows: [:])], sampledAt: now)
        let model = makeModel(reader: FixedQuotaReader(result: .success(empty)))

        await model.refreshAntigravityQuota()

        XCTAssertTrue(model.usageQuotaBars.isEmpty)
        XCTAssertTrue(model.hasUsagePopoverContent)
        XCTAssertNil(model.antigravityQuotaError)
        XCTAssertEqual(model.antigravityQuotaStatusNote, "Google AI Pro: no quota windows to show right now.")
    }

    func test_aRetryAfterAFailureShowsACheckingNoteWhileTheReadRuns() async throws {
        let reader = FailThenHangReader()
        let model = makeModel(reader: reader)
        await model.refreshAntigravityQuota()
        XCTAssertNotNil(model.antigravityQuotaError)

        let retry = Task { await model.refreshAntigravityQuota() }
        var spins = 0
        while !model.isRefreshingAntigravityQuota, spins < 10_000 {
            spins += 1
            await Task.yield()
        }
        XCTAssertTrue(model.isRefreshingAntigravityQuota, "the retry should be running")

        XCTAssertNil(model.antigravityQuotaError, "the error clears while the retry runs")
        XCTAssertTrue(model.usageQuotaBars.isEmpty)
        XCTAssertTrue(model.hasUsagePopoverContent)
        XCTAssertEqual(model.antigravityQuotaStatusNote, "Google AI Pro: checking quota…")

        retry.cancel()
        await retry.value
    }

    // MARK: - A failed read keeps the last good reading

    func test_aFailedReadAfterAGoodOneKeepsTheBarsWithTheirOldSampleTimeAndShowsTheError() async {
        let model = makeModel(reader: SequencedQuotaReader([
            .success(snapshot()), .failure(AntigravityQuotaError.unavailable),
        ]))
        await model.refreshAntigravityQuota()
        let good = model.usageQuotaBars

        await model.refreshAntigravityQuota()

        XCTAssertEqual(model.usageQuotaBars, good, "the last good bars stay, with their original sample time")
        XCTAssertTrue(model.usageQuotaBars.allSatisfy { $0.lastUpdated == now })
        XCTAssertEqual(model.menuBarIconQuotaBars, good)
        XCTAssertNotNil(model.antigravityQuotaError)
        XCTAssertTrue(model.showsAntigravityQuota)
        XCTAssertTrue(model.hasUsagePopoverContent)
        XCTAssertNil(model.antigravityQuotaStatusNote, "the error row already explains it")
    }

    func test_aKeptReadingStillDropsWindowsWhoseResetHasPassed() async {
        let clock = ClockBox(now)
        let model = makeModel(reader: SequencedQuotaReader([
            .success(snapshot()), .failure(AntigravityQuotaError.invalidResponse),
        ]), clock: clock)
        await model.refreshAntigravityQuota()
        await model.refreshAntigravityQuota()
        XCTAssertEqual(model.usageQuotaBars.count, 4)

        clock.date = now.addingTimeInterval(7_201)

        XCTAssertEqual(model.usageQuotaBars.map(\.heading), ["Weekly", "Weekly"], "the 5-hour windows have reset")
    }

    func test_aFailedReadRedrawsTheIconBarsSoAResetWindowDropsOutOfTheIconToo() async {
        let clock = ClockBox(now)
        let model = makeModel(reader: SequencedQuotaReader([
            .success(snapshot()), .failure(AntigravityQuotaError.unavailable),
        ]), clock: clock)
        await model.refreshAntigravityQuota()

        let redraw = FlagBox()
        withObservationTracking {
            _ = model.menuBarIconQuotaBars
        } onChange: {
            redraw.value = true
        }
        clock.date = now.addingTimeInterval(7_201)
        await model.refreshAntigravityQuota()

        XCTAssertTrue(redraw.value, "the icon observes the bars, which must change with the error")
        XCTAssertEqual(model.menuBarIconQuotaBars.map(\.heading), ["Weekly", "Weekly"], "the reset 5-hour windows left the icon")
    }

    func test_aRetryRunningAfterAFailureKeepsTheBarsAndHidesTheErrorRowUntilItEnds() async {
        let model = makeModel(reader: GoodFailThenHangReader(snapshot()))
        await model.refreshAntigravityQuota()
        await model.refreshAntigravityQuota()
        XCTAssertNotNil(model.antigravityQuotaError)

        let retry = Task { await model.refreshAntigravityQuota() }
        var spins = 0
        while !model.isRefreshingAntigravityQuota, spins < 10_000 {
            spins += 1
            await Task.yield()
        }
        XCTAssertTrue(model.isRefreshingAntigravityQuota, "the retry should be running")

        XCTAssertEqual(model.usageQuotaBars.count, 4, "the kept bars stay while the retry runs")
        XCTAssertNil(model.antigravityQuotaError)
        XCTAssertNil(model.antigravityQuotaStatusNote)

        retry.cancel()
        await retry.value
        XCTAssertNotNil(model.antigravityQuotaError, "a cancelled retry restores the error")
        XCTAssertEqual(model.usageQuotaBars.count, 4)
    }

    func test_aMissingCLIAfterAGoodReadClearsTheBarsAndChangesNothing() async {
        let model = makeModel(reader: SequencedQuotaReader([
            .success(snapshot()), .failure(AntigravityQuotaError.executableMissing),
        ]))
        await model.refreshAntigravityQuota()
        XCTAssertEqual(model.usageQuotaBars.count, 4)

        await model.refreshAntigravityQuota()

        XCTAssertTrue(model.usageQuotaBars.isEmpty)
        XCTAssertTrue(model.menuBarIconQuotaBars.isEmpty)
        XCTAssertFalse(model.showsAntigravityQuota)
        XCTAssertFalse(model.hasUsagePopoverContent)
        XCTAssertNil(model.antigravityQuotaStatusNote)
    }

    func test_openingThePopoverAfterAFailureRetriesEvenThoughTheKeptReadingIsFresh() async {
        let clock = ClockBox(now)
        let reader = SequencedQuotaReader([
            .success(snapshot()), .failure(AntigravityQuotaError.unavailable), .success(snapshot()),
        ])
        let model = makeModel(reader: reader, clock: clock)
        await model.refreshAntigravityQuota()
        await model.refreshAntigravityQuota()
        XCTAssertEqual(reader.calls, 2)

        clock.date = now.addingTimeInterval(30)
        await model.refreshAntigravityQuotaIfNeeded(for: .popoverOpened)
        XCTAssertEqual(reader.calls, 2, "the 60 second retry gap still applies")

        clock.date = now.addingTimeInterval(AppModel.antigravityPopoverRetryMinimumInterval + 1)
        await model.refreshAntigravityQuotaIfNeeded(for: .popoverOpened)

        XCTAssertEqual(reader.calls, 3, "a failed read is retried although the kept reading is not stale")
        XCTAssertNil(model.antigravityQuotaError)
    }

    func test_aLaterGoodReadClearsTheErrorAndUpdatesTheBars() async {
        let clock = ClockBox(now)
        let later = now.addingTimeInterval(600)
        let model = makeModel(reader: SequencedQuotaReader([
            .success(snapshot()),
            .failure(AntigravityQuotaError.unavailable),
            .success(snapshot(sampledAt: later, geminiFiveHourRemaining: 0.25)),
        ]), clock: clock)
        await model.refreshAntigravityQuota()
        await model.refreshAntigravityQuota()
        XCTAssertNotNil(model.antigravityQuotaError)

        clock.date = later
        await model.refreshAntigravityQuota()

        XCTAssertNil(model.antigravityQuotaError)
        XCTAssertEqual(model.usageQuotaBars.map(\.percentage), [75, 0, 100, 95])
        XCTAssertTrue(model.usageQuotaBars.allSatisfy { $0.lastUpdated == later })
    }

    // MARK: - Fixtures

    private func snapshot(
        sampledAt: Date? = nil,
        geminiFiveHourRemaining: Double = 0.625
    ) -> AntigravityQuotaSnapshot {
        let reset = now.addingTimeInterval(7_200)
        let weekly = now.addingTimeInterval(86_400)
        return AntigravityQuotaSnapshot(groups: [
            .init(name: "Gemini Models", windows: [
                .fiveHour: .init(remainingFraction: geminiFiveHourRemaining, resetAt: reset),
                .weekly: .init(remainingFraction: 1, resetAt: weekly),
            ]),
            .init(name: "Claude and GPT models", windows: [
                .fiveHour: .init(remainingFraction: 0, resetAt: reset),
                .weekly: .init(remainingFraction: 0.05, resetAt: weekly),
            ]),
        ], sampledAt: sampledAt ?? now)
    }

    private func makeModel(reader: any AntigravityQuotaReading, clock: ClockBox? = nil) -> AppModel {
        let clock = clock ?? ClockBox(now)
        return AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            notificationService: NotificationServiceSpy(),
            antigravityQuotaReader: reader,
            antigravityQuotaNow: { clock.date }
        )
    }
}

private struct FixedQuotaReader: AntigravityQuotaReading {
    let result: Result<AntigravityQuotaSnapshot, Error>

    func readQuota() async throws -> AntigravityQuotaSnapshot { try result.get() }
    func isExecutablePresent() -> Bool { true }
}

/// Fails once, then hangs until its task is cancelled.
private final class FailThenHangReader: AntigravityQuotaReading, @unchecked Sendable {
    private var calls = 0

    func readQuota() async throws -> AntigravityQuotaSnapshot {
        calls += 1
        if calls == 1 { throw AntigravityQuotaError.unavailable }
        try await Task.sleep(nanoseconds: 60_000_000_000)
        throw AntigravityQuotaError.unavailable
    }

    func isExecutablePresent() -> Bool { true }
}

/// A clock the test can move.
private final class ClockBox: @unchecked Sendable {
    var date: Date
    init(_ date: Date) { self.date = date }
}

/// Returns its results in order, then repeats the last one.
private final class SequencedQuotaReader: AntigravityQuotaReading, @unchecked Sendable {
    private let results: [Result<AntigravityQuotaSnapshot, Error>]
    private(set) var calls = 0

    init(_ results: [Result<AntigravityQuotaSnapshot, Error>]) { self.results = results }

    func readQuota() async throws -> AntigravityQuotaSnapshot {
        calls += 1
        return try results[min(calls, results.count) - 1].get()
    }

    func isExecutablePresent() -> Bool { true }
}

/// A flag a test can set from an observation callback.
private final class FlagBox: @unchecked Sendable {
    var value = false
}

/// A good reading, then a failure, then it hangs until its task is cancelled.
private final class GoodFailThenHangReader: AntigravityQuotaReading, @unchecked Sendable {
    private let good: AntigravityQuotaSnapshot
    private var calls = 0

    init(_ good: AntigravityQuotaSnapshot) { self.good = good }

    func readQuota() async throws -> AntigravityQuotaSnapshot {
        calls += 1
        if calls == 1 { return good }
        if calls == 2 { throw AntigravityQuotaError.unavailable }
        try await Task.sleep(nanoseconds: 60_000_000_000)
        throw AntigravityQuotaError.unavailable
    }

    func isExecutablePresent() -> Bool { true }
}
